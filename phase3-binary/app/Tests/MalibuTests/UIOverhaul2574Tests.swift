import XCTest
@testable import Malibu

@MainActor
final class UIOverhaul2574Tests: XCTestCase {
    // MARK: - #2593 Preserve last active tab on reopen

    func testNavigationPersistsAndRestoresLastSelectedSection() {
        var persisted: [MalibuSection] = []
        let nav = MalibuNavigation(persistSelection: { persisted.append($0) })
        XCTAssertEqual(nav.selection, .chat)

        nav.show(.automations)
        XCTAssertEqual(nav.selection, .automations)
        XCTAssertEqual(persisted.last, .automations)

        let restored = MalibuNavigation(persistedValue: persisted.last?.rawValue)
        XCTAssertEqual(restored.selection, .automations)
    }

    func testNavigationPreservesSelectionWhenReopenedWithoutExplicitSection() {
        let nav = MalibuNavigation()
        nav.show(.usage)
        // Simulates presentDashboard(section: nil): only updates when section != nil.
        let requestedSection: MalibuSection? = nil
        if let requestedSection {
            nav.show(requestedSection)
        }
        XCTAssertEqual(nav.selection, .usage)
    }

    // MARK: - #2589 Truthful startup / model-loading status

    func testServingStateWithoutLoadedModelNeverShowsGreenServingPillOrStaleHealth() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.currentModelID = nil
        snapshot.advertisedMaxConcurrency = 1
        snapshot.thermalState = .fair

        XCTAssertTrue(AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot))
        let status = AgentSnapshotPresenter.consolidatedStatus(snapshot)
        XCTAssertEqual(status.tone, .neutral)
        XCTAssertNotEqual(status.label, "Serving")
        XCTAssertEqual(status.label, "Loading model…")

        let pill = AgentSnapshotPresenter.statusPill(snapshot)
        XCTAssertEqual(pill.tone, .neutral)
        XCTAssertEqual(pill.label, "Loading model…")

        XCTAssertEqual(ShellSidebarPresentation.footerModel(snapshot), "Loading model…")
        XCTAssertNil(ShellSidebarPresentation.footerHealth(snapshot))
    }

    func testStartingStateShowsStartingProviderInFooterAndNeutralPill() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .starting
        snapshot.advertisedMaxConcurrency = 2
        snapshot.thermalState = .nominal

        XCTAssertTrue(AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot))
        XCTAssertEqual(ShellSidebarPresentation.footerModel(snapshot), "Starting provider…")
        XCTAssertNil(ShellSidebarPresentation.footerHealth(snapshot))
    }

    func testServingStateWithLoadedModelShowsGreenServingAndHealth() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.currentModelID = "mlx-community/Qwen3-32B-4bit"
        snapshot.advertisedMaxConcurrency = 4
        snapshot.thermalState = .nominal

        XCTAssertFalse(AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot))
        let pill = AgentSnapshotPresenter.statusPill(snapshot)
        XCTAssertEqual(pill.tone, .positive)
        XCTAssertEqual(pill.label, "Serving")
        XCTAssertEqual(ShellSidebarPresentation.footerModel(snapshot), "Qwen3-32B-4bit")
        XCTAssertEqual(ShellSidebarPresentation.footerHealth(snapshot), "4 slots · cool")
    }

    // MARK: - #2574 Sidebar groups & Command Palette coverage

    func testSidebarGroupsPartitionPrimarySectionsInSpecOrder() {
        let grouped = MalibuSection.workspace + MalibuSection.engineAndNetwork
        XCTAssertEqual(grouped, MalibuSection.primary)
        XCTAssertTrue(MalibuSection.apps.searchKeywords.contains("local api"))
        XCTAssertTrue(MalibuSection.automations.searchKeywords.contains("legion"))
    }

    func testARestartingProviderIsNotServingUntilItsModelLoads() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.currentModelID = "mlx-community/Qwen3-32B-4bit"
        snapshot.currentModelLoaded = false
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Loading model…")
        XCTAssertEqual(ShellSidebarPresentation.footerModel(snapshot), "Loading Qwen3-32B-4bit…")
        snapshot.providerSoftwareRepairInProgress = true
        XCTAssertNotEqual(AgentSnapshotPresenter.statusPill(snapshot).tone, .positive)
    }

    func testFooterNamesTheConfiguredModelOnlyWhileLoading() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .starting
        XCTAssertEqual(ShellSidebarPresentation.footerModel(snapshot, configuredModel: "org/Qwen3-8B"), "Loading Qwen3-8B…")
        snapshot.state = .paused
        XCTAssertFalse(ShellSidebarPresentation.footerModel(snapshot, configuredModel: "org/Qwen3-8B").contains("Qwen3-8B"))
    }

    func testCommandPaletteFindsScreensModelsSwarmsAndSettings() {
        let navigation = MalibuNavigation(persistedValue: nil, persistSelection: { _ in })
        let swarm = SwarmDefinition(name: "Night audit")
        let items = CommandPalette.items(
            navigation: navigation, models: [], canSwitchModel: false, chatModels: ["org/big-model"],
            swarms: [swarm], newChat: {}, chatWith: { _ in }, switchTo: { _ in }
        )
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        XCTAssertEqual(CommandPalette.matches(items, query: "usa").first?.id, "screen.usage")
        XCTAssertTrue(CommandPalette.matches(items, query: "nothing like this").isEmpty)

        CommandPalette.matches(items, query: "night").first?.run()
        XCTAssertEqual(navigation.selection, .automations)
        XCTAssertEqual(navigation.automationsTab, .swarms)
        XCTAssertEqual(navigation.swarmID, swarm.id)
        CommandPalette.matches(items, query: "wallet").first { $0.kind == "Settings" }?.run()
        XCTAssertEqual(navigation.selection, .settings)
        XCTAssertEqual(navigation.settingsTab, .providerAndPayout)
        XCTAssertEqual(CommandPalette.matches(items, query: "big-model").first?.title, "Chat with big-model")
    }

    func testSwarmInspectorOffersOnlyTabsTheRunCanFill() {
        XCTAssertEqual(SwarmInspectorTab.available(for: .flow, council: false), [.board, .output, .synthesis])
        XCTAssertEqual(SwarmInspectorTab.available(for: .panel, council: true), [.board, .output, .council])
        XCTAssertEqual(SwarmInspectorTab.available(for: .legion, council: false), [.board, .output, .results])
        XCTAssertEqual(SwarmInspectorTab.available(for: .team, council: false), [.board, .output, .synthesis])
    }
}
