import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@main
struct MalibuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // SwiftUI needs a scene; Settings live in the main window (SPEC-025-R001),
        // so this one only points there.
        Settings { SettingsRedirectView() }
            .commands {
                // The main menu is visible while a Malibu window keeps the
                // app in the Dock. Settings and the dashboard open through
                // the same presenters as the menu-bar item.
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { AppDelegate.current?.presentDashboard(section: .settings) }
                        .keyboardShortcut(",", modifiers: .command)
                }
                CommandGroup(replacing: .newItem) {
                    Button("Open Malibu") { AppDelegate.current?.presentDashboard(section: nil) }
                        .keyboardShortcut("d", modifiers: .command)
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The running delegate, for menu commands declared on the SwiftUI scene.
    private(set) static weak var current: AppDelegate?

    private let agent = MalibuAgent()
    private var menuBar: MenuBarController!
    private var onboardingWindow: NSWindow?
    private var dashboardWindow: NSWindow?
    private let navigation = MalibuNavigation(
        persistedValue: UserDefaults.standard.string(forKey: MalibuNavigation.lastSectionDefaultsKey),
        persistSelection: { UserDefaults.standard.set($0.rawValue, forKey: MalibuNavigation.lastSectionDefaultsKey) }
    )
    private let preferences = AppPreferences.shared
    private var quickAsk: QuickAskController?
    private var preferenceCancellables: Set<AnyCancellable> = []
    private var bundleRelaunchMonitor: AppBundleRelaunchMonitor?
    private var instanceHandoff: AppInstanceHandoff?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Log both installed versions so support can identify a partially
        // completed compatibility-set transaction without reading the bundle.
        _ = CLIUpdateRunner.runningAppVersion
        _ = SparkleUpdaterController.shared
        logStartupProvenance()
        if let handoff = AppInstanceHandoff() {
            instanceHandoff = handoff
            Task { @MainActor [weak self] in
                guard await handoff.claim() else { return }
                self?.finishLaunching()
            }
        } else {
            finishLaunching()
        }
    }

    private func finishLaunching() {
        AppDelegate.current = self

        menuBar = MenuBarController(agent: agent, isVisible: preferences.showsMenuBarIcon) { [weak self] action in
            self?.handle(action)
        }
        DockPresenceController.shared.setKeepsDockIcon(preferences.keepsDockIcon)
        preferences.$showsMenuBarIcon
            .removeDuplicates()
            .sink { [weak self] visible in self?.menuBar.setVisible(visible) }
            .store(in: &preferenceCancellables)
        preferences.$keepsDockIcon
            .removeDuplicates()
            .sink { visible in DockPresenceController.shared.setKeepsDockIcon(visible) }
            .store(in: &preferenceCancellables)

        // Host-based unit tests launch the real AppDelegate. Do not let that
        // test host inspect, start, repair, or terminate the user's installed
        // provider while XCTest is still executing.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        AgentTaskRuntime.shared.start()
        quickAsk = QuickAskController(preferences: preferences)
        Task { @MainActor [weak self] in
            await self?.handleStartup()
        }
        ProviderCredentialHandoffRunner.rememberRunningTeamID()
        // SPEC-025 §3.3: relaunch onto the installed bundle after the
        // CLI-owned update swaps it, instead of running stale code.
        bundleRelaunchMonitor = AppBundleRelaunchMonitor(readiness: { [weak self] in
            self?.bundleRelaunchReadiness ?? .blocked
        })
        bundleRelaunchMonitor?.start()
    }

    /// Defers a self-relaunch while the provider update/rollback transaction,
    /// a Malibu-driven update or repair, onboarding, quit, uninstall, or a
    /// modal prompt is in flight.
    private var bundleRelaunchReadiness: AppBundleRelaunchWatcher.Readiness {
        let snapshot = agent.snapshot
        return AppBundleRelaunchWatcher.readiness(
            lifecycleState: snapshot.lifecycleState,
            lifecycleRecordState: snapshot.lifecycleRecordState,
            lifecycleLeaseKind: snapshot.lifecycleLeaseKind,
            cliUpdateInProgress: snapshot.cliUpdateInProgress,
            providerSoftwareRepairInProgress: snapshot.providerSoftwareRepairInProgress,
            appFlowInProgress: terminationDeadline.started
                || uninstallTask != nil
                || onboardingWindow != nil
                || NSApp.modalWindow != nil
        )
    }

    /// A Dock click (or Finder relaunch) with no window open shows the
    /// dashboard instead of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            presentDashboard(section: nil)
        }
        return true
    }

    // SPEC-026 §7.3: browser deep-link onboarding retired.
    // The application(_:open:) implementation has been removed in v0.11 impl
    // step 2. Any deep-link scheme SPEC-027 needs (verified-email flow) is
    // that spec's normative surface, not SPEC-026's.

    // Ordinary quit detaches app observers without stopping the launchd provider.
    // Uninstall is awaited when possible, but cannot strand a stale app forever.
    private let terminationDeadline = AppTerminationDeadline()
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AgentTaskRuntime.shared.stop()
        terminationDeadline.begin(drain: { [weak self] in
            guard let self else { return }
            await TerminalSession.terminateAll()
            ManagedPrivacyConsumer.shared.shutdown()
            await self.agent.shutdown(gracefulSeconds: 15)
            if let uninstall = self.uninstallTask {
                _ = await uninstall.value
            }
        }, reply: { timedOut in
            if timedOut {
                NSLog("Malibu quit drain exceeded 35 seconds; shutdown or uninstall did not finish; allowing termination")
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        })
        return .terminateLater
    }

    // MARK: - UI actions

    // AUDIT R3 CODE M1: uninstall runs in a tracked Task so a concurrent
    // Quit/Cmd-Q from applicationShouldTerminate does not exit the process
    // before Keychain/config cleanup finishes.
    private var uninstallTask: Task<Void, Never>?

    private func handle(_ action: MenuBarController.Action) {
        switch action {
        case .openDashboard: presentDashboard(section: nil)
        case .quickChat: presentDashboard(section: .chat)
        case .openUsage: presentDashboard(section: .usage)
        case .openEarnings: presentDashboard(section: .earn)
        case .openOnboarding: presentOnboarding()
        case .pause: if confirmPause() { Task { await agent.pause() } }
        case .resume: Task { await agent.resume() }
        case .checkForAppUpdates: SparkleUpdaterController.shared.checkForUpdates()
        case .checkForUpdates, .updateCLI: Task { await agent.updateCLINow() }
        case .repairProviderSoftware: Task { await agent.repairProviderSoftware() }
        case .exportDiagnostics: exportDiagnostics()
        case .resetProviderService: resetProviderService()
        case .openSettings:
            presentDashboard(section: .settings)
        case .quitAndUninstall:
            guard uninstallTask == nil else { return }
            guard confirmUninstall() else { return }
            uninstallTask = Task { @MainActor [weak self] in
                await self?.performUninstall()
            }
        }
    }

    private func confirmUninstall() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Uninstall Malibu and stop this provider?"
        alert.informativeText = "This removes the background provider, Malibu settings, and local provider setup. It preserves saved provider access so the same provider ownership can be recovered by reinstalling. Downloaded model caches are not removed."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Quit and Uninstall")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmPause() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = ProviderScreenPresentation.pauseTitle
        alert.informativeText = ProviderScreenPresentation.pauseMessage
        alert.addButton(withTitle: "Pause")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func resetProviderService() {
        guard confirmResetProvider() else { return }
        presentOnboarding(repairExistingInstall: true)
    }

    private func confirmResetProvider() -> Bool {
        let alert = NSAlert()
        alert.messageText = DashboardCopy.resetProviderConfirmTitle
        alert.informativeText = DashboardCopy.resetProviderConfirmDetail
        alert.alertStyle = .warning
        alert.addButton(withTitle: DashboardCopy.resetProviderConfirmButton)
        alert.addButton(withTitle: DashboardCopy.resetProviderCancelButton)
        return alert.runModal() == .alertFirstButtonReturn
    }

    // SPEC-026 §7.3: consume(_:) / presentLinkError(_:) retired along with
    // the browser callback handler. Provider onboarding now happens
    // in-App via LaunchProviderController (SPEC-026 §7.2, follow-up impl
    // in this same PR).

    private func presentOnboarding(
        replacementConfirmed: Bool = false,
        repairExistingInstall: Bool = false
    ) {
        if repairExistingInstall, onboardingWindow != nil {
            onboardingWindow?.close()
            onboardingWindow = nil
        }
        if onboardingWindow == nil {
            onboardingWindow = OnboardingWindow.make(
                agent: agent,
                replacementConfirmed: replacementConfirmed,
                repairExistingInstall: repairExistingInstall
            ) { [weak self] in
                self?.onboardingWindow?.close()
                self?.onboardingWindow = nil
            }
        }
        if let onboardingWindow {
            DockPresenceController.shared.present(onboardingWindow)
        }
    }

    private func handleStartup() async {
        let route = await StartupState.detect().route()
        await handleStartupRoute(route)
    }

    private func handleStartupRoute(
        _ route: StartupRoute,
        replacementConfirmed: Bool = false
    ) async {
        switch route {
        case .startAgent:
            // #2735: if a Sparkle update changed the app's CDHash, begin App Attest
            // rotation on normal startup before advertising attestor readiness.
            agent.scheduleStartupAppAttestRotationIfNeeded()
            await agent.start()
        case .startAgentAndRepairWatchdog:
            agent.scheduleStartupAppAttestRotationIfNeeded()
            await agent.start()
            // Starting a healthy provider is safe to do automatically, but
            // reinstalling it can replace the running binary and launchd
            // identity. Keep that mutation behind the explicit repair action.
            presentOnboarding(repairExistingInstall: true)
        case .repairExistingInstall:
            presentOnboarding(repairExistingInstall: true)
        case .showOnboarding:
            presentOnboarding(replacementConfirmed: replacementConfirmed)
        case .showLaunchdConflict:
            presentLaunchdConflict()
        case .quit:
            NSApp.terminate(nil)
        case .showImportDialog:
            while true {
                let decision = presentMigrationDialog()
                if decision == .startFresh, !presentStartFreshConfirmation() {
                    continue
                }
                do {
                    let result = try await StartupState.applyMigrationDecision(
                        decision,
                        deferStartFreshBackup: decision == .startFresh
                    )
                    if let backupPath = result.backupPath {
                        presentStartFreshBackup(path: backupPath)
                    }
                    await handleStartupRoute(
                        result.route,
                        replacementConfirmed: decision == .startFresh
                    )
                    return
                } catch {
                    guard presentMigrationError(error) else {
                        NSApp.terminate(nil)
                        return
                    }
                }
            }
        }
    }

    private func presentMigrationDialog() -> MigrationDecision {
        let alert = NSAlert()
        alert.messageText = MigrationDialogCopy.title
        alert.informativeText = MigrationDialogCopy.message
        alert.alertStyle = .informational
        alert.addButton(withTitle: MigrationDialogCopy.useExistingButton)
        alert.addButton(withTitle: MigrationDialogCopy.startFreshButton)
        alert.addButton(withTitle: MigrationDialogCopy.cancelButton)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .importExisting
        case .alertSecondButtonReturn: return .startFresh
        default: return .cancel
        }
    }

    private func presentStartFreshBackup(path: String) {
        let alert = NSAlert()
        alert.messageText = StartFreshBackupCopy.title
        alert.informativeText = StartFreshBackupCopy.message(path: path)
        alert.alertStyle = .informational
        alert.runModal()
    }

    private func presentStartFreshConfirmation() -> Bool {
        let alert = NSAlert()
        alert.messageText = StartFreshConfirmationCopy.title
        alert.informativeText = StartFreshConfirmationCopy.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: StartFreshConfirmationCopy.cancelButton)
        alert.addButton(withTitle: StartFreshConfirmationCopy.startFreshButton)
        return StartFreshConfirmationCopy.confirms(alert.runModal())
    }

    private func presentLaunchdConflict() {
        let alert = NSAlert()
        alert.messageText = LaunchdConflictCopy.title
        alert.informativeText = LaunchdConflictCopy.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: LaunchdConflictCopy.dismissButton)
        alert.runModal()
    }

    private func presentMigrationError(_ error: Error) -> Bool {
        let alert = NSAlert()
        alert.messageText = MigrationErrorCopy.title
        alert.informativeText = MigrationErrorCopy.message(error)
        alert.alertStyle = .warning
        alert.addButton(withTitle: MigrationErrorCopy.cancelButton)
        alert.addButton(withTitle: MigrationErrorCopy.retryButton)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func presentDashboard(section: MalibuSection? = nil) {
        if let section {
            navigation.show(section)
        }
        if dashboardWindow == nil {
            dashboardWindow = DashboardWindow.make(
                agent: agent,
                navigation: navigation,
                onExportDiagnostics: { [weak self] in self?.exportDiagnostics() },
                onResetProvider: { [weak self] in self?.resetProviderService() }
            )
        }
        if let dashboardWindow {
            DockPresenceController.shared.present(dashboardWindow)
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "malibu-diagnostics-\(formatter.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                ?? "unknown"
            let data = try ProviderDiagnosticsBundle.make(
                snapshot: agent.snapshot,
                providerLogLines: agent.logLines,
                watchdogLogURL: ProviderPaths.current.watchdogLog,
                appVersion: appVersion,
                launchdNeedsRepair: StartupState.launchdInstallEvidenceExists()
                    && InstalledProviderMonitor.launchdServiceRepairState().needsRepair
            )
            try data.write(to: destination, options: [.atomic])
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not export diagnostics"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    // Uninstall normally completes residue reporting before termination. The
    // independent quit deadline still applies. If applicationShouldTerminate
    // is already awaiting `uninstallTask`, we let it drive termination; otherwise we
    // request termination ourselves.
    private func performUninstall() async {
        await agent.shutdown(gracefulSeconds: 30)
        let cliTeardown = await CLIInstallTeardown.uninstallBackgroundProvider()
        let unregisterFailure = await AppLoginItem.unregisterReturningError()
        var residue = await ProviderConfig.wipeAppOwnedState()
        residue.cliUninstallWarnings = cliTeardown.warnings

        if !residue.clean || unregisterFailure != nil {
            self.presentUninstallResidue(residue, loginItem: unregisterFailure)
        }

        if terminationDeadline.started {
            // applicationShouldTerminate is awaiting `uninstallTask.value`.
            // Returning from here completes the task; that side will call
            // NSApp.reply(toApplicationShouldTerminate: true).
            return
        }
        NSApp.terminate(nil)
    }

    private func presentUninstallResidue(_ residue: ProviderConfig.UninstallResidue,
                                         loginItem: Error?) {
        var bullets: [String] = []
        if let e = residue.configRemoveFailed { bullets.append("Config file: \(e.localizedDescription)") }
        if let e = residue.appSupportRemoveFailed { bullets.append("App Support: \(e.localizedDescription)") }
        if let e = residue.keychainDeleteFailed { bullets.append("Keychain: \(e.localizedDescription)") }
        if let e = loginItem { bullets.append("Login item: \(e.localizedDescription)") }
        for warning in residue.cliUninstallWarnings {
            bullets.append("Background provider: \(warning)")
        }
        let alert = NSAlert()
        alert.messageText = "Uninstall finished with residue"
        alert.informativeText = bullets.isEmpty
            ? "Cleanup reported success but is being surfaced defensively."
            : bullets.joined(separator: "\n")
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func logStartupProvenance() {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        NSLog("[malibu] startup app_version=%@ build=%@ managed_by=malibu-app",
              appVersion, buildNumber)
    }
}

enum MigrationDialogCopy {
    static let title = "Use your existing provider?"
    static let message = """
    Malibu found an existing provider on this Mac. Use Existing Provider keeps the same provider identity, payment history, saved access, and local model setup.

    Start Fresh creates a new provider. The new provider will not reuse the previous identity, payment history, saved access, or local model setup unless you restore the old setup.
    """
    static let useExistingButton = "Use Existing Provider"
    static let startFreshButton = "Start Fresh"
    static let cancelButton = "Cancel"
}

enum StartFreshBackupCopy {
    static let title = "Old provider setup moved aside"

    static func message(path: String) -> String {
        """
        Backup: \(path)

        Keep this backup if you may need the previous provider identity, payment history, saved access, or local model setup restored later.
        """
    }
}

enum StartFreshConfirmationCopy {
    static let title = "Create a new provider instead?"
    static let message = """
    Malibu will keep the existing setup unchanged until the new provider is ready.

    The new provider will have a different identity and will not include the previous payment history, saved access, or local model setup unless you restore the old setup.
    """
    static let cancelButton = "Keep Existing Provider"
    static let startFreshButton = "Create New Provider"

    static func confirms(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }
}

enum LaunchdConflictCopy {
    static let title = "Another background service needs attention"
    static let message = "Malibu found a background service in the provider slot that it does not own. Automatic repair is disabled so Malibu will not replace another program. Disable or remove that service, then reopen Malibu."
    static let dismissButton = "OK"
}

enum MigrationErrorCopy {
    static let title = "Could not use existing provider"
    static let cancelButton = "Cancel"
    static let retryButton = "Try Again"

    static func message(_ error: Error) -> String {
        let reason: String
        if let handoffError = error as? ProviderCredentialHandoffRunner.Error {
            reason = publicHandoffReason(handoffError)
        } else {
            reason = AgentSnapshotPresenter.publicErrorDetail(error.localizedDescription)
                ?? "Technical details are available in Diagnostics."
        }
        return "\(reason)\n\nYour current setup was not changed."
    }

    private static func publicHandoffReason(_ error: ProviderCredentialHandoffRunner.Error) -> String {
        switch error {
        case .cliNotFound, .invalidCLI, .importFailed, .freshProcessVerificationFailed,
             .statusFailed, .repairFailed, .admissionRecoveryFailed, .timedOut:
            return error.localizedDescription
        case .invalidOutput:
            return "The installed provider returned an incompatible import result. Update the provider and retry."
        case .launchFailed:
            return "Could not start provider import. Update the provider and retry."
        }
    }
}
