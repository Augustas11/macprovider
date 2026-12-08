import Foundation

// Malibu is a CLI wrapper: onboarding runs install.sh, then Malibu monitors
// the launchd-managed macprovider-cli. No in-app register/autotune/spawn path.

@MainActor
final class LaunchProviderController: ObservableObject {

    enum TrustTier: String, Equatable, Codable {
        case provisional
        case trusted
    }

    enum Stage: Equatable {
        case idle
        case runningCLIInstall
        case startingAgent
        case importingProviderCredential
        case live(model: String, tier: TrustTier)
        case failed(stage: String, retryable: Bool, message: String)
    }

    @Published private(set) var stage: Stage = .idle
    @Published private(set) var installLogLines: [String] = []
    @Published private(set) var installProgress: CLIInstallRunner.InstallProgress?
    @Published private(set) var installStartedAt: Date?
    @Published var referralInput = ""
    @Published private(set) var referralInputAvailable = false
    @Published private(set) var referralAvailabilityChecked = false

    private var installProgressTask: Task<Void, Never>?
    private var lastLocalOnlyModel: String?
    private let replacementConfirmed: Bool
    private let repairExistingInstall: Bool
    private let dependencies: Dependencies

    struct Dependencies {
        var localInstallSucceeded: @MainActor () async -> Bool
        var restartSafeIncumbentPresent: @MainActor () async -> Bool
        var referralInputAvailable: @MainActor () async -> Bool
        var registerLoginItem: @MainActor () async throws -> Void
        var runCLIInstall: @MainActor (
            String?,
            Bool,
            Bool,
            @escaping @Sendable @MainActor (String) -> Void
        ) async throws -> Void
        var importCLIConfigAfterInstall: @MainActor () async throws -> Void
        var waitForInstalledProviderHealth: @MainActor () async -> Bool
        var attachInstalledProviderAfterInstall: @MainActor () async -> Bool
        var readConfigModel: () -> String?
        var providerStartFailure: @MainActor () -> String?
        var appIdentityConfigured: @MainActor () async -> Bool
        var waitBeforeImportRetry: @MainActor () async throws -> Void
        var runLocalOnlySetup: @MainActor (
            String,
            @escaping @Sendable @MainActor (String) -> Void
        ) async throws -> Void = { model, onLogLine in
            try await LocalOnlySetupRunner.installAndStart(
                model: model,
                onLogLine: onLogLine
            )
        }

        static func live(agent: MalibuAgent?) -> Dependencies {
            Dependencies(
                localInstallSucceeded: { await CLIInstallRunner.localInstallSucceeded() },
                restartSafeIncumbentPresent: {
                    await LaunchProviderController.restartSafeIncumbentPresent()
                },
                referralInputAvailable: {
                    await LaunchProviderController.referralInputAvailableForCurrentInstall()
                },
                registerLoginItem: { try AppLoginItem.register() },
                runCLIInstall: { referralCode, replacingIncumbentProvider, repairExistingInstall, onLogLine in
                    try await CLIInstallRunner.run(
                        referralCode: referralCode,
                        replacingIncumbentProvider: replacingIncumbentProvider,
                        repairExistingInstall: repairExistingInstall,
                        onLogLine: onLogLine
                    )
                },
                importCLIConfigAfterInstall: {
                    try await ProviderConfig.importExistingCLIConfig()
                },
                waitForInstalledProviderHealth: {
                    await LaunchProviderController.waitForInstalledProviderHealth(
                        timeout: MalibuOnboardingTimeouts.firstServingFrameSec
                    )
                },
                attachInstalledProviderAfterInstall: {
                    await agent?.monitorInstalledProviderIfPresent(
                        timeout: MalibuOnboardingTimeouts.firstServingFrameSec
                    ) ?? false
                },
                readConfigModel: { ProviderConfig.readModel() },
                providerStartFailure: { agent?.providerStartFailure },
                appIdentityConfigured: { await ProviderConfig.isConfigured },
                waitBeforeImportRetry: {
                    try await Task.sleep(
                        nanoseconds: UInt64(MalibuOnboardingTimeouts.providerTokenImportRetryIntervalSec * 1_000_000_000)
                    )
                }
            )
        }
    }

