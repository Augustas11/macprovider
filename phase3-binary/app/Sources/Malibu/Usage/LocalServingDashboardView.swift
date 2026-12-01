import AppKit
import SwiftUI

/// oMLX-inspired local serving stats, speed averages, per-model breakdown,
/// day-by-hour token heatmap, and active model footer.
/// Polished under Impeccable Operate mode + Craft Floor + better-ui.
struct LocalServingDashboardView: View {
    @ObservedObject var store: LocalServingStatsStore
    let agent: MalibuAgent?
    @State private var copiedModelID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            servingStatsSection
            averageSpeedSection
            usageHistorySection
            heatmapSection
            if let agent {
                activeModelSection(agent.snapshot)
            }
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

    private var servingStatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text("Serving Stats")
                    .font(.title2.weight(.semibold))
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
            HStack(spacing: 10) {
                Picker("Range", selection: $store.statsRange) {
                    ForEach(LocalServingStatsStore.StatsRange.allCases) { range in
                        Text(range.rawValue).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 164)

                Button {
                    Task { await store.clearSession() }
                } label: {
                    Label("Clear Session", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((store.snapshot?.session.requests ?? 0) == 0 || store.isLoading)
                .help("Reset current session counters (keeps persisted 400-day history)")

                Spacer()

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

            if store.isLoading && store.snapshot == nil {
                HStack(spacing: 12) {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.10))
                            .frame(maxWidth: .infinity)
                            .frame(height: 68)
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
                let totals = store.activeTotals
                HStack(spacing: 12) {
                    kpiCard(title: "Requests", value: LocalServingStatsFormatter.integerWithCommas(totals.requests))
                    kpiCard(title: "Total Prefill Tokens", value: LocalServingStatsFormatter.compactCount(totals.promptTokens))
                    kpiCard(title: "Cached Tokens", value: LocalServingStatsFormatter.compactCount(totals.cachedTokens))
                    kpiCard(
                        title: "Cache Efficiency",
                        value: LocalServingStatsFormatter.percent(totals.cacheEfficiencyPct),
                        accent: totals.cacheEfficiencyPct >= 80 ? .green : nil
                    )
                }

                if totals.requests == 0 {
                    ShellPanel {
                        Text("No local requests recorded yet. Start a message in Chat or connect Claude Code / Codex in Terminal → Other apps to measure live prefill and decode speeds.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var averageSpeedSection: some View {
        let totals = store.activeTotals
        return ShellPanel("Average Speed") {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Prompt Processing (excl. cached)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(LocalServingStatsFormatter.tokPerSec(totals.avgPrefillTokPerSec))
                        .font(.title3.weight(.semibold).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().frame(height: 36)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Token Generation")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(LocalServingStatsFormatter.tokPerSec(totals.avgDecodeTokPerSec))
                        .font(.title3.weight(.semibold).monospacedDigit())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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
                kpiCard(title: "Requests", value: LocalServingStatsFormatter.compactCount(history.requests))
                kpiCard(title: "Total Tokens", value: LocalServingStatsFormatter.compactCount(history.totalTokens))
                kpiCard(title: "Prompt Tokens", value: LocalServingStatsFormatter.compactCount(history.promptTokens))
                kpiCard(title: "Output Tokens", value: LocalServingStatsFormatter.compactCount(history.outputTokens))
                kpiCard(title: "Cached Tokens", value: LocalServingStatsFormatter.compactCount(history.cachedTokens))
            }

            if let rows = store.snapshot?.models, !rows.isEmpty {
                ShellPanel {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Requests").frame(width: 68, alignment: .trailing)
                            Text("Prompt").frame(width: 72, alignment: .trailing)
                            Text("Output").frame(width: 72, alignment: .trailing)
                            Text("Cached").frame(width: 72, alignment: .trailing)
                            Text("Total").frame(width: 72, alignment: .trailing)
                            Text("Output tok/s").frame(width: 74, alignment: .trailing)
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

                                Text(LocalServingStatsFormatter.compactCount(row.requests)).frame(width: 68, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.promptTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.outputTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.cachedTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.totalTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.shortRate(row.outputTokPerSec)).frame(width: 74, alignment: .trailing)
                            }
                            .font(.caption.monospacedDigit())
                        }
                    }
                }
            }
        }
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

    private func activeModelSection(_ snapshot: AgentSnapshot) -> some View {
        let model = snapshot.currentModelID ?? "No model loaded"
        let loaded = snapshot.currentModelLoaded == true
        let totalRAMGB = Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)
        let health = ShellSidebarPresentation.footerHealth(snapshot)

        return ShellPanel("Active Model") {
            HStack(spacing: 12) {
                Circle()
                    .fill(loaded ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(ShellSidebarPresentation.shortModelName(model))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model)
                Spacer()
                if let health {
                    Text(health)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(String(format: "%.0f GB unified RAM", totalRAMGB))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func kpiCard(title: String, value: String, accent: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(accent ?? .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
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
