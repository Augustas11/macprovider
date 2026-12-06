import AppKit
import SwiftUI
import XCTest
@testable import Malibu

/// Draws every screen at its minimum and desktop width in light and dark.
/// Runs only with MALIBU_SCREENS_DIR and a throwaway home folder, so it never
/// reads this Mac's chats, keys or provider:
///   TEST_RUNNER_MALIBU_SCREENS_DIR=<dir> TEST_RUNNER_CFFIXED_USER_HOME=<dir> xcodebuild test …
@MainActor
final class ScreenGalleryTests: XCTestCase {
    func testDrawsEveryScreen() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["MALIBU_SCREENS_DIR"] else { throw XCTSkip("set MALIBU_SCREENS_DIR") }
        let home = try XCTUnwrap(environment["CFFIXED_USER_HOME"])
        let actual = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        XCTAssertEqual(actual, URL(fileURLWithPath: home).resolvingSymlinksInPath().path, "needs a throwaway home folder")
        guard actual == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else { return }
        let output = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        var snapshot = DashboardWindowE2ETests.readyUSDCWithoutMALIBU()
        snapshot.localProviderID = nil
        snapshot.currentModelID = "qwen3.6-35b-a3b"
        snapshot.currentModelLoaded = true
        let agent = MalibuAgent(initialSnapshot: snapshot)
        let rows = [
            ShellScreensTests.rowJSON(key: "qwen3.6-35b-a3b", isCurrent: true, estimatedGB: 20.4, completion: 0.52, demandRank: 2),
            ShellScreensTests.rowJSON(key: "llama-3.2-3b-instruct", weightsLocal: true, estimatedGB: 1.8, completion: 0.08, demandRank: 9, switchable: true),
            ShellScreensTests.catalogOnlyRowJSON(key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000, completion: 0.36, demandRank: 3),
        ]
        let models = ModelManagementStore(
            cli: ProjectionCLI(stdout: ModelScreensHostedTests.projection(rows: rows)),
            makeBrowseCLI: { ProjectionCLI(stdout: "") },
            paths: ModelScreensHostedTests.paths(),
            defaults: UserDefaults(suiteName: "ScreenGallery-\(UUID().uuidString)")!
        )
        await models.refresh(currentModelID: snapshot.currentModelID, peer: ModelScreensHostedTests.peer())

        let history = ChatHistoryStore()
        let chat = SavedChat(id: UUID(), title: "Rename a helper", model: "qwen3.6-35b-a3b", createdAt: Date(), updatedAt: Date(), turns: [
            SavedChatTurn(prompt: "Where is the port read, and is it checked?",
                          answer: "`readHTTPPort()` reads it from the config file. It returns nothing when the value is out of range:\n\n```swift\nguard (1...65535).contains(port) else { return nil }\n```",
                          complete: true, tools: ["search_files readHTTPPort", "read_file ProviderConfig.swift"], completionTokens: 212, tokensPerSecond: 61.4),
        ])
        try history.save(chat)
        let chatStore = ChatStore(historyStore: history, buyerKey: { throw ConnectedAppsError.credential })
        chatStore.openConversation(chat.id)

        let runtime = AgentTaskRuntime.shared
        var writer = AgentDefinition(); writer.name = "Writer"
        try runtime.agents.save(writer)
        let flow = SwarmStarterTemplate.researchDraftReview.makeDefinition(defaultAgentID: writer.id)
        try runtime.swarms.save(flow)

        let configDir = URL(fileURLWithPath: actual, isDirectory: true)
            .appendingPathComponent(".config/macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let usageDBURL = configDir.appendingPathComponent("usage.sqlite")
        if let writer = try? LocalUsageStore(path: usageDBURL.path) {
            writer.record(model: "qwen3.6-35b-a3b", scope: .local, promptTokens: 2_400, cachedTokens: 1_900, outputTokens: 420, prefillMS: 120, decodeMS: 6_200)
            writer.record(model: "llama-3.2-3b-instruct", scope: .local, promptTokens: 800, cachedTokens: 600, outputTokens: 150, prefillMS: 40, decodeMS: 1_100)
        }

        let stores = ShellStores(
            models: models,
            chat: chatStore,
            usage: BuyerUsageStore(hasKey: { false }, readKey: { throw ConnectedAppsError.credential })
        )
        let navigation = MalibuNavigation(persistedValue: nil, persistSelection: { _ in })
        let window = DashboardWindow.make(agent: agent, navigation: navigation, stores: stores,
                                          onExportDiagnostics: {}, onResetProvider: {})
        defer { window.close() }
        window.orderFrontRegardless()

        for (scheme, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: name)
            for width in [820, 1280] {
                window.setContentSize(NSSize(width: width, height: width == 820 ? 620 : 800))
                for section in MalibuSection.allCases {
                    navigation.show(section)
                    if section == .automations {
                        navigation.automationsTab = .swarms
                        navigation.swarmID = nil
                    }
                    if section == .settings {
                        navigation.settingsTab = .general
                    }
                    if section == .chat {
                        await settle(0.4)
                        chatStore.openConversation(chat.id)
                    }
                    try await draw(window, to: output.appendingPathComponent("\(section.rawValue)-\(width)-\(scheme).png"))
                }
                navigation.show(.automations)
                navigation.automationsTab = .agents
                try await draw(window, to: output.appendingPathComponent("automations-agents-\(width)-\(scheme).png"))
                navigation.automationsTab = .tasks
                try await draw(window, to: output.appendingPathComponent("automations-tasks-\(width)-\(scheme).png"))
                navigation.showSwarm(flow.id)
                try await draw(window, to: output.appendingPathComponent("swarm-flow-\(width)-\(scheme).png"))
                navigation.showModels(.onThisMac)
                try await draw(window, to: output.appendingPathComponent("models-onthismac-\(width)-\(scheme).png"))
                navigation.showSettings(.toolsAndMCP)
                try await draw(window, to: output.appendingPathComponent("settings-mcp-\(width)-\(scheme).png"))
                navigation.showSettings(.providerAndPayout)
                try await draw(window, to: output.appendingPathComponent("settings-payouts-\(width)-\(scheme).png"))
                navigation.showSettings(.diagnostics)
                try await draw(window, to: output.appendingPathComponent("settings-diagnostics-\(width)-\(scheme).png"))
            }
            let palette = CommandPalette(
                items: CommandPalette.items(navigation: navigation, models: models.rows, canSwitchModel: true,
                                            chatModels: [], swarms: runtime.swarms.swarms, newChat: {}, chatWith: { _ in }, switchTo: { _ in })
            ) { _ in }
            try await draw(panel(palette, name), to: output.appendingPathComponent("palette-\(scheme).png"))
            try await draw(panel(MenuBarGlance(agent: agent) { _ in }, name), to: output.appendingPathComponent("glance-\(scheme).png"))
        }
    }

    private func panel<V: View>(_ view: V, _ appearance: NSAppearance.Name) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    private func settle(_ seconds: TimeInterval) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try? await Task.sleep(for: .milliseconds(50))
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    private func draw(_ window: NSWindow, to file: URL) async throws {
        await settle(0.7)
        let image = try XCTUnwrap(DashboardWindowE2ETests.capture(window))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: file)
    }
}
