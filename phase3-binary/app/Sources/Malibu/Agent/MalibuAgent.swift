import Combine
import Foundation

// AUDIT R1 + R2 fixes wired into this file:
//   - H1 (R1): crash reconnect used to re-enter start() while `child` was still
//         non-nil, so the guard returned immediately and the daemon never
//         restarted. We now nil `child` before scheduling reconnect.
//   - H2 (R1): intentional stop paths must NOT fire onUnexpectedExit; a flag on
//         CLIChildProcess suppresses the callback and MalibuAgent cancels
//         any pending reconnect task before setting child = nil.
//   - H3 (R2): reconnect task could complete `start()` AFTER shutdown() returned.
//         We now gate `start()` on an isShuttingDown flag and re-check it after
//         every suspension.
//   - H4 (R2): `start()` refuses to launch when ProviderConfig.isConfigured
//         is false. Onboarding "Start earning" no longer bypasses the deep-
//         link + Keychain gate.
//   - A1 (R1+R2): pause/resume no longer optimistically flip snapshot.state.
//         A legacy all-zero metrics tuple is treated as unavailable so older
//         supported CLI peers cannot misreport "no earnings" as authoritative.

@MainActor
final class MalibuAgent: ObservableObject {
    @Published private(set) var snapshot: AgentSnapshot = .empty
    @Published private(set) var logLines: [String] = []
    @Published private(set) var providerStartFailure: String?
    @Published private(set) var rewardActivityEvents: [RewardActivityEvent] = []
    @Published private(set) var rewardActivityNextBeforeID: String?
    @Published private(set) var rewardActivityLoading = false
    @Published private(set) var rewardActivityError: String?
    @Published private(set) var rewardAuditSupported = false
    /// #2535: what the local provider is serving now, from loopback health
    /// reads and the provider's own receipt log lines.
    @Published private(set) var liveActivity = EarnLiveActivity()
    private var rewardActivityPendingBeforeID: String?
    private var rewardActivityRequestID: UUID?
    private var rewardActivityControl: ControlSocketClient?
    private var rewardActivityProviderID: String?
    private var controlSocketPath: String?

    private var child: CLIChildProcess?
    private var control: ControlSocketClient?
    private var metricsPoller: Task<Void, Never>?
    private var eventStreamTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var providerLogTail: ProviderLogTail?
    private var providerLogTailCancellable: AnyCancellable?
    private var watchdogLogTailCancellable: AnyCancellable?
    private var watchdogLogLines: [String] = []
    private var reconnect = ReconnectPolicy()
    private let thermalMonitor = ThermalMonitor()
    private var cancellables: Set<AnyCancellable> = []
    // AUDIT R2 CODE H3 fix: once shutdown begins, refuse any subsequent start()
    // — including a reconnect Task that already slept past its cancellation
    // check but hadn't yet re-entered the MainActor.
    private var isShuttingDown: Bool = false
    private var healthPollTask: Task<Void, Never>?
    private var monitorsLaunchdProvider = false
    /// Reward projections may become fresh only after the current provider
    /// passes both the local readiness and service-identity checks.
    private var providerProjectionEligible = false
    private var lastRequestsRateSample: (total: Int, date: Date)?
    private var lastLiveEarningsRefreshAt: Date?
    /// A finished request asks the CLI for fresh earnings at most this often.
    static let liveEarningsRefreshMinimumInterval: TimeInterval = 5
    /// First timestamp of the current local health/status miss streak.
    /// Cleared on a successful `/v1/status` refresh.
    var localStatusMissStartedAt: Date?
    private var dashboardObservationFileURLForTest: URL?
    private var latestReleaseFetchedAt: Date?
    /// No latest-release fetch before this time (#2036): set after a failure
    /// or a spent GitHub API budget so the two-second status poll never
    /// re-requests a failing source.
    private var latestReleaseRetryAfter: Date?
    private var latestReleaseRefreshInFlight = false
    private var cliUpdateTask: Task<Void, Never>?
    private var providerSoftwareRepairTask: Task<Void, Never>?
    private var suppressedProviderSoftwareRepairEvidenceLine: String?
    /// HOME-ACL stranded installs get one automatic repair attempt per session
    /// so a sideloaded Malibu.app actually lands the bundled watchdog/CLI.
    private var homeACLAutoRepairAttempted = false
    /// Attach first so a still-serving provider keeps Ready copy, then repair.
    private var homeACLAutoRepairAllowed = false
    private var hardwareVerificationRetryTask: Task<Void, Never>?
    /// Set while corrective `--recover-hardware-admission` may have drained
    /// launchd and therefore owes a restore/bootstrap. Cleared on success.
    private var hardwareRecoveryOwnsLaunchdRestore = false
    private var credentialRepairTask: Task<Void, Never>?
    private var admissionIdentityRecoveryTask: Task<Void, Never>?
    private var referralStatusExpiryTask: Task<Void, Never>?
    private let referralActionWatchdog = ReferralActionWatchdog()
    private let cliUpdateRunner: @Sendable (
        _ installedVersion: String?,
        _ compatibilitySetID: String?,
        _ onLogLine: @escaping @Sendable @MainActor (String) -> Void
    ) async throws -> Void
    private let providerSoftwareRepairRunner: @Sendable (
        _ onLogLine: @escaping @Sendable @MainActor (String) -> Void
    ) async throws -> Void
    private let recoveryDiagnosticsBundleWriter: @Sendable @MainActor (
        _ snapshot: AgentSnapshot,
        _ providerLogLines: [String],
        _ watchdogLogURL: URL?,
        _ launchdNeedsRepair: Bool,
        _ appVersion: String
    ) throws -> URL
    private var lastReferralRefreshRequestedAt: Date?
    private let latestReleaseTTL: TimeInterval = 3600
    private let appAttestEnrollment: AppAttestEnrollment
    private var appAttestEnrollmentTask: Task<Void, Never>?
    /// SPEC-049-R035 attestor; nil until the provider serves, and on Macs
    /// and builds without App Attest.
    private let privacyCodeBoundAttestorFactory: @MainActor () -> PrivacyCodeBoundAttestorServer?
    private var privacyCodeBoundAttestor: PrivacyCodeBoundAttestorServer?

    init(
        initialSnapshot: AgentSnapshot = .empty,
        initialProviderStartFailure: String? = nil,
        projectionEligibleForMetrics: Bool = false,
        cliUpdateRunner: @escaping @Sendable (
            _ installedVersion: String?,
            _ compatibilitySetID: String?,
            _ onLogLine: @escaping @Sendable @MainActor (String) -> Void
        ) async throws -> Void = { installedVersion, compatibilitySetID, onLogLine in
            try await CLIUpdateRunner.run(
                installedVersion: installedVersion,
                compatibilitySetID: compatibilitySetID,
                onLogLine: onLogLine
            )
        },
        providerSoftwareRepairRunner: @escaping @Sendable (
            _ onLogLine: @escaping @Sendable @MainActor (String) -> Void
        ) async throws -> Void = { onLogLine in
            try await CLIInstallRunner.run(
                referralCode: nil,
                replacingIncumbentProvider: false,
                repairExistingInstall: true,
                onLogLine: onLogLine
            )
        },
        recoveryDiagnosticsBundleWriter: @escaping @Sendable @MainActor (
            _ snapshot: AgentSnapshot,
            _ providerLogLines: [String],
            _ watchdogLogURL: URL?,
            _ launchdNeedsRepair: Bool,
            _ appVersion: String
        ) throws -> URL = { snapshot, providerLogLines, watchdogLogURL, launchdNeedsRepair, appVersion in
            try ProviderRecoveryDiagnosticsBundle.write(
                snapshot: snapshot,
                providerLogLines: providerLogLines,
                watchdogLogURL: watchdogLogURL,
                launchdNeedsRepair: launchdNeedsRepair,
                appVersion: appVersion
            )
        },
        appAttestEnrollment: AppAttestEnrollment = .live,
        privacyCodeBoundAttestorFactory: @escaping @MainActor () -> PrivacyCodeBoundAttestorServer? = { PrivacyCodeBoundAttestorServer.live() }
    ) {
        self.appAttestEnrollment = appAttestEnrollment
        self.privacyCodeBoundAttestorFactory = privacyCodeBoundAttestorFactory
        snapshot = initialSnapshot
        providerStartFailure = initialProviderStartFailure
        providerProjectionEligible = projectionEligibleForMetrics
        self.cliUpdateRunner = cliUpdateRunner
        self.providerSoftwareRepairRunner = providerSoftwareRepairRunner
        self.recoveryDiagnosticsBundleWriter = recoveryDiagnosticsBundleWriter
        thermalMonitor.$state
            .sink { [weak self] state in
                self?.snapshot.thermalState = state
            }
            .store(in: &cancellables)
        snapshot.thermalState = thermalMonitor.state
    }

    // MARK: - Lifecycle

    func start() async {
        guard !isShuttingDown else { return }

        guard ProviderConfig.readLocalOnly() || ProviderConfig.readProviderID() != nil else {
            snapshot.state = .error
            snapshot.lastError = "Not set up yet. Click Start Local AI or Launch Provider to activate."
            return
        }
        guard StartupState.launchdInstallEvidenceExists() else {
            snapshot.state = .error
            snapshot.lastError = "Not set up yet. Click Launch Provider to run the installer."
            return
        }
        guard await ProviderConfig.isConfigured else {
            snapshot.state = .error
            snapshot.lastError = "Not set up yet. Click Launch Provider to activate."
            return
        }

        // Release any Malibu-spawned CLI from older builds before attaching to launchd.
        await releaseSpawnedChildForLaunchdMonitor()

        snapshot.state = .starting
        restoreDashboardObservation()
        if await monitorInstalledProviderIfPresent() {
            homeACLAutoRepairAllowed = true
            scheduleHomeACLAutoRepairIfNeeded()
            return
        }
        homeACLAutoRepairAllowed = true
        startProviderLogTail()
        scheduleHomeACLAutoRepairIfNeeded()

        if let failure = providerStartFailure {
            snapshot.state = .error
            snapshot.lastError = failure
            return
        }
        guard !isShuttingDown else { return }

        if let failure = diagnosedProviderFailure(includingLaunchdState: true) {
            providerStartFailure = failure
            snapshot.state = .error
            snapshot.lastError = failure
            return
        }

        snapshot.state = .reconnecting
        snapshot.lastError = ProviderLogDiagnostics.timeoutMessage(
            logHint: ProviderLogDiagnostics.logHint()
        )
        await scheduleReconnect()
    }

    // Do not flip state until the CLI persists and acknowledges the lifecycle
    // transition. Malibu requests the transaction but never owns pause state.
    func pause() async {
        guard let control else {
            snapshot.lastError = "Provider control is unavailable. Malibu will retry the local connection."
            return
        }
        snapshot.pauseAcknowledged = false
        do {
            try await control.send(.pauseRequest)
        } catch {
            snapshot.lastError = "Could not request provider pause: \(error.localizedDescription)"
        }
    }

    func resume() async {
        guard let control else {
            snapshot.lastError = "Provider control is unavailable. Malibu will retry the local connection."
            return
        }
        do {
            try await control.send(.resumeRequest)
        } catch {
            snapshot.lastError = "Could not request provider resume: \(error.localizedDescription)"
        }
    }

    func refreshReferralStatus() async {
        guard snapshot.hasTrustedReferralBoundary() else {
            snapshot.referralAvailability = .unsupported
            snapshot.referralStatus = nil
            snapshot.referralLastError = nil
            return
        }
        guard control != nil else {
            snapshot.referralAvailability = .unavailable
            snapshot.referralLastError = "The provider control connection is unavailable."
            return
        }
        snapshot.referralLastError = nil
        _ = await requestReferralStatusIfDue()
    }

