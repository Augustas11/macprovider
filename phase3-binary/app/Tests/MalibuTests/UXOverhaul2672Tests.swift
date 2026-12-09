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

    func testOpenCodeLocalLaunchQuotesOutsideSingleQuotesForShellAndScript() throws {
        let spec = LocalAPIHarness.openCode.launchSpec(
            baseURL: "http://127.0.0.1:8080",
            model: "qwen/qwen3-8b",
            apiKey: ""
        )
        let oneLiner = spec.shellOneLiner
        XCTAssertTrue(oneLiner.contains("\"\(LocalAPIHarness.keyFileSubshellPlaceholder)\""))
        XCTAssertFalse(oneLiner.contains("'\(LocalAPIHarness.keyFileSubshellPlaceholder)'"))
        XCTAssertEqual(spec.env["OPENCODE_DISABLE_PROJECT_CONFIG"], "1")
        XCTAssertEqual(spec.env["OPENCODE_CONFIG_PROJECT_DISABLE"], "1")

        let script = try TerminalSession.buildLocalLaunchScript(
            spec: spec,
            executablePath: "/opt/homebrew/bin/opencode",
            keyFilePath: "/Users/example/.config/macprovider/local-api.key"
        )
        XCTAssertTrue(script.contains("\"$KEY_VALUE\""))
        XCTAssertTrue(script.contains("*[!A-Za-z0-9_-]*"))
        XCTAssertTrue(script.contains("LC_ALL=C"))
        XCTAssertTrue(script.contains("OPENCODE_DISABLE_PROJECT_CONFIG"))
        XCTAssertFalse(script.contains(LocalAPIHarness.keyFileSubshellPlaceholder))
    }

    func testEnableLocalAPIKeyRefusesToOverwriteExistingUntrustedConfigFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-local-key-untrusted-\(UUID().uuidString)", isDirectory: true)
        let dotConfig = root.appendingPathComponent(".config", isDirectory: true)
        let configDir = dotConfig.appendingPathComponent("macprovider", isDirectory: true)
        let appSupport = root.appendingPathComponent("app-support", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotConfig.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }

        let configFile = configDir.appendingPathComponent("config.yaml")
        let sentinel = "provider_id: keep-me-intact\n"
        try sentinel.write(to: configFile, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: configFile.path)

        let paths = ProviderPaths(
            configFile: configFile,
            controlSocket: appSupport.appendingPathComponent("ctl.sock"),
            cliLogFile: root.appendingPathComponent("cli.log"),
            launchdStdoutLog: root.appendingPathComponent("out.log"),
            launchdStderrLog: root.appendingPathComponent("err.log"),
            appSupport: appSupport,
            appMarkerFile: appSupport.appendingPathComponent(".installed-by-app"),
            onboardingStateFile: appSupport.appendingPathComponent("onboarding.json"),
            downloadsDirectory: appSupport.appendingPathComponent("Downloads", isDirectory: true)
        )

        XCTAssertThrowsError(try ProviderConfig.enableLocalAPIKey(paths: paths))
        XCTAssertEqual(try String(contentsOf: configFile, encoding: .utf8), sentinel)

        try fm.removeItem(at: configFile)
        let outsideTarget = root.appendingPathComponent("outside.yaml")
        try sentinel.write(to: outsideTarget, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: configFile, withDestinationURL: outsideTarget)
        XCTAssertThrowsError(try ProviderConfig.enableLocalAPIKey(paths: paths))
        XCTAssertEqual(try String(contentsOf: outsideTarget, encoding: .utf8), sentinel)
    }

    func testMCPEnvKeyValidationAndStrictJSONTypes() throws {
        for blocked in ["DYLD_INSERT_LIBRARIES", "LD_PRELOAD", "BASH_ENV", "ENV", "ZDOTDIR", "IFS", "BAD=KEY"] {
            XCTAssertFalse(ProcessEnvironmentSanitizer.isSafeKey(blocked))
            XCTAssertThrowsError(try ProcessEnvironmentSanitizer.sanitized(extraEnvironment: [blocked: "value"]))
            let badConfig = MCPServerConfiguration(
                name: "Test",
                command: "/usr/bin/true",
                arguments: [],
                environment: [blocked: "value"]
            )
            XCTAssertFalse(badConfig.isAcceptable)
        }

        let nonStringArgs = #"{"mcpServers":{"s":{"command":"/usr/bin/true","args":[123]}}}"#
        XCTAssertThrowsError(try AddMCPServerSheet.parseMCPServersJSON(nonStringArgs))

        let nonStringEnv = #"{"mcpServers":{"s":{"command":"/usr/bin/true","env":{"PORT":8080}}}}"#
        XCTAssertThrowsError(try AddMCPServerSheet.parseMCPServersJSON(nonStringEnv))
    }

    func testUpdatesNewsFeedRejectsUnsafeURLsAndIgnoresMalformedBody() throws {
        let json = """
        {
          "items": [
            {
              "id": "good-1",
              "title": "Valid",
              "summary": "Safe link",
              "category": "release",
              "url": "https://www.malibu.tech/changelog"
            },
            {
              "id": "bad-scheme",
              "title": "Bad",
              "summary": "Unsafe link",
              "category": "network",
              "url": "javascript:alert(1)"
            },
            {
              "id": "bad-host",
              "title": "Empty host",
              "summary": "Hostless link",
              "category": "network",
              "url": "https:///relative"
            }
          ]
        }
        """
        let parsed = try XCTUnwrap(UpdatesNewsStore.parseNewsFeed(Data(json.utf8)))
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].url?.absoluteString, "https://www.malibu.tech/changelog")
        XCTAssertNil(parsed[1].url)
        XCTAssertNil(parsed[2].url)
        XCTAssertNil(UpdatesNewsStore.validatedExternalURL("file:///etc/passwd"))
        XCTAssertNil(UpdatesNewsStore.validatedExternalURL("https://user:pass@www.malibu.tech/news"))
        XCTAssertNil(UpdatesNewsStore.parseNewsFeed(Data(#"{"items":[]}"#.utf8)))
    }

    func testUpdatesNewsFeedParsesUnifiedSchemaFiltersSurfacesAndBlocksInternalNames() throws {
        let blockedGeneric = ["Up", "stream ", "part", "ner release"].joined()
        let blockedLegacyPlan = ["Whole", "sale Pass announcement"].joined()
        let json = """
        {
          "schema_version": 1,
          "updated_at": "2026-12-09",
          "items": [
            {
              "id": "deepseek-v41-flash-plans-2026-12-09",
              "date": "2026-12-09",
              "title": "DeepSeek V4.1 Flash at $0.014/$0.105 per 1M on Malibu Plans",
              "summary": "Deposit $19 and keep 100% as credits.",
              "badge": "PRICING",
              "cta_label": "See Plans",
              "cta_url": "/plans/",
              "pinned_banner": true,
              "surfaces": ["web_banner", "console", "macos_app"],
              "price_pill": "$0.014 / 1M"
            },
            {
              "id": "web-only-item",
              "date": "2026-12-09",
              "title": "Web Banner Only",
              "summary": "Should not appear in macOS app.",
              "badge": "NEW",
              "cta_label": "Open",
              "cta_url": "/models/",
              "pinned_banner": false,
              "surfaces": ["web_banner"]
            },
            {
              "id": "internal-leak-item",
              "date": "2026-12-09",
              "title": "\(blockedGeneric)",
              "summary": "Should be filtered out.",
              "badge": "NEW",
              "cta_label": "Open",
              "cta_url": "/models/",
              "pinned_banner": false,
              "surfaces": ["macos_app"]
            },
            {
              "id": "legacy-plan-item",
              "date": "2026-12-09",
              "title": "\(blockedLegacyPlan)",
              "summary": "Should be filtered out.",
              "badge": "NEW",
              "cta_label": "Open",
              "cta_url": "/plans/",
              "pinned_banner": false,
              "surfaces": ["macos_app"]
            }
          ]
        }
        """
        let parsed = try XCTUnwrap(UpdatesNewsStore.parseNewsFeed(Data(json.utf8)))
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].id, "deepseek-v41-flash-plans-2026-12-09")
        XCTAssertEqual(parsed[0].category, .pricing)
        XCTAssertEqual(parsed[0].badgeLabel, "PRICING")
        XCTAssertEqual(parsed[0].ctaLabel, "See Plans")
        XCTAssertEqual(parsed[0].pricePill, "$0.014 / 1M")
        XCTAssertEqual(parsed[0].url?.absoluteString, "https://malibu.tech/plans/")
        XCTAssertNotNil(parsed[0].publishedAt)

        XCTAssertEqual(UpdatesNewsStore.validatedExternalURL("/plans/")?.absoluteString, "https://malibu.tech/plans/")
        XCTAssertNil(UpdatesNewsStore.validatedExternalURL("//evil.example/foo"))
        XCTAssertTrue(UpdatesNewsStore.containsForbiddenTerm("Internal \(["mac", "provider-cli"].joined()) build"))
        XCTAssertTrue(UpdatesNewsStore.containsForbiddenTerm("\(["Whole", "sale Pass"].joined()) pricing"))
    }

    func testUpdatesNewsStorePersistsOfflineDiskCacheAndRestoresWithoutGitHubReleases() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-news-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            MockNewsURLProtocol.setHandler(nil)
            try? FileManager.default.removeItem(at: dir)
        }

        let feedURL = URL(string: "https://malibu.tech/news.json")!
        let liveJSON = """
        {
          "schema_version": 1,
          "updated_at": "2026-12-09",
          "items": [
            {
              "id": "malibu-plans-live-2026-12-09",
              "date": "2026-12-09",
              "title": "Malibu Plans are live: $9 Starter & $19 Builder",
              "summary": "$0 effective fee, 100% stays as credits.",
              "badge": "NEW",
              "cta_label": "See Plans",
              "cta_url": "/plans/",
              "surfaces": ["web_banner", "console", "macos_app"],
              "price_pill": "$0 fee"
            }
          ]
        }
        """

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNewsURLProtocol.self]
        let session = URLSession(configuration: config)

        MockNewsURLProtocol.setHandler { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"v1\""])!
            return (response, Data(liveJSON.utf8))
        }

        let prefs = AppPreferences(fileURL: dir.appendingPathComponent("prefs.json"))
        let cacheFile = dir.appendingPathComponent("news-cache.json")
        let store = UpdatesNewsStore(feedURL: feedURL, cacheFileURL: cacheFile, session: session, preferences: prefs)
        await store.refresh(force: true)
        XCTAssertEqual(store.items.map(\.id), ["malibu-plans-live-2026-12-09"])
        XCTAssertNil(store.sourceNote)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        // Offline restart loads from disk cache and reports offline cache note.
        MockNewsURLProtocol.setHandler { _ in throw URLError(.notConnectedToInternet) }
        let offlineStore = UpdatesNewsStore(feedURL: feedURL, cacheFileURL: cacheFile, session: session, preferences: prefs)
        XCTAssertEqual(offlineStore.items.map(\.id), ["malibu-plans-live-2026-12-09"])
        await offlineStore.refresh(force: true)
        XCTAssertEqual(offlineStore.items.map(\.id), ["malibu-plans-live-2026-12-09"])
        XCTAssertEqual(offlineStore.sourceNote, "Showing cached news (offline).")
        XCTAssertEqual(UpdatesNewsStore.newsFeedURL.absoluteString, "https://malibu.tech/news.json")
        for highlight in UpdatesNewsStore.bundledHighlights {
            XCTAssertFalse(UpdatesNewsStore.containsForbiddenTerm(highlight.title + " " + highlight.summary))
        }
    }

    func testIsManagedSetupReadyRejectsPrefixSubstringModelMismatch() throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-apps-model-match-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let resolved = try XCTUnwrap(realpath(temporary.path, nil))
        defer { free(resolved) }
        let home = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)

        let fakeExec = home.appendingPathComponent("opencode")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeExec.path)

        let fullModel = ConnectedModel(id: "mlx-community/Qwen3-8B-4bit", contextWindow: 32768, maxOutputTokens: 1024)
        let prefixModel = ConnectedModel(id: "mlx-community/Qwen3-8B", contextWindow: 32768, maxOutputTokens: 1024)
        let plugin = Data("export default {};\n".utf8)

        let store = ConnectedAppsStore(
            home: home,
            keyExists: { true },
            loadGatewayModels: { _ in [fullModel, prefixModel] },
            readKey: { "buyer-key-1234567890" },
            saveKey: { _ in },
            loadOpenCodePlugin: { plugin }
        )
        store.app = .openCode
        store.executable = fakeExec
        store.models = [fullModel, prefixModel]
        store.modelID = fullModel.id

        store.preview()
        XCTAssertTrue(store.canSetup, store.status)
        store.setup()
        XCTAssertTrue(store.isManagedSetupReady(for: .openCode, expectedModelID: fullModel.id), store.status)
        XCTAssertFalse(store.isManagedSetupReady(for: .openCode, expectedModelID: prefixModel.id))
    }
}

private final class MockNewsURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ next: ((URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let active = Self.handler
        Self.lock.unlock()
        guard let active else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try active(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
