import SwiftUI

/// The menu-bar popover: what this Mac is doing, and the few things worth
/// doing without opening the window (#2574).
struct MenuBarGlance: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject private var models = ModelManagementStore.shared
    @StateObject private var stats = LocalServingStatsStore()
    let onAction: (MenuBarController.Action) -> Void

    private var snapshot: AgentSnapshot { agent.snapshot }
    private var isLocalOnly: Bool { ProviderConfig.readLocalOnly() }
    private var pill: AgentSnapshotPresenter.StatusPill {
        guard isLocalOnly else { return AgentSnapshotPresenter.statusPill(snapshot) }
        return AgentSnapshotPresenter.StatusPill(
            label: MenuBarPresentation.localOnlyStatus(snapshot),
            tone: snapshot.state == .serving ? .positive : .neutral
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Malibu").font(.headline)
                Spacer()
                StatusPillView(pill: pill)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(ShellSidebarPresentation.footerModel(snapshot))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ModelMemoryBar(models: models)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                if !isLocalOnly {
                    GridRow {
                        Text("Now").foregroundStyle(.secondary)
                        Text(EarnLivePresentation.strip(snapshot, activity: agent.liveActivity).headline)
                    }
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
                    switch ProviderScreenPresentation.pauseAction(snapshot) {
                    case .pause: Button("Pause…") { onAction(.pause) }
                    case .resume: Button("Resume") { onAction(.resume) }
                    case .none: EmptyView()
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .task { await stats.refresh() }
        // The main window may not have loaded the model list yet.
        .task {
            guard models.rows.isEmpty else { return }
            await models.refresh(
                currentModelID: snapshot.currentModelID,
                peer: MalibuModelPeerEvidence(snapshot: snapshot),
                background: true
            )
        }
        .task { await agent.runLiveActivityPolling() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("malibu.menubar.glance")
    }
}
