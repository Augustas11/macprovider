import SwiftUI

/// The buyer Usage screen (#2536): quota against every enforced limit, use by
/// model and key, cost and allowance, and recent requests with why any
/// failed.
struct UsageScreen: View {
    enum Surface: String, CaseIterable, Identifiable {
        case thisMac = "This Mac"
        case network = "Malibu Network"
        var id: String { rawValue }
    }

    @ObservedObject var store: BuyerUsageStore
    let agent: MalibuAgent?
    let models: ModelManagementStore
    let openTerminal: () -> Void
    @StateObject private var localStats = LocalServingStatsStore()
    @State private var surface: Surface

    init(
        store: BuyerUsageStore,
        agent: MalibuAgent? = nil,
        models: ModelManagementStore? = nil,
        openTerminal: @escaping () -> Void
    ) {
        self.store = store
        self.agent = agent
        self.models = models ?? .shared
        self.openTerminal = openTerminal
        let initial: Surface = (agent != nil && !store.hasSavedKey) ? .thisMac : .network
        _surface = State(initialValue: initial)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if agent != nil {
                    MalibuSegmentedPicker("Usage source", selection: $surface) {
                        ForEach(Surface.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("malibu.usage.surface-picker")
                }
                if surface == .thisMac, agent != nil {
                    LocalServingDashboardView(store: localStats, agent: agent, models: models)
                } else {
                    header
                    consoleLinks
                    content
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.visible)
        .task(id: surface) {
            let shouldRefresh = (!store.hasSavedKey && store.phase != .noKey)
                || (surface == .network && (store.hasSavedKey || store.phase != .noKey))
            if shouldRefresh {
                Task { await store.refresh() }
            }
        }
        .accessibilityIdentifier("malibu.usage")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(BuyerUsagePresentation.title)
                    .font(.title2.weight(.semibold))
                Text(BuyerUsagePresentation.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if store.phase != .noKey {
                if let updated = store.lastUpdated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(BuyerUsagePresentation.refresh) { Task { await store.refresh() } }
                    .accessibilityIdentifier("malibu.usage.refresh")
            }
        }
    }

    /// 2-Surface rule: billing, keys, activity and the catalog are Console
    /// screens; the app links to them rather than mirroring them.
    private var consoleLinks: some View {
        HStack(spacing: 14) {
            Text(MalibuConsoleLink.openInConsole)
                .foregroundStyle(.secondary)
            ForEach(MalibuConsoleLink.allCases) { link in
                Link(link.title, destination: link.url)
                    .accessibilityIdentifier("malibu.usage.console.\(link.rawValue)")
            }
        }
        .font(.caption)
        .accessibilityIdentifier("malibu.usage.console-links")
    }

    @ViewBuilder
    private var content: some View {
        switch store.phase {
        case .noKey:
            ShellPanel {
                Text(BuyerUsagePresentation.noKeyTitle)
                    .font(.callout.weight(.semibold))
                Text(BuyerUsagePresentation.noKeyDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(BuyerUsagePresentation.openTerminal, action: openTerminal)
                    .accessibilityIdentifier("malibu.usage.open-terminal")
            }
            .accessibilityIdentifier("malibu.usage.no-key")
        case .loading where store.usage == nil:
            ProgressView("Loading usage…")
                .controlSize(.small)
                .accessibilityIdentifier("malibu.usage.loading")
        default:
            if case .failed(let message) = store.phase {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("malibu.usage.error")
            }
            if let usage = store.usage {
                loaded(usage)
            }
        }
    }

    @ViewBuilder
    private func loaded(_ usage: BuyerUsage) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            quotaPanel(usage, now: context.date)
        }
        HStack(alignment: .top, spacing: 16) {
            ShellPanel(BuyerUsagePresentation.limitsTitle) {
                ForEach(BuyerUsagePresentation.limitLines(usage), id: \.self) { line in
                    Text(line).font(.callout)
                }
            }
            .accessibilityIdentifier("malibu.usage.limits")
            costPanel(usage)
        }
        modelsPanel(usage)
        if !usage.keys.isEmpty {
            ShellPanel(BuyerUsagePresentation.keysTitle) {
                ForEach(usage.keys) { key in
                    Text(BuyerUsagePresentation.keyLine(key, now: Date()))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .accessibilityIdentifier("malibu.usage.keys")
        }
        recentPanel(usage)
        Text(BuyerUsagePresentation.retentionNote)
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    private func quotaPanel(_ usage: BuyerUsage, now: Date) -> some View {
        ShellPanel(BuyerUsagePresentation.quotaTitle) {
            if let fraction = BuyerUsagePresentation.quotaFraction(usage) {
                ProgressView(value: fraction)
                    .tint(fraction >= 0.8 ? .orange : .accentColor)
                    .accessibilityLabel(Text(BuyerUsagePresentation.quotaTitle))
                    .accessibilityValue(Text(BuyerUsagePresentation.quotaLine(usage)))
            }
            Text(BuyerUsagePresentation.quotaLine(usage))
                .font(.callout.monospacedDigit())
            if let reset = BuyerUsagePresentation.resetLine(usage, now: now) {
                Text(reset)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let warning = BuyerUsagePresentation.nextLimit(usage, allowance: store.allowance, now: now) {
                Text(warning)
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("malibu.usage.limit-warning")
            }
        }
        .accessibilityIdentifier("malibu.usage.quota")
    }

    private func costPanel(_ usage: BuyerUsage) -> some View {
        ShellPanel(BuyerUsagePresentation.costTitle) {
            Text(BuyerUsagePresentation.costLine(usage))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let allowance = store.allowance, let line = BuyerUsagePresentation.allowanceLine(allowance) {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // SPEC-050-R012: shown unchanged wherever the allowance is.
                Text(allowance.disclosure)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("malibu.usage.allowance-disclosure")
            }
        }
        .accessibilityIdentifier("malibu.usage.cost")
    }

    private func modelsPanel(_ usage: BuyerUsage) -> some View {
        ShellPanel(BuyerUsagePresentation.modelsTitle) {
            MalibuSegmentedPicker("Window", selection: Binding(
                get: { store.window },
                set: { window in Task { await store.select(window) } }
            )) {
                ForEach(BuyerUsageWindow.allCases) { window in
                    Text(window.title).tag(window)
                }
            }
            .frame(maxWidth: 260)
            .accessibilityIdentifier("malibu.usage.window")
            if case .failed = store.phase,
               let stale = BuyerUsagePresentation.staleWindowLine(shown: usage.window, picked: store.window) {
                Text(stale)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if usage.models.isEmpty {
                Text(BuyerUsagePresentation.modelsEmpty)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(usage.models) { model in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(BuyerUsagePresentation.modelName(model.model))
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(model.model)
                        Text(BuyerUsagePresentation.modelLine(model, caps: store.modelCaps[model.model]))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .accessibilityIdentifier("malibu.usage.models")
    }

    private func recentPanel(_ usage: BuyerUsage) -> some View {
        ShellPanel(BuyerUsagePresentation.recentTitle) {
            if usage.recentRequests.isEmpty {
                Text(BuyerUsagePresentation.recentEmpty)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(usage.recentRequests) { request in
                    let outcome = BuyerUsagePresentation.outcome(request)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(request.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 120, alignment: .leading)
                        Text(BuyerUsagePresentation.requestLine(request))
                            .font(.caption.monospacedDigit())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(outcome.text)
                            .font(.caption.weight(outcome.isFailure ? .semibold : .regular))
                            .foregroundStyle(outcome.isFailure ? Color.red : Color.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .accessibilityIdentifier("malibu.usage.recent")
    }
}
