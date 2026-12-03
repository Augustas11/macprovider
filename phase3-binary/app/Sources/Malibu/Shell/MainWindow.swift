import AppKit
import SwiftUI

/// The sidebar sections of the main window (SPEC-025-R001). The order is the
/// order shown; `isUtility` sections sit below the divider.
enum MalibuSection: String, CaseIterable, Identifiable, Hashable {
    case chat
    case terminal
    case create
    case agents
    case swarms
    case tasks
    case models
    case usage
    case earn
    case settings
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return String(localized: "Chat", comment: "Sidebar section")
        case .terminal: return String(localized: "Terminal", comment: "Sidebar section")
        case .create: return "Create"
        case .agents: return "Agents"
        case .swarms: return "Swarms"
        case .tasks: return "Tasks"
        case .models: return String(localized: "Models", comment: "Sidebar section")
        case .usage: return String(localized: "Usage", comment: "Sidebar section")
        case .earn: return String(localized: "Earn", comment: "Sidebar section")
        case .settings: return String(localized: "Settings", comment: "Sidebar section")
        case .diagnostics: return String(localized: "Diagnostics", comment: "Sidebar section")
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .terminal: return "terminal"
        case .create: return "paintbrush.pointed"
        case .agents: return "person.crop.rectangle.stack"
        case .swarms: return "person.3.sequence"
        case .tasks: return "checklist"
        case .models: return "square.stack.3d.up"
        case .usage: return "chart.bar.xaxis"
        case .earn: return "dollarsign.circle"
        case .settings: return "gearshape"
        case .diagnostics: return "stethoscope"
        }
    }

    static func migrated(_ value: String) -> MalibuSection? {
        switch value {
        case "dashboard", "provider": return .earn
        case "discover": return .models
        case "connectedApps": return .terminal
        default: return Self(rawValue: value)
        }
    }

    var isUtility: Bool { self == .settings || self == .diagnostics }
    static var primary: [MalibuSection] { allCases.filter { !$0.isUtility } }
    static var utility: [MalibuSection] { allCases.filter(\.isUtility) }

    /// Visual sidebar groups that keep SPEC-025 ordering intact while breaking
    /// up the 9-item primary list into scannable mental models (#2574).
    static var workspace: [MalibuSection] { [.chat, .terminal, .create] }
    static var automation: [MalibuSection] { [.agents, .swarms, .tasks] }
    static var engineAndNetwork: [MalibuSection] { [.models, .usage, .earn] }

    var sidebarGroupTitle: String {
        switch self {
        case .chat, .terminal, .create: return "Workspace"
        case .agents, .swarms, .tasks: return "Automation"
        case .models, .usage, .earn: return "Engine & Network"
        case .settings, .diagnostics: return "System"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .chat: return ["conversation", "ask", "prompt", "ai"]
        case .terminal: return ["shell", "claude", "codex", "opencode", "crush", "harness"]
        case .create: return ["image", "sdxl", "gallery", "generate"]
        case .agents: return ["mcp", "tools", "named agent"]
        case .swarms: return ["panel", "team", "legion", "flow", "council", "multi-agent", "worktree"]
        case .tasks: return ["cron", "schedule", "automation"]
        case .models: return ["weights", "download", "switch", "browse", "recommended"]
        case .usage: return ["stats", "serving", "quota", "tokens", "heatmap", "speed"]
        case .earn: return ["provider", "usdc", "payout", "pause", "resume", "dashboard"]
        case .settings: return ["local api", "connected apps", "quick-connect", "wallet", "updates", "dock", "menu bar"]
        case .diagnostics: return ["logs", "export", "reset", "repair", "health"]
        }
    }
}

/// One navigation owner retains model-tab destinations when restoring legacy links.
@MainActor
final class MalibuNavigation: ObservableObject {
    static let lastSectionDefaultsKey = "malibu.navigation.lastSection"

    @Published var selection: MalibuSection? = .chat {
        didSet {
            if let selection {
                persistSelection?(selection)
            }
        }
    }
    @Published var modelsTab: ModelsHubTab = .recommended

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

