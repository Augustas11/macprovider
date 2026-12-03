import SwiftUI

/// The menu-bar popover: what this Mac is doing, and the few things worth
/// doing without opening the window (#2574).
struct MenuBarGlance: View {
    @ObservedObject var agent: MalibuAgent
    @StateObject private var stats = LocalServingStatsStore()
    let onAction: (MenuBarController.Action) -> Void

    private var snapshot: AgentSnapshot { agent.snapshot }
    private var isLocalOnly: Bool { ProviderConfig.readLocalOnly() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Malibu").font(.headline)
                Spacer()
                StatusPillView(pill: AgentSnapshotPresenter.statusPill(snapshot))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(ShellSidebarPresentation.footerModel(snapshot))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ModelMemoryBar(rows: ModelManagementStore.shared.rows)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("Now").foregroundStyle(.secondary)
                    Text(EarnLivePresentation.strip(snapshot, activity: agent.liveActivity).headline)
                }
                if let rate = stats.snapshot?.session.avgDecodeTokPerSec {
                    GridRow {
                        Text("Decode").foregroundStyle(.secondary)
                        Text(LocalServingStatsFormatter.tokPerSec(rate) + " average").monospacedDigit()
                    }
                }
            }
            .font(.callout)
            Divider()
            HStack {
                Button("Quick Chat") { onAction(.quickChat) }
                    .keyboardShortcut(.defaultAction)
                Button("Open Malibu") { onAction(.openDashboard) }
                Spacer()
                if !isLocalOnly {
                    if snapshot.state == .paused {
                        Button("Resume") { onAction(.resume) }
                    } else if snapshot.state == .serving {
                        Button("Pause") { onAction(.pause) }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .task { await stats.refresh() }
        .task { await agent.runLiveActivityPolling() }
        .accessibilityIdentifier("malibu.menubar.glance")
    }
}