    init(
        agent: MalibuAgent? = nil,
        replacementConfirmed: Bool = false,
        repairExistingInstall: Bool = false,
        dependencies: Dependencies? = nil
    ) {
        self.replacementConfirmed = replacementConfirmed
        self.repairExistingInstall = repairExistingInstall
        self.dependencies = dependencies ?? .live(agent: agent)
    }

    func launch() async {
        if repairExistingInstall && !replacementConfirmed {
            await launchViaCLIInstall(
                referralCode: nil,
                replacingIncumbentProvider: false,
                repairExistingInstall: true
            )
            return
        }

        let referralCode: String?
        do {
            referralCode = try ReferralOnboardingInput.normalize(referralInput)
        } catch {
            stage = .failed(stage: "referral", retryable: true, message: error.localizedDescription)
            return
        }

        if let referralCode {
            if !(await dependencies.referralInputAvailable()) {
                stage = .failed(
                    stage: "referral",
                    retryable: true,
                    message: "Invite entry is unavailable with the currently installed provider software. Update Malibu and provider software, then retry."
                )
                return
            }
            if replacementConfirmed {
                await launchViaCLIInstall(
                    referralCode: referralCode,
                    replacingIncumbentProvider: true
                )
                return
            }
            if await dependencies.localInstallSucceeded() {
                await finalizeExistingInstall(
                    logLine: "Background provider is already running locally. Connecting Malibu to it."
                )
                return
            }
            if await dependencies.restartSafeIncumbentPresent() {
                await launchViaCLIInstall(referralCode: nil, replacingIncumbentProvider: false)
                return
            }
            await launchViaCLIInstall(referralCode: referralCode, replacingIncumbentProvider: false)
            return
        }

        if replacementConfirmed {
            stage = .failed(
                stage: "referral",
                retryable: true,
                message: CLIInstallRunner.Error.ReferralFailure.required.message
            )
            return
        }

        if await dependencies.localInstallSucceeded() {
            await finalizeExistingInstall(
                logLine: "Background provider is already running locally. Connecting Malibu to it."
            )
            return
        }
        if await dependencies.restartSafeIncumbentPresent() {
            await launchViaCLIInstall(referralCode: nil, replacingIncumbentProvider: false)
            return
        }
        stage = .failed(
            stage: "referral",
            retryable: true,
            message: CLIInstallRunner.Error.ReferralFailure.required.message
        )
    }

    func refreshReferralInputAvailability() async {
        referralInputAvailable = await dependencies.referralInputAvailable()
        referralAvailabilityChecked = true
    }

    func retry() async {
        guard case .failed(let failedStage, let retryable, _) = stage, retryable else { return }
        if failedStage == "localSetup", let model = lastLocalOnlyModel {
            await launchLocalOnly(model: model)
            return
        }
        await launch()
    }

