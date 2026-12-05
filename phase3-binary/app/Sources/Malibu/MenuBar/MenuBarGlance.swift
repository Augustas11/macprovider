import SwiftUI

/// The menu-bar popover: what this Mac is doing, and the few things worth
/// doing without opening the window (#2574).
struct MenuBarGlance: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject private var models = ModelManagementStore.shared
    @StateObject private var stats = LocalServingStatsStore()
    @State private var liveSpeed = LiveDecodeSpeed()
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
                if let engine = snapshot.engineRuntime {
                    GridRow {
                        Text("Engine").foregroundStyle(.secondary)
                        Text(ProviderScreenPresentation.engineSummaryLine(engine))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                if let speed = liveSpeed.line(average: stats.snapshot?.session.avgDecodeTokPerSec) {
                    GridRow {
                        Text("Decode").foregroundStyle(.secondary)
                        Text(speed)
                            .monospacedDigit()
                            .help("Now: every request on this Mac together. Average: one request.")
                            .accessibilityIdentifier("malibu.menubar.decode")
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
        // The main window may not have loaded the current model list.
        .task {
            await models.refresh(
                currentModelID: snapshot.currentModelID,
                peer: MalibuModelPeerEvidence(snapshot: snapshot),
                background: true
            )
        }
        .task { await agent.runLiveActivityPolling() }
        .task { await pollLiveSpeed() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("malibu.menubar.glance")
    }

    /// Runs only while the popover is open.
    private func pollLiveSpeed() async {
        while !Task.isCancelled {
            var status: InstalledProviderMonitor.StatusSnapshot?
            if let port = ProviderConfig.readDirectInferencePort() {
                status = await InstalledProviderMonitor.fetchStatus(port: port, timeout: 2)
            }
            guard !Task.isCancelled else { return }
            liveSpeed.observe(tokens: status?.modelProgressTokens, serviceInstanceID: status?.serviceInstanceID, at: Date())
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }
}
