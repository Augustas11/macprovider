import SwiftUI

/// Settings screen copy (SPEC-025-R008).
enum SettingsPresentation {
    static let openAtLogin = String(localized: "Open Malibu at login", comment: "Settings login toggle")
    static let menuBarIcon = String(localized: "Show menu-bar icon", comment: "Settings menu-bar toggle")
    static let dockIcon = String(localized: "Keep Malibu in the Dock", comment: "Settings Dock toggle")
    static let quickAsk = String(localized: "Quick ask with ⌥Space", comment: "Settings quick-ask toggle")
    static let quickAskNote = String(localized: "Optional. While this is on, ⌥Space in any app opens a prompt for this Mac's local model.", comment: "Settings quick-ask note")
    static let quickAskUnavailable = String(localized: "⌥Space is not available, so quick ask is off. Another app may be using it. Quick Chat in the menu bar still works.", comment: "Settings quick-ask shortcut refused")

    static func quickAskLine(shortcutUnavailable: Bool) -> String {
        shortcutUnavailable ? quickAskUnavailable : quickAskNote
    }

    static let appearanceNote = String(localized: "Malibu always keeps at least one shortcut visible. The provider service keeps running when the app window is closed.", comment: "Settings appearance note")
    static let preferenceSaveFailed = String(localized: "Malibu could not save these appearance and update preferences. Check that your Application Support folder is writable, then try again.", comment: "Settings preference persistence failure")
    static let loginFailed = String(localized: "macOS did not accept the login item change. Try again, or check System Settings › General › Login Items.", comment: "Settings login toggle failure")
    static let updatesNote = String(localized: "Provider software updates are signed and installed automatically when the network recommends a version.", comment: "Settings updates note")
    static let updateChannel = String(localized: "Update channel", comment: "Settings update-channel label")
    static let stableChannelNote = String(localized: "Stable is the supported public update channel. Preview releases are not offered to providers.", comment: "Settings stable update channel note")
    static let invitesTitle = String(localized: "Invites", comment: "Settings section")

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
        strings += [SettingsGroup.general.title, openAtLogin, menuBarIcon, dockIcon, appearanceNote, quickAsk, quickAskNote]
        strings += [SettingsGroup.localAPI.title, SettingsGroup.models.title]
        strings += [SettingsGroup.payouts.title, "Payout wallet", PayoutWalletSettingsSection.coolingOffNotice]
        if s.localProviderID != nil { strings.append(invitesTitle) }
        strings += [SettingsGroup.updates.title, updateChannel, AppPreferences.UpdateChannel.stable.title, updatesNote, stableChannelNote]
        if let status = AgentSnapshotPresenter.cliUpdateStatusLine(s) { strings.append(status) }
        strings += aboutRows(s, appVersion: appVersion).map { "\($0.0): \($0.1)" }
        return strings
    }
}

/// The Settings groups, in order. ⌘K can open Settings at any of them.
enum SettingsGroup: String, CaseIterable, Identifiable {
    case general, localAPI, models, payouts, updates

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return String(localized: "General & Startup", comment: "Settings group")
        case .localAPI: return String(localized: "Local API & Connected Apps", comment: "Settings group")
        case .models: return String(localized: "Models & Storage", comment: "Settings group")
        case .payouts: return String(localized: "Payouts & Invites", comment: "Settings group")
        case .updates: return String(localized: "Updates & About", comment: "Settings group")
        }
    }

    var keywords: [String] {
        switch self {
        case .general: return ["login", "dock", "menu bar", "startup", "quick ask", "shortcut"]
        case .localAPI: return ["key", "claude code", "codex", "cursor", "opencode", "endpoint", "buyer key"]
        case .models: return ["llama.cpp", "lm studio", "runtime", "recommendations"]
        case .payouts: return ["wallet", "usdc", "invite", "referral"]
        case .updates: return ["version", "software", "channel"]
        }
    }
}