    func startReferralChallenge() async {
        guard snapshot.hasTrustedReferralBoundary(),
              snapshot.localStatusCapabilities.contains("referral_advocacy_v1"),
              snapshot.referralStatus?.isCurrent() == true,
              snapshot.referralStatus?.canStartSocialChallenge == true,
              let control else { return }
        beginReferralAction()
        snapshot.referralLastError = nil
        do {
            try await control.send(.referralChallengeRequest)
        } catch {
            finishReferralAction()
            resumeReferralStatusExpiryOrRefresh()
            snapshot.referralLastError = "The X verification request could not reach the provider."
        }
    }

    func reopenReferralChallenge() async {
        guard snapshot.hasTrustedReferralBoundary(),
              snapshot.localStatusCapabilities.contains("referral_advocacy_v1"),
              let pending = snapshot.referralStatus?.pendingChallenge,
              pending.expiresAt > Date(),
              let control else { return }
        beginReferralAction()
        snapshot.referralLastError = nil
        do {
            try await control.send(.referralChallengeReopenRequest)
        } catch {
            finishReferralAction()
            resumeReferralStatusExpiryOrRefresh()
            snapshot.referralLastError = "The X composer could not be reopened by the provider."
        }
    }

    func verifyReferralPost(_ postURL: String) async {
        guard snapshot.hasTrustedReferralBoundary(),
              snapshot.localStatusCapabilities.contains("referral_advocacy_v1"),
              snapshot.referralStatus?.isCurrent() == true,
              snapshot.referralStatus?.pendingChallenge != nil,
              let control else { return }
        beginReferralAction()
        snapshot.referralLastError = nil
        do {
            try await control.send(.referralVerifyRequest(postURL: postURL))
        } catch {
            finishReferralAction()
            resumeReferralStatusExpiryOrRefresh()
            snapshot.referralLastError = "The X post could not be submitted to the provider."
        }
    }

    func cancelReferralChallenge() async {
        guard snapshot.hasTrustedReferralBoundary(),
              snapshot.localStatusCapabilities.contains("referral_advocacy_v1"),
              snapshot.referralStatus?.isCurrent() == true,
              let control else { return }
        beginReferralAction()
        snapshot.referralLastError = nil
        do {
            try await control.send(.referralChallengeCancelRequest)
        } catch {
            finishReferralAction()
            resumeReferralStatusExpiryOrRefresh()
            snapshot.referralLastError = "The pending X verification could not be cleared."
        }
    }

