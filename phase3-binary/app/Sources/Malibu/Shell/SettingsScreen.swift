import SwiftUI

/// Settings screen copy and tabs (SPEC-025-R008, #2672).
enum SettingsPresentation {
    static let openAtLogin = String(localized: "Open Malibu at login", comment: "Settings login toggle")
    static let menuBarIcon = String(localized: "Show menu-bar icon", comment: "Settings menu-bar toggle")
    static let dockIcon = String(localized: "Keep Malibu in the Dock", comment: "Settings Dock toggle")
    static let quickAsk = String(localized: "Quick ask with ⌥Space", comment: "Settings quick-ask toggle")
    static let quickAskNote = String(localized: "Optional. Opens a quick prompt for this Mac's local model.", comment: "Settings quick-ask note")
    static let quickAskUnavailable = String(localized: "⌥Space is in use by another app. Quick Chat in the menu bar still works.", comment: "Settings quick-ask shortcut refused")
    static let developerMode = String(localized: "Developer mode", comment: "Settings developer mode toggle")
    static let developerModeNote = String(localized: "Shows token counts and tok/s in Chat replies.", comment: "Settings developer mode note")

    static func quickAskLine(shortcutUnavailable: Bool) -> String {
        shortcutUnavailable ? quickAskUnavailable : quickAskNote
    }

    static let preferenceSaveFailed = String(localized: "Malibu could not save preferences. Check that Application Support is writable.", comment: "Settings preference persistence failure")
    static let loginFailed = String(localized: "macOS did not accept the login item change. Check System Settings › General › Login Items.", comment: "Settings login toggle failure")
    static let invitesTitle = String(localized: "Invites", comment: "Settings section")

    static func updatesSummaryLine(_ s: AgentSnapshot, appVersion: String) -> String {
        if let status = AgentSnapshotPresenter.cliUpdateStatusLine(s),
           s.cliUpdateInProgress || AgentSnapshotPresenter.updateAvailable(s) || s.cliUpdateLastError != nil {
            return "Malibu \(appVersion) · \(status)"
        }
        return "Malibu \(appVersion) · Updates automatically"
    }

    static func aboutRows(_ s: AgentSnapshot, appVersion: String) -> [(String, String)] {
        var rows: [(String, String)] = [
            (String(localized: "Malibu app", comment: "Settings about row"), appVersion),
            (String(localized: "Provider software", comment: "Settings about row"), AgentSnapshotPresenter.compatibilitySetLine(s)),
        ]
        if let engine = s.engineRuntime {
            rows.append((String(localized: "Engine", comment: "Settings about row"), ProviderScreenPresentation.engineSummaryLine(engine)))
        }
        return rows
    }

    @MainActor
    static func screenStrings(_ s: AgentSnapshot, appVersion: String) -> [String] {
        var strings = [String(localized: "Settings", comment: "Settings title")]
        strings += SettingsTab.allCases.map(\.title)
        strings += [openAtLogin, menuBarIcon, dockIcon, quickAsk, developerMode]
        strings += ["Payout wallet", PayoutWalletSettingsSection.coolingOffNotice]
        if s.localProviderID != nil { strings.append(invitesTitle) }
        strings.append(updatesSummaryLine(s, appVersion: appVersion))
        strings += aboutRows(s, appVersion: appVersion).map { "\($0.0): \($0.1)" }
        return strings
    }
}

/// The Settings tabs inside the main window (#2672). ⌘K can jump to any of them.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, toolsAndMCP, providerAndPayout, diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return String(localized: "General", comment: "Settings tab")
        case .toolsAndMCP: return String(localized: "Tools & MCP", comment: "Settings tab")
        case .providerAndPayout: return String(localized: "Provider & Payout", comment: "Settings tab")
        case .diagnostics: return String(localized: "Diagnostics", comment: "Settings tab")
        }
    }

    var keywords: [String] {
        switch self {
        case .general: return ["login", "dock", "menu bar", "startup", "quick ask", "shortcut", "developer", "version", "updates"]
        case .toolsAndMCP: return ["mcp", "tools", "servers", "claude code", "codex", "cursor", "opencode", "apps"]
        case .providerAndPayout: return ["wallet", "usdc", "invite", "referral", "llama.cpp", "lm studio", "runtime", "recommendations"]
        case .diagnostics: return ["logs", "export", "reset", "repair", "health", "findings", "events", "status"]
        }
    }
}

