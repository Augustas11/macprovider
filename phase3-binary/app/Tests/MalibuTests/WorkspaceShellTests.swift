import XCTest
@testable import Malibu

/// #2574 and #2646: slots in use, live speed, Keep loaded, quick ask and the
/// project folder.
@MainActor
final class WorkspaceShellTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Slots

    private func activity(_ running: Int) -> EarnLiveActivity {
        var activity = EarnLiveActivity()
        activity.observe(requestsInFlight: running, requestsTotal: 1, outputTokensAllTime: 1, model: "org/main", now: now)
        return activity
    }

    private func engine(_ models: [ProviderEngineStatus.LoadedModel]) throws -> ProviderEngineStatus {
        let entries = models.map { model -> [String: Any] in
            var entry: [String: Any] = ["model_id": model.modelID, "state": model.state, "primary": model.primary, "pinned": model.primary]
            entry["slots_total"] = model.slotsTotal
            entry["slots_free"] = model.slotsFree
            return entry
        }
        return try XCTUnwrap(ProviderEngineStatus.decode(status: ["warm_models": entries]))
    }

    private func loaded(_ id: String, primary: Bool = false, state: String = "warm", total: Int = 8, free: Int = 8) -> ProviderEngineStatus.LoadedModel {
        .init(modelID: id, state: state, primary: primary, slotsTotal: total, slotsFree: free, maxContextTokens: nil)
    }

    func testSlotsReadTheSameEverywhereAndNeverExceedTheTotal() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "org/main"
        snapshot.currentModelLoaded = true
        snapshot.networkState = "buyer_serving"
        snapshot.advertisedMaxConcurrency = 8

        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(1)), "1 of 8 slots in use")
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(0)), "0 of 8 slots in use")
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(11)), "8 of 8 slots in use", "queued requests are not slots")
        XCTAssertEqual(AgentSnapshotPresenter.macHealthLine(snapshot, activity: activity(1)), "1 of 8 slots in use")
        XCTAssertEqual(ShellSidebarPresentation.footerHealth(snapshot, activity: activity(1)), "1 of 8 slots in use")
        XCTAssertTrue(AgentSnapshotPresenter.advertisedCapacityLine(snapshot, activity: activity(1)).hasPrefix("1 of 8 slots in use · "))

        var unreachable = activity(3)
        unreachable.markUnreachable()
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: unreachable), "8 slots")
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: nil), "8 slots")
        snapshot.advertisedMaxConcurrency = nil
        XCTAssertNil(SlotUse.servedModelLine(snapshot, activity: activity(1)))
        XCTAssertEqual(SlotUse.line(total: 1, inUse: 1), "1 of 1 slot in use")
    }

    func testSeveralLoadedModelsKeepTheirOwnSlots() throws {
        var snapshot = AgentSnapshot.empty
        snapshot.advertisedMaxConcurrency = 8
        let second = loaded("org/second", total: 2, free: 0)
        snapshot.providerEngine = try engine([loaded("org/main", primary: true, free: 7), second])
        let models = try XCTUnwrap(snapshot.providerEngine?.loadedModels)
        func secondLine(_ running: Int) -> String? {
            SlotUse.loadedModelLine(second, among: models, activity: activity(running))
        }
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(3)), "1 of 8 slots in use")
        XCTAssertEqual(secondLine(3), "2 of 2 slots in use")

        // The slots are older than the running count, or a request waits in
        // the queue: no model gets the credit.
        for running in [0, 1, 2, 4] {
            XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(running)), "8 slots")
            XCTAssertEqual(secondLine(running), "2 slots")
        }

        // A held model reports no free slots without running anything.
        snapshot.providerEngine = try engine([loaded("org/main", primary: true, free: 0), second])
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(3)), "8 slots")

        snapshot.providerEngine = try engine([loaded("org/main", primary: true), loaded("org/second", total: 2, free: 2)])
        XCTAssertEqual(SlotUse.servedModelLine(snapshot, activity: activity(0)), "0 of 8 slots in use")
    }

    // MARK: Live speed

    func testLiveSpeedNeedsTwoReadsOfOneProviderRun() {
        var speed = LiveDecodeSpeed()
        speed.observe(tokens: 100, serviceInstanceID: "a", at: now)
        XCTAssertNil(speed.tokensPerSecond)
        XCTAssertEqual(speed.line(average: 20), "20.0 tok/s average")
        speed.observe(tokens: 200, serviceInstanceID: "a", at: now.addingTimeInterval(2))
        XCTAssertEqual(speed.line(average: 20), "50.0 tok/s now")
        speed.observe(tokens: 200, serviceInstanceID: "a", at: now.addingTimeInterval(4))
        XCTAssertNil(speed.line(average: nil), "nothing is being generated")
        speed.observe(tokens: 900, serviceInstanceID: "b", at: now.addingTimeInterval(6))
        XCTAssertNil(speed.tokensPerSecond, "a restarted provider starts over")
        speed.observe(tokens: nil, serviceInstanceID: "b", at: now.addingTimeInterval(8))
        speed.observe(tokens: 950, serviceInstanceID: "b", at: now.addingTimeInterval(10))
        XCTAssertNil(speed.tokensPerSecond, "a missed read starts over")
    }

    func testStatusReadsTheProgressCounterOnlyWhenAdvertised() throws {
        func tokens(_ capability: String) throws -> Int64? {
            let json = #"{"local_status_contract":{"version":1,"minimum_reader_version":1,"capabilities":["\#(capability)"]},"model_liveness":{"token":42}}"#
            return try XCTUnwrap(InstalledProviderMonitor.decodeStatus(Data(json.utf8))).modelProgressTokens
        }
        XCTAssertEqual(try tokens("model_liveness_token_v1"), 42)
        XCTAssertNil(try tokens("model_status_v1"))
    }

    // MARK: Keep loaded

    func testKeepLoadedSwitchFollowsTheSavedSetAndTheProvider() throws {
        let row = try ShellScreensTests.row(key: "org/Second")
        let running = try engine([loaded("org/main", primary: true)])
        func control(_ row: MalibuModelRow, engine: ProviderEngineStatus?, saved: Set<String> = [], working: String? = nil) -> ModelsPresentation.KeepLoadedSwitch? {
            ModelsPresentation.keepLoadedSwitch(row, engine: engine, saved: saved, working: working)
        }

        let off = try XCTUnwrap(control(row, engine: running))
        XCTAssertEqual(off.modelID, "org/Second")
        XCTAssertFalse(off.isOn)
        XCTAssertTrue(off.isEnabled)
        XCTAssertFalse(off.isNotLoadedNow)
        let missing = try XCTUnwrap(control(row, engine: running, saved: ["org/second"]))
        XCTAssertTrue(missing.isOn)
        XCTAssertTrue(missing.isNotLoadedNow, "saved, but unloaded or never loaded at start")
        XCTAssertTrue(missing.isEnabled)
        XCTAssertEqual(control(row, engine: running, saved: ["org/second"], working: "org/second")?.isNotLoadedNow, false)
        XCTAssertEqual(control(row, engine: nil, saved: ["org/second"])?.isNotLoadedNow, false, "unknown while the provider is off")
        let both = try engine([loaded("org/main", primary: true), loaded("org/second")])
        XCTAssertEqual(control(row, engine: both, saved: ["org/second"])?.isNotLoadedNow, false)
        XCTAssertEqual(control(row, engine: nil, saved: ["org/second"])?.isEnabled, false)

        let working = try XCTUnwrap(control(row, engine: running, working: "org/second"))
        XCTAssertTrue(working.isWorking)
        XCTAssertFalse(working.isEnabled)
        XCTAssertEqual(control(row, engine: running, working: "org/other")?.isWorking, false)
        XCTAssertEqual(control(row, engine: running, working: "org/other")?.isEnabled, false)

        let loading = try engine([loaded("org/main", primary: true), loaded("org/second", state: "loading")])
        XCTAssertEqual(control(row, engine: loading)?.isEnabled, false)

        let served = try XCTUnwrap(control(ShellScreensTests.row(key: "org/main", isCurrent: true), engine: running))
        XCTAssertTrue(served.isOn)
        XCTAssertFalse(served.isEnabled)
        XCTAssertEqual(control(try ShellScreensTests.row(key: "org/big", fit: "does_not_fit"), engine: running)?.isEnabled, false)
        XCTAssertNil(control(try ShellScreensTests.row(key: "org/absent", weightsLocal: false), engine: running))
        XCTAssertNil(control(try ShellScreensTests.row(key: "ollama:llama3.2:3b"), engine: running), "another runtime's model")
        XCTAssertNil(control(try ShellScreensTests.row(key: "lmstudio:google/gemma-3-12b"), engine: running), "another runtime's model with an owner")
    }

    // MARK: Quick ask

    func testQuickAskStatusNamesTheLocalModelOrTheProblem() {
        XCTAssertEqual(QuickAskPresentation.status(model: "org/Qwen3-8B-4bit", notice: nil), "Qwen3-8B-4bit on this Mac · not saved")
        XCTAssertEqual(QuickAskPresentation.status(model: "org/m", notice: "Stopped."), "Stopped.")
        XCTAssertFalse(QuickAskPresentation.status(model: nil, notice: nil).isEmpty)
    }

    // MARK: Project

    func testProjectPersistsAndOwnsNewTerminalTabsAndAnEmptyAgentChat() throws {
        let suite = "WorkspaceShellTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(suite, isDirectory: true)
        let alpha = root.appendingPathComponent("alpha", isDirectory: true)
        let beta = root.appendingPathComponent("beta", isDirectory: true)
        for folder in [alpha, beta] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let projects = ProjectFolderStore(defaults: defaults)
        XCTAssertNil(projects.activeFolder)
        projects.select(alpha)
        projects.select(beta)
        projects.select(alpha)
        let reloaded = ProjectFolderStore(defaults: defaults)
        XCTAssertEqual(reloaded.activeFolder?.path, alpha.path)
        XCTAssertEqual(reloaded.recents.map(\.path), [alpha.path, beta.path])

        let tabs = TerminalTabs(projectFolder: { reloaded.activeFolder })
        XCTAssertEqual(tabs.add(.shell)?.workingDirectory.path, alpha.path)

        let chat = ChatStore()
        chat.useProjectFolder(reloaded.activeFolder)
        XCTAssertNil(chat.folderName, "a plain chat has no folder")
        chat.agentMode = true
        chat.setWebSearch(true)
        chat.useProjectFolder(reloaded.activeFolder)
        XCTAssertEqual(chat.folderName?.contains("alpha"), true)
        XCTAssertTrue(chat.webSearch, "taking the project does not switch web search off")
        chat.useProjectFolder(beta)
        XCTAssertEqual(chat.folderName?.contains("beta"), true, "an empty chat follows the project")
        chat.useProjectFolder(nil)
        XCTAssertNil(chat.folderName, "no project leaves no folder behind")
        chat.selectFolder(alpha)
        chat.useProjectFolder(beta)
        chat.useProjectFolder(nil)
        XCTAssertEqual(chat.folderName?.contains("alpha"), true, "a folder chosen by hand stays")

        try FileManager.default.removeItem(at: alpha)
        XCTAssertNil(reloaded.activeFolder, "a missing folder is no project")
        XCTAssertTrue(reloaded.isSelectedMissing)
        XCTAssertEqual(ProjectPresentation.switcherTitle(reloaded.selected, isMissing: true), "alpha (missing)")
        XCTAssertTrue(ProjectPresentation.switcherHelp(reloaded.selected, isMissing: true).hasPrefix("This folder is missing"))
        XCTAssertEqual(tabs.add(.shell)?.workingDirectory, FileManager.default.homeDirectoryForCurrentUser)
        reloaded.select(nil)
        XCTAssertFalse(reloaded.isSelectedMissing)
        XCTAssertNil(ProjectFolderStore(defaults: defaults).selected)
    }

    func testProjectMenuTellsApartFoldersWithOneName() {
        let one = URL(fileURLWithPath: "/work/one/app"), two = URL(fileURLWithPath: "/work/two/app")
        XCTAssertEqual(ProjectPresentation.menuTitle(one, among: [one]), "app")
        XCTAssertEqual(ProjectPresentation.menuTitle(two, among: [one, two]), "app — two")
        XCTAssertEqual(ProjectPresentation.title(nil), "No project")
    }
}
