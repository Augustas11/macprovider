import Foundation
import XCTest
@testable import Malibu

final class BuyerUXModelPickerAndInstantSignupTests: XCTestCase {
    // MARK: - Connected Apps Model Display & Collision Disambiguation

    func testConnectedModelUsesMainModelDisplayNameAndPickerLabelsDisambiguateCollisions() throws {
        let raw = Data("""
        {
          "object": "list",
          "data": [
            {
              "id": "glm-5.3-flash-uncensored",
              "display_name": "GLM 5.3 Flash Uncensored",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true, "ehbp": true, "vision": false }
            },
            {
              "id": "zai-org/glm-5.3-uncensored",
              "display_name": "Bad\\u0007Name",
              "max_context_tokens": 65536,
              "capabilities": { "tools": true }
            },
            {
              "id": "vendor-a/qwen3-coder-30b",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true }
            },
            {
              "id": "vendor-b/qwen3-coder-30b",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true }
            }
          ]
        }
        """.utf8)
        let models = try ConnectedGatewayClient.decodeModels(raw)
        XCTAssertEqual(models.count, 4)

        let explicit = try XCTUnwrap(models.first { $0.id == "glm-5.3-flash-uncensored" })
        XCTAssertEqual(explicit.displayName, "GLM 5.3 Flash Uncensored")
        XCTAssertEqual(explicit.humanReadableName, "GLM 5.3 Flash Uncensored")

        let controlRejected = try XCTUnwrap(models.first { $0.id == "zai-org/glm-5.3-uncensored" })
        XCTAssertNil(controlRejected.displayName)
        XCTAssertEqual(controlRejected.humanReadableName, "GLM 5.3 Uncensored")

        let labels = ModelDisplayName.pickerLabels(for: models)
        XCTAssertEqual(labels["glm-5.3-flash-uncensored"], "GLM 5.3 Flash Uncensored")
        XCTAssertEqual(labels["vendor-a/qwen3-coder-30b"], "Qwen3 Coder 30B (vendor-a/qwen3-coder-30b)")
        XCTAssertEqual(labels["vendor-b/qwen3-coder-30b"], "Qwen3 Coder 30B (vendor-b/qwen3-coder-30b)")
    }

    // MARK: - Instant Signup (SPEC-006-R031)

    func testInstantSignupValidationAndAgentNormalization() throws {
        XCTAssertEqual(try ConnectedGatewayClient.normalizedInstantSignupEmail("  buyer@example.com  "), "buyer@example.com")
        for bad in ["", "   ", "not-an-email", "a@b", "a@.com", "a@b.", "a b@example.com", "a@example.com\n"] {
            XCTAssertThrowsError(try ConnectedGatewayClient.normalizedInstantSignupEmail(bad), bad)
        }

        XCTAssertEqual(ConnectedGatewayClient.normalizedInstantSignupAgent("claude-code"), "claude-code")
        XCTAssertEqual(ConnectedGatewayClient.normalizedInstantSignupAgent("OpenCode"), "opencode")
        XCTAssertEqual(ConnectedGatewayClient.normalizedInstantSignupAgent("pi"), "pi")
        XCTAssertEqual(ConnectedGatewayClient.normalizedInstantSignupAgent("unknown-client"), "other")
    }