    /// Starts Malibu in invite-free local-only mode: writes `local_only: true`,
    /// starts `macprovider-cli serve --local-only`, and attaches without needing
    /// coordinator registration or a referral code.
    func launchLocalOnly(model: String) async {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stage = .failed(stage: "localSetup", retryable: true, message: "Select a model to run on this Mac.")
            return
        }
        lastLocalOnlyModel = trimmed
        installStartedAt = Date()
        do {
            stage = .runningCLIInstall
            installLogLines = []
            try await dependencies.runLocalOnlySetup(trimmed) { [weak self] line in
                guard let self else { return }
                self.installLogLines.append(LogTailBuffer.redacted(line))
                if self.installLogLines.count > 200 {
                    self.installLogLines.removeFirst(self.installLogLines.count - 200)
                }
            }
            stage = .startingAgent
            guard await dependencies.waitForInstalledProviderHealth() else {
                let message = dependencies.providerStartFailure()
                    ?? ProviderLogDiagnostics.timeoutMessage(logHint: ProviderLogDiagnostics.logHint())
                throw launchdMonitorUnavailableError(message: message)
            }
            guard await dependencies.attachInstalledProviderAfterInstall() else {
                let message = dependencies.providerStartFailure()
                    ?? ProviderLogDiagnostics.timeoutMessage(logHint: ProviderLogDiagnostics.logHint())
                throw launchdMonitorUnavailableError(message: message)
            }
            let activeModel = dependencies.readConfigModel() ?? trimmed
            stage = .live(model: activeModel, tier: .provisional)
        } catch {
            stage = .failed(stage: "localSetup", retryable: true, message: error.localizedDescription)
        }
        installStartedAt = nil
    }

    func setPayoutWallet(_ address: String) async throws {
        throw NSError(
            domain: "Malibu.WalletBinding",
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Wallet setup is not available in this Malibu build."]
        )
    }

    func refreshFromExistingInstall() async {
        guard !replacementConfirmed, !repairExistingInstall else { return }
        switch stage {
        case .idle, .failed(stage: "cliInstall", _, _), .failed(stage: "identityImport", _, _):
            break
        default:
            return
        }
        guard await dependencies.localInstallSucceeded() else { return }
        await finalizeExistingInstall(logLine: "Background provider is already running locally.")
    }

    private func launchViaCLIInstall(
        referralCode: String?,
        replacingIncumbentProvider: Bool,
        repairExistingInstall: Bool = false
    ) async {
        beginInstallProgressWatch()
        defer { endInstallProgressWatch() }
        do {
            stage = .runningCLIInstall
            installLogLines = []
            if ProviderConfig.readLocalOnly() {
                try? await ProviderConfig.clearLocalOnlyFlagViaControlSocketOrLocal()
            }
            try await dependencies.runCLIInstall(
                referralCode,
                replacingIncumbentProvider,
                repairExistingInstall
            ) { [weak self] line in
                guard let self else { return }
                self.installLogLines.append(LogTailBuffer.redacted(line))
                if self.installLogLines.count > 200 {
                    self.installLogLines.removeFirst(self.installLogLines.count - 200)
                }
            }
            var importError: Error?
            do {
                try await dependencies.importCLIConfigAfterInstall()
            } catch {
                if isRetriableImportError(error) {
                    importError = error
                    installLogLines.append(deferredImportMessage(for: error))
                } else {
                    stage = .failed(stage: "identityImport", retryable: true, message: error.localizedDescription)
                    return
                }
            }
            await finalizeInstall(pendingImportError: importError)
        } catch let CLIInstallRunner.Error.referralFailure(failure) {
            await refreshReferralInputAvailability()
            stage = .failed(
                stage: "referral",
                retryable: true,
                message: failure.message
            )
        } catch {
            stage = .failed(stage: "cliInstall", retryable: true, message: error.localizedDescription)
        }
    }

    private func finalizeExistingInstall(logLine: String) async {
        installLogLines = [logLine]
        guard !Task.isCancelled else { return }
        if await dependencies.appIdentityConfigured() {
            await finalizeInstall()
            return
        }
        var importError: Error?
        do {
            try await dependencies.importCLIConfigAfterInstall()
        } catch {
            guard isRetriableImportError(error) else {
                stage = .failed(stage: "identityImport", retryable: true, message: error.localizedDescription)
                return
            }
            importError = error
            installLogLines.append(deferredImportMessage(for: error))
        }
        await finalizeInstall(pendingImportError: importError)
    }

    private func finalizeInstall(pendingImportError: Error? = nil) async {
        do {
            stage = .startingAgent
            guard await dependencies.waitForInstalledProviderHealth() else {
                let message = dependencies.providerStartFailure()
                    ?? ProviderLogDiagnostics.timeoutMessage(logHint: ProviderLogDiagnostics.logHint())
                throw launchdMonitorUnavailableError(message: message)
            }
            if let pendingImportError {
                stage = .importingProviderCredential
                do {
                    try await retryPendingImportAfterProviderStart(initialError: pendingImportError)
                } catch {
                    stage = .failed(stage: "identityImport", retryable: true, message: error.localizedDescription)
                    return
                }
            }
            guard await dependencies.appIdentityConfigured() else {
                stage = .failed(
                    stage: "identityImport",
                    retryable: true,
                    message: providerIdentityImportUnavailableError(
                        underlying: ProviderConfig.SaveError.savedIdentityNotConfigured
                    ).localizedDescription
                )
                return
            }
            guard await dependencies.attachInstalledProviderAfterInstall() else {
                let message = dependencies.providerStartFailure()
                    ?? ProviderLogDiagnostics.timeoutMessage(logHint: ProviderLogDiagnostics.logHint())
                throw launchdMonitorUnavailableError(message: message)
            }
            try await dependencies.registerLoginItem()
            let model = dependencies.readConfigModel() ?? "installed"
            stage = .live(model: model, tier: .provisional)
        } catch {
            stage = .failed(stage: "cliInstall", retryable: true, message: error.localizedDescription)
        }
    }

    private func retryPendingImportAfterProviderStart(initialError: Error) async throws {
        var lastError = initialError
        for attempt in 1...MalibuOnboardingTimeouts.providerTokenImportRetryAttempts {
            try Task.checkCancellation()
            do {
                try await dependencies.importCLIConfigAfterInstall()
                return
            } catch {
                guard isRetriableImportError(error) else {
                    throw error
                }
                lastError = error
                if attempt < MalibuOnboardingTimeouts.providerTokenImportRetryAttempts {
                    try await dependencies.waitBeforeImportRetry()
                }
            }
        }
        throw providerIdentityImportUnavailableError(underlying: lastError)
    }

    private func launchdMonitorUnavailableError(message: String) -> NSError {
        NSError(
            domain: "Malibu.LaunchProviderController",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func isMissingProviderToken(_ error: Error) -> Bool {
        if case ProviderConfig.SaveError.missingProviderToken = error {
            return true
        }
        return false
    }

    private func isRetriableImportError(_ error: Error) -> Bool {
        isMissingProviderToken(error)
    }

    private func providerIdentityImportUnavailableError(underlying: Error) -> NSError {
        NSError(
            domain: "Malibu.LaunchProviderController",
            code: 4,
            userInfo: [
                NSLocalizedDescriptionKey: "The existing provider was not fully imported after the background provider became healthy. Retry setup once saved provider access is available.",
                NSUnderlyingErrorKey: underlying,
            ]
        )
    }

    private func deferredImportMessage(for error: Error) -> String {
        if isMissingProviderToken(error) {
            return "Saved provider access is not available yet; waiting for the background provider before import."
        }
        return "Provider import failed; waiting for the background provider before retrying."
    }

    private static func waitForInstalledProviderHealth(timeout: TimeInterval) async -> Bool {
        guard let port = ProviderConfig.readHTTPPort(),
              (ProviderConfig.readLocalOnly() || ProviderConfig.readProviderID() != nil),
              StartupState.launchdInstallEvidenceExists() else {
            return false
        }
        let deadline = Date().addingTimeInterval(max(1, timeout))
        while Date() < deadline {
            if Task.isCancelled {
                return false
            }
            if await InstalledProviderMonitor.isHealthy(port: port) {
                return true
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return false
    }

    private static func referralInputAvailableForCurrentInstall() async -> Bool {
        let bundledHandoffEnabled = Bundle.main.object(
            forInfoDictionaryKey: "MalibuBundledReferralBootstrapV1"
        ) as? Bool == true
        // Malibu executes its separately bundled, signed installer. Fresh or
        // partial installs therefore use that verified capability rather than
        // requiring a possibly stopped installed provider to negotiate it.
        return bundledHandoffEnabled
    }

    private static func restartSafeIncumbentPresent(
        paths: ProviderPaths = .current,
        fileManager: FileManager = .default
    ) async -> Bool {
        guard let providerID = ProviderConfig.readProviderID(paths: paths),
              (try? ProviderCredentialHandoffRunner.resolveInstalledExecutable(
                  home: fileManager.homeDirectoryForCurrentUser,
                  fileManager: fileManager
              )) != nil else {
            return false
        }
        if ProviderConfig.hasProviderToken(paths: paths) {
            return true
        }
        if await ProviderConfig.isConfigured(paths: paths) {
            return true
        }
        if let credential = try? await ProviderCredentialHandoffRunner.credentialStatus(
            configURL: paths.configFile,
            expectedProviderID: providerID
        ), credential.restartSafe {
            return true
        }
        let manifest = fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/macprovider/install_manifest.json"
        )
        let launchd = fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/LaunchAgents/live.malibu.provider.plist"
        )
        return fileManager.isReadableFile(atPath: manifest.path)
            && fileManager.isReadableFile(atPath: launchd.path)
    }

    static func referralHandoffAvailable(
        bundledHandoffEnabled: Bool,
        installedCLIAdvertisesReferralBootstrapV1: Bool?
    ) -> Bool {
        guard bundledHandoffEnabled else { return false }
        return installedCLIAdvertisesReferralBootstrapV1 ?? true
    }

    private func beginInstallProgressWatch() {
        installStartedAt = Date()
        installProgress = .starting
        installProgressTask?.cancel()
        installProgressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // snapshot() runs the `ps` subprocess off the main actor; the
                // await suspends (never blocks) the main actor, and we hop back
                // only to assign installProgress.
                let logLines = self.installLogLines
                let next = await CLIInstallRunner.ActivityMonitor.snapshot(logLines: logLines)
                guard !Task.isCancelled else { return }
                self.installProgress = next
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func endInstallProgressWatch() {
        installProgressTask?.cancel()
        installProgressTask = nil
        installStartedAt = nil
        installProgress = nil
    }
}

enum StartupRoute: Equatable {
    case startAgent
    case startAgentAndRepairWatchdog
    case repairExistingInstall
    case showOnboarding
    case showLaunchdConflict
    case showImportDialog
    case quit
}

enum MigrationDecision: Equatable {
    case importExisting
    case startFresh
    case cancel
}

struct MigrationResult: Equatable {
    let route: StartupRoute
    let backupPath: String?
}

struct StartupState: Equatable {
    let configExists: Bool
    let appMarkerExists: Bool
    let appIdentityConfigured: Bool
    let launchdInstallEvidenceExists: Bool
    let backgroundProviderHealthy: Bool
    let launchdJobNeedsRepair: Bool
    let launchdJobNeedsManualIntervention: Bool
    let providerLaunchdJobNeedsRepair: Bool
    let watchdogJobNeedsRepair: Bool

    init(
        configExists: Bool,
        appMarkerExists: Bool,
        appIdentityConfigured: Bool,
        launchdInstallEvidenceExists: Bool,
        backgroundProviderHealthy: Bool,
        launchdJobNeedsRepair: Bool = false,
        launchdJobNeedsManualIntervention: Bool = false,
        providerLaunchdJobNeedsRepair: Bool? = nil,
        watchdogJobNeedsRepair: Bool = false
    ) {
        self.configExists = configExists
        self.appMarkerExists = appMarkerExists
        self.appIdentityConfigured = appIdentityConfigured
        self.launchdInstallEvidenceExists = launchdInstallEvidenceExists
        self.backgroundProviderHealthy = backgroundProviderHealthy
        self.launchdJobNeedsRepair = launchdJobNeedsRepair
        self.launchdJobNeedsManualIntervention = launchdJobNeedsManualIntervention
        self.providerLaunchdJobNeedsRepair = providerLaunchdJobNeedsRepair ?? launchdJobNeedsRepair
        self.watchdogJobNeedsRepair = watchdogJobNeedsRepair
    }

    @MainActor
    static func detect(
        paths: ProviderPaths = .current,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        launchctlURL: URL = URL(fileURLWithPath: "/bin/launchctl"),
        fileManager: FileManager = .default
    ) async -> StartupState {
        let fm = fileManager
        try? await ProviderConfig.recoverPendingImportIfNeeded(paths: paths)
        let configExists = fm.fileExists(atPath: paths.configFile.path)
        let markerExists = fm.fileExists(atPath: paths.appMarkerFile.path)
        let identityConfigured = await ProviderConfig.isConfigured(paths: paths)
        let launchdInstallEvidenceExists = Self.launchdInstallEvidenceExists(
            paths: paths,
            homeDirectory: homeDirectory,
            fileManager: fm
        )
        let launchdRepairEvidenceExists = Self.launchdRepairEvidenceExists(
            paths: paths,
            homeDirectory: homeDirectory,
            fileManager: fm
        )

        var backgroundProviderHealthy = false
        let isLocalOnly = ProviderConfig.readLocalOnly(paths: paths)
        if case let .serviceStatusResponse(liveStatus) = try? await ControlSocketClient.request(
            .serviceStatusRequest,
            socketPath: paths.controlSocket.path,
            connectTimeout: 0.35,
            responseTimeout: 1.0
        ), liveStatus.providerPID > 0 {
            if let livePort = liveStatus.httpPort ?? ProviderConfig.readHTTPPort(paths: paths) {
                backgroundProviderHealthy = await InstalledProviderMonitor.isHealthy(port: livePort)
            } else {
                backgroundProviderHealthy = true
            }
        } else if (isLocalOnly || ProviderConfig.readProviderID(paths: paths) != nil),
                  let port = ProviderConfig.readHTTPPort(paths: paths),
                  launchdInstallEvidenceExists {
            backgroundProviderHealthy = await InstalledProviderMonitor.isHealthy(port: port)
        }
        let providerRepairState = InstalledProviderMonitor.launchdServiceRepairState(
                launchctlURL: launchctlURL,
                homeDirectory: homeDirectory,
                fileManager: fm
        )
        let launchdJobNeedsRepair = launchdRepairEvidenceExists && providerRepairState.needsRepair
        // A loaded provider label with an unexpected executable/plist is a
        // conflict even when the on-disk evidence is missing or unsafe. The
        // installer intentionally refuses label-only reclamation without a
        // durable recovery plist, so routing this state to onboarding would
        // create a retry loop instead of exposing the required manual action.
        let providerNeedsManualIntervention = providerRepairState.requiresManualIntervention
        let watchdogRepairState = InstalledProviderMonitor.launchdServiceRepairState(
                label: InstalledProviderMonitor.watchdogLaunchdLabel,
                launchctlURL: launchctlURL,
                homeDirectory: homeDirectory,
                expectedProgram: homeDirectory
                    .appendingPathComponent(".local/share/macprovider-watchdog/macprovider-health-monitor"),
                alternateProgram: homeDirectory
                    .appendingPathComponent(".local/share/macprovider-watchdog/watchdog.sh"),
                fileManager: fm
            )
        // Do not gate watchdog inspection on a readable plist. A loaded job
        // whose plist disappeared or became unsafe is itself a manual
        // conflict; suppressing that state creates an endless repair loop.
        let watchdogJobNeedsRepair = launchdRepairEvidenceExists && watchdogRepairState.needsRepair
        let watchdogNeedsManualIntervention = watchdogRepairState.requiresManualIntervention

        return StartupState(
            configExists: configExists,
            appMarkerExists: markerExists,
            appIdentityConfigured: identityConfigured,
            launchdInstallEvidenceExists: launchdInstallEvidenceExists,
            backgroundProviderHealthy: backgroundProviderHealthy,
            launchdJobNeedsRepair: launchdJobNeedsRepair || watchdogJobNeedsRepair,
            launchdJobNeedsManualIntervention: providerNeedsManualIntervention || watchdogNeedsManualIntervention,
            providerLaunchdJobNeedsRepair: launchdJobNeedsRepair,
            watchdogJobNeedsRepair: watchdogJobNeedsRepair
        )
    }

    func route() -> StartupRoute {
        if launchdJobNeedsManualIntervention {
            return .showLaunchdConflict
        }
        if configExists && !appMarkerExists {
            return .showImportDialog
        }
        if providerLaunchdJobNeedsRepair {
            return .repairExistingInstall
        }
        if watchdogJobNeedsRepair {
            return backgroundProviderHealthy ? .startAgentAndRepairWatchdog : .repairExistingInstall
        }
        if configExists && appMarkerExists && !appIdentityConfigured {
            return .showOnboarding
        }
        if backgroundProviderHealthy {
            return .startAgent
        }
        // Launchd + config but provider still starting: attach and poll health.
        if launchdInstallEvidenceExists && configExists {
            return .startAgent
        }
        // Legacy app-track config without launchd, or launchd plist without config:
        // run install.sh via onboarding instead of a reconnect loop.
        if configExists || launchdInstallEvidenceExists {
            return .showOnboarding
        }
        return .showOnboarding
    }

    static func launchdInstallEvidenceExists(
        paths: ProviderPaths = .current,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> Bool {
        let fm = fileManager
        let home = homeDirectory
        let manifest = home.appendingPathComponent("Library/Application Support/macprovider/install_manifest.json")
        let launchd = home.appendingPathComponent("Library/LaunchAgents/live.malibu.provider.plist")
        func trusted(_ url: URL) -> Bool {
            InstalledProviderMonitor.isSafePrivateDirectoryChain(
                url.deletingLastPathComponent(),
                under: home
            ) && InstalledProviderMonitor.hasTrustedPrivateFile(
                at: url,
                maxBytes: 64 * 1024,
                fileManager: fm
            )
        }
        return trusted(manifest) || trusted(launchd)
    }

    /// Repair is admitted only when Malibu can present the same durable
    /// incumbent identity that install.sh requires before bypassing referral
    /// admission. A stale plist or manifest by itself is onboarding evidence,
    /// not proof that the existing provider can be safely repaired in place.
    static func launchdRepairEvidenceExists(
        paths: ProviderPaths = .current,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> Bool {
        let fm = fileManager
        let configDirectory = paths.configFile.deletingLastPathComponent()
        let providerIDURL = configDirectory.appendingPathComponent("provider_id")
        let manifest = homeDirectory.appendingPathComponent(
            "Library/Application Support/macprovider/install_manifest.json"
        )
        let launchd = homeDirectory.appendingPathComponent(
            "Library/LaunchAgents/live.malibu.provider.plist"
        )
        func trusted(_ url: URL, maxBytes: Int = 1024 * 1024) -> Bool {
            InstalledProviderMonitor.isSafePrivateDirectoryChain(
                url.deletingLastPathComponent(),
                under: homeDirectory
            ) && InstalledProviderMonitor.hasTrustedPrivateFile(
                at: url,
                maxBytes: maxBytes,
                fileManager: fm
            )
        }
        guard let configuredProviderID = ProviderConfig.readProviderID(paths: paths),
              trusted(paths.configFile),
              let savedProviderID = InstalledProviderMonitor.readOwnerPrivateRegularFile(
                  providerIDURL,
                  maxBytes: 64 * 1024,
                  fileManager: fm
              ),
              String(decoding: savedProviderID, as: UTF8.self)
                  .trimmingCharacters(in: .whitespacesAndNewlines) == configuredProviderID,
              trusted(providerIDURL, maxBytes: 64 * 1024),
              trusted(manifest),
              let manifestData = InstalledProviderMonitor.readOwnerPrivateRegularFile(
                  manifest,
                  maxBytes: 64 * 1024,
                  fileManager: fm
              ),
              let manifestObject = try? JSONSerialization.jsonObject(with: manifestData),
              let manifestValues = manifestObject as? [String: Any],
              let installPrefix = manifestValues["install_prefix"] as? String,
              let binaryPath = manifestValues["binary_path"] as? String,
              let launchdLabels = manifestValues["launchd_labels"] as? [String],
              let launchdPlists = manifestValues["launchd_plists"] as? [String] else {
            return false
        }
        let installDirectory = URL(fileURLWithPath: installPrefix).standardizedFileURL
        let expectedBinaryPath = installDirectory.appendingPathComponent("macprovider-cli").path
        guard installPrefix == installDirectory.path,
              InstalledProviderMonitor.isSupportedProviderInstallDirectory(
                  installDirectory,
                  under: homeDirectory
              ),
              binaryPath == expectedBinaryPath,
              launchdLabels.isEmpty
                  || launchdLabels.contains(InstalledProviderMonitor.providerLaunchdLabel),
              launchdPlists.contains(launchd.path) else {
            return false
        }
        // #1289: a legitimate install can lose its LaunchAgent plist (and leave
        // manifest launchd_labels empty) when a prior install stalled before the
        // launchd layer was written. Ownership is still proven by the matching
        // config/provider_id, the manifest (install_prefix / binary_path and the
        // expected plist path listed in launchd_plists), and the installed
        // binary; the repair transaction rebuilds the plist. So a genuinely
        // absent plist is acceptable — but a plist that IS present must still be
        // owner-trusted and valid. This mirrors repair_safe_incumbent_present in
        // install.sh, which tolerates a missing plist but rejects an unsafe one.
        let legacyBinaryPath = homeDirectory
            .appendingPathComponent(".local/bin/macprovider-cli")
            .path
        if fm.fileExists(atPath: launchd.path) {
            guard trusted(launchd),
                  let plistData = InstalledProviderMonitor.readOwnerPrivateRegularFile(
                      launchd,
                      maxBytes: 64 * 1024,
                      fileManager: fm
                  ),
                  let plistObject = try? PropertyListSerialization.propertyList(
                      from: plistData,
                      options: [],
                      format: nil
                  ),
                  let plistValues = plistObject as? [String: Any],
                  plistValues["Label"] as? String == InstalledProviderMonitor.providerLaunchdLabel,
                  let plistProgram = (plistValues["Program"] as? String)
                      ?? (plistValues["ProgramArguments"] as? [String])?.first,
                  plistProgram == binaryPath || plistProgram == legacyBinaryPath else {
                return false
            }
        }
        return true
    }

    static func applyMigrationDecision(
        _ decision: MigrationDecision,
        paths: ProviderPaths = .current,
        now: Date = Date(),
        deferStartFreshBackup: Bool = false,
        importCredentialIntoCLI: (@Sendable (URL) async throws -> Void)? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        launchctlURL: URL = URL(fileURLWithPath: "/bin/launchctl")
    ) async throws -> MigrationResult {
        switch decision {
        case .importExisting:
            let preImportState = await StartupState.detect(
                paths: paths,
                homeDirectory: homeDirectory,
                launchctlURL: launchctlURL
            )
            if preImportState.launchdJobNeedsManualIntervention {
                return MigrationResult(route: .showLaunchdConflict, backupPath: nil)
            }
            if preImportState.launchdJobNeedsRepair {
                return MigrationResult(route: .repairExistingInstall, backupPath: nil)
            }
            if let importCredentialIntoCLI {
                try await ProviderConfig.importExistingCLIConfig(
                    paths: paths,
                    importCredentialIntoCLI: importCredentialIntoCLI
                )
            } else {
                try await ProviderConfig.importExistingCLIConfig(paths: paths)
            }
            let state = await StartupState.detect(
                paths: paths,
                homeDirectory: homeDirectory,
                launchctlURL: launchctlURL
            )
            return MigrationResult(route: state.route(), backupPath: nil)
        case .startFresh:
            let preStartFreshState = await StartupState.detect(
                paths: paths,
                homeDirectory: homeDirectory,
                launchctlURL: launchctlURL
            )
            if preStartFreshState.launchdJobNeedsManualIntervention {
                return MigrationResult(route: .showLaunchdConflict, backupPath: nil)
            }
            if deferStartFreshBackup {
                return MigrationResult(route: .showOnboarding, backupPath: nil)
            }
            let backup = try ProviderConfig.startFreshMovingCLIConfigAside(now: now, paths: paths)
            return MigrationResult(route: .showOnboarding, backupPath: backup?.path)
        case .cancel:
            return MigrationResult(route: .quit, backupPath: nil)
        }
    }
}
