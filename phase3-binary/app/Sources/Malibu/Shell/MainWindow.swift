import AppKit
import SwiftUI

/// The sidebar sections of the main window (SPEC-025-R001, #2672). The order
/// is the order shown; `isUtility` sections sit at the bottom of the sidebar.
enum MalibuSection: String, CaseIterable, Identifiable, Hashable {
    case chat
    case apps
    case create
    case automations
    case models
    case usage
    case earn
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return String(localized: "Chat", comment: "Sidebar section")
        case .apps: return String(localized: "Apps", comment: "Sidebar section")
        case .create: return "Create"
        case .automations: return "Automations"
        case .models: return String(localized: "Models", comment: "Sidebar section")
        case .usage: return String(localized: "Usage", comment: "Sidebar section")
        case .earn: return String(localized: "Earn", comment: "Sidebar section")
        case .settings: return String(localized: "Settings", comment: "Sidebar section")
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .apps: return "terminal"
        case .create: return "paintbrush.pointed"
        case .automations: return "point.3.connected.trianglepath.dotted"
        case .models: return "square.stack.3d.up"
        case .usage: return "chart.bar.xaxis"
        case .earn: return "dollarsign.circle"
        case .settings: return "gearshape"
        }
    }

    static func migrated(_ value: String) -> MalibuSection? {
        switch value {
        case "dashboard", "provider": return .earn
        case "discover": return .models
        case "connectedApps", "terminal": return .apps
        case "agents", "tasks", "swarms": return .automations
        case "diagnostics": return .settings
        default: return Self(rawValue: value)
        }
    }

    var isUtility: Bool { self == .settings }
    static var primary: [MalibuSection] { allCases.filter { !$0.isUtility } }
    static var utility: [MalibuSection] { allCases.filter(\.isUtility) }

    /// Sidebar groups (SPEC-025-R001, #2672).
    static let workspace: [MalibuSection] = [.chat, .apps, .create, .automations]
    static let engineAndNetwork: [MalibuSection] = [.models, .usage, .earn]

    var searchKeywords: [String] {
        switch self {
        case .chat: return ["conversation", "ask", "prompt", "ai"]
        case .apps: return ["terminal", "shell", "claude", "codex", "opencode", "cursor", "pi", "hermes", "crush", "harness", "local api", "connected apps"]
        case .create: return ["image", "sdxl", "gallery", "generate"]
        case .automations: return ["agents", "tasks", "swarms", "mcp", "tools", "cron", "schedule", "panel", "team", "legion", "flow", "council", "worktree"]
        case .models: return ["weights", "download", "switch", "browse", "recommended"]
        case .usage: return ["stats", "serving", "quota", "tokens", "heatmap", "speed"]
        case .earn: return ["provider", "usdc", "payout", "pause", "resume", "dashboard"]
        case .settings: return ["diagnostics", "logs", "export", "reset", "repair", "wallet", "updates", "dock", "menu bar", "mcp", "developer"]
        }
    }
}

/// One navigation owner retains tab destinations when restoring legacy links.
@MainActor
final class MalibuNavigation: ObservableObject {
    enum AutomationsTab: String, CaseIterable, Identifiable {
        case swarms, agents, tasks
        var id: String { rawValue }
        var title: String {
            switch self {
            case .swarms: return "Swarms"
            case .agents: return "Agents"
            case .tasks: return "Tasks"
            }
        }
    }

    static let lastSectionDefaultsKey = "malibu.navigation.lastSection"

    @Published var selection: MalibuSection? = .chat {
        didSet {
            if let selection {
                persistSelection?(selection)
            }
        }
    }
    @Published var modelsTab: ModelsHubTab = .recommended
    @Published var automationsTab: AutomationsTab = .swarms
    @Published var swarmID: UUID?
    @Published var settingsTab: SettingsTab = .general

    private let persistSelection: ((MalibuSection) -> Void)?

    init(persistedValue: String? = nil, persistSelection: ((MalibuSection) -> Void)? = nil) {
        self.persistSelection = persistSelection
        if let persistedValue { showPersistedValue(persistedValue) }
    }

    func show(_ section: MalibuSection) { selection = section }

    func showModels(_ tab: ModelsHubTab) {
        modelsTab = tab
        selection = .models
    }

    func showSettings(_ tab: SettingsTab) {
        settingsTab = tab
        selection = .settings
    }

    func showDiagnostics() {
        showSettings(.diagnostics)
    }

    func showAutomations(_ tab: AutomationsTab) {
        automationsTab = tab
        selection = .automations
    }