    func showPersistedValue(_ value: String) {
        if value == "discover" { modelsTab = .browse }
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
    static func footerModel(_ snapshot: AgentSnapshot) -> String {
        if AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot) {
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

    static func footerHealth(_ snapshot: AgentSnapshot) -> String? {
        if AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot) {
            return nil
        }
        var parts: [String] = []
        if let slots = snapshot.advertisedMaxConcurrency {
            parts.append(slots == 1
                ? String(localized: "1 slot", comment: "Sidebar footer slot count")
                : String(localized: "\(slots) slots", comment: "Sidebar footer slot count"))
        }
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
        onExportDiagnostics: @escaping () -> Void,
        onResetProvider: @escaping () -> Void
    ) -> NSWindow {
        let hosting = NSHostingController(rootView: MainShellView(
            agent: agent,
            navigation: navigation,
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

struct MainShellView: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject var navigation: MalibuNavigation
    let onExportDiagnostics: () -> Void
    let onResetProvider: () -> Void
    @ObservedObject private var modelStore = ModelManagementStore.shared
    @StateObject private var terminalWorkspace = TerminalWorkspace()
    @StateObject private var createStore = CreateStore()
    @StateObject private var chatStore = ChatStore(historyStore: ChatHistoryStore(), settingsStore: ChatSettingsStore())
    @StateObject private var usageStore = BuyerUsageStore()
    @State private var showingCommandPalette = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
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
        .sheet(isPresented: $showingCommandPalette) {
            MalibuCommandPaletteSheet(isPresented: $showingCommandPalette) { section in
                navigation.show(section)
            }
        }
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
                .keyboardShortcut("k", modifiers: .command)
                .help("Jump to screen (⌘K)")
                .accessibilityLabel("Command palette")
                .accessibilityIdentifier("malibu.sidebar.command-palette")
            }
            .padding(.horizontal, 14)
            .padding(.top, 34)
            .padding(.bottom, 10)

            List(selection: $navigation.selection) {
                Section("Workspace") {
                    ForEach(MalibuSection.workspace) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(section)
                            .accessibilityIdentifier("malibu.sidebar.\(section.rawValue)")
                    }
                }
                Section("Automation") {
                    ForEach(MalibuSection.automation) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(section)
                            .accessibilityIdentifier("malibu.sidebar.\(section.rawValue)")
                    }
                }
                Section("Engine & Network") {
                    ForEach(MalibuSection.engineAndNetwork) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(section)
                            .accessibilityIdentifier("malibu.sidebar.\(section.rawValue)")
                    }
                }
                Section {
                    ForEach(MalibuSection.utility) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(section)
                            .accessibilityIdentifier("malibu.sidebar.\(section.rawValue)")
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text(ShellSidebarPresentation.footerModel(agent.snapshot))
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ShellText.display(agent.snapshot.currentModelID ?? ""))
                if let health = ShellSidebarPresentation.footerHealth(agent.snapshot) {
                    Text(health)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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

    @ViewBuilder
    private var detail: some View {
        switch navigation.selection ?? .chat {
        case .earn:
            EarnScreen(
                agent: agent,
                navigate: navigation.show,
                browseModels: { navigation.showModels(.browse) },
                onThisMacModels: { navigation.showModels(.onThisMac) },
                onExportDiagnostics: onExportDiagnostics,
                onResetProvider: onResetProvider
            )
        case .chat:
            ChatScreen(agent: agent, store: chatStore)
        case .terminal:
            TerminalScreen(workspace: terminalWorkspace)
        case .create:
            CreateScreen(store: createStore)
        case .agents:
            AgentsScreen(store: AgentTaskRuntime.shared.agents)
        case .swarms:
            SwarmsScreen(store: AgentTaskRuntime.shared.swarms, runner: AgentTaskRuntime.shared.swarmRunner, agents: AgentTaskRuntime.shared.agents)
        case .tasks:
            TasksScreen(store: AgentTaskRuntime.shared.tasks, scheduler: AgentTaskRuntime.shared.scheduler, agents: AgentTaskRuntime.shared.agents, swarms: AgentTaskRuntime.shared.swarms)
        case .models:
            ModelsHubScreen(store: modelStore, agent: agent, selection: $navigation.modelsTab)
        case .usage:
            UsageScreen(store: usageStore, agent: agent, openTerminal: { navigation.show(.terminal) })
        case .settings:
            SettingsScreen(agent: agent)
        case .diagnostics:
            DiagnosticsScreen(
                agent: agent,
                onExportDiagnostics: onExportDiagnostics,
                onResetProvider: onResetProvider
            )
        }
    }
}

/// The single status pill: colour plus a text label, never colour alone.
struct StatusPillView: View {
    let pill: AgentSnapshotPresenter.StatusPill

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(pill.label)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pill.accessibilityLabel)
        .accessibilityIdentifier("malibu.dashboard.status-pill")
    }

    private var color: Color {
        switch pill.tone {
        case .positive: return .green
        case .neutral: return .secondary
        case .attention: return .red
        }
    }
}

/// A rounded panel used by every screen.
struct ShellPanel<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .kerning(0.4)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MalibuDesign.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: MalibuDesign.cardRadius, style: .continuous)
                .fill(MalibuDesign.surfaceBg)
                .overlay(
                    RoundedRectangle(cornerRadius: MalibuDesign.cardRadius, style: .continuous)
                        .strokeBorder(MalibuDesign.hairline, lineWidth: 0.5)
                )
        )
    }
}

/// A label/value pair used by the Provider, Diagnostics and Settings screens.
struct MetricRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}
