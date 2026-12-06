import Foundation
import XCTest
@testable import Malibu

@MainActor
final class UXOverhaul2672Tests: XCTestCase {
    func testDeveloperModePreferenceDefaultsFalseAndPersists() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-prefs-dev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prefsURL = dir.appendingPathComponent("prefs.json")
        let initial = AppPreferences(fileURL: prefsURL)
        XCTAssertFalse(initial.developerModeEnabled)

        initial.setDeveloperModeEnabled(true)
        XCTAssertTrue(initial.developerModeEnabled)

        let reloaded = AppPreferences(fileURL: prefsURL)
        XCTAssertTrue(reloaded.developerModeEnabled)
    }

    func testUpdatesNewsStoreTracksUnreadStateAndMarksSeen() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-news-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prefs = AppPreferences(fileURL: dir.appendingPathComponent("prefs.json"))
        let store = UpdatesNewsStore(preferences: prefs)
        XCTAssertFalse(store.items.isEmpty)
        XCTAssertTrue(store.hasUnread)

        store.markSeen()
        XCTAssertFalse(store.hasUnread)
        XCTAssertEqual(prefs.lastSeenNewsID, store.items.first?.id)
    }

    func testAddMCPServerSheetParsesValidJSONAndRejectsUnsafeOrDuplicateKeys() throws {
        let validJSON = """
        {
          "mcpServers": {
            "docs": {
              "url": "https://mcp.example.com/sse"
            },
            "fs": {
              "command": "/usr/local/bin/npx",
              "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
              "env": { "READ_ONLY": "1" }
            }
          }
        }
        """
        let parsed = try AddMCPServerSheet.parseMCPServersJSON(validJSON)
        XCTAssertEqual(parsed.map(\.name), ["docs", "fs"])
        XCTAssertEqual(parsed[0].url, "https://mcp.example.com/sse")
        XCTAssertEqual(parsed[1].command, "/usr/local/bin/npx")
        XCTAssertEqual(parsed[1].arguments, ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"])
        XCTAssertEqual(parsed[1].environment, ["READ_ONLY": "1"])

        let duplicateKeys = #"{"mcpServers":{"fs":{"command":"/bin/echo"},"fs":{"command":"/bin/cat"}}}"#
        XCTAssertThrowsError(try AddMCPServerSheet.parseMCPServersJSON(duplicateKeys))

        let unsafeEnv = #"{"mcpServers":{"bad":{"command":"/bin/echo","env":{"DYLD_INSERT_LIBRARIES":"/tmp/x.dylib"}}}}"#
        XCTAssertThrowsError(try AddMCPServerSheet.parseMCPServersJSON(unsafeEnv))

        let relativeCommand = #"{"mcpServers":{"rel":{"command":"npx"}}}"#
        XCTAssertThrowsError(try AddMCPServerSheet.parseMCPServersJSON(relativeCommand))
    }

    func testEnableLocalAPIKeyCreatesOwnerOnlyKeyAndPreservesExistingKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-local-key-\(UUID().uuidString)", isDirectory: true)
        let dotConfig = root.appendingPathComponent(".config", isDirectory: true)
        let configDir = dotConfig.appendingPathComponent("macprovider", isDirectory: true)
        let appSupport = root.appendingPathComponent("app-support", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotConfig.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }

        let paths = ProviderPaths(
            configFile: configDir.appendingPathComponent("config.yaml"),
            controlSocket: appSupport.appendingPathComponent("ctl.sock"),
            cliLogFile: root.appendingPathComponent("cli.log"),
            launchdStdoutLog: root.appendingPathComponent("out.log"),
            launchdStderrLog: root.appendingPathComponent("err.log"),
            appSupport: appSupport,
            appMarkerFile: appSupport.appendingPathComponent(".installed-by-app"),
            onboardingStateFile: appSupport.appendingPathComponent("onboarding.json"),
            downloadsDirectory: appSupport.appendingPathComponent("Downloads", isDirectory: true)
        )

        let firstKey = try ProviderConfig.enableLocalAPIKey(paths: paths)
        XCTAssertFalse(firstKey.isEmpty)

        let keyURL = configDir.appendingPathComponent("local-api.key")
        let keyAttrs = try fm.attributesOfItem(atPath: keyURL.path)
        XCTAssertEqual(keyAttrs[.posixPermissions] as? Int, 0o600)

        let yaml = try String(contentsOf: paths.configFile, encoding: .utf8)
        XCTAssertTrue(yaml.contains("local_api_key_path"))

        let secondKey = try ProviderConfig.enableLocalAPIKey(paths: paths)
        XCTAssertEqual(secondKey, firstKey)
    }
}