struct SettingsScreen: View {
    @ObservedObject var agent: MalibuAgent
    @Binding var group: SettingsGroup?
    @ObservedObject var preferences: AppPreferences = .shared
    @State private var openAtLogin = AppLoginItem.isRegistered
    @State private var loginError: String?
    @State private var loginChangeInFlight = false
    @State private var showingConnectedApps = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(MalibuSection.settings.title)
                        .font(.title2.weight(.semibold))
                    ForEach(SettingsGroup.allCases) { group in
                        ShellPanel(group.title) { content(of: group) }
                            .id(group)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("malibu.settings.\(group.rawValue)")
                    }
                }
                .padding(20)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { show(group, with: proxy) }
            .onChange(of: group) { _, group in show(group, with: proxy) }
        }
        .onAppear { openAtLogin = AppLoginItem.isRegistered }
        .sheet(isPresented: $showingConnectedApps) {
            VStack(spacing: 0) {
                ConnectedAppsScreen(showsLocalAPI: false)
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { showingConnectedApps = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(12)
            }
            .frame(width: 680, height: 560)
        }
        .accessibilityIdentifier("malibu.settings")
    }

    private func show(_ group: SettingsGroup?, with proxy: ScrollViewProxy) {
        guard let group else { return }
        // The list must be laid out before it can scroll.
        Task { @MainActor in
            proxy.scrollTo(group, anchor: .top)
            self.group = nil
        }
    }

    @ViewBuilder
    private func content(of group: SettingsGroup) -> some View {
        switch group {
        case .general: startup
        case .localAPI:
            LocalAPIQuickConnectView()
            Button("Set up apps on the Malibu Network…") { showingConnectedApps = true }
                .accessibilityIdentifier("malibu.settings.connected-apps")
        case .models: ModelSettingsView()
        case .payouts:
            PayoutWalletSettingsSection(agent: agent)
            if agent.snapshot.localProviderID != nil {
                ReferralPanel(agent: agent)
                    .padding(.top, 8)
            }
        case .updates:
            updates
            ForEach(SettingsPresentation.aboutRows(agent.snapshot, appVersion: DiagnosticsPresentation.appVersion), id: \.0) { row in
                MetricRow(title: row.0, value: row.1)
            }
        }
    }

    @ViewBuilder
    private var startup: some View {
        Toggle(SettingsPresentation.openAtLogin, isOn: Binding(
            get: { openAtLogin },
            set: { setOpenAtLogin($0) }
        ))
        // One change at a time, so a slow unregister cannot land
        // after a newer register.
        .disabled(loginChangeInFlight)
        Toggle(SettingsPresentation.menuBarIcon, isOn: Binding(
            get: { preferences.showsMenuBarIcon },
            set: { preferences.setShowsMenuBarIcon($0) }
        ))
        Toggle(SettingsPresentation.dockIcon, isOn: Binding(
            get: { preferences.keepsDockIcon },
            set: { preferences.setKeepsDockIcon($0) }
        ))
        Text(SettingsPresentation.appearanceNote)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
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

    @ViewBuilder
    private var updates: some View {
        Picker(SettingsPresentation.updateChannel, selection: Binding(
            get: { preferences.updateChannel },
            set: { preferences.setUpdateChannel($0) }
        )) {
            ForEach(AppPreferences.UpdateChannel.allCases) { channel in
                Text(channel.title).tag(channel)
            }
        }
        .pickerStyle(.menu)
        Text(SettingsPresentation.stableChannelNote)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text(SettingsPresentation.updatesNote)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let status = AgentSnapshotPresenter.cliUpdateStatusLine(agent.snapshot) {
            Text(status)
                .font(.caption)
                .foregroundStyle(agent.snapshot.cliUpdateLastError == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if AgentSnapshotPresenter.updateAvailable(agent.snapshot) {
            Button(agent.snapshot.cliUpdateInProgress
                   ? String(localized: "Installing latest provider software…", comment: "Settings update in progress")
                   : String(localized: "Install latest provider software", comment: "Settings update action")) {
                Task { await agent.updateCLINow() }
            }
            .disabled(agent.snapshot.cliUpdateInProgress || agent.snapshot.providerSoftwareRepairInProgress)
        }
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