struct SettingsScreen: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject var chatStore: ChatStore
    @Binding var tab: SettingsTab
    let openApps: () -> Void
    let onExportDiagnostics: () -> Void
    let onResetProvider: () -> Void

    @ObservedObject var preferences: AppPreferences = .shared
    @ObservedObject private var sparkleUpdater: SparkleUpdaterController = .shared
    @State private var openAtLogin = AppLoginItem.isRegistered
    @State private var loginError: String?
    @State private var loginChangeInFlight = false
    @State private var showingAddMCP = false
    @State private var showVersionDetails = false
    @State private var showModelRuntimes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(MalibuSection.settings.title)
                        .font(.title2.weight(.semibold))
                    Spacer(minLength: 12)
                    settingsTabsPicker
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(MalibuSection.settings.title)
                        .font(.title2.weight(.semibold))
                    settingsTabsPicker
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if tab == .diagnostics {
                DiagnosticsScreen(
                    agent: agent,
                    onExportDiagnostics: onExportDiagnostics,
                    onResetProvider: onResetProvider
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        tabContent
                    }
                    .padding(20)
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.visible)
            }
        }
        .onAppear { openAtLogin = AppLoginItem.isRegistered }
        .sheet(isPresented: $showingAddMCP) {
            AddMCPServerSheet(existingCount: (chatStore.settings.servers ?? []).count) { added in
                var list = chatStore.settings.servers ?? []
                list.append(contentsOf: added)
                chatStore.settings.servers = Array(list.prefix(8))
                chatStore.saveSettings()
            }
        }
        .accessibilityIdentifier("malibu.settings")
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var settingsTabsPicker: some View {
        MalibuSegmentedPicker("Settings tab", selection: $tab) {
            ForEach(SettingsTab.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .accessibilityIdentifier("malibu.settings.tabs")
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .general:
            generalTab
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("malibu.settings.general")
        case .toolsAndMCP:
            toolsAndMCPTab
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("malibu.settings.toolsAndMCP")
        case .providerAndPayout:
            providerAndPayoutTab
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("malibu.settings.providerAndPayout")
        case .diagnostics:
            EmptyView()
        }
    }

    @ViewBuilder
    private var generalTab: some View {
        ShellPanel("Startup & Presence") {
            Toggle(SettingsPresentation.openAtLogin, isOn: Binding(
                get: { openAtLogin },
                set: { setOpenAtLogin($0) }
            ))
            .disabled(loginChangeInFlight)

            Toggle(SettingsPresentation.menuBarIcon, isOn: Binding(
                get: { preferences.showsMenuBarIcon },
                set: { preferences.setShowsMenuBarIcon($0) }
            ))
            Toggle(SettingsPresentation.dockIcon, isOn: Binding(
                get: { preferences.keepsDockIcon },
                set: { preferences.setKeepsDockIcon($0) }
            ))

            Toggle(SettingsPresentation.quickAsk, isOn: Binding(
                get: { preferences.quickAskEnabled },
                set: { preferences.setQuickAskEnabled($0) }
            ))
            .accessibilityIdentifier("malibu.settings.quick-ask")
            Text(SettingsPresentation.quickAskLine(shortcutUnavailable: preferences.quickAskShortcutUnavailable))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preferences.persistenceFailed {
                Text(SettingsPresentation.preferenceSaveFailed)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        ShellPanel("Chat & Telemetry") {
            Toggle(SettingsPresentation.developerMode, isOn: Binding(
                get: { preferences.developerModeEnabled },
                set: { preferences.setDeveloperModeEnabled($0) }
            ))
            .accessibilityIdentifier("malibu.settings.developer-mode")
            Text(SettingsPresentation.developerModeNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        ShellPanel("Updates & About") {
            HStack(spacing: 12) {
                Text(SettingsPresentation.updatesSummaryLine(agent.snapshot, appVersion: DiagnosticsPresentation.appVersion))
                    .font(.callout)
                    .foregroundStyle(agent.snapshot.cliUpdateLastError == nil ? Color.primary : Color.red)
                Spacer()
                Button(String(localized: "Check for App Updates…", comment: "Sparkle manual check button")) {
                    sparkleUpdater.checkForUpdates()
                }
                .disabled(!sparkleUpdater.canCheckForUpdates)
                if AgentSnapshotPresenter.updateAvailable(agent.snapshot) {
                    Button(agent.snapshot.cliUpdateInProgress
                           ? String(localized: "Installing…", comment: "Settings update in progress")
                           : String(localized: "Install update", comment: "Settings update action")) {
                        Task { await agent.updateCLINow() }
                    }
                    .disabled(agent.snapshot.cliUpdateInProgress || agent.snapshot.providerSoftwareRepairInProgress)
                }
            }
            DisclosureGroup("Version details", isExpanded: $showVersionDetails) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(SettingsPresentation.aboutRows(agent.snapshot, appVersion: DiagnosticsPresentation.appVersion), id: \.0) { row in
                        MetricRow(title: row.0, value: row.1)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var toolsAndMCPTab: some View {
        ShellPanel("MCP Servers") {
            let servers = chatStore.settings.servers ?? []
            if servers.isEmpty {
                Text("No MCP servers configured. Add a server to give Chat and Tools access to external tools.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(servers) { server in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).font(.callout.weight(.medium))
                            Text(server.command.isEmpty ? server.url : ([server.command] + server.arguments).joined(separator: " "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) {
                            let remaining = servers.filter { $0.id != server.id }
                            chatStore.settings.servers = remaining.isEmpty ? nil : remaining
                            chatStore.saveSettings()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    Divider()
                }
            }

            HStack {
                Button("Add MCP server…", systemImage: "plus") {
                    showingAddMCP = true
                }
                .disabled(servers.count >= 8)
                .accessibilityIdentifier("malibu.settings.add-mcp")
                Spacer()
                Text("Each tool call asks for approval before running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        ShellPanel("Coding Apps") {
            HStack {
                Text("Configure Claude Code, Codex, OpenCode, Cursor, Pi, or Hermes for This Mac or the Malibu Network.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Apps") { openApps() }
                    .accessibilityIdentifier("malibu.settings.open-apps")
            }
        }
    }

    @ViewBuilder
    private var providerAndPayoutTab: some View {
        ShellPanel("Payouts & Invites") {
            PayoutWalletSettingsSection(agent: agent)
            if agent.snapshot.localProviderID != nil {
                ReferralPanel(agent: agent)
                    .padding(.top, 8)
            }
        }

        DisclosureGroup("Local model runtimes & recommendations", isExpanded: $showModelRuntimes) {
            ModelSettingsView()
                .padding(.top, 8)
        }
        .font(.headline)
        .flatSection()
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        guard !loginChangeInFlight else { return }
        loginError = nil
        if enabled {
            do {
                try AppLoginItem.register()
            } catch {
                loginError = SettingsPresentation.loginFailed
            }
            openAtLogin = AppLoginItem.isRegistered
        } else {
            loginChangeInFlight = true
            Task {
                if await AppLoginItem.unregisterReturningError() != nil {
                    loginError = SettingsPresentation.loginFailed
                }
                openAtLogin = AppLoginItem.isRegistered
                loginChangeInFlight = false
            }
        }
    }
}

/// The SwiftUI Settings scene's content. Settings live in the main window;
/// this opens them there and closes itself.
struct SettingsRedirectView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Text(String(localized: "Settings are in the Malibu window.", comment: "Settings scene redirect"))
            .padding(24)
            .onAppear {
                AppDelegate.current?.presentDashboard(section: .settings)
                dismiss()
            }
    }
}