    func testDecodeInstantSignupAndErrorMapping() throws {
        let valid = Data("""
        {
          "api_key": "test-instant-key-placeholder-123",
          "key_id": "key_abc",
          "free_daily_tokens": 1000000,
          "default_model": "glm-5.3-flash-uncensored"
        }
        """.utf8)
        let parsed = try ConnectedGatewayClient.decodeInstantSignup(valid)
        XCTAssertEqual(parsed.apiKey, "test-instant-key-placeholder-123")
        XCTAssertEqual(parsed.keyID, "key_abc")
        XCTAssertEqual(parsed.freeDailyTokens, 1_000_000)
        XCTAssertEqual(parsed.defaultModel, "glm-5.3-flash-uncensored")

        // Reject missing key, whitespace in key, duplicate keys, or error bodies.
        XCTAssertThrowsError(try ConnectedGatewayClient.decodeInstantSignup(Data(#"{"key_id":"k"}"#.utf8)))
        XCTAssertThrowsError(try ConnectedGatewayClient.decodeInstantSignup(Data(#"{"api_key":"bad key"}"#.utf8)))
        XCTAssertThrowsError(try ConnectedGatewayClient.decodeInstantSignup(Data(#"{"api_key":"a","api_key":"b"}"#.utf8)))
        XCTAssertThrowsError(try ConnectedGatewayClient.decodeInstantSignup(Data(#"{"error":{"code":"x"},"api_key":"a"}"#.utf8)))

        // Error mapping covers SPEC-006-R031 refusal codes.
        let conflictBody = Data(#"{"error":{"code":"email_sign_in_required","message":"sign in"}}"#.utf8)
        if case .instantSignupSignInRequired = ConnectedGatewayClient.mappedInstantSignupError(statusCode: 409, body: conflictBody) {} else {
            XCTFail("Expected instantSignupSignInRequired")
        }
        let disposableBody = Data(#"{"error":{"code":"email_not_accepted","message":"disposable"}}"#.utf8)
        if case .instantSignupEmailNotAccepted = ConnectedGatewayClient.mappedInstantSignupError(statusCode: 400, body: disposableBody) {} else {
            XCTFail("Expected instantSignupEmailNotAccepted")
        }
        let disabledBody = Data(#"{"error":{"code":"instant_signup_disabled"}}"#.utf8)
        if case .instantSignupDisabled = ConnectedGatewayClient.mappedInstantSignupError(statusCode: 503, body: disabledBody) {} else {
            XCTFail("Expected instantSignupDisabled")
        }
        let capacityBody = Data(#"{"error":{"code":"capacity_signup_closed"}}"#.utf8)
        if case .instantSignupDisabled = ConnectedGatewayClient.mappedInstantSignupError(statusCode: 503, body: capacityBody) {} else {
            XCTFail("Expected instantSignupDisabled for capacity_signup_closed")
        }
        if case .instantSignupRateLimited = ConnectedGatewayClient.mappedInstantSignupError(statusCode: 429, body: nil) {} else {
            XCTFail("Expected instantSignupRateLimited")
        }
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupSavesKeyLoadsModelsAndNeverLeaksSecret() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-signup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var storedKey: String?
        var capturedEmail: String?
        var capturedAgent: String?
        let secret = "test-instant-key-placeholder-999"

        let store = ConnectedAppsStore(
            home: home,
            keyExists: { storedKey != nil },
            loadGatewayModels: { key in
                XCTAssertEqual(key, secret)
                return [
                    ConnectedModel(id: "qwen3-coder-30b", contextWindow: 131072, maxOutputTokens: 16384, supportsTools: true),
                    ConnectedModel(id: "glm-5.3-flash-uncensored", contextWindow: 131072, maxOutputTokens: 16384, supportsTools: true),
                ]
            },
            instantSignupRequest: { email, agent in
                capturedEmail = email
                capturedAgent = agent
                return ConnectedGatewayClient.InstantSignupResult(
                    apiKey: secret,
                    keyID: "key_1",
                    freeDailyTokens: 1_000_000,
                    defaultModel: "glm-5.3-flash-uncensored"
                )
            },
            readKey: {
                guard let storedKey else { throw ConnectedAppsError.credential }
                return storedKey
            },
            saveKey: { storedKey = $0 }
        )

        store.instantSignup(email: "  dev@example.com ", agent: "claude-code")
        await store.waitForOperation()

        XCTAssertEqual(capturedEmail, "dev@example.com")
        XCTAssertEqual(capturedAgent, "claude-code")
        XCTAssertEqual(storedKey, secret)
        XCTAssertTrue(store.hasBuyerKey)
        XCTAssertEqual(store.modelID, "glm-5.3-flash-uncensored")
        XCTAssertEqual(store.models.count, 2)
        XCTAssertFalse(store.instantSignupFailed)
        XCTAssertFalse(store.instantSignupNeedsConsoleSignIn)
        XCTAssertTrue(store.instantSignupMessage?.contains("1M free tokens/day") == true)
        // Secret must never appear in user-visible status or message strings.
        XCTAssertFalse(store.status.contains(secret))
        XCTAssertFalse((store.instantSignupMessage ?? "").contains(secret))
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupConflictPromptsConsoleSignIn() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-conflict-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var saved = false
        let store = ConnectedAppsStore(
            home: home,
            keyExists: { saved },
            instantSignupRequest: { _, _ in throw ConnectedAppsError.instantSignupSignInRequired },
            saveKey: { _ in saved = true }
        )

        store.instantSignup(email: "existing@example.com", agent: "opencode")
        await store.waitForOperation()

        XCTAssertFalse(saved)
        XCTAssertFalse(store.hasBuyerKey)
        XCTAssertTrue(store.instantSignupFailed)
        XCTAssertTrue(store.instantSignupNeedsConsoleSignIn)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupRateLimitShowsConsoleLink() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-ratelimit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let store = ConnectedAppsStore(
            home: home,
            keyExists: { false },
            instantSignupRequest: { _, _ in throw ConnectedAppsError.instantSignupRateLimited }
        )

        store.instantSignup(email: "buyer@example.com", agent: "pi")
        await store.waitForOperation()

        XCTAssertTrue(store.instantSignupFailed)
        // The copy points at Malibu Console, so the screens must render its link.
        XCTAssertTrue(store.instantSignupNeedsConsoleSignIn)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupRejectsInvalidEmailBeforeNetwork() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-invalid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var calledNetwork = false
        let store = ConnectedAppsStore(
            home: home,
            keyExists: { false },
            instantSignupRequest: { _, _ in
                calledNetwork = true
                throw ConnectedAppsError.network
            }
        )

        store.instantSignup(email: "not-an-email", agent: "pi")
        await store.waitForOperation()

        XCTAssertFalse(calledNetwork)
        XCTAssertTrue(store.instantSignupFailed)
        XCTAssertFalse(store.instantSignupNeedsConsoleSignIn)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupKeychainFailurePreservesAccountCreatedGuidance() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-keychain-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let store = ConnectedAppsStore(
            home: home,
            keyExists: { false },
            instantSignupRequest: { _, _ in
                ConnectedGatewayClient.InstantSignupResult(
                    apiKey: "test-instant-key-placeholder-fail",
                    keyID: "key_fail",
                    freeDailyTokens: 1_000_000,
                    defaultModel: nil
                )
            },
            saveKey: { _ in throw ConnectedAppsError.credential }
        )

        store.instantSignup(email: "buyer@example.com", agent: "codex")
        await store.waitForOperation()

        XCTAssertFalse(store.hasBuyerKey)
        XCTAssertTrue(store.instantSignupFailed)
        XCTAssertTrue(store.instantSignupNeedsConsoleSignIn)
        XCTAssertEqual(store.instantSignupMessage, ConnectedAppsError.instantSignupKeychainSaveFailed.localizedDescription)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupNeverOverwritesExistingKeychainKey() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-existing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var existingKey = "existing-paid-key-placeholder"
        var keyPresentInKeychain = false
        var calledNetwork = false

        // Store initialized when Keychain appeared empty, then a key appears out-of-band before signup.
        let store = ConnectedAppsStore(
            home: home,
            keyExists: { keyPresentInKeychain },
            loadGatewayModels: { key in
                XCTAssertEqual(key, "existing-paid-key-placeholder")
                return [ConnectedModel(id: "qwen3-coder-30b", contextWindow: 131072, maxOutputTokens: 16384, supportsTools: true)]
            },
            instantSignupRequest: { _, _ in
                calledNetwork = true
                return ConnectedGatewayClient.InstantSignupResult(
                    apiKey: "new-key-must-not-clobber",
                    keyID: "key_new",
                    freeDailyTokens: 1_000_000,
                    defaultModel: nil
                )
            },
            readKey: { existingKey },
            saveKey: { existingKey = $0 }
        )
        XCTAssertFalse(store.hasBuyerKey)

        keyPresentInKeychain = true
        store.instantSignup(email: "buyer@example.com", agent: "codex")
        await store.waitForOperation()

        XCTAssertFalse(calledNetwork)
        XCTAssertEqual(existingKey, "existing-paid-key-placeholder")
        XCTAssertTrue(store.hasBuyerKey)
        XCTAssertTrue(store.instantSignupFailed)
        XCTAssertEqual(store.instantSignupMessage, ConnectedAppsError.instantSignupExistingKeyPresent.localizedDescription)
        // The key-present branch must not leave the picker stuck on "Loading models…".
        XCTAssertEqual(store.models.map(\.id), ["qwen3-coder-30b"])
        XCTAssertFalse(store.modelsLoadFailed)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupKeyRaceLoadsModelsForExistingKey() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var existingKey: String?
        let store = ConnectedAppsStore(
            home: home,
            keyExists: { existingKey != nil },
            loadGatewayModels: { key in
                XCTAssertEqual(key, "existing-key-saved-mid-flight")
                return [ConnectedModel(id: "qwen3-coder-30b", contextWindow: 131072, maxOutputTokens: 16384, supportsTools: true)]
            },
            instantSignupRequest: { _, _ in
                // A key lands in Keychain out-of-band while the signup POST is in flight.
                existingKey = "existing-key-saved-mid-flight"
                return ConnectedGatewayClient.InstantSignupResult(
                    apiKey: "new-key-must-not-clobber", keyID: "key_race", freeDailyTokens: 1_000_000, defaultModel: nil)
            },
            readKey: {
                guard let existingKey else { throw ConnectedAppsError.credential }
                return existingKey
            },
            saveKey: { existingKey = $0 }
        )

        store.instantSignup(email: "buyer@example.com", agent: "codex")
        await store.waitForOperation()

        XCTAssertEqual(existingKey, "existing-key-saved-mid-flight")
        XCTAssertTrue(store.hasBuyerKey)
        XCTAssertTrue(store.instantSignupFailed)
        XCTAssertEqual(store.models.map(\.id), ["qwen3-coder-30b"])
        XCTAssertFalse(store.modelsLoadFailed)
    }

    @MainActor
    func testInstantSignupAgentMappingIsSharedBetweenScreens() {
        for choice in AppsScreen.CodingAppChoice.allCases {
            if let connectedApp = choice.connectedApp {
                XCTAssertEqual(choice.instantSignupAgent, connectedApp.instantSignupAgent, "\(choice)")
            }
        }
        XCTAssertEqual(AppsScreen.CodingAppChoice.claudeCode.instantSignupAgent, "claude-code")
        XCTAssertEqual(AppsScreen.CodingAppChoice.pi.instantSignupAgent, "pi")
        XCTAssertEqual(AppsScreen.CodingAppChoice.hermes.instantSignupAgent, "hermes")
        XCTAssertEqual(ConnectedApp.goose.instantSignupAgent, "other")
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupCancellationIsNotReportedAsFailure() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var saved = false
        let store = ConnectedAppsStore(
            home: home,
            keyExists: { saved },
            instantSignupRequest: { _, _ in throw CancellationError() },
            saveKey: { _ in saved = true }
        )

        store.instantSignup(email: "buyer@example.com", agent: "codex")
        await store.waitForOperation()

        XCTAssertFalse(saved)
        XCTAssertFalse(store.hasBuyerKey)
        XCTAssertFalse(store.instantSignupFailed)
        XCTAssertFalse(store.instantSignupNeedsConsoleSignIn)
        XCTAssertNil(store.instantSignupMessage)
    }

    @MainActor
    func testConnectedAppsStoreInstantSignupPreservesSavedKeyWhenModelLoadCancelsAndIgnoresDoubleSubmit() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-instant-postsave-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var storedKey: String?
        var signupCalls = 0

        let store = ConnectedAppsStore(
            home: home,
            keyExists: { storedKey != nil },
            loadGatewayModels: { _ in throw CancellationError() },
            instantSignupRequest: { _, _ in
                signupCalls += 1
                try await Task.sleep(nanoseconds: 30_000_000)
                return ConnectedGatewayClient.InstantSignupResult(
                    apiKey: "test-instant-key-postsave",
                    keyID: "key_postsave",
                    freeDailyTokens: 1_000_000,
                    defaultModel: nil
                )
            },
            saveKey: { storedKey = $0 }
        )

        // Rapid double-submit while busy must issue only one signup POST.
        store.instantSignup(email: "buyer@example.com", agent: "opencode")
        store.instantSignup(email: "buyer@example.com", agent: "opencode")
        await store.waitForOperation()

        XCTAssertEqual(signupCalls, 1)
        XCTAssertEqual(storedKey, "test-instant-key-postsave")
        XCTAssertTrue(store.hasBuyerKey)
        XCTAssertFalse(store.instantSignupFailed)
        XCTAssertTrue(store.instantSignupMessage?.contains("Free key saved in Keychain") == true)
        XCTAssertTrue(store.modelsLoadFailed)
    }
}