    func showSwarm(_ id: UUID) {
        automationsTab = .swarms
        swarmID = id
        selection = .automations
    }

    func showPersistedValue(_ value: String) {
        if value == "discover" { modelsTab = .browse }
        if value == "diagnostics" { settingsTab = .diagnostics }
        if value == "agents" { automationsTab = .agents }
        if value == "tasks" { automationsTab = .tasks }
        if value == "swarms" { automationsTab = .swarms }
        selection = MalibuSection.migrated(value) ?? .chat
    }
}

/// Text that came from the provider (status, logs, lifecycle) is shown as
/// one plain line: control, format (including bidi overrides) and separator
/// characters are dropped and the length is capped.
enum ShellText {
    static func display(_ text: String, maxLength: Int = 240) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                if scalar == "\n" || scalar == "\t" { out.append(" ") }
            default:
                out.append(scalar)
            }
        }
        let line = String(out)
        guard line.count > maxLength else { return line }
        return String(line.prefix(maxLength - 1)) + "…"
    }
}

/// Sidebar footer: the loaded model and one health line (SPEC-025-R002).
enum ShellSidebarPresentation {
    /// Only the model the provider reports in status counts as loaded; a
    /// model merely named in the config is not shown as loaded. While the
    /// provider is starting or loading weights (#2589), report loading state
    /// instead of "No model loaded".
    /// `configuredModel` is only ever shown as loading.
    static func footerModel(_ snapshot: AgentSnapshot, configuredModel: String? = nil) -> String {
        if AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot) {
            let reported = snapshot.currentModelID.flatMap { $0.isEmpty ? nil : $0 }
            if let model = reported ?? configuredModel, !model.isEmpty {
                let name = ShellText.display(shortModelName(model), maxLength: 80)
                return String(localized: "Loading \(name)…", comment: "Sidebar footer while a named model loads")
            }
            return snapshot.state == .starting
                ? String(localized: "Starting provider…", comment: "Sidebar footer while provider is starting")
                : String(localized: "Loading model…", comment: "Sidebar footer while model is loading")
        }
        guard let model = snapshot.currentModelID, !model.isEmpty else {
            return String(localized: "No model loaded", comment: "Sidebar footer without a model")
        }
        return ShellText.display(shortModelName(model), maxLength: 80)
    }

    /// The last path component of a model id ("mlx-community/Qwen3-8B-4bit"
    /// becomes "Qwen3-8B-4bit"); the full id stays in the help tag.
    static func shortModelName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    /// Shown only while a buyer request runs on this Mac (#2535).
    static func footerLive(_ snapshot: AgentSnapshot, activity: EarnLiveActivity) -> String? {
        guard case .serving(let count) = EarnLivePresentation.phase(snapshot, activity: activity) else { return nil }
        return count == 1
            ? String(localized: "Serving a request", comment: "Sidebar footer live request")
            : String(localized: "Serving \(count) requests", comment: "Sidebar footer live requests")
    }

    static func footerHealth(_ snapshot: AgentSnapshot, activity: EarnLiveActivity? = nil) -> String? {
        if AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot) {
            return nil
        }
        var parts: [String] = []
        if let slots = SlotUse.servedModelLine(snapshot, activity: activity) { parts.append(slots) }
        if let thermal = snapshot.thermalState {
            switch thermal {
            case .nominal: parts.append(String(localized: "cool", comment: "Sidebar footer thermal"))
            case .fair: parts.append(String(localized: "warm", comment: "Sidebar footer thermal"))
            case .serious: parts.append(String(localized: "hot", comment: "Sidebar footer thermal"))
            case .critical: parts.append(String(localized: "throttled by heat", comment: "Sidebar footer thermal"))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

@MainActor
enum DashboardWindow {
    static let minimumContentSize = NSSize(width: 820, height: 560)
    static let defaultContentSize = NSSize(width: 1120, height: 760)

    static func make(
        agent: MalibuAgent,
        navigation: MalibuNavigation = MalibuNavigation(),
        stores: ShellStores = ShellStores(),
        onExportDiagnostics: @escaping () -> Void,
        onResetProvider: @escaping () -> Void
    ) -> NSWindow {
        let hosting = NSHostingController(rootView: MainShellView(
            agent: agent,
            navigation: navigation,
            stores: stores,
            onExportDiagnostics: onExportDiagnostics,
            onResetProvider: onResetProvider
        ))
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = "Malibu"
        window.contentMinSize = minimumContentSize
        window.setContentSize(defaultContentSize)
        window.center()
        window.isReleasedWhenClosed = false
        return window
    }
}

/// The state the main window owns, so it survives switching sections.
@MainActor
final class ShellStores {
    let models: ModelManagementStore
    let chat: ChatStore
    let usage: BuyerUsageStore

    init(models: ModelManagementStore? = nil, chat: ChatStore? = nil, usage: BuyerUsageStore? = nil) {
        self.models = models ?? .shared
        self.chat = chat ?? ChatStore(historyStore: ChatHistoryStore(), settingsStore: ChatSettingsStore())
        self.usage = usage ?? BuyerUsageStore()
    }
}

struct MainShellView: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject var navigation: MalibuNavigation
    let onExportDiagnostics: () -> Void
    let onResetProvider: () -> Void
    @ObservedObject private var modelStore: ModelManagementStore
    @ObservedObject private var chatStore: ChatStore
    @ObservedObject private var usageStore: BuyerUsageStore
    @StateObject private var terminalWorkspace = TerminalWorkspace()
    @StateObject private var createStore = CreateStore()
    @StateObject private var updatesNewsStore = UpdatesNewsStore()
    private let stores: ShellStores
    @State private var showingCommandPalette = false
    @State private var showingUpdatesNews = false
    @State private var paletteAction: (() -> Void)?
    @State private var switchRow: MalibuModelRow?

    init(
        agent: MalibuAgent,
        navigation: MalibuNavigation,
        stores: ShellStores,
        onExportDiagnostics: @escaping () -> Void,
        onResetProvider: @escaping () -> Void
    ) {
        self.agent = agent
        self.navigation = navigation
        self.stores = stores
        self.onExportDiagnostics = onExportDiagnostics
        self.onResetProvider = onResetProvider
        modelStore = stores.models
        chatStore = stores.chat
        usageStore = stores.usage
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 256)
        } detail: {
            // A minimum width keeps wrapped text from being measured at zero
            // width, which made fixed-height text columns overflow the window.
            detail
                .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // Fill the window: without a max frame the split view takes the
        // sidebar list's ideal height and overflows the window.
        .frame(
            minWidth: DashboardWindow.minimumContentSize.width,
            maxWidth: .infinity,
            minHeight: DashboardWindow.minimumContentSize.height,
            maxHeight: .infinity
        )
        // One refresh for every screen: the model projection follows each new
        // provider status observation.
        .task(id: "\(agent.snapshot.localProviderID ?? "unknown"):\(agent.snapshot.statusObservationID ?? "unknown")") {
            if agent.snapshot.localProviderID != nil {
                await agent.refreshPayoutRegistration()
            }
            await modelStore.refresh(
                currentModelID: agent.snapshot.currentModelID,
                peer: MalibuModelPeerEvidence(snapshot: agent.snapshot),
                background: true
            )
            await modelStore.startBackgroundCheckIfEligible(thermalState: agent.snapshot.thermalState)
        }
        // #2535: follow requests about once a second while this window is open.
        .task { await agent.runLiveActivityPolling() }
        // #2536: buyer usage for the sidebar meter and the Usage screen.
        .task { await usageStore.runRefreshLoop() }
        // #2672: refresh Updates & News badge in background (skipped during XCTest).
        .task {
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            await updatesNewsStore.refresh()
        }
        // The chosen action runs after the palette closes, so it can open its
        // own sheet.
        .sheet(isPresented: $showingCommandPalette, onDismiss: {
            paletteAction?()
            paletteAction = nil
        }) {
            CommandPalette(items: paletteItems) { paletteAction = $0.run }
                .task {
                    if chatStore.networkModels.isEmpty { await chatStore.refreshNetworkModels() }
                }
        }
        // Here rather than on the sidebar button, which can be collapsed away.
        .background {
            Button("Go to…") { showingCommandPalette = true }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .sheet(item: $switchRow) { row in
            ModelSwitchSheet(store: modelStore, row: row, isRevert: false) { switchRow = nil }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    showingUpdatesNews.toggle()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "newspaper")
                        if updatesNewsStore.hasUnread || AgentSnapshotPresenter.updateAvailable(agent.snapshot) {
                            Circle()
                                .fill(MalibuBrand.coral)
                                .frame(width: 7, height: 7)
                                .offset(x: 3, y: -2)
                        }
                    }
                }
                .help("Updates & News")
                .accessibilityLabel("Updates and News")
                .accessibilityIdentifier("malibu.toolbar.updates")
                .popover(isPresented: $showingUpdatesNews, arrowEdge: .bottom) {
                    UpdatesNewsPopover(agent: agent, store: updatesNewsStore)
                }
            }
        }
    }

    private var paletteItems: [CommandPalette.Item] {
        CommandPalette.items(
            navigation: navigation,
            models: modelStore.rows,
            canSwitchModel: modelStore.canPerformModelAction,
            chatModels: chatStore.networkModels.map(\.id),
            swarms: AgentTaskRuntime.shared.swarms.swarms,
            newChat: { chatStore.newConversation() },
            chatWith: { chatStore.newConversation(with: $0) },
            switchTo: { switchRow = $0 }
        )
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                MalibuBrandTile()
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Malibu")
                        .font(.system(size: 14, weight: .semibold))
                    StatusPillView(pill: AgentSnapshotPresenter.statusPill(agent.snapshot))
                }
                Spacer(minLength: 0)
                Button {
                    showingCommandPalette = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(MalibuDesign.quietFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Go to… (⌘K)")
                .accessibilityLabel("Go to")
                .accessibilityIdentifier("malibu.sidebar.command-palette")
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 6)
            ProjectSwitcher(store: .shared)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            List(selection: $navigation.selection) {
                Section("Workspace") { rows(MalibuSection.workspace) }
                Section("Engine & Network") { rows(MalibuSection.engineAndNetwork) }
                Section { rows(MalibuSection.utility) }
            }
            .listStyle(.sidebar)

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text(footerModel)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ShellText.display(agent.snapshot.currentModelID ?? ""))
                if let health = ShellSidebarPresentation.footerHealth(agent.snapshot, activity: agent.liveActivity) {
                    Text(health)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(SlotUse.help)
                }
                if let live = ShellSidebarPresentation.footerLive(agent.snapshot, activity: agent.liveActivity) {
                    HStack(spacing: 5) {
                        LivePulseDot(active: true)
                        Text(live)
                            .font(.caption2.weight(.semibold))
                    }
                    .accessibilityIdentifier("malibu.sidebar.footer.live")
                }
                if let usage = usageStore.usage {
                    HStack(spacing: 6) {
                        if let fraction = BuyerUsagePresentation.quotaFraction(usage) {
                            ProgressView(value: fraction)
                                .frame(width: 44)
                                .controlSize(.mini)
                        }
                        Text(BuyerUsagePresentation.footerMeter(usage))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("malibu.sidebar.footer.usage")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("malibu.sidebar.footer")
        }
    }

    private func rows(_ sections: [MalibuSection]) -> some View {
        ForEach(sections) { section in
            Label(section.title, systemImage: section.systemImage)
                .tag(section)
                .accessibilityIdentifier("malibu.sidebar.\(section.rawValue)")
        }
    }

    private var footerModel: String {
        let starting = AgentSnapshotPresenter.isStartingOrLoadingModel(agent.snapshot)
        return ShellSidebarPresentation.footerModel(
            agent.snapshot,
            configuredModel: starting ? ProviderConfig.readModel() : nil
        )
    }

    @ViewBuilder
    private var detail: some View {
        switch navigation.selection ?? .chat {
        case .earn:
            EarnScreen(
                agent: agent,
                navigate: navigation.show,
                openDiagnostics: navigation.showDiagnostics,
                browseModels: { navigation.showModels(.browse) },
                onThisMacModels: { navigation.showModels(.onThisMac) },
                openInvites: { navigation.showSettings(.providerAndPayout) },
                onExportDiagnostics: onExportDiagnostics,
                onResetProvider: onResetProvider
            )
        case .chat:
            ChatScreen(agent: agent, store: chatStore)
        case .apps:
            AppsScreen(workspace: terminalWorkspace, agent: agent)
        case .create:
            CreateScreen(store: createStore)
        case .automations:
            AutomationsScreen(tab: $navigation.automationsTab, swarmSelection: $navigation.swarmID)
        case .models:
            ModelsHubScreen(store: modelStore, agent: agent, selection: $navigation.modelsTab)
        case .usage:
            UsageScreen(store: usageStore, agent: agent, models: modelStore, openTerminal: { navigation.show(.apps) })
        case .settings:
            SettingsScreen(
                agent: agent,
                chatStore: chatStore,
                tab: $navigation.settingsTab,
                openApps: { navigation.show(.apps) },
                onExportDiagnostics: onExportDiagnostics,
                onResetProvider: onResetProvider
            )
        }
    }
}