    /// Online #582 recovery without reinstalling provider identity.
    /// Pending trust resubmits stored evidence; corrective paths use the CLI
    /// `--recover-hardware-admission` drain/recommend/restore transaction.
    func retryHardwareVerification() async {
        guard !isShuttingDown else { return }
        guard AgentSnapshotPresenter.publicStatus(snapshot).executableAction == .retryHardwareVerification else {
            return
        }
        guard !snapshot.hardwareVerificationRetryInProgress else { return }
        if let previous = hardwareVerificationRetryTask {
            previous.cancel()
            await previous.value
        }
        guard !isShuttingDown, !Task.isCancelled else { return }
        let pendingTrust = snapshot.lifecycleReason == "autotune_evidence_required"
        snapshot.hardwareVerificationRetryInProgress = true
        snapshot.hardwareVerificationRetryLastError = nil
        hardwareVerificationRetryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !self.isShuttingDown {
                    self.snapshot.hardwareVerificationRetryInProgress = false
                }
            }
            var attemptedCorrectiveRecovery = !pendingTrust
            do {
                let cliURL = URL(fileURLWithPath: CLIUpdateRunner.installedCLIPath())
                if pendingTrust {
                    do {
                        try await AutotuneRecommendationRunner.runPendingEvidenceResubmit(cliURL: cliURL)
                    } catch let AutotuneRecommendationError.nonZeroExit(code, _) where code == 10 {
                        // Stored recommendation/evidence missing or stale —
                        // fall through to corrective drain/restore recovery.
                        attemptedCorrectiveRecovery = true
                        self.hardwareRecoveryOwnsLaunchdRestore = true
                        try await AutotuneRecommendationRunner.runHardwareAdmissionRecovery(cliURL: cliURL)
                    }
                } else {
                    self.hardwareRecoveryOwnsLaunchdRestore = true
                    try await AutotuneRecommendationRunner.runHardwareAdmissionRecovery(cliURL: cliURL)
                }
                guard !Task.isCancelled, !self.isShuttingDown else {
                    await self.restoreLaunchdIfCorrectiveRecoveryOwned(attemptedCorrectiveRecovery)
                    return
                }
                self.hardwareRecoveryOwnsLaunchdRestore = false
                self.snapshot.hardwareVerificationRetryLastError = nil
                if let port = ProviderConfig.readHTTPPort() {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await self.applyProviderSnapshot(port: port)
                }
            } catch is CancellationError {
                await self.restoreLaunchdIfCorrectiveRecoveryOwned(attemptedCorrectiveRecovery)
                return
            } catch {
                await self.restoreLaunchdIfCorrectiveRecoveryOwned(attemptedCorrectiveRecovery)
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.snapshot.hardwareVerificationRetryLastError =
                    AgentSnapshotPresenter.publicErrorDetail(error.localizedDescription)
                    ?? "Provider setup could not be completed. Export diagnostics for support."
                self.assembleRecoveryDiagnosticsBundle()
            }
        }
        await hardwareVerificationRetryTask?.value
    }

    private func restoreLaunchdIfCorrectiveRecoveryOwned(_ attemptedCorrectiveRecovery: Bool) async {
        guard AutotuneRecommendationRunner.shouldBestEffortBootstrapLaunchd(
            attemptedCorrectiveRecovery: attemptedCorrectiveRecovery
        ) || hardwareRecoveryOwnsLaunchdRestore else {
            return
        }
        await AutotuneRecommendationRunner.bestEffortBootstrapLaunchdProvider()
        hardwareRecoveryOwnsLaunchdRestore = false
    }

    func updateCLINow() async {
        guard !snapshot.cliUpdateInProgress else { return }
        guard !snapshot.providerSoftwareRepairInProgress else { return }
        guard AgentSnapshotPresenter.updateAvailable(snapshot) else { return }
        cliUpdateTask?.cancel()
        snapshot.cliUpdateInProgress = true
        let installedVersion = snapshot.cliVersion
        let compatibilitySetID = snapshot.compatibilitySetID
        cliUpdateTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.cliUpdateRunner(installedVersion, compatibilitySetID) { line in
                    self.logLines.append(LogTailBuffer.redacted(line))
                    if self.logLines.count > 400 {
                        self.logLines.removeFirst(self.logLines.count - 400)
                    }
                }
                self.snapshot.cliUpdateLastError = nil
                self.recordProviderSoftwareInstallHandledAutoupdateACL()
                if let port = ProviderConfig.readHTTPPort() {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await self.applyProviderSnapshot(port: port)
                }
            } catch {
                self.snapshot.cliUpdateLastError = error.localizedDescription
            }
            self.snapshot.cliUpdateInProgress = false
        }
        await cliUpdateTask?.value
    }

    func repairProviderSoftware() async {
        guard !isShuttingDown,
              AgentSnapshotPresenter.canRepairProviderSoftware(snapshot) else { return }
        if let previous = providerSoftwareRepairTask {
            previous.cancel()
            await previous.value
        }
        guard !isShuttingDown, !Task.isCancelled else { return }
        let attemptedRepairEvidenceLine = providerSoftwareRepairEvidenceLine(
            watchdogLogLines: watchdogLogLines,
            watchdogLogURL: ProviderPaths.current.watchdogLog
        )
        snapshot.providerSoftwareRepairInProgress = true
        snapshot.providerSoftwareRepairLastError = nil
        providerSoftwareRepairTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !self.isShuttingDown {
                    self.snapshot.providerSoftwareRepairInProgress = false
                    self.refreshDiagnosticFindings()
                }
            }
            do {
                try await self.providerSoftwareRepairRunner { line in
                    self.logLines.append(LogTailBuffer.redacted(line))
                    if self.logLines.count > 400 {
                        self.logLines.removeFirst(self.logLines.count - 400)
                    }
                    self.refreshDiagnosticFindings()
                }
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.snapshot.providerSoftwareRepairLastError = nil
                self.snapshot.providerSoftwareRepairRecommended = false
                self.recordProviderSoftwareInstallHandledAutoupdateACL()
                self.watchdogLogLines.append(ProviderLogDiagnostics.providerSoftwareInstallHandledAutoupdateACLMarker)
                do {
                    try await ProviderConfig.importExistingCLIConfig()
                } catch {
                    self.logLines.append("Provider import after repair will retry after provider restart.")
                }
                if let port = ProviderConfig.readHTTPPort() {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled, !self.isShuttingDown else { return }
                    await self.applyProviderSnapshot(port: port)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.snapshot.providerSoftwareRepairLastError = error.localizedDescription
                self.suppressedProviderSoftwareRepairEvidenceLine = attemptedRepairEvidenceLine
                self.snapshot.providerSoftwareRepairRecommended = false
                self.snapshot.providerSoftwareRepairInProgress = false
                self.assembleRecoveryDiagnosticsBundle()
                self.recordProviderSoftwareInstallFailedAutoupdateACL()
                self.watchdogLogLines.append(ProviderLogDiagnostics.providerSoftwareInstallFailedAutoupdateACLMarker)
            }
        }
        await providerSoftwareRepairTask?.value
    }

    private func scheduleHomeACLAutoRepairIfNeeded() {
        guard homeACLAutoRepairAllowed, !homeACLAutoRepairAttempted, !isShuttingDown else { return }
        guard AgentSnapshotPresenter.canRepairProviderSoftware(snapshot) else { return }
        guard providerSoftwareRepairTask == nil else { return }
        Task { [weak self] in
            await self?.repairProviderSoftware()
            self?.homeACLAutoRepairAttempted = true
        }
    }

    private func recordProviderSoftwareInstallHandledAutoupdateACL(paths: ProviderPaths = .current) {
        recordProviderSoftwareInstallAutoupdateACLMarker(
            ProviderLogDiagnostics.providerSoftwareInstallHandledAutoupdateACLMarker,
            paths: paths
        )
    }

    private func recordProviderSoftwareInstallFailedAutoupdateACL(paths: ProviderPaths = .current) {
        recordProviderSoftwareInstallAutoupdateACLMarker(
            ProviderLogDiagnostics.providerSoftwareInstallFailedAutoupdateACLMarker,
            paths: paths
        )
    }

    private func recordProviderSoftwareInstallAutoupdateACLMarker(
        _ marker: String,
        paths: ProviderPaths = .current
    ) {
        do {
            try FileManager.default.createDirectory(
                at: paths.watchdogLog.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let line = "[\(timestamp)] \(marker)\n"
            let data = Data(line.utf8)
            if FileManager.default.fileExists(atPath: paths.watchdogLog.path) {
                let handle = try FileHandle(forWritingTo: paths.watchdogLog)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } else {
                try data.write(to: paths.watchdogLog, options: .atomic)
            }
        } catch {
            logLines.append("Provider software repair marker could not be recorded; diagnostics may show an older update-recovery hint.")
        }
    }

    func repairProviderCredential() async {
        guard !isShuttingDown,
              AgentSnapshotPresenter.canRepairCredential(snapshot),
              let expectedProviderID = snapshot.localProviderID,
              ProviderConfig.readProviderID() == expectedProviderID else { return }
        if let previous = credentialRepairTask {
            previous.cancel()
            await previous.value
        }
        guard !isShuttingDown, !Task.isCancelled else { return }
        snapshot.credentialRepairInProgress = true
        snapshot.credentialRepairLastError = nil
        credentialRepairTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await ProviderCredentialHandoffRunner.repairCredential(
                    configURL: ProviderPaths.current.configFile,
                    expectedProviderID: expectedProviderID,
                    previousServiceInstanceID: self.snapshot.serviceInstanceID
                )
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.applyCredentialSnapshot(result)
                if let port = ProviderConfig.readHTTPPort() {
                    await self.applyProviderSnapshot(port: port)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.snapshot.credentialRepairLastError = error.localizedDescription
                await self.refreshCredentialDiagnosis()
                self.assembleRecoveryDiagnosticsBundle()
            }
            if !self.isShuttingDown {
                self.snapshot.credentialRepairInProgress = false
            }
        }
        await credentialRepairTask?.value
    }

    func repairAdmissionIdentity() async {
        guard !isShuttingDown,
              AgentSnapshotPresenter.canRepairAdmissionIdentity(snapshot) else { return }
        let expectedProviderID = snapshot.localProviderID
        if let configError = AgentSnapshotPresenter.admissionIdentityRecoveryConfigError(
            expectedProviderID: expectedProviderID,
            configuredProviderID: ProviderConfig.readProviderID()
        ) {
            snapshot.admissionIdentityRecoveryLastError = configError
            return
        }
        guard let expectedProviderID else { return }
        if let previous = admissionIdentityRecoveryTask {
            previous.cancel()
            await previous.value
        }
        guard !isShuttingDown, !Task.isCancelled else { return }
        let activate = ["approval_required", "committed_cleanup"]
            .contains(snapshot.admissionIdentityRecoveryJournalState)
            || snapshot.admissionIdentityState == "recovery_pending"
        snapshot.admissionIdentityRecoveryInProgress = true
        snapshot.admissionIdentityRecoveryLastError = nil
        admissionIdentityRecoveryTask = Task { [weak self] in
            guard let self else { return }
            do {
                if activate {
                    let result = try await ProviderCredentialHandoffRunner.activateAdmissionIdentityRecovery(
                        configURL: ProviderPaths.current.configFile,
                        expectedProviderID: expectedProviderID,
                        previousServiceInstanceID: self.snapshot.serviceInstanceID
                    )
                    guard !Task.isCancelled, !self.isShuttingDown else { return }
                    self.snapshot.applyAdmissionIdentityRecoveryJournal(result)
                    self.snapshot.admissionIdentityState = "ready"
                    self.snapshot.admissionIdentityPublicKeySHA256 = result.publicKeySHA256
                    self.snapshot.admissionIdentityPendingPublicKeySHA256 = nil
                    self.snapshot.admissionIdentityTransitionError = nil
                    self.snapshot.admissionIdentityRecoveryAction = "none"
                    if let port = ProviderConfig.readHTTPPort() {
                        await self.applyProviderSnapshot(port: port)
                    }
                } else {
                    let incidentID = "malibu-\(UUID().uuidString.lowercased())"
                    let result = try await ProviderCredentialHandoffRunner.stageAdmissionIdentityRecovery(
                        configURL: ProviderPaths.current.configFile,
                        expectedProviderID: expectedProviderID,
                        incidentID: incidentID,
                        reason: "Malibu network verification repair"
                    )
                    guard !Task.isCancelled, !self.isShuttingDown else { return }
                    self.snapshot.applyAdmissionIdentityRecoveryJournal(result)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                self.snapshot.admissionIdentityRecoveryLastError = error.localizedDescription
                self.assembleRecoveryDiagnosticsBundle()
            }
            if !self.isShuttingDown {
                self.snapshot.admissionIdentityRecoveryInProgress = false
            }
        }
        await admissionIdentityRecoveryTask?.value
    }

    // Detach Malibu from the standalone launchd provider. Option 2 makes the
    // CLI the lifecycle owner, so quitting or updating the read-only app must
    // never drain, stop, or restart a healthy provider. Explicit uninstall is
    // performed separately by the CLI-owned teardown transaction.
    func shutdown(gracefulSeconds: Int) async {
        _ = gracefulSeconds
        isShuttingDown = true
        reconnectTask?.cancel(); reconnectTask = nil
        healthPollTask?.cancel(); healthPollTask = nil
        cliUpdateTask?.cancel(); cliUpdateTask = nil
        appAttestEnrollmentTask?.cancel(); appAttestEnrollmentTask = nil
        let repairSoftwareTask = providerSoftwareRepairTask
        providerSoftwareRepairTask = nil
        repairSoftwareTask?.cancel()
        await repairSoftwareTask?.value
        referralStatusExpiryTask?.cancel(); referralStatusExpiryTask = nil
        let hardwareRetryTask = hardwareVerificationRetryTask
        hardwareVerificationRetryTask = nil
        hardwareRetryTask?.cancel()
        await hardwareRetryTask?.value
        // Only restore when corrective recovery may have drained launchd.
        // Ordinary quit must not re-bootstrap an intentionally unloaded job.
        if hardwareRecoveryOwnsLaunchdRestore {
            await AutotuneRecommendationRunner.bestEffortBootstrapLaunchdProvider()
            hardwareRecoveryOwnsLaunchdRestore = false
        }
        let admissionRecoveryTask = admissionIdentityRecoveryTask
        admissionIdentityRecoveryTask = nil
        admissionRecoveryTask?.cancel()
        await admissionRecoveryTask?.value
        let repairTask = credentialRepairTask
        credentialRepairTask = nil
        repairTask?.cancel()
        await repairTask?.value
        monitorsLaunchdProvider = false
        lastRequestsRateSample = nil
        privacyCodeBoundAttestor?.stop()
        privacyCodeBoundAttestor = nil
        await control?.close()
        await rewardActivityControl?.close()
        metricsPoller?.cancel(); metricsPoller = nil
        eventStreamTask?.cancel(); eventStreamTask = nil
        stopProviderLogTail()
        logLines = []
        child = nil
        control = nil
        controlSocketPath = nil
        clearRewardActivity(closeConnection: false)
        snapshot = .empty
        snapshot.thermalState = thermalMonitor.state
    }

    // MARK: - Private

    /// Attach to an existing launchd-managed provider (CLI install track).
    /// Returns true when local /v1/health is reachable on the configured port.
    @discardableResult
    func monitorInstalledProviderIfPresent(
        timeout: TimeInterval = MalibuOnboardingTimeouts.firstServingFrameSec
    ) async -> Bool {
        guard let port = ProviderConfig.readHTTPPort(),
              (ProviderConfig.readLocalOnly() || ProviderConfig.readProviderID() != nil) else {
            return false
        }
        providerStartFailure = nil
        await releaseSpawnedChildForLaunchdMonitor()
        startProviderLogTail()
        monitorsLaunchdProvider = true
        // An app attaching during an update may see only startup failures.
        // Keep observing even when this initial attempt returns a diagnostic
        // or times out; the replacement service can recover without relaunch.
        defer {
            if !isShuttingDown { startHealthPolling(port: port) }
        }
        let deadline = Date().addingTimeInterval(max(1, timeout))
        let pollInterval: TimeInterval = 2
        while Date() < deadline {
            if await InstalledProviderMonitor.isHealthy(port: port) {
                monitorsLaunchdProvider = true
                providerStartFailure = nil
                await applyProviderSnapshot(port: port)
                await refreshAdmissionIdentityRecoveryDiagnosis()
                await attachInstalledProviderControlIfAvailable()
                scheduleAppAttestEnrollment()
                return snapshot.state == .serving
            }
            if let failure = diagnosedProviderFailure() {
                providerStartFailure = failure
                snapshot.state = .error
                snapshot.lastError = failure
                await refreshCredentialDiagnosis()
                return false
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            let sleep = min(pollInterval, remaining)
            try? await Task.sleep(nanoseconds: UInt64(sleep * 1_000_000_000))
        }
        let failure = diagnosedProviderFailure(includingLaunchdState: true)
            ?? ProviderLogDiagnostics.timeoutMessage(logHint: ProviderLogDiagnostics.logHint())
        providerStartFailure = failure
        snapshot.state = .error
        snapshot.lastError = failure
        await refreshCredentialDiagnosis()
        return false
    }

    /// Stop a Malibu-spawned CLI child before attaching to launchd. Without
    /// this, onboarding can leave two macprovider-cli processes (different
    /// ports, same provider_id) running concurrently.
    private func releaseSpawnedChildForLaunchdMonitor() async {
        invalidateProviderProjectionFreshness()
        reconnectTask?.cancel()
        reconnectTask = nil
        let oldControl = control
        let oldRewardActivityControl = rewardActivityControl
        metricsPoller?.cancel()
        metricsPoller = nil
        eventStreamTask?.cancel()
        eventStreamTask = nil
        control = nil
        controlSocketPath = nil
        clearRewardActivity(closeConnection: false)
        if child != nil {
            child?.markStopping()
            try? await oldControl?.send(.shutdownRequest(graceSeconds: 5))
            await child?.stop(gracePeriod: 5)
        }
        await oldControl?.close()
        await oldRewardActivityControl?.close()
        child = nil
        invalidateProviderProjectionFreshness()
    }

    private func applyProviderSnapshot(port: Int) async {
        async let healthTask = InstalledProviderMonitor.fetchHealth(port: port)
        async let pidsTask = InstalledProviderMonitor.resolveServicePIDs()
        let status = await InstalledProviderMonitor.fetchStatus(port: port)
        let pids = await pidsTask
        await applyInstalledProviderObservation(
            status: status,
            health: await healthTask,
            expectedProviderID: ProviderConfig.readProviderID(),
            launchdPID: pids.providerPID,
            enginePID: pids.enginePID,
            liveCodeMatches: ProviderCredentialHandoffRunner.validatedInstalledProcessMatches(pid:)
        )
        refreshLatestReleaseIfNeeded()
    }

    /// Accept a replacement service only after the same provider, launchd PID
    /// and installed executable checks used for initial attachment pass again.
    func applyInstalledProviderObservation(
        status: InstalledProviderMonitor.StatusSnapshot?,
        health: InstalledProviderMonitor.HealthSnapshot?,
        expectedProviderID: String?,
        launchdPID: Int?,
        enginePID: Int? = nil,
        liveCodeMatches: (pid_t) -> Bool
    ) async {
        let healthReady = applyHealthCounters(health)
        if let rewardActivityProviderID, rewardActivityProviderID != expectedProviderID {
            // Configuration identity changed even if the live process has not
            // yet passed identity matching. Never show the prior provider's
            // coordinator history during that transition.
            clearRewardActivity()
        }
        let isLocalOnly = ProviderConfig.readLocalOnly()
        let identityMatched = status.map { fetched in
            if isLocalOnly && expectedProviderID == nil {
                guard let pid = fetched.servicePID, pid > 0 else { return false }
                if let launchdPID, launchdPID != pid { return false }
                return liveCodeMatches(pid_t(pid))
            }
            guard let expectedProviderID else { return false }
            return InstalledProviderMonitor.serviceIdentityMatches(
                fetched,
                expectedProviderID: expectedProviderID,
                launchdPID: launchdPID,
                liveCodeMatches: liveCodeMatches
            )
        } ?? false
        var hardFailClosed = false
        let identityMismatch = status != nil && !identityMatched
        let effectiveEnginePID = enginePID ?? status?.engineRuntime?.pid
        if let status, identityMatched, isLocalOnly, expectedProviderID == nil {
            providerStartFailure = nil
            localStatusMissStartedAt = nil
            snapshot.serviceInstanceID = status.serviceInstanceID
            snapshot.servicePID = status.servicePID
            snapshot.engineRuntime = status.engineRuntime
            ProviderConfig.updateSplitEnginePort(status.engineRuntime?.enginePort)
            snapshot.currentModelID = status.modelID ?? ProviderConfig.readModel()
            snapshot.currentModelIDFromStatus = status.modelID != nil
            snapshot.currentModelLoaded = status.modelLoaded
            snapshot.state = (status.modelLoaded == true || healthReady) ? .serving : .starting
            snapshot.lastError = nil
            return
        }
        if let status, let expectedProviderID, identityMatched {
            let serviceChanged = snapshot.serviceInstanceID != status.serviceInstanceID
                || snapshot.servicePID != status.servicePID
            let preservingWarmEngine = snapshot.engineRuntime != nil
                && status.engineRuntime != nil
                && snapshot.engineRuntime?.instanceID == status.engineRuntime?.instanceID
                && snapshot.engineRuntime?.pid == status.engineRuntime?.pid
            if serviceChanged {
                // A connection to the previous service must not hold the new
                // service's metrics/referral channel open or deliver old frames.
                let previousControl = control
                control = nil
                controlSocketPath = nil
                eventStreamTask?.cancel()
                eventStreamTask = nil
                metricsPoller?.cancel()
                metricsPoller = nil
                markReferralControlDisconnected()
                if !preservingWarmEngine {
                    lastRequestsRateSample = nil
                }
                snapshot.invalidateLocalStatusObservation(preserveWarmEngine: preservingWarmEngine)
                snapshot.diagnosticFindings = []
                if let previousControl {
                    Task { await previousControl.close() }
                }
            }
            snapshot.engineRuntime = status.engineRuntime
            ProviderConfig.updateSplitEnginePort(status.engineRuntime?.enginePort)
            providerStartFailure = nil
            localStatusMissStartedAt = nil
            applyLocalProviderIdentity(expectedProviderID)
            snapshot.localStatusContractVersion = status.contractVersion
            snapshot.localStatusMinimumReaderVersion = status.minimumReaderVersion
            snapshot.localStatusContractCompatible = status.contractCompatible
            snapshot.localStatusLifecycleOwner = status.lifecycleOwner
            snapshot.localStatusCapabilities = status.capabilities
            snapshot.statusObservationID = status.observationID
            snapshot.statusObservedAt = status.observedAt
            snapshot.statusObservationValidForMS = status.observationValidForMS
            snapshot.statusObservationFresh = status.observationFresh
            snapshot.serviceInstanceID = status.serviceInstanceID
            snapshot.servicePID = status.servicePID
            snapshot.serviceBootSession = status.serviceBootSession
            snapshot.serviceStartedAt = status.serviceStartedAt
            snapshot.serviceRole = status.serviceRole
            snapshot.lifecycleRecordState = status.transitionRecordState
            snapshot.lifecycleSequence = status.transitionSequence
            snapshot.lifecycleTransitionID = status.transitionID
            snapshot.lifecycleTransitionAt = status.transitionAt
            snapshot.lifecycleState = status.transitionState
            snapshot.lifecycleReason = status.transitionReason
            snapshot.lifecycleAuthority = status.transitionAuthority
            snapshot.lifecycleWriter = status.transitionWriter
            snapshot.lifecycleOperationID = status.transitionOperationID
            snapshot.lifecycleOperatorPaused = status.operatorPaused
            snapshot.lifecycleLastRestart = status.lastRestart
            snapshot.lifecycleLastRejection = status.lastRejection
            snapshot.lifecycleLastUpdate = status.lastUpdate
            snapshot.lifecycleLastWatchdog = status.lastWatchdog
            snapshot.lifecycleLeaseState = status.lifecycleLeaseState
            snapshot.lifecycleLeaseKind = status.lifecycleLeaseKind
            snapshot.lifecycleLeaseOperationID = status.lifecycleLeaseOperationID
            snapshot.lifecycleLeaseExpiresWallMS = status.lifecycleLeaseExpiresWallMS
            if status.modelStatusTrusted {
                snapshot.currentModelID = status.modelID
                snapshot.currentModelIDFromStatus = true
                snapshot.currentModelLoaded = status.modelLoaded
                snapshot.modelHash = status.modelHash
                snapshot.modelHashAlgorithm = status.modelHashAlgorithm
                snapshot.weightsManifestSHA256 = status.weightsManifestSHA256
                snapshot.weightsManifestAlgorithm = status.weightsManifestAlgorithm
            }
            snapshot.credentialSource = status.credentialSource
            snapshot.credentialState = status.credentialState
            snapshot.credentialRestartSafe = status.credentialRestartSafe
            snapshot.credentialMigrationPending = status.credentialMigrationPending
            snapshot.credentialRecoveryAction = status.credentialRecoveryAction
            snapshot.credentialStatusObservedAt = status.observedAt
            snapshot.credentialStatusFromDiagnostic = false
            snapshot.admissionIdentitySource = status.admissionIdentitySource
            snapshot.admissionIdentityState = status.admissionIdentityState
            snapshot.admissionIdentityPublicKeySHA256 = status.admissionIdentityPublicKeySHA256
            snapshot.admissionIdentityPendingPublicKeySHA256 = status.admissionIdentityPendingPublicKeySHA256
            snapshot.admissionIdentityPreviousPublicKeySHA256 = status.admissionIdentityPreviousPublicKeySHA256
            snapshot.admissionIdentityPreviousValidUntil = status.admissionIdentityPreviousValidUntil
            snapshot.admissionIdentityCoordinatorGeneration = status.admissionIdentityCoordinatorGeneration
            snapshot.admissionIdentityCoordinatorPublicKeySHA256 = status.admissionIdentityCoordinatorPublicKeySHA256
            snapshot.admissionIdentityCoordinatorKeyRole = status.admissionIdentityCoordinatorKeyRole
            snapshot.admissionIdentityTransitionError = status.admissionIdentityTransitionError
            snapshot.admissionIdentityRecoveryAction = status.admissionIdentityRecoveryAction
            snapshot.coordinatorIdentityAdmissionMode = status.coordinatorIdentityAdmissionMode
            snapshot.coordinatorConnected = status.coordinatorConnected
            snapshot.networkState = status.networkState
            providerProjectionEligible = true
            snapshot.advertisedMaxConcurrency = status.advertisedMaxConcurrency
            snapshot.providerEngine = status.engine
            snapshot.localImageGenerationState = status.localImageGenerationState
            snapshot.catalogState = status.catalogState
            snapshot.catalogReleaseID = status.catalogReleaseID
            snapshot.catalogDigest = status.catalogDigest
            snapshot.catalogSignerKeyID = status.catalogSignerKeyID
            snapshot.catalogSource = status.catalogSource
            snapshot.compatibilitySetID = status.compatibilitySetID
            snapshot.compatibilitySetSHA256 = status.compatibilitySetSHA256
            restoreDashboardObservation(providerID: expectedProviderID)
            if let version = status.binaryVersion {
                snapshot.cliVersion = ProviderCLIVersion.normalize(version)
            }
            snapshot.coordinatorRecommendedVersion = status.recommendedVersion.map(ProviderCLIVersion.normalize)
            if snapshot.hasTrustedReferralBoundary() {
                if snapshot.referralAvailability == .unsupported {
                    snapshot.referralAvailability = .unavailable
                }
            } else {
                referralStatusExpiryTask?.cancel()
                referralStatusExpiryTask = nil
                snapshot.referralAvailability = .unsupported
                snapshot.referralStatus = nil
                snapshot.referralLastError = nil
                finishReferralAction()
            }
        } else if LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
            fetchedStatus: status != nil,
            identityMatched: identityMatched,
            missStartedAt: localStatusMissStartedAt,
            launchdPID: launchdPID,
            engineAlive: effectiveEnginePID != nil
        ) {
            // Identity mismatch and a missing launchd pid are hard fails for the control plane.
            // Preserve warm engine state only while the engine PID/status is genuinely observed alive
            // and identity matched, so stale engine state is cleared if both processes stop.
            let pidGone = launchdPID == nil
            let engineGone = effectiveEnginePID == nil
            let controlPlaneHardFail = pidGone || identityMismatch
            hardFailClosed = controlPlaneHardFail
            let preserveWarmEngine = !engineGone
                && !identityMismatch
                && (snapshot.engineRuntime == nil || effectiveEnginePID == snapshot.engineRuntime?.pid)
            snapshot.invalidateLocalStatusObservation(
                clearBuyerServingHold: controlPlaneHardFail,
                preserveWarmEngine: preserveWarmEngine
            )
            if !preserveWarmEngine {
                ProviderConfig.updateSplitEnginePort(nil)
            }
            if controlPlaneHardFail {
                invalidateProviderProjectionFreshness()
            }
        } else {
            noteLocalStatusPollMiss()
        }
        let localReady = !hardFailClosed && ((status != nil && identityMatched) || healthReady)
        if !localReady && (hardFailClosed || launchdPID == nil) {
            invalidateProviderProjectionFreshness()
        }
        reconcileNetworkState(
            localReady: localReady,
            hardFailClosed: hardFailClosed,
            identityMismatch: hardFailClosed && identityMismatch
        )
        refreshDiagnosticFindings()
    }

    private func noteLocalStatusPollMiss(now: Date = Date()) {
        if localStatusMissStartedAt == nil {
            localStatusMissStartedAt = now
        }
    }

    private func refreshCredentialDiagnosis() async {
        guard FileManager.default.fileExists(atPath: ProviderPaths.current.configFile.path),
              let expectedProviderID = ProviderConfig.readProviderID() else { return }
        do {
            let result = try await ProviderCredentialHandoffRunner.credentialStatus(
                configURL: ProviderPaths.current.configFile,
                expectedProviderID: expectedProviderID
            )
            if !snapshot.hasFreshServeOwnedCredentialState() {
                applyCredentialSnapshot(result)
            }
        } catch {
            snapshot.credentialRepairLastError = snapshot.credentialRepairLastError
                ?? error.localizedDescription
        }
        await refreshAdmissionIdentityRecoveryDiagnosis()
    }

    private func refreshAdmissionIdentityRecoveryDiagnosis() async {
        guard FileManager.default.fileExists(atPath: ProviderPaths.current.configFile.path),
              let expectedProviderID = ProviderConfig.readProviderID() else {
            if snapshot.admissionIdentityRecoveryJournalState != nil {
                snapshot.admissionIdentityRecoveryLastError =
                    "Network verification repair requires the current provider setup."
            }
            return
        }
        do {
            let result = try await ProviderCredentialHandoffRunner.admissionIdentityRecoveryStatus(
                configURL: ProviderPaths.current.configFile,
                expectedProviderID: expectedProviderID
            )
            snapshot.applyAdmissionIdentityRecoveryJournal(result)
        } catch {
            snapshot.admissionIdentityRecoveryLastError = error.localizedDescription
        }
    }

    private func applyCredentialSnapshot(_ credential: ProviderCredentialHandoffRunner.CredentialSnapshot) {
        applyLocalProviderIdentity(credential.providerID)
        snapshot.credentialSource = credential.source
        snapshot.credentialState = credential.condition
        snapshot.credentialRestartSafe = credential.restartSafe
        snapshot.credentialMigrationPending = credential.migrationPending
        snapshot.credentialRecoveryAction = credential.action
        snapshot.credentialStatusObservedAt = Date()
        snapshot.credentialStatusFromDiagnostic = true
        refreshDiagnosticFindings()
    }

    /// Local /v1/health readiness only — coordinator session is reconciled separately.
    @discardableResult
    private func applyHealthSnapshot(port: Int) async -> Bool {
        applyHealthCounters(await InstalledProviderMonitor.fetchHealth(port: port))
    }

    @discardableResult
    private func applyHealthCounters(_ health: InstalledProviderMonitor.HealthSnapshot?) -> Bool {
        guard let health else { return false }
        updateLiveActivity { _ = $0.observe(health: health, now: Date()) }
        if let model = health.model, !model.isEmpty, !snapshot.hasFreshServeOwnedModelStatus() {
            snapshot.currentModelID = model
            snapshot.currentModelIDFromStatus = false
            snapshot.currentModelLoaded = nil
            snapshot.modelHash = nil
            snapshot.modelHashAlgorithm = nil
            snapshot.weightsManifestSHA256 = nil
            snapshot.weightsManifestAlgorithm = nil
        }
        if let total = health.requestsTotal {
            snapshot.requestsServedAllTime = total
            updateRequestsPerMinute(from: total)
        }
        if let today = health.requestsToday {
            snapshot.requestsServedToday = today
        }
        if let inputToday = health.inputTokensToday {
            snapshot.inputTokensToday = inputToday
        }
        if let outputToday = health.outputTokensToday {
            snapshot.outputTokensToday = outputToday
        }
        if let inputAllTime = health.inputTokensAllTime {
            snapshot.inputTokensAllTime = inputAllTime
        }
        if let outputAllTime = health.outputTokensAllTime {
            snapshot.outputTokensAllTime = outputAllTime
        }
        if let uptime = health.uptimeSeconds {
            snapshot.uptimeSec = uptime
        }
        if let restarts = health.restartCount {
            snapshot.restartCount = restarts
        }
        snapshot.restartCount7d = health.restartCount7d
        return health.ready
    }

    /// Serving requires the CLI's coordinator-authoritative buyer-serving
    /// state. A WebSocket connection proves transport only, not admission.
    private func reconcileNetworkState(
        localReady: Bool,
        hardFailClosed: Bool = false,
        identityMismatch: Bool = false
    ) {
        if snapshot.lifecycleRecordState == "valid",
           (snapshot.lifecycleState == "paused_by_operator" || snapshot.lifecycleOperatorPaused == true) {
            snapshot.state = .paused
            snapshot.pauseAcknowledged = true
            snapshot.lastError = nil
            snapshot.lastBuyerServingAt = nil
            return
        }
        if snapshot.state == .paused {
            // The persisted CLI transition, not an old UI acknowledgement, is
            // authoritative. Once it advances, clear the local paused view.
            snapshot.state = localReady ? .reconnecting : .starting
            snapshot.pauseAcknowledged = false
        }
        if hardFailClosed {
            demoteSnapshotAfterHardFail(identityMismatch: identityMismatch)
        }
        snapshot.updateBuyerServingHold()
        persistDashboardObservation()
        let observationCurrent = snapshot.isLocalStatusObservationCurrent()
        let buyerServing = observationCurrent && snapshot.networkState == "buyer_serving"
        let holdReady = snapshot.isHoldingBuyerServingReady()
        if localReady && (buyerServing || holdReady) {
            snapshot.state = .serving
            snapshot.lastError = nil
            return
        }
        if localReady {
            snapshot.state = .reconnecting
            snapshot.lastError = coordinatorDisconnectMessage()
            return
        }
    }

    private func demoteSnapshotAfterHardFail(identityMismatch: Bool) {
        snapshot.lastBuyerServingAt = nil
        if identityMismatch {
            snapshot.state = .error
            snapshot.lastError = "Installed provider identity does not match this Mac."
            return
        }
        if let failure = diagnosedProviderFailure(includingLaunchdState: true) {
            providerStartFailure = failure
            snapshot.state = .error
            snapshot.lastError = failure
        } else {
            snapshot.state = .reconnecting
            snapshot.lastError = ProviderLogDiagnostics.timeoutMessage(
                logHint: ProviderLogDiagnostics.logHint()
            )
        }
    }

    private func coordinatorDisconnectMessage() -> String {
        if snapshot.localStatusContractCompatible == false {
            return "Provider running · Malibu needs an update to read its status"
        }
        if !snapshot.isLocalStatusObservationCurrent() {
            return "Provider running · checking status again"
        }
        switch snapshot.networkState {
        case "safe_offline_fallback":
            return "Model loaded locally · provider software is using an offline fallback"
        case "catalog_update_required":
            return "Model loaded locally · provider software update required"
        case "catalog_integrity_failure":
            return "Model loaded locally · provider software check failed"
        case "local_donor":
            return "Model loaded locally · this mode does not receive customer work"
        case "not_buyer_serving":
            return "Model loaded locally · this Mac is not currently eligible for customer work"
        case "buyer_serving_unknown":
            return "Model loaded locally · checking customer availability"
        case "live_verified":
            return snapshot.coordinatorConnected == true
                ? "Model loaded locally · waiting for network approval"
                : "Model loaded locally · provider software verified; reconnecting to the network"
        default:
            break
        }
        switch snapshot.coordinatorConnected {
        case .some(false):
            return "Model loaded locally · not connected to the network"
        case .none:
            return "Model loaded locally · checking network connection…"
        case .some(true):
            return snapshot.networkState == nil
                ? "Model loaded locally · checking customer availability"
                : "Checking background provider…"
        }
    }

    /// Off the status poll path: a slow or failing release source must never
    /// delay the local status refresh that drives the provider state.
    private func refreshLatestReleaseIfNeeded(now: Date = Date()) {
        if let fetchedAt = latestReleaseFetchedAt,
           now.timeIntervalSince(fetchedAt) < latestReleaseTTL,
           snapshot.latestReleaseVersion != nil {
            return
        }
        if latestReleaseRetryAfter == nil {
            // A relaunch keeps honoring a deferral recorded before it.
            latestReleaseRetryAfter = LatestReleaseClient.persistedRetryAfter(now: now)
        }
        if let retryAfter = latestReleaseRetryAfter, now < retryAfter {
            return
        }
        guard !latestReleaseRefreshInFlight, !isShuttingDown else { return }
        latestReleaseRefreshInFlight = true
        let healthz = LatestReleaseClient.healthzURL(coordinatorURL: ProviderConfig.readCoordinatorURL())
        Task { [weak self] in
            let outcome = await LatestReleaseClient.fetch(coordinatorHealthzURL: healthz)
            guard let self else { return }
            let finishedAt = Date()
            self.latestReleaseRefreshInFlight = false
            guard !self.isShuttingDown else { return }
            self.latestReleaseRetryAfter = LatestReleaseClient.retryAfter(outcome, now: finishedAt)
            LatestReleaseClient.persistRetryAfter(self.latestReleaseRetryAfter)
            if case .version(let version) = outcome {
                self.latestReleaseFetchedAt = finishedAt
                self.snapshot.latestReleaseVersion = version
            }
        }
    }

    private func updateRequestsPerMinute(from total: Int) {
        let now = Date()
        if let last = lastRequestsRateSample {
            let elapsedMinutes = now.timeIntervalSince(last.date) / 60.0
            if elapsedMinutes > 0 {
                let delta = max(0, total - last.total)
                snapshot.requestsPerMinute = Double(delta) / elapsedMinutes
            }
        }
        lastRequestsRateSample = (total, now)
    }

    /// Loopback `/v1/health` reads about once a second while the main window
    /// is open, so Earn and the sidebar follow a request starting and
    /// finishing (#2535). Only the local provider is read; a finished request
    /// adds one throttled earnings refresh over the control socket.
    func runLiveActivityPolling(
        intervalNanoseconds: UInt64 = 1_000_000_000,
        failureThreshold: Int = 2,
        fetchHealth: (@Sendable (Int) async -> InstalledProviderMonitor.HealthSnapshot?)? = nil
    ) async {
        let reader = fetchHealth ?? { port in
            await InstalledProviderMonitor.fetchHealth(port: port, timeout: 3)
        }
        var consecutiveFailures = 0
        while !Task.isCancelled {
            if !isShuttingDown, let port = ProviderConfig.readHTTPPort() {
                let health = await reader(port)
                guard !Task.isCancelled else { return }
                consecutiveFailures = applyLiveHealthPollResult(
                    health,
                    consecutiveFailures: consecutiveFailures,
                    failureThreshold: failureThreshold
                )
            }
            try? await Task.sleep(nanoseconds: intervalNanoseconds)
        }
    }

    @discardableResult
    func applyLiveHealthPollResult(
        _ health: InstalledProviderMonitor.HealthSnapshot?,
        consecutiveFailures: Int,
        failureThreshold: Int = 2,
        now: Date = Date()
    ) -> Int {
        if let health {
            applyLiveHealth(health, now: now)
            return 0
        }
        let nextFailures = consecutiveFailures + 1
        if nextFailures >= max(1, failureThreshold) {
            applyLiveHealth(nil, now: now)
        }
        return nextFailures
    }

    /// Applies one fast health read. Lifecycle state keeps coming from the
    /// regular status poll; this only moves the live activity.
    func applyLiveHealth(_ health: InstalledProviderMonitor.HealthSnapshot?, now: Date = Date()) {
        guard let health else {
            updateLiveActivity { $0.markUnreachable() }
            return
        }
        var finished = false
        updateLiveActivity { finished = $0.observe(health: health, now: now) }
        if finished { requestEarningsAfterServedRequest(now: now) }
    }

    private func requestEarningsAfterServedRequest(now: Date) {
        guard let control else { return }
        if let last = lastLiveEarningsRefreshAt,
           now.timeIntervalSince(last) < Self.liveEarningsRefreshMinimumInterval {
            return
        }
        lastLiveEarningsRefreshAt = now
        Task { try? await control.send(.metricsRequest) }
    }

    /// Publishes only real changes, so a once-a-second read of an idle Mac
    /// does not redraw every screen.
    private func updateLiveActivity(_ change: (inout EarnLiveActivity) -> Void) {
        var next = liveActivity
        change(&next)
        if next != liveActivity { liveActivity = next }
    }

    private func startHealthPolling(port: Int) {
        lastRequestsRateSample = nil
        healthPollTask?.cancel()
        healthPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: LocalStatusObservationPolicy.pollIntervalNanoseconds)
                guard let self else { return }
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                // Health is intentionally 503 while paused, loading or holding
                // customers for Create. Status still identifies the new service
                // and explains its state, so never gate observation on health.
                await self.applyProviderSnapshot(port: port)
                if self.snapshot.servicePID != nil {
                    await self.attachInstalledProviderControlIfAvailable()
                    try? await self.control?.send(.metricsRequest)
                    try? await self.control?.send(.statusRequest)
                    await self.requestReferralStatusIfDue()
                    await self.scheduleAppAttestEnrollment()
                }
            }
        }
    }

    private func connectControl(socketPath: String) async {
        metricsPoller?.cancel(); metricsPoller = nil
        eventStreamTask?.cancel(); eventStreamTask = nil
        if let control {
            await control.close()
            self.control = nil
            controlSocketPath = nil
            rewardAuditSupported = false
            clearRewardActivity()
        }

        let client = ControlSocketClient(socketPath: socketPath)
        do {
            try await client.connect(timeout: MalibuOnboardingTimeouts.controlSocketConnectSec)
        } catch {
            // AUDIT R6 CODE M-connect fix: previously we set .error and returned,
            // leaving `self.child` pointing at a running CLI. `start()`'s
            // `guard child == nil` then blocked every subsequent restart, and
            // the orphan kept holding the model in memory. Stop the child
            // cleanly and route through the same reconnect backoff as an
            // unexpected exit so the user (or model-load recovery) can retry.
            snapshot.state = .error
            snapshot.lastError = "Control socket: \(error)"
            invalidateProviderProjectionFreshness()
            child?.markStopping()
            await child?.stop(gracePeriod: 5)
            child = nil
            guard !isShuttingDown else { return }
            snapshot.state = .reconnecting
            await scheduleReconnect()
            return
        }
        guard !isShuttingDown else { await client.close(); return }
        self.control = client
        controlSocketPath = socketPath
        reconnect.reset()
        snapshot.state = .starting

        eventStreamTask = Task { [weak self] in
            for await frame in client.stream {
                guard let self, !Task.isCancelled, self.control === client else { return }
                self.consume(frame)
            }
            await client.close()
            guard let self, self.control === client else { return }
            if self.monitorsLaunchdProvider { self.control = nil }
            self.markReferralControlDisconnected()
        }

        metricsPoller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: LocalStatusObservationPolicy.pollIntervalNanoseconds)
                try? await client.send(.metricsRequest)
                try? await client.send(.statusRequest)
                if let port = ProviderConfig.readHTTPPort() {
                    await self?.applyProviderSnapshot(port: port)
                }
                await self?.requestReferralStatusIfDue()
            }
        }

        try? await client.send(.statusRequest)
        try? await client.send(.metricsRequest)
        await requestReferralStatusIfDue()
    }

    /// Attach a strictly read-only Malibu client to the launchd-owned CLI.
    /// Failure is non-fatal because HTTP health/status remains the lifecycle
    /// source; the control socket adds the CLI-authenticated earnings view.
    private func attachInstalledProviderControlIfAvailable() async {
        guard monitorsLaunchdProvider, control == nil else { return }
        let client = ControlSocketClient(socketPath: ProviderPaths.current.controlSocket.path)
        do {
            try await client.connect(timeout: 2)
        } catch {
            await client.close()
            return
        }
        guard monitorsLaunchdProvider, !isShuttingDown else {
            await client.close()
            return
        }
        control = client
        controlSocketPath = ProviderPaths.current.controlSocket.path
        eventStreamTask?.cancel()
        eventStreamTask = Task { [weak self] in
            for await frame in client.stream {
                guard let self, !Task.isCancelled, self.control === client else { return }
                self.consume(frame)
            }
            await client.close()
            guard let self, self.control === client else { return }
            if self.monitorsLaunchdProvider { self.control = nil }
            self.markReferralControlDisconnected()
        }
        try? await client.send(.statusRequest)
        try? await client.send(.metricsRequest)
        await requestReferralStatusIfDue()
    }

    @discardableResult
    private func requestReferralStatusIfDue() async -> Bool {
        guard snapshot.hasTrustedReferralBoundary(), let control else { return false }
        let now = Date()
        guard ReferralRefreshPolicy.shouldRequest(
            now: now,
            lastRequestedAt: lastReferralRefreshRequestedAt
        ) else { return false }
        lastReferralRefreshRequestedAt = now
        beginReferralAction()
        do {
            try await control.send(.referralStatusRequest)
            return true
        } catch {
            markReferralControlDisconnected()
            return false
        }
    }

    func beginReferralAction() {
        referralStatusExpiryTask?.cancel()
        referralStatusExpiryTask = nil
        snapshot.referralActionInProgress = true
        referralActionWatchdog.arm { [weak self] in
            guard let self else { return }
            self.snapshot.referralActionInProgress = false
            self.referralStatusExpiryTask?.cancel()
            self.referralStatusExpiryTask = nil
            self.snapshot.referralStatus = nil
            self.snapshot.referralAvailability = self.snapshot.hasTrustedReferralBoundary()
                ? .unavailable
                : .unsupported
            self.snapshot.referralLastError =
                "The provider did not return a supported invite response in time."
        }
    }

    // MARK: - Payout address (Add wallet)

    /// Refresh registered payout address via CLI challenge GET (read-only).
    func refreshPayoutRegistration() async {
        guard !snapshot.payoutRegistrationInProgress else { return }
        // Seed from local display cache before network.
        if snapshot.payoutRegisteredAddress == nil,
           let stored = PayoutRegistrationStore.load() {
            snapshot.payoutRegisteredAddress = stored.address
            snapshot.payoutPendingUntilUTC = stored.pendingUntilUTC
        }
        do {
            let challenge = try await PayoutWalletFlow.fetchChallenge()
            snapshot.payoutRegisteredAddress = challenge.registeredAddress
            snapshot.payoutPendingUntilUTC = challenge.pendingUntilUTC
            snapshot.payoutLastError = nil
            if let addr = challenge.registeredAddress {
                PayoutRegistrationStore.save(
                    address: addr,
                    pendingUntilUTC: challenge.pendingUntilUTC
                )
            }
        } catch {
            // Soft-fail on dashboard load; keep any locally remembered address.
        }
    }

    /// Requests one authenticated coordinator audit page through the provider's
    /// same-user control socket. Reward history is intentionally independent
    /// from the reward projection: an unavailable page never changes balances,
    /// holds, earning state, or withdrawal eligibility.
    func loadRewardActivity(loadOlder: Bool = false) async {
        guard !rewardActivityLoading else { return }
        guard rewardAuditSupported else {
            rewardActivityError = "Reward activity is available after the provider software updates."
            return
        }
        guard control != nil, let controlSocketPath else {
            rewardActivityError = "Reward activity is unavailable while Malibu reconnects to the provider."
            return
        }
        guard let providerID = snapshot.localProviderID,
              !providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            rewardActivityError = "Reward activity is unavailable until provider identity is verified."
            return
        }
        if let rewardActivityProviderID, rewardActivityProviderID != providerID {
            clearRewardActivity()
        }
        let beforeID = loadOlder ? rewardActivityNextBeforeID : nil
        guard !loadOlder || beforeID != nil else { return }
        let requestID = UUID()
        let historyControl = ControlSocketClient(socketPath: controlSocketPath)
        rewardActivityLoading = true
        rewardActivityError = nil
        rewardActivityPendingBeforeID = beforeID
        rewardActivityRequestID = requestID
        rewardActivityProviderID = providerID
        rewardActivityControl = historyControl
        do {
            try await historyControl.connect(timeout: 2)
            try await historyControl.send(.rewardAuditRequest(beforeID: beforeID))
            let response = try await historyControl.receiveOne(timeout: 15)
            await historyControl.close()
            guard rewardActivityRequestID == requestID,
                  rewardActivityProviderID == providerID,
                  snapshot.localProviderID == providerID else { return }
            rewardActivityControl = nil
            switch response {
            case .rewardAuditResponse, .rewardAuditError:
                consume(response)
            default:
                rewardActivityLoading = false
                rewardActivityPendingBeforeID = nil
                rewardActivityRequestID = nil
                rewardActivityError = "Reward activity could not be verified. Try again."
            }
        } catch {
            await historyControl.close()
            guard rewardActivityRequestID == requestID,
                  rewardActivityProviderID == providerID,
                  snapshot.localProviderID == providerID else { return }
            rewardActivityControl = nil
            rewardActivityRequestID = nil
            rewardActivityLoading = false
            rewardActivityPendingBeforeID = nil
            rewardActivityError = "Reward activity is temporarily unavailable. Try again."
        }
    }

    /// Full non-custodial register flow: challenge → browser sign → register.
    /// Optional `pasted` skips the browser when the provider copy-pasted.
    func registerPayoutWallet(pasted: PayoutSignedPayload? = nil) async {
        guard !snapshot.payoutRegistrationInProgress else { return }
        snapshot.payoutRegistrationInProgress = true
        snapshot.payoutRegistrationCanCancel = true
        snapshot.payoutLastError = nil
        snapshot.payoutLastStatus = nil
        defer {
            snapshot.payoutRegistrationInProgress = false
            snapshot.payoutRegistrationCanCancel = false
        }

        do {
            let challenge = try await PayoutWalletFlow.fetchChallenge()
            try Task.checkCancellation()
            if let existing = challenge.registeredAddress {
                snapshot.payoutRegisteredAddress = existing
                snapshot.payoutPendingUntilUTC = challenge.pendingUntilUTC
            }

            let nonce = try PayoutWalletFlow.randomNonceHex()
            let ts = PayoutWalletFlow.tsUtc(serverTsUTC: challenge.serverTsUTC)
            let state = try PayoutWalletFlow.randomState()

            let signed: PayoutSignedPayload
            if let pasted {
                // Paste path: provider supplies address+signature (+nonce/ts)
                // from the signer fallback UI. Shape-check only; coordinator
                // EIP-712 verify is the trust boundary.
                guard PayoutWalletFlow.validateCallback(
                    payload: pasted,
                    expectedState: pasted.state,
                    expectedNonce: pasted.nonce,
                    expectedTsUtc: pasted.tsUtc
                ) else {
                    throw PayoutWalletFlowError.invalidCallback
                }
                signed = pasted
            } else {
                signed = try await PayoutWalletFlow.captureSignature(
                    challenge: challenge,
                    nonce: nonce,
                    tsUtc: ts,
                    state: state
                )
            }

            try Task.checkCancellation()
            // Registration is the remote commit boundary. From this point the
            // sheet may be closed, but it must not promise cancellation: the
            // coordinator could commit even if the local CLI were terminated.
            snapshot.payoutRegistrationCanCancel = false
            let result = try await PayoutWalletFlow.register(
                address: signed.address,
                nonce: signed.nonce,
                tsUtc: signed.tsUtc,
                signature: signed.signature
            )
            snapshot.payoutRegisteredAddress = result.address
            snapshot.payoutPendingUntilUTC = result.pendingUntilUTC
            snapshot.payoutLastStatus = result.status
            snapshot.payoutLastError = nil
            snapshot.walletBound = true
            PayoutRegistrationStore.save(
                address: result.address,
                pendingUntilUTC: result.pendingUntilUTC
            )
        } catch is CancellationError {
            snapshot.payoutLastError = Self.payoutErrorMessage(.cancelled)
        } catch let error as PayoutWalletFlowError {
            snapshot.payoutLastError = Self.payoutErrorMessage(error)
        } catch {
            snapshot.payoutLastError = "Wallet registration failed. Try again."
        }
    }

    private static func payoutErrorMessage(_ error: PayoutWalletFlowError) -> String {
        PayoutWalletFlow.publicErrorMessage(error)
    }

    private func finishReferralAction() {
        referralActionWatchdog.cancel()
        snapshot.referralActionInProgress = false
    }

    private func markReferralControlDisconnected() {
        finishReferralAction()
        invalidateProviderProjectionFreshness()
        referralStatusExpiryTask?.cancel()
        referralStatusExpiryTask = nil
        lastReferralRefreshRequestedAt = nil
        snapshot.referralAvailability = snapshot.hasTrustedReferralBoundary() ? .unavailable : .unsupported
        snapshot.referralStatus = nil
        if snapshot.hasTrustedReferralBoundary() {
            snapshot.referralLastError = "Invite status is unavailable while Malibu reconnects to the provider."
        }
        rewardAuditSupported = false
        controlSocketPath = nil
        clearRewardActivity()
    }

    func applyLocalProviderIdentity(_ providerID: String?) {
        if let rewardActivityProviderID, rewardActivityProviderID != providerID {
            clearRewardActivity()
        }
        snapshot.localProviderID = providerID
    }

    private func clearRewardActivity(closeConnection: Bool = true) {
        rewardActivityEvents = []
        rewardActivityNextBeforeID = nil
        rewardActivityLoading = false
        rewardActivityError = nil
        rewardActivityPendingBeforeID = nil
        rewardActivityRequestID = nil
        rewardActivityProviderID = nil
        let historyControl = rewardActivityControl
        rewardActivityControl = nil
        if closeConnection, let historyControl {
            Task { await historyControl.close() }
        }
    }

    private func invalidateProviderProjectionFreshness() {
        snapshot.updateRewardInputs(
            providerEarningsFresh: false,
            malibuProjectionFresh: false
        )
        providerProjectionEligible = false
    }

    private func restoreDashboardObservation(providerID: String? = nil) {
        let id = providerID ?? ProviderConfig.readProviderID()
        guard let id,
              let record = DashboardObservationStore.load(
                  providerID: id,
                  fileURL: DashboardObservationStore.fileURL()
              ) else {
            return
        }
        if snapshot.lastBuyerServingAt == nil {
            snapshot.lastBuyerServingAt = record.lastBuyerServingAt
        }
        guard record.hasObservedProviderEarnings, !snapshot.hasObservedProviderEarnings else {
            return
        }
        snapshot.applyDashboardObservation(record)
    }

    private func persistDashboardObservation() {
        guard let providerID = snapshot.localProviderID ?? ProviderConfig.readProviderID(),
              !providerID.isEmpty else {
            return
        }
        let fileURL = dashboardObservationFileURLForTest ?? DashboardObservationStore.fileURL()
        var record = snapshot.dashboardObservationRecord(providerID: providerID)
        if record.lastBuyerServingAt == nil,
           snapshot.state == .serving,
           !snapshot.shouldClearBuyerServingHold,
           let held = DashboardObservationStore.load(providerID: providerID, fileURL: fileURL)?.lastBuyerServingAt {
            record = DashboardObservationStore.Record(
                providerID: record.providerID,
                lastBuyerServingAt: held,
                hasObservedProviderEarnings: record.hasObservedProviderEarnings,
                earningsUsdcToday: record.earningsUsdcToday,
                earningsUsdcWeek: record.earningsUsdcWeek,
                earningsUsdcPending: record.earningsUsdcPending,
                earningsUsdcLifetime: record.earningsUsdcLifetime,
                malibuAccruedToday: record.malibuAccruedToday,
                malibuAccruedAllTime: record.malibuAccruedAllTime,
                malibuWithdrawable: record.malibuWithdrawable,
                malibuHeld: record.malibuHeld,
                walletBound: record.walletBound,
                recordedAt: record.recordedAt
            )
        }
        DashboardObservationStore.save(record, fileURL: fileURL)
    }

    func consume(_ frame: ControlFrame) {
        switch frame {
        case let .statusResponse(model, state):
            if !model.isEmpty, !snapshot.hasFreshServeOwnedModelStatus() {
                snapshot.currentModelID = model
                snapshot.currentModelIDFromStatus = false
                snapshot.currentModelLoaded = nil
                snapshot.modelHash = nil
                snapshot.modelHashAlgorithm = nil
                snapshot.weightsManifestSHA256 = nil
                snapshot.weightsManifestAlgorithm = nil
            }
            // CLI's `SwapState` (`RuntimeStateMachine.swift:public enum SwapState`)
            // has only `.loading` / `.ready` / `.draining`; there is no
            // `.serving`. `.ready` = model loaded + accepting requests, which
            // matches what SPEC-026 §6.1 j and coordinator heartbeats
            // (`state:"ready"`) call the "serving" transition. Accept
            // either spelling so the state contract survives a rename on
            // either side.
            if state == "ready" || state == "serving" {
                reconcileNetworkState(localReady: true)
            }
        case let .metricsResponse(
            usdc,
            malibu,
            providerEarnings,
            gpuTemperature,
            gpuUtilization,
            latencyP50,
            latencyP99,
            queueDepth,
            requestsToday,
            requestsAllTime,
            requestsPerMinute,
            inputTokensToday,
            outputTokensToday,
            inputTokensAllTime,
            outputTokensAllTime,
            uptime
        ):
            // Supported legacy CLI peers emitted an all-zero tuple before the
            // operational metrics contract existed. Rendering that tuple as
            // authoritative "$0.00" masks "not reported" as "you earned
            // nothing." Suppress only that legacy shape; current peers report
            // uptime and the CLI-owned provider earnings projection.
            let looksLikeStub = usdc == 0 && malibu == 0 && uptime == 0
                                 && gpuTemperature == nil && gpuUtilization == nil
                                 && latencyP50 == nil && latencyP99 == nil
                                 && queueDepth == nil && requestsToday == nil
                                 && requestsAllTime == nil && requestsPerMinute == nil
                                 && inputTokensToday == nil && outputTokensToday == nil
                                 && inputTokensAllTime == nil && outputTokensAllTime == nil
            if looksLikeStub {
                if snapshot.hasObservedProviderEarnings {
                    snapshot.demoteRewardInputsAfterLegacyStub()
                    rewardAuditSupported = false
                    clearRewardActivity()
                    persistDashboardObservation()
                    return
                }
                clearRuntimeMetrics()
                snapshot.hasObservedProviderEarnings = false
            } else {
                snapshot.earningsUsdcToday = usdc
                snapshot.malibuAccruedToday = malibu
                snapshot.uptimeSec = uptime
                snapshot.gpuTemperatureC = gpuTemperature
                snapshot.gpuUtilizationPct = gpuUtilization
                snapshot.latencyP50Ms = latencyP50
                snapshot.latencyP99Ms = latencyP99
                snapshot.queueDepth = queueDepth
                snapshot.requestsServedToday = requestsToday
                snapshot.requestsServedAllTime = requestsAllTime
                // CLIs before metrics_request_rate_v1 sent completion
                // tokens/s x 60 here. Keep Malibu's own request-count rate
                // from /v1/health for them.
                if snapshot.localStatusCapabilities.contains("metrics_request_rate_v1") {
                    snapshot.requestsPerMinute = requestsPerMinute
                }
                snapshot.inputTokensToday = inputTokensToday
                snapshot.outputTokensToday = outputTokensToday
                snapshot.inputTokensAllTime = inputTokensAllTime
                snapshot.outputTokensAllTime = outputTokensAllTime
            }
            snapshot.updateRewardFreshness(
                providerProjectionEligible: providerProjectionEligible,
                providerEarnings: providerEarnings
            )
            let supportsRewardAudit = providerEarnings?.rewardAuditSupported ?? false
            rewardAuditSupported = supportsRewardAudit
            if !supportsRewardAudit {
                clearRewardActivity()
            }
            if let providerEarnings {
                snapshot.applyProviderEarnings(
                    providerEarnings,
                    providerProjectionEligible: providerProjectionEligible
                )
            }
            persistDashboardObservation()
        case let .rewardAuditResponse(page):
            if rewardActivityProviderID == nil {
                rewardActivityProviderID = snapshot.localProviderID
            }
            guard let rewardActivityProviderID,
                  rewardActivityProviderID == snapshot.localProviderID else {
                clearRewardActivity()
                return
            }
            rewardActivityEvents = page.mergedEvents(
                with: rewardActivityEvents,
                loadingOlderPage: rewardActivityPendingBeforeID != nil
            )
            rewardActivityNextBeforeID = page.nextBeforeID
            rewardActivityLoading = false
            rewardActivityPendingBeforeID = nil
            rewardActivityRequestID = nil
            rewardActivityError = nil
        case let .rewardAuditError(code, retryAfterSeconds):
            rewardActivityLoading = false
            rewardActivityPendingBeforeID = nil
            rewardActivityRequestID = nil
            rewardActivityError = RewardActivityPresentation.errorText(
                code,
                retryAfterSeconds: retryAfterSeconds
            )
        case let .pauseAck(accepted, reason):
            if accepted {
                snapshot.state = .paused
                snapshot.pauseAcknowledged = true
                snapshot.lastBuyerServingAt = nil
                persistDashboardObservation()
            } else {
                snapshot.lastError = reason ?? "Pause was refused"
            }
        case let .resumeAck(accepted, reason):
            if accepted {
                snapshot.state = .reconnecting
                reconcileNetworkState(localReady: true)
                snapshot.pauseAcknowledged = false
            } else {
                snapshot.lastError = reason ?? "Resume was refused"
            }
        case let .referralStatusResponse(status):
            finishReferralAction()
            guard snapshot.hasTrustedReferralBoundary() else {
                referralStatusExpiryTask?.cancel()
                referralStatusExpiryTask = nil
                snapshot.referralAvailability = .unsupported
                snapshot.referralStatus = nil
                return
            }
            snapshot.referralAvailability = .available
            snapshot.referralStatus = status
            scheduleReferralStatusExpiry(for: status)
            snapshot.referralLastError = nil
        case let .referralChallengeResponse(expiresAt):
            finishReferralAction()
            defer { resumeReferralStatusExpiryOrRefresh() }
            guard snapshot.hasTrustedReferralBoundary(),
                  let expiry = ReferralWireDate.parse(expiresAt),
                  let current = snapshot.referralStatus,
                  let next = current.withPendingChallenge(
                      ReferralPendingChallengeProjection(expiresAt: expiry)
                  ),
                  expiry > Date() else {
                snapshot.referralLastError = "The provider returned an invalid X verification expiry."
                return
            }
            snapshot.referralStatus = next
            snapshot.referralAvailability = .available
            snapshot.referralLastError = nil
        case let .referralChallengeReopenAck(expiresAt):
            finishReferralAction()
            defer { resumeReferralStatusExpiryOrRefresh() }
            guard ReferralWireDate.parse(expiresAt).map({ $0 > Date() }) == true else {
                snapshot.referralLastError = "The provider could not reopen an active X verification."
                return
            }
            snapshot.referralLastError = nil
        case let .referralChallengeCancelAck(status):
            finishReferralAction()
            if let status {
                snapshot.referralStatus = status
                snapshot.referralAvailability = .available
                scheduleReferralStatusExpiry(for: status)
            } else {
                snapshot.referralStatus = snapshot.referralStatus?.withPendingChallenge(nil)
                resumeReferralStatusExpiryOrRefresh()
            }
            snapshot.referralLastError = nil
        case let .referralError(operation, code, retryAfterSeconds):
            finishReferralAction()
            let staleStatusRequestFailed = operation == .status
                && snapshot.referralStatus?.isCurrent() == false
            if code == .featureUnavailable, operation == .status {
                referralStatusExpiryTask?.cancel()
                referralStatusExpiryTask = nil
                snapshot.referralAvailability = .disabled
                snapshot.referralStatus = nil
            } else if code == .featureUnavailable {
                snapshot.referralStatus = snapshot.referralStatus?.withSocialBonusEnabled(false)
            } else if [.temporarilyUnavailable, .invalidResponse, .authenticationRequired].contains(code) {
                referralStatusExpiryTask?.cancel()
                referralStatusExpiryTask = nil
                snapshot.referralAvailability = .unavailable
                snapshot.referralStatus = nil
            }
            if [.challengeInvalid, .postNotVerified].contains(code) {
                snapshot.referralStatus = snapshot.referralStatus?.withPendingChallenge(nil)
            }
            if staleStatusRequestFailed, code != .featureUnavailable {
                referralStatusExpiryTask?.cancel()
                referralStatusExpiryTask = nil
                snapshot.referralStatus = nil
                snapshot.referralAvailability = snapshot.hasTrustedReferralBoundary()
                    ? .unavailable
                    : .unsupported
            } else {
                resumeReferralStatusExpiryOrRefresh()
            }
            snapshot.referralLastError = referralErrorMessage(
                operation,
                code,
                retryAfterSeconds: retryAfterSeconds
            )
        default:
            break
        }
    }

    private func scheduleReferralStatusExpiry(for status: ReferralStatusProjection) {
        referralStatusExpiryTask?.cancel()
        let observedAt = status.observedAt
        let delay = max(
            0,
            observedAt.addingTimeInterval(ReferralRefreshPolicy.statusLifetime)
                .timeIntervalSinceNow
        )
        referralStatusExpiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  self.snapshot.referralStatus?.observedAt == observedAt,
                  self.snapshot.referralStatus?.isCurrent() != true else { return }
            self.snapshot.referralStatus = nil
            self.snapshot.referralAvailability = self.snapshot.hasTrustedReferralBoundary()
                ? .unavailable
                : .unsupported
            self.snapshot.referralLastError = "Invite status expired while Malibu waited for the provider."
            self.referralStatusExpiryTask = nil
        }
    }

    private func resumeReferralStatusExpiryOrRefresh() {
        guard let status = snapshot.referralStatus else { return }
        if status.isCurrent() {
            scheduleReferralStatusExpiry(for: status)
            return
        }
        referralStatusExpiryTask?.cancel()
        referralStatusExpiryTask = nil
        lastReferralRefreshRequestedAt = nil
        Task { [weak self] in
            _ = await self?.requestReferralStatusIfDue()
        }
    }

    private func referralErrorMessage(
        _ operation: ReferralControlOperation,
        _ code: ReferralControlErrorCode,
        retryAfterSeconds: Int?
    ) -> String {
        switch code {
        case .authenticationRequired:
            return "Saved provider access needs repair before invite status can be read."
        case .featureUnavailable:
            return operation == .status
                ? "Invite actions are not enabled yet."
                : "X rewards are not enabled. Existing invite capacity remains available."
        case .rateLimited:
            if let retryAfterSeconds { return "Too many referral requests. Retry in \(retryAfterSeconds) seconds." }
            return "Too many referral requests. Wait before retrying."
        case .temporarilyUnavailable:
            return "Referral status is temporarily unavailable."
        case .invalidResponse:
            return "The provider rejected an invalid invite response."
        case .invalidPostURL:
            return "Enter a public x.com post URL."
        case .firstServingRequired:
            return "Complete one network-verified customer job before sharing."
        case .challengeUnavailable:
            return "A new X verification link is not available yet."
        case .challengeInvalid:
            return "The X verification link expired or was already used. Start over."
        case .postNotVerified:
            return "The post is unavailable or does not contain the exact invite link."
        case .referralLocked:
            return "The network has not unlocked this provider's invite yet."
        }
    }

    private func clearRuntimeMetrics() {
        snapshot.earningsUsdcToday = nil
        snapshot.malibuAccruedToday = nil
        snapshot.clearRuntimeRewardInputs()
        snapshot.uptimeSec = nil
        snapshot.gpuTemperatureC = nil
        snapshot.gpuUtilizationPct = nil
        snapshot.latencyP50Ms = nil
        snapshot.latencyP99Ms = nil
        snapshot.queueDepth = nil
        snapshot.requestsServedToday = nil
        snapshot.requestsServedAllTime = nil
        snapshot.requestsPerMinute = nil
        snapshot.inputTokensToday = nil
        snapshot.outputTokensToday = nil
        snapshot.inputTokensAllTime = nil
        snapshot.outputTokensAllTime = nil
        snapshot.restartCount7d = nil
        snapshot.payoutsEnabled = nil
        snapshot.lastPaidJobAt = nil
        snapshot.earningsCreditsByModel = nil
        snapshot.malibuTrustProgress = nil
        snapshot.malibuEmission = nil
    }

    private func startProviderLogTail(paths: ProviderPaths = .current) {
        providerLogTailCancellable?.cancel()
        watchdogLogTailCancellable?.cancel()
        providerLogTail?.stop()
        let tail = ProviderLogTail()
        providerLogTailCancellable = tail.$lines
            .sink { [weak self] lines in
                self?.applyProviderLogLines(lines)
            }
        watchdogLogTailCancellable = tail.$watchdogLines
            .sink { [weak self] lines in
                guard let self else { return }
                self.applyWatchdogLogLines(lines, paths: paths)
                self.scheduleHomeACLAutoRepairIfNeeded()
            }
        providerLogTail = tail
        tail.start(paths: paths)
        if ProviderLogDiagnostics.homeAutoupdateACLRejection(logFile: paths.watchdogLog) != nil {
            snapshot.providerSoftwareRepairRecommended = true
            refreshDiagnosticFindings(watchdogLogURL: paths.watchdogLog)
            scheduleHomeACLAutoRepairIfNeeded()
        }
    }

    func applyProviderLogTailsForTest(
        providerLogLines: [String],
        watchdogLogLines: [String],
        launchdNeedsRepair: Bool = false,
        now: Date = Date()
    ) {
        applyProviderLogLines(providerLogLines, launchdNeedsRepair: launchdNeedsRepair, now: now)
        applyWatchdogLogLines(watchdogLogLines, paths: nil, launchdNeedsRepair: launchdNeedsRepair, now: now)
        scheduleHomeACLAutoRepairIfNeeded()
    }

    func allowHomeACLAutoRepairForTest() {
        homeACLAutoRepairAllowed = true
    }

    func setDashboardObservationFileURLForTest(_ url: URL) {
        dashboardObservationFileURLForTest = url
    }

    func reconcileNetworkStateForTest(
        localReady: Bool,
        hardFailClosed: Bool,
        identityMismatch: Bool
    ) {
        reconcileNetworkState(
            localReady: localReady,
            hardFailClosed: hardFailClosed,
            identityMismatch: identityMismatch
        )
    }

    var providerSoftwareRepairTaskScheduledForTest: Bool {
        providerSoftwareRepairTask != nil
    }

    private func stopProviderLogTail() {
        providerLogTailCancellable?.cancel()
        providerLogTailCancellable = nil
        watchdogLogTailCancellable?.cancel()
        watchdogLogTailCancellable = nil
        providerLogTail?.stop()
        providerLogTail = nil
        watchdogLogLines = []
        snapshot.diagnosticFindings = []
    }

    private func applyProviderLogLines(
        _ lines: [String],
        launchdNeedsRepair: Bool? = nil,
        now: Date = Date()
    ) {
        logLines = lines
        updateLiveActivity { $0.ingest(logLines: lines) }
        refreshDiagnosticFindings(launchdNeedsRepair: launchdNeedsRepair, now: now)
    }

    private func applyWatchdogLogLines(
        _ lines: [String],
        paths: ProviderPaths?,
        launchdNeedsRepair: Bool? = nil,
        now: Date = Date()
    ) {
        watchdogLogLines = lines
        let evidenceLine = providerSoftwareRepairEvidenceLine(
            watchdogLogLines: lines,
            watchdogLogURL: paths?.watchdogLog
        )
        if evidenceLine != nil && evidenceLine != suppressedProviderSoftwareRepairEvidenceLine {
            suppressedProviderSoftwareRepairEvidenceLine = nil
        }
        snapshot.providerSoftwareRepairRecommended = evidenceLine != nil
            && evidenceLine != suppressedProviderSoftwareRepairEvidenceLine
        refreshDiagnosticFindings(watchdogLogURL: paths?.watchdogLog, launchdNeedsRepair: launchdNeedsRepair, now: now)
    }

    private func refreshDiagnosticFindings(
        watchdogLogURL: URL? = nil,
        launchdNeedsRepair: Bool? = nil,
        now: Date = Date()
    ) {
        var diagnosticWatchdogLines = watchdogLogLines
        if let watchdogLogURL,
           let fileFinding = ProviderLogDiagnostics.homeAutoupdateACLRejection(logFile: watchdogLogURL) {
            diagnosticWatchdogLines.append(fileFinding.matchedLine)
        }
        snapshot.diagnosticFindings = ProviderDiagnosticFindingAggregator.aggregate(
            snapshot: snapshot,
            providerLogLines: logLines,
            watchdogLogLines: diagnosticWatchdogLines,
            launchdNeedsRepair: launchdNeedsRepair ?? currentLaunchdNeedsRepair(),
            now: now
        )
    }

    private func providerSoftwareRepairEvidenceLine(
        watchdogLogLines: [String],
        watchdogLogURL: URL?
    ) -> String? {
        ProviderLogDiagnostics.homeAutoupdateACLRejection(lines: watchdogLogLines)?.matchedLine
            ?? watchdogLogURL.flatMap { ProviderLogDiagnostics.homeAutoupdateACLRejection(logFile: $0)?.matchedLine }
    }

    private func currentLaunchdNeedsRepair() -> Bool {
        StartupState.launchdInstallEvidenceExists()
            && InstalledProviderMonitor.launchdServiceRepairState().needsRepair
    }

    @discardableResult
    private func assembleRecoveryDiagnosticsBundle() -> URL? {
        refreshDiagnosticFindings(watchdogLogURL: ProviderPaths.current.watchdogLog)
        do {
            return try recoveryDiagnosticsBundleWriter(
                snapshot,
                logLines,
                ProviderPaths.current.watchdogLog,
                currentLaunchdNeedsRepair(),
                ProviderRecoveryDiagnosticsBundle.appVersion()
            )
        } catch {
            logLines.append("Recovery diagnostics bundle could not be assembled.")
            if logLines.count > 400 {
                logLines.removeFirst(logLines.count - 400)
            }
            return nil
        }
    }

    private func diagnosedProviderFailure(includingLaunchdState: Bool = false) -> String? {
        let launchdNeedsRepair = StartupState.launchdInstallEvidenceExists()
            && InstalledProviderMonitor.launchdServiceRepairState().needsRepair
        if let finding = ProviderLogDiagnostics.diagnose(
            providerLines: logLines,
            watchdogLines: watchdogLogLines,
            launchdNeedsRepair: launchdNeedsRepair
        ), ProviderLogDiagnostics.isActionable(finding, launchdNeedsRepair: launchdNeedsRepair) {
            return finding.userMessage
        }
        guard includingLaunchdState,
              launchdNeedsRepair else {
            return nil
        }
        return ProviderLogDiagnostics.staleLaunchAgentMessage
    }

    /// Runs App Attest CDHash rotation immediately at Malibu.app startup
    /// whenever `enrolledBuild != currentBuildFingerprint()` (#2735), before
    /// advertising readiness on `attestor.sock` / Mach `v2`.
    func scheduleStartupAppAttestRotationIfNeeded(providerIDOverride: String? = nil) {
        guard !isShuttingDown,
              let providerID = providerIDOverride ?? ProviderConfig.readProviderID(),
              appAttestEnrollment.needsBuildRotation(providerID: providerID) else {
            return
        }
        scheduleAppAttestEnrollment(providerIDOverride: providerID)
    }

    /// One-time App Attest enrollment once the installed provider answers
    /// locally (or immediately at startup when a Sparkle upgrade changed the
    /// app's CDHash). When rotating for a new build fingerprint, enrollment
    /// completes before `attestor.sock` / Mach `v2` starts advertising
    /// readiness to minimize transient `code_bound_attested` -> `device-bound`
    /// downgrades (#2735).
    private func scheduleAppAttestEnrollment(providerIDOverride: String? = nil) {
        guard appAttestEnrollmentTask == nil, !isShuttingDown,
              let providerID = providerIDOverride ?? ProviderConfig.readProviderID() else { return }
        let deferAttestorUntilRotation = appAttestEnrollment.needsBuildRotation(providerID: providerID)
        if !deferAttestorUntilRotation {
            startPrivacyCodeBoundAttestor()
        }
        let enrollment = appAttestEnrollment
        appAttestEnrollmentTask = Task.detached(priority: .utility) { [weak self] in
            _ = await enrollment.run(providerID: providerID)
            await self?.finishAppAttestEnrollment(startAttestorIfDeferred: deferAttestorUntilRotation)
        }
    }

    private func finishAppAttestEnrollment(startAttestorIfDeferred: Bool = false) {
        appAttestEnrollmentTask = nil
        if startAttestorIfDeferred && !isShuttingDown {
            startPrivacyCodeBoundAttestor()
        }
    }

    func awaitAppAttestEnrollmentForTesting() async {
        await appAttestEnrollmentTask?.value
    }

    /// Starts the SPEC-049-R035 attestor once. A failure only leaves the
    /// provider's privacy postures device-bound; it never affects serving.
    private func startPrivacyCodeBoundAttestor() {
        // After an update the previous app may still hold the v2 service name,
        // or remove the v1 socket as it quits.
        if !isShuttingDown { privacyCodeBoundAttestor?.ensureRunning() }
        guard privacyCodeBoundAttestor == nil, !isShuttingDown, let attestor = privacyCodeBoundAttestorFactory() else { return }
        attestor.setOnKeyInvalid { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleAppAttestEnrollment()
            }
        }
        do {
            try attestor.start()
            privacyCodeBoundAttestor = attestor
        } catch {
            NSLog("[malibu] privacy_code_bound_attestor unavailable reason=socket")
        }
    }

    private func scheduleReconnect() async {
        reconnectTask?.cancel()
        let delay = reconnect.nextDelay()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.start()
        }
    }

    static func resolveCLIExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        codesignValidator: ProviderCLIResolver.CodesignValidator = ProviderCLIResolver.defaultCodesignValidator
    ) throws -> URL {
        guard let resolved = ProviderCLIResolver.resolve(
            environment: environment,
            bundleURL: bundleURL,
            homeDirectory: homeDirectory,
            includeUserLocal: true,
            codesignValidator: codesignValidator
        ) else {
            throw POSIXError(.ENOENT)
        }
        return resolved
    }
}

struct ReconnectPolicy {
    private var attempt = 0
    private let backoff: [TimeInterval] = [1, 2, 5, 15, 60]

    mutating func nextDelay() -> TimeInterval {
        defer { attempt += 1 }
        return backoff[min(attempt, backoff.count - 1)]
    }

    mutating func reset() { attempt = 0 }
}
