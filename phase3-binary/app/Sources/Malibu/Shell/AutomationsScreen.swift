import SwiftUI

/// Consolidated automation hub (Agents | Tasks | Swarms) replacing three separate
/// top-level sidebar items (#2672).
@MainActor
struct AutomationsScreen: View {
    @Binding var tab: MalibuNavigation.AutomationsTab
    @Binding var swarmSelection: UUID?
    private let runtime = AgentTaskRuntime.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text("Automations")
                        .font(.title2.weight(.semibold))
                    Spacer(minLength: 12)
                    automationsTabsPicker
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Automations")
                        .font(.title2.weight(.semibold))
                    automationsTabsPicker
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            switch tab {
            case .agents:
                AgentsScreen(store: runtime.agents)
            case .tasks:
                TasksScreen(
                    store: runtime.tasks,
                    scheduler: runtime.scheduler,
                    agents: runtime.agents,
                    swarms: runtime.swarms
                )
            case .swarms:
                SwarmsScreen(
                    store: runtime.swarms,
                    runner: runtime.swarmRunner,
                    agents: runtime.agents,
                    selection: $swarmSelection
                )
            }
        }
        .accessibilityIdentifier("malibu.automations.screen")
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var automationsTabsPicker: some View {
        MalibuSegmentedPicker("Automations view", selection: $tab) {
            ForEach(MalibuNavigation.AutomationsTab.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .accessibilityIdentifier("malibu.automations.tabs")
    }
}
