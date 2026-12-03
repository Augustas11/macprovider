import XCTest
@testable import Malibu

@MainActor
final class UIOverhaul2574Tests: XCTestCase {
    // MARK: - #2593 Preserve last active tab on reopen

    func testNavigationPersistsAndRestoresLastSelectedSection() {
        var persisted: [MalibuSection] = []
        let nav = MalibuNavigation(persistSelection: { persisted.append($0) })
        XCTAssertEqual(nav.selection, .chat)

        nav.show(.swarms)
        XCTAssertEqual(nav.selection, .swarms)
        XCTAssertEqual(persisted.last, .swarms)

        let restored = MalibuNavigation(persistedValue: persisted.last?.rawValue)
        XCTAssertEqual(restored.selection, .swarms)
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
        let grouped = MalibuSection.workspace + MalibuSection.automation + MalibuSection.engineAndNetwork
        XCTAssertEqual(grouped, MalibuSection.primary)
        XCTAssertTrue(MalibuSection.settings.searchKeywords.contains("local api"))
        XCTAssertTrue(MalibuSection.swarms.searchKeywords.contains("legion"))
    }
}
