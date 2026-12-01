import SwiftUI

/// oMLX-inspired local serving stats, speed averages, per-model breakdown,
/// day-by-hour token heatmap, and active model memory footer.
struct LocalServingDashboardView: View {
    @ObservedObject var store: LocalServingStatsStore
    let agent: MalibuAgent?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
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
        }
        .accessibilityIdentifier("malibu.local-serving-dashboard")
    }

    private var servingStatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DASHBOARD")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Serving Stats")
                        .font(.title3.weight(.semibold))
                }
                Spacer()
                Picker("Range", selection: $store.statsRange) {
                    ForEach(LocalServingStatsStore.StatsRange.allCases) { range in
                        Text(range.rawValue).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                Button("Clear") {
                    Task { await store.clearSession() }
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Picker("Scope", selection: $store.scopeFilter) {
                    ForEach(LocalServingStatsStore.ScopeFilter.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .labelsHidden()
                .frame(width: 130)

                Picker("Model", selection: $store.selectedModel) {
                    Text("All Models").tag("")
                    ForEach(store.snapshot?.availableModels ?? [], id: \.self) { model in
                        Text(ShellSidebarPresentation.shortModelName(model)).tag(model)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
            }

            if let error = store.errorMessage, store.snapshot == nil {
                ShellPanel {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            let totals = store.activeTotals
            HStack(spacing: 12) {
                kpiCard(title: "Requests", value: LocalServingStatsFormatter.integerWithCommas(totals.requests))
                kpiCard(title: "Total Prefill Tokens", value: LocalServingStatsFormatter.compactCount(totals.promptTokens))
                kpiCard(title: "Cached Tokens", value: LocalServingStatsFormatter.compactCount(totals.cachedTokens))
                kpiCard(title: "Cache Efficiency", value: LocalServingStatsFormatter.percent(totals.cacheEfficiencyPct))
            }
        }
    }

    private var averageSpeedSection: some View {
        let totals = store.activeTotals
        return ShellPanel("AVERAGE SPEED") {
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
                    Text("Local aggregates · server local time · \(retention)-day retention")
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
                .frame(width: 110)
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
                            Text("tok/s").frame(width: 58, alignment: .trailing)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                        Divider()

                        ForEach(rows) { row in
                            HStack {
                                Text(ShellSidebarPresentation.shortModelName(row.model))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(row.model)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(LocalServingStatsFormatter.compactCount(row.requests)).frame(width: 68, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.promptTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.outputTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.cachedTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.compactCount(row.totalTokens)).frame(width: 72, alignment: .trailing)
                                Text(LocalServingStatsFormatter.shortRate(row.outputTokPerSec)).frame(width: 58, alignment: .trailing)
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
                    Text("00–23 hours · more vivid green means more tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let peak = trend.max(), peak > 0 {
                        Text(LocalServingStatsFormatter.integerWithCommas(peak))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                // Hourly trend bar chart
                HStack(alignment: .bottom, spacing: 3) {
                    Spacer().frame(width: 78)
                    ForEach(0..<24, id: \.self) { hour in
                        let frac = Double(trend[hour]) / Double(maxTrend)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(trend[hour] > 0 ? Color.green.opacity(0.85) : Color.secondary.opacity(0.12))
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

                // Day x Hour heatmap rows (up to 7 most recent days)
                ForEach(rows.prefix(7)) { row in
                    HStack(spacing: 3) {
                        Text(row.day)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .leading)
                        ForEach(0..<min(24, row.hours.count), id: \.self) { hour in
                            let val = row.hours[hour]
                            let intensity = val > 0 ? max(0.22, Double(val) / Double(maxCell)) : 0.0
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

        return ShellPanel("ACTIVE MODELS") {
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

    private func kpiCard(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
