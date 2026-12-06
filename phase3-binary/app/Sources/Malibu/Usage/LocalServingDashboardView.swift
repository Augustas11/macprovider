import AppKit
import SwiftUI

/// oMLX-inspired local serving stats, speed averages, per-model breakdown,
/// day-by-hour token heatmap, and active model footer.
/// Polished under Impeccable Operate mode + Craft Floor + better-ui.
struct LocalServingDashboardView: View {
    @ObservedObject var store: LocalServingStatsStore
    let agent: MalibuAgent?
    let models: ModelManagementStore
    @State private var copiedModelID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            servingStatsSection
            if let agent { LoadedModelSection(agent: agent, models: models) }
            usageHistorySection
            heatmapSection
        }
        .task(id: "\(store.windowDays)-\(store.selectedModel)-\(store.scopeFilter.rawValue)") {
            await store.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { break }
                await store.refresh()
            }
        }
        .accessibilityIdentifier("malibu.local-serving-dashboard")
    }

    private var liveState: EngineUsageLiveState {
        EngineUsageLiveState.resolve(snapshot: agent?.snapshot, liveFetchSucceeded: store.isLiveSource)
    }

    private var servingStatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text("Serving Stats")
                    .font(.title2.weight(.semibold))
                if store.showingPersistedFallback {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(liveState == .loading ? Color.orange : Color.secondary)
                            .frame(width: 6, height: 6)
                        Text(liveState.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(MalibuDesign.quietFill, in: Capsule())
                    .accessibilityIdentifier("malibu.usage.engine-state")
                }
                Spacer()
                if let updated = store.lastUpdated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await store.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(store.isLoading)
                .help("Refresh local serving stats")
                .accessibilityLabel("Refresh local serving stats")
            }

            // Compact filter toolbar that fits cleanly at 820px minimum window width.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    rangeAndClearControls
                    Spacer()
                    scopeAndModelPickers
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        rangeAndClearControls
                        Spacer()
                    }
                    HStack(spacing: 10) {
                        scopeAndModelPickers
                        Spacer()
                    }
                }
            }

            if store.isLoading && store.snapshot == nil {
                HStack(spacing: 12) {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.10))
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                    }
                }
                .accessibilityLabel("Loading local serving stats")
            } else if let error = store.errorMessage, store.snapshot == nil {
                ShellPanel {
                    HStack(spacing: 10) {
                        Image(systemName: "bolt.slash")
                            .foregroundStyle(.secondary)
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                if store.showingPersistedFallback {
                    Text(liveState.liveHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("malibu.usage.persisted-note")
                }

                let liveUnavailableForSession = store.showingPersistedFallback && store.statsRange == .session
                let totals = store.activeTotals
                HStack(spacing: 12) {
                    MalibuMetric(
                        title: "Requests",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.integerWithCommas(totals.requests)
                    )
                    MalibuMetric(
                        title: "Total Prefill Tokens",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.compactCount(totals.promptTokens)
                    )
                    MalibuMetric(
                        title: "Cached Tokens",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.compactCount(totals.cachedTokens)
                    )
                    MalibuMetric(
                        title: "Cache Efficiency",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.percent(totals.cacheEfficiencyPct)
                    )
                }

                HStack(spacing: 12) {
                    MalibuMetric(
                        title: "Average prefill, not counting cached tokens",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.tokPerSec(totals.avgPrefillTokPerSec)
                    )
                    MalibuMetric(
                        title: "Average decode",
                        value: liveUnavailableForSession ? "—" : LocalServingStatsFormatter.tokPerSec(totals.avgDecodeTokPerSec)
                    )
                }

                if totals.requests == 0 && !(store.showingPersistedFallback && store.statsRange == .session && (store.snapshot?.allTime.requests ?? 0) > 0) {
                    ShellPanel {
                        Text("No local requests recorded yet. Start a message in Chat or connect Claude Code / Codex in Apps to measure live prefill and decode speeds.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var rangeAndClearControls: some View {
        MalibuSegmentedPicker("Range", selection: $store.statsRange) {
            ForEach(LocalServingStatsStore.StatsRange.allCases) { range in
                Text(range.rawValue).tag(range)
            }
        }
        .fixedSize()

        Button {
            Task { await store.clearSession() }
        } label: {
            Label("Clear Session", systemImage: "arrow.counterclockwise").labelStyle(.iconOnly)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!store.isLiveSource || (store.snapshot?.session.requests ?? 0) == 0 || store.isLoading)
        .help("Reset current session counters (keeps persisted 400-day history)")
    }

    @ViewBuilder
    private var scopeAndModelPickers: some View {
        Picker("Scope", selection: $store.scopeFilter) {
            ForEach(LocalServingStatsStore.ScopeFilter.allCases) { scope in
                Text(scope.rawValue).tag(scope)
            }
        }
        .labelsHidden()
        .frame(width: 128)

        Picker("Model", selection: $store.selectedModel) {
            Text("All Models").tag("")
            ForEach(store.snapshot?.availableModels ?? [], id: \.self) { model in
                Text(ShellSidebarPresentation.shortModelName(model)).tag(model)
            }
        }
        .labelsHidden()
        .frame(width: 176)
    }

    private var usageHistorySection: some View {
        let history = store.snapshot?.history ?? .empty
        let retention = store.snapshot?.retentionDays ?? 400
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usage History")
                        .font(.headline)
                    Text("Local aggregates · server local time · updated every 15s · \(retention)-day retention")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Window", selection: $store.windowDays) {
                    Text("7 Days").tag(7)
                    Text("30 Days").tag(30)
                    Text("All Time").tag(retention)
                }
                .labelsHidden()
                .frame(width: 112)
            }

            HStack(spacing: 10) {
                MalibuMetric(title: "Requests", value: LocalServingStatsFormatter.compactCount(history.requests))
                MalibuMetric(title: "Total Tokens", value: LocalServingStatsFormatter.compactCount(history.totalTokens))
                MalibuMetric(title: "Prompt Tokens", value: LocalServingStatsFormatter.compactCount(history.promptTokens))
                MalibuMetric(title: "Output Tokens", value: LocalServingStatsFormatter.compactCount(history.outputTokens))
                MalibuMetric(title: "Cached Tokens", value: LocalServingStatsFormatter.compactCount(history.cachedTokens))
            }

            if let rows = store.snapshot?.models, !rows.isEmpty {
                ShellPanel {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Requests").frame(width: 58, alignment: .trailing)
                            Text("Prompt").frame(width: 56, alignment: .trailing)
                            Text("Output").frame(width: 56, alignment: .trailing)
                            Text("Cached").frame(width: 56, alignment: .trailing)
                            Text("Total").frame(width: 56, alignment: .trailing)
                            Text("Tok/s").frame(width: 60, alignment: .trailing)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                        Divider()

                        ForEach(rows) { row in
                            HStack(spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(ShellSidebarPresentation.shortModelName(row.model))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(row.model)
                                    Button {
                                        copyModel(row.model)
                                    } label: {
                                        Image(systemName: copiedModelID == row.model ? "checkmark" : "doc.on.doc")
                                            .font(.caption2)
                                            .foregroundStyle(copiedModelID == row.model ? .green : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Copy model ID")
                                    .accessibilityLabel("Copy \(row.model)")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Text(LocalServingStatsFormatter.compactCount(row.requests)).frame(width: 58, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.promptTokens)).frame(width: 56, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.outputTokens)).frame(width: 56, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.cachedTokens)).frame(width: 56, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.totalTokens)).frame(width: 56, alignment: .trailing)
                                Text(LocalServingStatsFormatter.shortRate(row.outputTokPerSec)).frame(width: 60, alignment: .trailing)
                            }
                            .font(.caption.monospacedDigit())
                        }
                    }
                }
            }
        }
        .flatSection()
    }

    private var heatmapSection: some View {
        let trend = store.snapshot?.hourlyTrend ?? [Int64](repeating: 0, count: 24)
        let rows = store.snapshot?.heatmap ?? []
        let maxTrend = max(1, trend.max() ?? 1)
        let maxCell = max(1, rows.flatMap(\.hours).max() ?? 1)

        return ShellPanel("Token Usage by Day and Hour") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("00–23 hours · darker green means more tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let peak = trend.max(), peak > 0 {
                        Text("Peak hour: \(LocalServingStatsFormatter.integerWithCommas(peak))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                // 24-hour trend bars
                HStack(alignment: .bottom, spacing: 3) {
                    Spacer().frame(width: 78)
                    ForEach(0..<24, id: \.self) { hour in
                        let value = hour < trend.count ? trend[hour] : 0
                        let frac = Double(value) / Double(maxTrend)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(value > 0 ? Color.green.opacity(0.85) : Color.secondary.opacity(0.12))
                            .frame(maxWidth: .infinity)
                            .frame(height: max(3, CGFloat(frac) * 28))
                    }
                }
                .frame(height: 30, alignment: .bottom)

                // Hour axis ticks
                HStack(spacing: 3) {
                    Spacer().frame(width: 78)
                    ForEach(0..<24, id: \.self) { hour in
                        Text(hour % 3 == 0 ? String(format: "%02d", hour) : "")
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                ForEach(rows.prefix(7)) { row in
                    HStack(spacing: 3) {
                        Text(row.day)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .leading)
                        ForEach(0..<min(24, row.hours.count), id: \.self) { hour in
                            let val = row.hours[hour]
                            let intensity = val > 0 ? max(0.24, Double(val) / Double(maxCell)) : 0.0
                            RoundedRectangle(cornerRadius: 2)
                                .fill(val > 0 ? Color.green.opacity(intensity) : Color.secondary.opacity(0.12))
                                .frame(maxWidth: .infinity)
                                .frame(height: 12)
                                .help("\(row.day) \(String(format: "%02d:00", hour)): \(LocalServingStatsFormatter.integerWithCommas(val)) tokens")
                        }
                    }
                }
            }
        }
    }

    private func copyModel(_ model: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model, forType: .string)
        copiedModelID = model
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedModelID == model {
                copiedModelID = nil
            }
        }
    }
}

/// Observes the agent so the slots in use stay live.
private struct LoadedModelSection: View {
    @ObservedObject var agent: MalibuAgent
    let models: ModelManagementStore

    var body: some View {
        ShellPanel("Loaded model") {
            HStack(spacing: 12) {
                Text(ShellSidebarPresentation.footerModel(agent.snapshot))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ShellText.display(agent.snapshot.currentModelID ?? ""))
                Spacer()
                if let health = ShellSidebarPresentation.footerHealth(agent.snapshot, activity: agent.liveActivity) {
                    Text(health)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .help(SlotUse.help)
                }
            }
            ModelMemoryBar(models: models)
        }
    }
}

/// The loaded model's catalog size against this Mac's memory. The provider
/// does not report live memory use, so the figure is labelled approximate.
struct ModelMemoryBar: View {
    @ObservedObject var models: ModelManagementStore

    var body: some View {
        let total = Double(ModelsPresentation.hostMemoryGB)
        if let used = models.rows.first(where: { $0.category == .current })?.estimatedGB, total > 0 {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: min(used, total), total: total)
                Text("About \(used.formatted(.number.precision(.fractionLength(0)))) GB of \(ModelsPresentation.hostMemoryGB) GB memory")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
