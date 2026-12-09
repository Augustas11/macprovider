import CryptoKit
import Darwin
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class CoordinatorClientTests: XCTestCase {
    func testCanaryHeartbeatOverrideRewritesOnlyAdmissionMetadata() async throws {
        let recorder = CoordinatorFrameRecorder()
        let overrideURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-canary-heartbeat-\(UUID().uuidString).json")
        let modelHash = String(repeating: "a", count: 64)
        let override: [String: Any] = [
            "type": "state_update",
            "model_id": "spec032/uncatalogued-canary",
            "model_hash": modelHash,
            "model_hash_algorithm": ModelArtifactIdentity.snapshotManifestV1,
            "weights_manifest_sha256": String(repeating: "b", count: 64),
            "weights_manifest_algorithm": ModelArtifactIdentity.safetensorsManifestV1,
            "catalog_release_id": "canary-release",
            "catalog_policy_version": "canary-policy",
            "catalog_candidate_sha256": String(repeating: "c", count: 64),
            "catalog_signer_key_id": "canary-signer",
            "catalog_row_identity": String(repeating: "d", count: 64),
            "model_params_b": 120.5,
        ]
        let data = try JSONSerialization.data(withJSONObject: override, options: [.sortedKeys])
        try data.write(to: overrideURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: overrideURL.path)
        defer { try? FileManager.default.removeItem(at: overrideURL) }

        setenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH", overrideURL.path, 1)
        setenv("MACPROVIDER_CANARY_COORDINATOR_HOST", "127.0.0.1", 1)
        defer {
            unsetenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH")
            unsetenv("MACPROVIDER_CANARY_COORDINATOR_HOST")
        }

        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2),
            modelHash: String(repeating: "e", count: 64),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1
        )
        let client = try await makeClient(status: status, recorder: recorder)

        try await client.sendHeartbeatForTest()

        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last)
        XCTAssertEqual(heartbeat["type"] as? String, "heartbeat")
        XCTAssertEqual(heartbeat["model_id"] as? String, "spec032/uncatalogued-canary")
        XCTAssertEqual(heartbeat["model_hash"] as? String, modelHash)
        XCTAssertEqual(heartbeat["weights_manifest_sha256"] as? String, String(repeating: "b", count: 64))
        XCTAssertEqual(heartbeat["catalog_release_id"] as? String, "canary-release")
        XCTAssertEqual(heartbeat["catalog_row_identity"] as? String, String(repeating: "d", count: 64))
        XCTAssertEqual(heartbeat["model_params_b"] as? Double, 120.5)
        XCTAssertEqual(heartbeat["status"] as? String, "ready")
        XCTAssertEqual(heartbeat["slots_total"] as? Int, 2)
        let safetyTelemetry = try XCTUnwrap(heartbeat["safety_telemetry"] as? [String: Any])
        XCTAssertEqual(safetyTelemetry["model_id"] as? String, "spec032/uncatalogued-canary")
    }

    func testCanaryHeartbeatOverrideRequiresCoordinatorHostBinding() async throws {
        let recorder = CoordinatorFrameRecorder()
        let overrideURL = try writeMinimalCanaryHeartbeatOverride()
        defer { try? FileManager.default.removeItem(at: overrideURL) }
        setenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH", overrideURL.path, 1)
        defer {
            unsetenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH")
            unsetenv("MACPROVIDER_CANARY_COORDINATOR_HOST")
        }

        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        do {
            try await client.sendHeartbeatForTest()
            XCTFail("heartbeat override without host binding should fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("MACPROVIDER_CANARY_COORDINATOR_HOST"), "\(error)")
        }
    }

    func testCanaryHeartbeatOverrideRejectsProductionCoordinatorHost() async throws {
        try await assertCanaryHeartbeatOverrideRejectsProductionCoordinator(
            coordinatorURL: "wss://coordinator.malibu.tech/ws/provider",
            expectedHost: "coordinator.malibu.tech"
        )
    }

    func testCanaryHeartbeatOverrideRejectsProductionCoordinatorTrailingDotHost() async throws {
        try await assertCanaryHeartbeatOverrideRejectsProductionCoordinator(
            coordinatorURL: "wss://coordinator.malibu.tech./ws/provider",
            expectedHost: "coordinator.malibu.tech."
        )
    }

    private func assertCanaryHeartbeatOverrideRejectsProductionCoordinator(
        coordinatorURL: String,
        expectedHost: String
    ) async throws {
        let recorder = CoordinatorFrameRecorder()
        let overrideURL = try writeMinimalCanaryHeartbeatOverride()
        defer { try? FileManager.default.removeItem(at: overrideURL) }
        setenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH", overrideURL.path, 1)
        setenv("MACPROVIDER_CANARY_COORDINATOR_HOST", expectedHost, 1)
        defer {
            unsetenv("MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH")
            unsetenv("MACPROVIDER_CANARY_COORDINATOR_HOST")
        }

        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            coordinatorURL: coordinatorURL
        )

        do {
            try await client.sendHeartbeatForTest()
            XCTFail("heartbeat override against Pearl should fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("production coordinator host"), "\(error)")
        }
    }

    private func writeMinimalCanaryHeartbeatOverride() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-canary-heartbeat-\(UUID().uuidString).json")
        let object: [String: Any] = [
            "model_id": "spec032/canary-small",
            "model_hash": String(repeating: "a", count: 64),
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private static func nativeMTPCanaryRequest() -> [String: Any] {
        [
            "type": "native_mtp_canary_request_v1",
            "version": 1,
            "request_id": "canary-1",
            "provider_id": "provider-test",
            "assigned_id": "assigned-native-mtp",
            "model_id": "model-a",
            "model_hash": String(repeating: "a", count: 64),
            "model_hash_algorithm": "macprovider.snapshot-manifest.v1",
            "provider_revision": "provider-rev-a",
            "runtime_revision": "mlx-rev-a",
            "target_generation": 7,
            "tokenizer_digest": String(repeating: "b", count: 64),
            "artifact_digest": String(repeating: "c", count: 64),
            "manifest_digest": String(repeating: "d", count: 64),
            "sidecar_digest": String(repeating: "e", count: 64),
            "provider_binary_sha256": String(repeating: "f", count: 64),
            "runtime_cdhash": String(repeating: "1", count: 64),
            "cache_namespace": "cache-a",
            "state_digest": String(repeating: "2", count: 64),
            "runtime_tuple": nativeMTPRuntimeTuple(),
            "challenge_id": "challenge-a",
            "challenge_corpus_sha256": String(repeating: "3", count: 64),
            "challenge_bank_sha256": String(repeating: "4", count: 64),
            "native_mtp_admission_tuple_sha256": Self.nativeMTPAdmissionTupleSHA256,
            "served_snapshot_id": "snapshot-a",
            "native_mtp_runtime_tuple_sha256": Self.nativeMTPRuntimeTupleSHA256,
            "expected_token_id_sha256": String(repeating: "5", count: 64),
            "expected_terminal_reason": "passed",
            "expected_counters": ["accepted": 2, "rejected": 1, "bonus": 0, "committed": 3],
            "expected_committed_state_sha256": String(repeating: "2", count: 64),
            "nonce": "0123456789abcdef0123456789abcdef",
            "request_digest": String(repeating: "6", count: 64),
            "issued_at": "2026-09-28T00:00:00Z",
            "expires_at": "2099-09-28T00:01:00Z",
            "prompt_token_ids": [1, 2, 3],
            "max_completion_tokens": 8,
            "proposal_depth": 2,
        ]
    }

    private static func nativeMTPRuntimeTuple() -> [String: Any] {
        [
            "model_id": "model-a",
            "model_hash": String(repeating: "a", count: 64),
            "model_hash_algorithm": "macprovider.snapshot-manifest.v1",
            "provider_revision": "provider-rev-a",
            "runtime_revision": "mlx-rev-a",
            "tokenizer_digest": String(repeating: "b", count: 64),
            "artifact_digest": String(repeating: "c", count: 64),
            "manifest_digest": String(repeating: "d", count: 64),
            "sidecar_digest": String(repeating: "e", count: 64),
            "provider_binary_sha256": String(repeating: "f", count: 64),
            "runtime_cdhash": String(repeating: "1", count: 64),
            "cache_namespace": "cache-a",
            "state_digest": String(repeating: "2", count: 64),
            "proposal_depth": 2,
        ]
    }

    private static let nativeMTPAdmissionTupleSHA256 = String(repeating: "7", count: 64)
    private static let nativeMTPRuntimeTupleSHA256 = "2886709db5f6b3cc0c37d70da2f665bb368dd2e4f48ac07befbfb7f8ee3d5060"

    private static func nativeMTPTupleDisable(
        reason: String = "mismatch",
        nonce: String = "abcdef0123456789abcdef0123456789"
    ) throws -> [String: Any] {
        let issuedAt = ISO8601DateFormatter().string(from: Date())
        let digest = try nativeMTPTupleDisableRequestDigest(issuedAt: issuedAt, reason: reason, nonce: nonce)
        return [
            "type": "native_mtp_tuple_disable_v1",
            "version": 1,
            "provider_id": "provider-test",
            "assigned_id": "assigned-native-mtp",
            "target_generation": 7,
            "native_mtp_admission_tuple_sha256": Self.nativeMTPAdmissionTupleSHA256,
            "served_snapshot_id": "snapshot-a",
            "native_mtp_runtime_tuple_sha256": Self.nativeMTPRuntimeTupleSHA256,
            "reason": reason,
            "nonce": nonce,
            "issued_at": issuedAt,
            "request_digest": digest,
        ]
    }

    private static func nativeMTPTupleDisableRequestDigest(
        issuedAt: String,
        reason: String = "mismatch",
        nonce: String = "abcdef0123456789abcdef0123456789"
    ) throws -> String {
        let canonical = try RFC8785JCS.canonicalStringRawStrings(.object([
            "schema_version": .int(1),
            "provider_id": .string("provider-test"),
            "assigned_id": .string("assigned-native-mtp"),
            "target_generation": .int(7),
            "native_mtp_admission_tuple_sha256": .string(Self.nativeMTPAdmissionTupleSHA256),
            "served_snapshot_id": .string("snapshot-a"),
            "native_mtp_runtime_tuple_sha256": .string(Self.nativeMTPRuntimeTupleSHA256),
            "reason": .string(reason),
            "nonce": .string(nonce),
            "issued_at": .string(issuedAt),
        ]))
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func nativeMTPGoVectorCanaryResultDigest() throws -> String {
        let runtimeTuple = RFC8785JCS.Value.object([
            "model_id": .string("model-a"),
            "model_hash": .string(String(repeating: "a", count: 64)),
            "model_hash_algorithm": .string("macprovider.snapshot-manifest.v1"),
            "provider_revision": .string("1.8.123"),
            "runtime_revision": .string("mlx-swift-lm-e874140"),
            "tokenizer_digest": .string(String(repeating: "b", count: 64)),
            "artifact_digest": .string(String(repeating: "c", count: 64)),
            "manifest_digest": .string(String(repeating: "d", count: 64)),
            "sidecar_digest": .string(String(repeating: "e", count: 64)),
            "provider_binary_sha256": .string(String(repeating: "f", count: 64)),
            "runtime_cdhash": .string(String(repeating: "1", count: 64)),
            "cache_namespace": .string("cache-a"),
            "state_digest": .string(String(repeating: "2", count: 64)),
            "proposal_depth": .int(2),
        ])
        let value = RFC8785JCS.Value.object([
            "schema_version": .string("macprovider.native-mtp-canary-result.v1"),
            "request_id": .string("canary-1"),
            "provider_id": .string("provider-a"),
            "assigned_id": .string("assigned-a"),
            "request_digest": .string(String(repeating: "6", count: 64)),
            "target_generation": .int(7),
            "provider_revision": .string("1.8.123"),
            "runtime_revision": .string("mlx-swift-lm-e874140"),
            "challenge_id": .string("challenge-a"),
            "challenge_bank_sha256": .string(String(repeating: "4", count: 64)),
            "nonce": .string("0123456789abcdef0123456789abcdef"),
            "native_mtp_runtime_tuple_sha256": .string("919d2f171e70f1cca3bc93b88cb4234f13fe4cda883ad69b976a4169a3a3bc24"),
            "expected_token_id_sha256": .string(String(repeating: "5", count: 64)),
            "actual_token_id_sha256": .string(String(repeating: "5", count: 64)),
            "terminal_reason": .string("passed"),
            "counters": .object([
                "accepted": .int(2),
                "rejected": .int(1),
                "bonus": .int(0),
                "committed": .int(3),
            ]),
            "committed_state_sha256": .string(String(repeating: "2", count: 64)),
            "actual_decode_path": .string("native_mtp"),
            "fallback_used": .bool(true),
            "runtime_tuple": runtimeTuple,
            "diagnostic": .string(""),
        ])
        let canonical = try RFC8785JCS.canonicalStringRawStrings(value)
        return SHA256.hash(data: Data("macprovider.native-mtp-canary-result.v1\n\(canonical)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func testDiagnosticStatusPayloadIsRedactedAndMatchesProviderSnapshot() async throws {
        let recorder = CoordinatorFrameRecorder()
        let modelHash = String(repeating: "a", count: 64)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: modelHash,
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1
        )
        await status.setCoordinatorSession(connected: true, assignedID: "assigned-1", tier: "pinned")
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerToken: "mpk_secret_should_not_leave_status"
        )

        let payload = await client.diagnosticStatusPayloadForTest(reason: "session_accepted")
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let text = String(decoding: encoded, as: UTF8.self)

        XCTAssertEqual(payload["type"] as? String, "diagnostic_status")
        XCTAssertEqual(payload["provider_id"] as? String, "provider-test")
        XCTAssertEqual(payload["assigned_id"] as? String, "assigned-1")
        XCTAssertEqual(payload["model_id"] as? String, "model-a")
        XCTAssertEqual(payload["model_loaded"] as? Bool, true)
        XCTAssertEqual(payload["model_hash"] as? String, modelHash)
        XCTAssertTrue((payload["credential"] as? [String: Any])?["token_configured"] as? Bool == true)
        XCTAssertFalse(text.contains("mpk_secret"), text)
    }

    func testDiagnosticStatusRedactsConnectionFailureSecrets() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        await status.setCoordinatorSession(connected: true, assignedID: "assigned-1", tier: "pinned")
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerToken: "mpk_secret_should_not_leave_status"
        )
        let hexSecret = String(repeating: "f", count: 64)
        await client.recordConnectionFailureDiagnosticForTest(
            reasonCode: "authentication_required",
            error: CoordinatorAuthError.rejected(
                code: "invalid_token",
                message: "Authorization: Bearer bearer-secret provider_token=mpk_inline_secret token=\(hexSecret)"
            )
        )

        let payload = await client.diagnosticStatusPayloadForTest(reason: "reconnect")
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let text = String(decoding: encoded, as: UTF8.self)

        XCTAssertTrue(text.contains("authentication_required"), text)
        XCTAssertFalse(text.contains("bearer-secret"), text)
        XCTAssertFalse(text.contains("mpk_inline_secret"), text)
        XCTAssertFalse(text.contains(hexSecret), text)
    }

    func testConnectionFailuresMapToStableRecoveryLifecycleStates() {
        let offline = CoordinatorClient.lifecycleClassification(
            for: URLError(.notConnectedToInternet)
        )
        XCTAssertEqual(offline.state, .networkOffline)
        XCTAssertEqual(offline.reasonCode, "network_offline")

        let authentication = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(code: "invalid_token", message: "secret detail")
        )
        XCTAssertEqual(authentication.state, .authenticationRequired)
        XCTAssertEqual(authentication.reasonCode, "authentication_required")

        let identity = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "identity_signature_required",
                message: "operator detail"
            )
        )
        XCTAssertEqual(identity.state, .identityMigrationRequired)
        XCTAssertEqual(identity.reasonCode, "identity_migration_required")

        let catalog = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.invalidMessage(
                "coordinator did not accept provider catalog release"
            )
        )
        XCTAssertEqual(catalog.state, .catalogIncompatible)
        XCTAssertEqual(catalog.reasonCode, "catalog_incompatible")

        let compatibilitySet = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "compatibility_set_unaccepted",
                message: "set is outside coordinator policy"
            )
        )
        XCTAssertEqual(compatibilitySet.state, .catalogIncompatible)
        XCTAssertEqual(compatibilitySet.reasonCode, "compatibility_update_required")

        let protocolFailure = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "invalid_auth_request",
                message: "wire detail"
            )
        )
        XCTAssertEqual(protocolFailure.state, .coordinatorUnavailable)
        XCTAssertEqual(protocolFailure.reasonCode, "coordinator_auth_protocol_invalid")

        let unavailable = CoordinatorClient.lifecycleClassification(
            for: URLError(.timedOut)
        )
        XCTAssertEqual(unavailable.state, .coordinatorUnavailable)
        XCTAssertEqual(unavailable.reasonCode, "coordinator_unavailable")

        let pendingHardware = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "autotune_evidence_required",
                message: "autotune_evidence_required"
            )
        )
        XCTAssertEqual(pendingHardware.state, .coordinatorUnavailable)
        XCTAssertEqual(pendingHardware.reasonCode, "autotune_evidence_required")

        let evidenceRejected = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "autotune_evidence_invalid",
                message: "autotune_evidence_invalid"
            )
        )
        XCTAssertEqual(evidenceRejected.state, .catalogIncompatible)
        XCTAssertEqual(evidenceRejected.reasonCode, "autotune_evidence_invalid")

        let evidenceBinaryMismatch = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "autotune_evidence_binary_version_mismatch",
                message: "autotune_evidence_binary_version_mismatch"
            )
        )
        XCTAssertEqual(evidenceBinaryMismatch.state, .catalogIncompatible)
        XCTAssertEqual(evidenceBinaryMismatch.reasonCode, "autotune_evidence_binary_version_mismatch")

        let uncatalogued = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "autotune_model_uncatalogued",
                message: "autotune_model_uncatalogued"
            )
        )
        XCTAssertEqual(uncatalogued.state, .catalogIncompatible)
        XCTAssertEqual(uncatalogued.reasonCode, "autotune_model_uncatalogued")

        let capExceeded = CoordinatorClient.lifecycleClassification(
            for: CoordinatorAuthError.rejected(
                code: "autotune_model_cap_exceeded",
                message: "autotune_model_cap_exceeded"
            )
        )
        XCTAssertEqual(capExceeded.state, .catalogIncompatible)
        XCTAssertEqual(capExceeded.reasonCode, "autotune_model_cap_exceeded")
    }

    func testCreativeHoldReleaseReauthenticatesAcceptedCoordinatorSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1))
        let client = try await makeClient(status: status, recorder: recorder)
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack", "assigned_id": "creative-session", "heartbeat_interval_s": 30,
        ])
        // Install the same handler installed by an accepted production session.
        await client.reinstallRequestCapacityStateUpdateHandlerForTest()
        await status.setLocalCreativeHold(true)
        try await client.sendHeartbeatForTest()
        let held = await recorder.frames.last { $0["type"] as? String == "heartbeat" }
        XCTAssertEqual(held?["status"] as? String, "unavailable")
        await status.setLocalCreativeHold(false)
        XCTAssertEqual(socket.cancelCount, 1, "A fresh authenticated registration must reopen routing")
        let admission = await status.beginRequestIfAccepting()
        XCTAssertNotNil(admission)
        if let admission { await status.finishRequest(startedAt: admission, completion: nil, failed: false) }
        // The reconnect registration advertises the restored model as ready.
        let replacement = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(replacement)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack", "assigned_id": "creative-reconnected", "heartbeat_interval_s": 30,
        ])
        try await client.sendHeartbeatForTest()
        let restored = await recorder.frames.last { $0["type"] as? String == "heartbeat" }
        XCTAssertEqual(restored?["status"] as? String, "ready")
        // A replayed release does not bounce the newly registered session.
        await status.setLocalCreativeHold(false)
        XCTAssertEqual(replacement.cancelCount, 0)
        await client.stop()
    }

    func testDelayedCreativeRestorationReauthenticatesUnavailableReplacement() async throws {
        try await assertDelayedCreativeRestoration(operatorPaused: false)
    }

    func testDelayedCreativeRestorationPreservesOperatorPause() async throws {
        try await assertDelayedCreativeRestoration(operatorPaused: true)
    }

    private func assertDelayedCreativeRestoration(operatorPaused: Bool) async throws {
        let recorder = CoordinatorFrameRecorder()
        let reloads = DelayedCreativeReloads()
        let status = ProviderStatus(modelID: "fixture", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1))
        let runtime = ModelRuntime(modelID: "fixture", warmSwapEnabled: false,
            loader: { _ in throw CocoaError(.fileReadUnknown) },
            testLoader: { try await reloads.load($0) },
            testCompletion: { _, _ in throw CocoaError(.fileReadUnknown) })
        await runtime.setProviderStatus(status)
        let client = try await makeClient(status: status, recorder: recorder)
        let initial = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(initial)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack", "assigned_id": "creative-initial", "heartbeat_interval_s": 30,
        ])
        await client.reinstallRequestCapacityStateUpdateHandlerForTest()
        let images = LocalImageGeneration(backend: DelayedCreativeFailingBackend(),
            lifecycle: LocalCreativeLifecycle(
                pause: { await status.setLocalCreativeHold(true) }, drain: {},
                unloadLanguage: { try await runtime.unloadForLocalCreativeHold() },
                restoreLanguage: { try await runtime.restoreAfterLocalCreativeHold() },
                resume: { await status.setLocalCreativeHold(false) },
                languageRestoredAfterRelease: { await status.localCreativeLanguageRestoredAfterRelease() }),
            physicalBytes: 16 * 1_073_741_824, availableBytes: { 0 },
            recoveryNanoseconds: 20_000_000)
        let request = try JSONDecoder().decode(LocalImageRequest.self, from: Data(#"{"prompt":"sea"}"#.utf8))
        do { _ = try await images.generate(request); XCTFail("Expected image backend failure") } catch {}
        let exhaustedState = await images.state
        let loadedBeforeRecovery = await runtime.isLoaded
        XCTAssertEqual(exhaustedState, .recoveryRequired)
        XCTAssertFalse(loadedBeforeRecovery)
        XCTAssertEqual(initial.cancelCount, 1)

        let replacement = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(replacement)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack", "assigned_id": "creative-unavailable", "heartbeat_interval_s": 30,
        ])
        await client.reinstallRequestCapacityStateUpdateHandlerForTest()
        try await client.sendHeartbeatForTest()
        let unavailable = await recorder.frames.last { $0["type"] as? String == "heartbeat" }
        XCTAssertEqual(unavailable?["status"] as? String, "unavailable",
            "An unloaded replacement session must never advertise ready")
        if operatorPaused { _ = await client.pauseByOperator() }
        let cancellationsBeforeRecovery = replacement.cancelCount
        await reloads.allowRestoration()
        for _ in 0..<400 {
            if await images.state == .idle { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let recoveredState = await images.state
        let loaded = await runtime.isLoaded
        let paused = await status.operatorPauseFence
        XCTAssertEqual(recoveredState, .idle)
        XCTAssertTrue(loaded)
        XCTAssertEqual(paused, operatorPaused)
        XCTAssertEqual(replacement.cancelCount, cancellationsBeforeRecovery + (operatorPaused ? 0 : 1),
            "Delayed recovery must request fresh authentication unless the operator is paused")
        let recovered = await status.snapshot()
        XCTAssertEqual(recovered.status, operatorPaused ? .unavailable : .ready)
        if !operatorPaused {
            let readySession = FakeProviderWebSocketTask(receiveResults: [])
            await client.setWebSocketForTest(readySession)
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack", "assigned_id": "creative-restored", "heartbeat_interval_s": 30,
            ])
        }
        try await client.sendHeartbeatForTest()
        let finalHeartbeat = await recorder.frames.last { $0["type"] as? String == "heartbeat" }
        XCTAssertEqual(finalHeartbeat?["status"] as? String, operatorPaused ? "unavailable" : "ready")
        let admission = await status.beginRequestIfAccepting()
        XCTAssertEqual(admission != nil, !operatorPaused)
        if let admission { await status.finishRequest(startedAt: admission, completion: nil, failed: false) }
        await client.stop()
    }

    func testCreativeHoldReleaseNeverLiftsOperatorPause() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1))
        let client = try await makeClient(status: status, recorder: recorder)
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack", "assigned_id": "creative-session", "heartbeat_interval_s": 30,
        ])
        await client.reinstallRequestCapacityStateUpdateHandlerForTest()
        await status.setLocalCreativeHold(true)
        _ = await client.pauseByOperator()
        let cancellations = socket.cancelCount
        await status.setLocalCreativeHold(false)
        XCTAssertEqual(socket.cancelCount, cancellations)
        let admission = await status.beginRequestIfAccepting()
        XCTAssertNil(admission)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .unavailable)
        await client.stop()
    }

    func testOperatorPauseAndResumeFenceRequestsAndPublishCoordinatorState() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        let pauseResult = await client.pauseByOperator()
        let pausedSnapshot = await status.snapshot()
        let pausedRequest = await status.beginRequestIfAccepting(requestID: "paused-request")
        XCTAssertEqual(pauseResult, .accepted)
        XCTAssertEqual(pausedSnapshot.status, .unavailable)
        XCTAssertNil(pausedRequest)

        let pauseReplay = await client.pauseByOperator()
        let resumeResult = await client.resumeByOperator()
        let resumedSnapshot = await status.snapshot()
        let resumedRequest = await status.beginRequestIfAccepting(requestID: "resumed-request")
        XCTAssertEqual(pauseReplay, .accepted, "pause replay must be idempotent")
        XCTAssertEqual(resumeResult, .accepted)
        XCTAssertEqual(resumedSnapshot.status, .ready)
        XCTAssertNotNil(resumedRequest)

        let frames = await recorder.frames
        let states = frames.compactMap { frame -> String? in
            guard frame["type"] as? String == "state_update" else { return nil }
            return frame["state"] as? String
        }
        XCTAssertEqual(states, ["draining", "unavailable", "ready"])
    }

    func testOperatorResumePublishesGraceBeforeReadyAndDoesNotRenewOnReplay() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let resumeStore = ProviderLifecycleLeaseStore(
            url: ProviderLifecycleLeaseStore.operatorResumeURL(lifecycleStateURL: fixture.store.url)
        )
        let maintenanceStore = ProviderLifecycleLeaseStore(url: fixture.root.appendingPathComponent("lease.json"))
        let maintenance = try maintenanceStore.acquire(kind: .maintenance, operationID: "update", duration: 120)
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            sendOverride: { frame in
                if frame["reason"] as? String == "operator_resumed" {
                    guard case .valid(let grace) = resumeStore.inspect() else {
                        return XCTFail("resume must publish grace before sending ready")
                    }
                    XCTAssertEqual(grace.expiresWallMilliseconds - grace.issuedWallMilliseconds, 60_000)
                    XCTAssertFalse(try fixture.record().operatorPauseRequested)
                }
            },
            lifecycleStateStore: fixture.store,
            operatorResumeLeaseStore: resumeStore,
            lifecycleOperationID: fixture.operationID
        )
        let paused = await client.pauseByOperator()
        XCTAssertEqual(paused, .accepted)
        let resumed = await client.resumeByOperator()
        XCTAssertEqual(resumed, .accepted)
        guard case .valid(let firstGrace) = resumeStore.inspect() else { return XCTFail("missing grace") }
        let replay = await client.resumeByOperator()
        XCTAssertEqual(replay, .accepted)
        XCTAssertEqual(resumeStore.inspect(), .valid(firstGrace), "unpaused replay must not extend grace")
        XCTAssertEqual(maintenanceStore.inspect(), .valid(maintenance), "resume must not replace updater lease")
        let pausedAgain = await client.pauseByOperator()
        XCTAssertEqual(pausedAgain, .accepted)
        let resumedAgain = await client.resumeByOperator()
        XCTAssertEqual(resumedAgain, .accepted, "a second pause/resume within the window must work")
    }

    func testOperatorResumeGraceFailureLeavesProviderPaused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let invalidURL = root.appendingPathComponent("operator-resume-lease.json")
        try Data("invalid".utf8).write(to: invalidURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: invalidURL.path)
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            operatorResumeLeaseStore: ProviderLifecycleLeaseStore(url: invalidURL)
        )
        let paused = await client.pauseByOperator()
        XCTAssertEqual(paused, .accepted)
        let resumed = await client.resumeByOperator()
        XCTAssertEqual(resumed, .rejected("operator_resume_grace_persistence_failed"))
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .unavailable)
        let fence = await status.operatorPauseFence
        XCTAssertTrue(fence)
    }

    func testOperatorResumeClosesAcceptedSessionSoFreshRegistrationCanRestoreBuyerServing() async throws {
        let recorder = CoordinatorFrameRecorder()
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        await client.setWebSocketForTest(socket)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])

        let pauseResult = await client.pauseByOperator()
        XCTAssertEqual(pauseResult, .accepted)
        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)

        let frames = await recorder.frames
        XCTAssertTrue(frames.contains { frame in
            frame["type"] as? String == "state_update" &&
                frame["reason"] as? String == "operator_resumed"
        })
        XCTAssertGreaterThan(socket.cancelCountSnapshot(), 0)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .ready)
    }

    func testAcceptedStateUpdateAlsoPublishesDiagnosticStatus() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])
        let admissionFrameCount = await recorder.frames.count

        let pauseResult = await client.pauseByOperator()

        XCTAssertEqual(pauseResult, .accepted)
        let frames = await recorder.frames
        let newFrames = Array(frames.dropFirst(admissionFrameCount))
        guard let pauseStateIndex = newFrames.firstIndex(where: { frame in
            frame["type"] as? String == "state_update" &&
                frame["reason"] as? String == "operator_pause_draining"
        }) else {
            XCTFail("missing operator pause state_update in \(newFrames)")
            return
        }
        XCTAssertGreaterThan(newFrames.count, pauseStateIndex + 1)
        let diagnostic = newFrames[pauseStateIndex + 1]
        XCTAssertEqual(diagnostic["type"] as? String, "diagnostic_status")
        XCTAssertEqual(diagnostic["reason"] as? String, "operator_pause_draining")
        XCTAssertEqual(diagnostic["assigned_id"] as? String, "assigned-v1")
    }

    func testDiagnosticStatusFailureDoesNotFailAcceptedStateUpdate() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            sendOverride: { frame in
                await recorder.append(frame)
                if frame["type"] as? String == "diagnostic_status" {
                    throw CoordinatorClientTestError.sendStateUpdateFailed
                }
            }
        )
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])
        let admissionFrameCount = await recorder.frames.count

        let pauseResult = await client.pauseByOperator()

        XCTAssertEqual(pauseResult, .accepted)
        let frames = await recorder.frames
        let newFrames = Array(frames.dropFirst(admissionFrameCount))
        XCTAssertTrue(newFrames.contains { frame in
            frame["type"] as? String == "state_update" &&
                frame["reason"] as? String == "operator_pause_draining"
        }, "state_update should still be sent when diagnostic_status fails: \(newFrames)")
        XCTAssertTrue(newFrames.contains { $0["type"] as? String == "diagnostic_status" })
    }

    func testIdlePrewarmEventIsNotSentBeforeCoordinatorAcceptsSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        await client.sendIdlePrewarmEvent(event: "idle_prewarm_skipped", reason: "idle_prewarmer_disabled")

        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty, "pre-auth idle prewarm event must not race ahead of auth: \(frames)")
    }

    func testWarmSwapCompletionDoesNotSendHeartbeatBeforeCoordinatorAcceptsSession() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.enableWarmSwap = true
        config.wsTunneledMode = true
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { _ in
                try await Task.sleep(nanoseconds: 1_000_000_000)
                throw CancellationError()
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil }
        ))

        await client.start()
        try await Task.sleep(nanoseconds: 10_000_000)
        let swapTask = try await runtime.beginSwap(targetModelID: "model-b")
        try await swapTask.value
        try await Task.sleep(nanoseconds: 50_000_000)
        await client.stop()

        let frames = socket.sentFrames()
        XCTAssertFalse(frames.contains { $0["type"] as? String == "heartbeat" },
                       "pre-auth warm-swap completion must not race a heartbeat ahead of auth: \(frames)")
    }

    func testPreflightAckKeepsRequestIDCorrelation() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        try await client.handleCoordinatorPayloadForTest([
            "type": "preflight",
            "request_id": "req-preflight",
            "estimated_tokens": 100,
        ])

        let frames = await recorder.frames
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0]["type"] as? String, "preflight_ack")
        XCTAssertEqual(frames[0]["request_id"] as? String, "req-preflight")
        XCTAssertEqual(frames[0]["accepted"] as? Bool, true)
        XCTAssertEqual(frames[0]["estimated_wait_ms"] as? Int, 0)
    }

    // Issue #2246: the preflight ack must not wait on the status actor. A
    // status actor held for 3 s (longer than the coordinator's 2 s preflight
    // timeout) must not delay the ack, on either the drainer path or the
    // receive-task fast path.
    func testPreflightAckDoesNotWaitOnStalledStatusActor() async throws {
        let recorder = CoordinatorFrameRecorder()
        let telemetry = StallingWorkloadTelemetryProvider()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            workloadTelemetryProvider: telemetry
        )
        let client = try await makeClient(status: status, recorder: recorder)
        telemetry.stallSeconds.set(3)
        let stall = Task { _ = await status.snapshot() }
        try await Task.sleep(nanoseconds: 200_000_000)

        let start = DispatchTime.now().uptimeNanoseconds
        try await client.handleCoordinatorPayloadForTest([
            "type": "preflight",
            "request_id": "req-stalled",
            "estimated_tokens": 30_000,
        ])
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start
        await stall.value

        XCTAssertLessThan(elapsedNs, 1_000_000_000, "preflight ack waited on the status actor: \(elapsedNs)ns")
        let frames = await recorder.frames
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0]["type"] as? String, "preflight_ack")
        XCTAssertEqual(frames[0]["request_id"] as? String, "req-stalled")
        XCTAssertEqual(frames[0]["accepted"] as? Bool, false)
        XCTAssertEqual(frames[0]["reason"] as? String, "context_exceeds_capacity")
        XCTAssertEqual(frames[0]["max_context_tokens"] as? Int, 20_000)
    }

    func testPreflightAckFastPathAnswersFromReceiveTaskWhileStatusActorStalls() async throws {
        let telemetry = StallingWorkloadTelemetryProvider()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            workloadTelemetryProvider: telemetry
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            useDefaultSendOverride: false
        )
        await status.setState(.draining, reason: "test_draining")
        let preflight = #"{"type":"preflight","request_id":"req-fast","estimated_tokens":100}"#
        let socket = FakeProviderWebSocketTask(receiveResults: [.success(.string(preflight))])
        telemetry.stallSeconds.set(3)
        let stall = Task { _ = await status.snapshot() }
        try await Task.sleep(nanoseconds: 200_000_000)

        let start = DispatchTime.now().uptimeNanoseconds
        try? await client.receiveLoopForTest(socket)
        var ack: [String: Any]?
        while ack == nil, DispatchTime.now().uptimeNanoseconds - start < 1_500_000_000 {
            ack = socket.sentFrames().first { $0["type"] as? String == "preflight_ack" }
            if ack == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start
        await stall.value

        let frame = try XCTUnwrap(ack, "no preflight_ack within 1.5 s while the status actor was stalled")
        XCTAssertLessThan(elapsedNs, 1_500_000_000)
        XCTAssertEqual(frame["request_id"] as? String, "req-fast")
        XCTAssertEqual(frame["accepted"] as? Bool, false)
        XCTAssertEqual(frame["reason"] as? String, "draining")
        XCTAssertEqual(socket.sentFrames().filter { $0["type"] as? String == "preflight_ack" }.count, 1)
    }

    func testPreflightAckReasonsMatchStatus() {
        func ack(_ view: ProviderPreflightView, tokens: Int = 100) -> [String: Any] {
            CoordinatorClient.preflightAck(requestID: "r", estimatedTokens: tokens, view: view)
        }
        let ready = ProviderPreflightView(status: .ready, modelLoaded: true, maxContextTokens: 1_000)
        XCTAssertEqual(ack(ready)["accepted"] as? Bool, true)
        XCTAssertEqual(ack(ready)["estimated_wait_ms"] as? Int, 0)
        XCTAssertEqual(ack(ProviderPreflightView(status: .busy, modelLoaded: true, maxContextTokens: 1_000))["accepted"] as? Bool, true)
        XCTAssertEqual(ack(ready, tokens: 1_001)["reason"] as? String, "context_exceeds_capacity")
        XCTAssertEqual(ack(ready, tokens: 1_001)["max_context_tokens"] as? Int, 1_000)
        XCTAssertEqual(ack(ProviderPreflightView(status: .draining, modelLoaded: true, maxContextTokens: 1_000))["reason"] as? String, "draining")
        XCTAssertEqual(ack(ProviderPreflightView(status: .ready, modelLoaded: false, maxContextTokens: 1_000))["reason"] as? String, "model_not_loaded")
        XCTAssertEqual(ack(ProviderPreflightView(status: .unavailable, modelLoaded: true, maxContextTokens: 1_000))["reason"] as? String, "unhealthy")
        XCTAssertNil(CoordinatorClient.inboundPreflight(.string(#"{"type":"heartbeat_ack","note":"preflight"}"#)))
        XCTAssertEqual(CoordinatorClient.inboundPreflight(.string(#"{"type":"preflight","request_id":"x","estimated_tokens":7}"#))?.estimatedTokens, 7)
    }

    // SPEC-001-R016: the heartbeat and hello carry `warm_models` beside the
    // top-level fields, which keep describing the primary; a busy secondary
    // member never moves the primary's slots_free.
    func testHeartbeatAndHelloCarryWarmModelsAndKeepThePrimarysSlots() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let table = WarmModelTable<WarmFakeRuntime>()
        try table.insertPrimary(modelID: "model-a", runtime: WarmFakeRuntime(memberID: 7_301, modelID: "model-a", hash: "a"))
        let token = try table.beginLoading(modelID: "model-b", pinned: false)
        try table.finishLoading(token: token, runtime: WarmFakeRuntime(memberID: 7_302, modelID: "model-b", hash: "b"))
        table.updateInfo(token: token, .init(maxContextTokens: 8_000, slotsTotal: 3, throughputTPSEstimate: 21, modelHash: String(repeating: "b", count: 64), modelHashAlgorithm: "sha256", modelParamsB: 4))
        _ = try table.beginLoading(modelID: "model-c", pinned: false)
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(status: status, recorder: recorder, warmModels: table)
        await client.setWebSocketForTest(FakeProviderWebSocketTask(receiveResults: []))

        let lease = try table.lease(servedModelID: "model-b")
        guard case .admitted(let startedAt) = await status.admitRequest(requestID: "secondary", warmMember: "model-b") else {
            return XCTFail("secondary request was not admitted")
        }
        try await client.sendHeartbeatBoundedForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last { $0["type"] as? String == "heartbeat" })
        XCTAssertEqual(heartbeat["slots_free"] as? Int, 2)
        XCTAssertEqual(heartbeat["slots_total"] as? Int, 2)
        let entries = try XCTUnwrap(heartbeat["warm_models"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["model_id"] as? String }, ["model-a", "model-b", "model-c"])
        XCTAssertEqual(entries[0]["primary"] as? Bool, true)
        XCTAssertEqual(entries[0]["state"] as? String, "warm")
        XCTAssertEqual(entries[0]["slots_free"] as? Int, heartbeat["slots_free"] as? Int)
        XCTAssertEqual(entries[0]["slots_total"] as? Int, heartbeat["slots_total"] as? Int)
        XCTAssertEqual(entries[0]["max_context_tokens"] as? Int, heartbeat["max_context_tokens"] as? Int)
        XCTAssertEqual(entries[1]["primary"] as? Bool, false)
        XCTAssertEqual(entries[1]["state"] as? String, "warm")
        XCTAssertEqual(entries[1]["slots_total"] as? Int, 3)
        XCTAssertEqual(entries[1]["slots_free"] as? Int, 2)
        XCTAssertEqual(entries[1]["max_context_tokens"] as? Int, 8_000)
        XCTAssertEqual(entries[1]["model_hash"] as? String, String(repeating: "b", count: 64))
        XCTAssertEqual(entries[2]["state"] as? String, "loading")
        XCTAssertNil(entries[2]["slots_free"])

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "secondary", warmMember: "model-b")
        lease.release()
        // A legacy hello declares no supported_models, so the coordinator
        // allows its top-level model alone (SPEC-002-R011): the primary.
        let hello = await client.helloMessage()
        let helloEntries = try XCTUnwrap(hello["warm_models"] as? [[String: Any]])
        XCTAssertEqual(helloEntries.map { $0["model_id"] as? String }, [hello["model_id"] as? String])
        XCTAssertEqual(helloEntries[0]["slots_free"] as? Int, 2)
    }

    /// The cross-language `warm_models` contract (SPEC-001-R016/R018,
    /// SPEC-002-R011): a heartbeat rendered while both members are busy,
    /// checked into `test/fixtures/warm-models/` and decoded by the
    /// coordinator's own parser in `internal/ws`
    /// (`TestWarmModelsContractFixtureIsAccepted`). Regenerate with
    /// `WARM_MODELS_CONTRACT_WRITE=1`.
    func testContendedHeartbeatPrimaryEntryMatchesTopLevelContract() async throws {
        let hash = { (c: Character) in String(repeating: c, count: 64) }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2, throughputTPSEstimate: 40),
            modelHash: hash("a"),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1
        )
        let table = WarmModelTable<WarmFakeRuntime>()
        try table.insertPrimary(modelID: "model-a", runtime: WarmFakeRuntime(memberID: 1, modelID: "model-a", hash: "a"))
        let token = try table.beginLoading(modelID: "model-b", pinned: true)
        try table.finishLoading(token: token, runtime: WarmFakeRuntime(memberID: 2, modelID: "model-b", hash: "b"))
        table.updateInfo(token: token, .init(
            maxContextTokens: 8_000, slotsTotal: 3, throughputTPSEstimate: 30, modelHash: hash("b"),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1, modelParamsB: 4))
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: status, recorder: recorder, warmModels: table, supportedModels: ["model-a", "model-b"])
        await client.setWebSocketForTest(FakeProviderWebSocketTask(receiveResults: []))
        let second: UInt64 = 1_000_000_000
        await client.setWarmSetContentionForTest(WarmSetContentionWindow(
            wallNanoseconds: 10 * second,
            busyNanoseconds: [1: 3 * second, 2: 6 * second],
            waitNanoseconds: [1: 3 * second, 2: second]))

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        try await client.sendHeartbeatBoundedForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last { $0["type"] as? String == "heartbeat" })
        let entries = try XCTUnwrap(heartbeat["warm_models"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["model_id"] as? String }, ["model-a", "model-b"])
        // Both members busy: the primary's contended estimate on both sides.
        XCTAssertEqual(heartbeat["throughput_tps_estimate"] as? Double, 20)
        XCTAssertEqual(entries[1]["throughput_tps_estimate"] as? Double, 25.7)
        for key in WarmModelsWire.primaryFieldKeys {
            let top = heartbeat[key].flatMap { $0 is NSNull ? nil : $0 }
            XCTAssertEqual(
                try top.map { try JSONSerialization.data(withJSONObject: [$0], options: .sortedKeys) },
                try entries[0][key].map { try JSONSerialization.data(withJSONObject: [$0], options: .sortedKeys) }, key)
        }
        XCTAssertEqual(entries[0]["slots_total"] as? Int, heartbeat["slots_total"] as? Int)
        XCTAssertEqual(entries[0]["slots_free"] as? Int, heartbeat["slots_free"] as? Int)

        let rendered: [String: Any] = [
            "supported_models": try XCTUnwrap(auth["supported_models"]),
            "heartbeat": Self.contractFields(heartbeat, Self.contractHeartbeatKeys),
        ]
        try assertMatchesContractFixture("contended-heartbeat-v1.json", rendered)
    }

    // MARK: SPEC-001-R016 cross-language contract fixtures

    /// The heartbeat fields the coordinator's heartbeat parser reads.
    private static let contractHeartbeatKeys = WarmModelsWire.primaryFieldKeys + [
        "type", "status", "ram_gb", "max_concurrency", "slots_free", "slots_total", "loading",
        "requests_served_since_last", "avg_latency_ms_since_last", "throughput_tps_since_last", "warm_models",
    ]

    /// The `hello` / `auth_request` fields `warm_models` is checked against.
    private static let contractHandshakeKeys = WarmModelsWire.primaryFieldKeys + [
        "type", "stage", "ram_gb", "max_concurrency", "supported_models", "publishes_supported_models", "warm_models",
    ]

    private static func contractFields(_ frame: [String: Any], _ keys: [String]) -> [String: Any] {
        frame.filter { keys.contains($0.key) }
    }

    private static func contractFixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../test/fixtures/warm-models/\(name)").standardizedFileURL
    }

    /// Compares a provider-rendered contract with its checked-in fixture,
    /// which the coordinator's decoders read in `internal/ws`
    /// (`warm_models_contract_test.go`). `WARM_MODELS_CONTRACT_WRITE=1`
    /// rewrites the fixture first.
    private func assertMatchesContractFixture(
        _ name: String, _ rendered: [String: Any], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let fixture = Self.contractFixtureURL(name)
        if ProcessInfo.processInfo.environment["WARM_MODELS_CONTRACT_WRITE"] == "1" {
            try FileManager.default.createDirectory(at: fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: rendered, options: [.sortedKeys, .prettyPrinted]).write(to: fixture)
        }
        let golden = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture))
        // The memory and chip classes are this Mac's, not the contract's.
        func portable(_ value: Any) -> Any {
            switch value {
            case let object as [String: Any]:
                return object.filter { !["ram_gb", "ram_class_gb", "chip_class"].contains($0.key) }.mapValues(portable)
            case let array as [Any]:
                return array.map(portable)
            default:
                return value
            }
        }
        XCTAssertEqual(
            String(decoding: try JSONSerialization.data(withJSONObject: portable(golden), options: .sortedKeys), as: UTF8.self),
            String(decoding: try JSONSerialization.data(withJSONObject: portable(rendered), options: .sortedKeys), as: UTF8.self),
            "the provider's frames drifted from the coordinator contract fixture \(name)", file: file, line: line)
    }

    // MARK: SPEC-001-R016 promotion on the wire

    /// One warm set mid-promotion: `model-a` primary, `model-b` warm and
    /// about to be promoted, `model-c` loading.
    private struct PromotionRig {
        let status: ProviderStatus
        let table: WarmModelTable<WarmFakeRuntime>
        let recorder: CoordinatorFrameRecorder
        let client: CoordinatorClient
        let tokenA: UInt64
        let tokenB: UInt64
        static let members: Set<String> = ["model-a", "model-b", "model-c"]
        static func hash(_ c: Character) -> String { String(repeating: c, count: 64) }
        static let infoA = WarmModelMemberInfo(
            maxContextTokens: 20_000, slotsTotal: 2, throughputTPSEstimate: 40, modelHash: hash("a"),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1, modelParamsB: 8)
        static let infoB = WarmModelMemberInfo(
            maxContextTokens: 8_000, slotsTotal: 3, throughputTPSEstimate: 30, modelHash: hash("b"),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1, modelParamsB: 4)

        /// The provider status names `model-b` primary: the one step that
        /// switches the wire.
        func switchStatus() async {
            await status.promoteWarmPrimary(
                memberKey: WarmModelTable<WarmFakeRuntime>.memberKey(token: tokenB), modelID: "model-b",
                modelHash: Self.hash("b"), modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1,
                weightsManifestSHA256: nil, maxContextTokens: 8_000, maxConcurrency: 3)
        }

        /// The auth initial stage and a heartbeat, as the coordinator would
        /// receive them now.
        func frames() async throws -> [(String, [String: Any])] {
            let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
            try await client.sendHeartbeatBoundedForTest()
            let recorded = await recorder.frames
            let heartbeat = try XCTUnwrap(recorded.last { $0["type"] as? String == "heartbeat" })
            return [("auth_request", auth), ("heartbeat", heartbeat)]
        }
    }

    private func promotionRig() async throws -> PromotionRig {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2, throughputTPSEstimate: 40),
            modelHash: PromotionRig.hash("a"),
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1
        )
        let table = WarmModelTable<WarmFakeRuntime>()
        let tokenA = try table.insertPrimary(modelID: "model-a", runtime: WarmFakeRuntime(memberID: 1, modelID: "model-a", hash: "a"))
        let tokenB = try table.beginLoading(modelID: "model-b", pinned: true)
        try table.finishLoading(token: tokenB, runtime: WarmFakeRuntime(memberID: 2, modelID: "model-b", hash: "b"))
        table.updateInfo(token: tokenB, PromotionRig.infoB)
        _ = try table.beginLoading(modelID: "model-c", pinned: false)
        await status.setPrimaryWarmMember(WarmModelTable<WarmFakeRuntime>.memberKey(token: tokenA))
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: status, recorder: recorder, warmModels: table, supportedModels: ["model-a", "model-b", "model-c"])
        await client.setWebSocketForTest(FakeProviderWebSocketTask(receiveResults: []))
        await client.setWarmSetContentionForTest(nil)
        return PromotionRig(
            status: status, table: table, recorder: recorder, client: client, tokenA: tokenA, tokenB: tokenB)
    }

    /// Every warm member listed exactly once, exactly one primary, first,
    /// and it is the model the top-level fields name.
    private func assertOneAgreeingPrimary(
        _ frame: [String: Any], _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let entries = try XCTUnwrap(frame["warm_models"] as? [[String: Any]], label, file: file, line: line)
        let ids = entries.compactMap { $0["model_id"] as? String }
        XCTAssertEqual(ids.count, Set(ids).count, "\(label): a member is listed twice: \(ids)", file: file, line: line)
        XCTAssertEqual(Set(ids), PromotionRig.members, "\(label): a member is missing: \(ids)", file: file, line: line)
        XCTAssertEqual(entries.filter { $0["primary"] as? Bool == true }.count, 1, "\(label): primaries", file: file, line: line)
        XCTAssertEqual(entries.first?["primary"] as? Bool, true, "\(label): primary first", file: file, line: line)
        XCTAssertEqual(entries.first?["model_id"] as? String, frame["model_id"] as? String,
                       "\(label): primary entry vs top-level model_id", file: file, line: line)
    }

    /// SPEC-001-R016: a promotion marks the new primary in the table, then
    /// the provider status names it, then the demoted member publishes its
    /// info. A frame built after each step lists every member once, with one
    /// primary that is the top-level model: the wire switches in the
    /// provider-status step alone.
    func testFramesBuiltBetweenThePromotionStepsKeepEveryMemberAndOnePrimary() async throws {
        let rig = try await promotionRig()
        var topLevel: [String] = []
        func check(_ step: String) async throws {
            for (kind, frame) in try await rig.frames() {
                try assertOneAgreeingPrimary(frame, "\(step) \(kind)")
                if kind == "heartbeat" { topLevel.append(frame["model_id"] as? String ?? "") }
            }
        }
        try await check("before")
        _ = try rig.table.promote(modelID: "model-b")
        try await check("table_promoted")
        await rig.switchStatus()
        try await check("status_switched")
        rig.table.updateInfo(token: rig.tokenA, PromotionRig.infoA)
        try await check("demoted_info_published")
        XCTAssertEqual(topLevel, ["model-a", "model-a", "model-b", "model-b"])

        // A legacy hello declares its top-level model alone: one entry, the
        // primary the top level names.
        let hello = await rig.client.helloMessage()
        let helloEntries = try XCTUnwrap(hello["warm_models"] as? [[String: Any]])
        XCTAssertEqual(helloEntries.map { $0["model_id"] as? String }, ["model-b"])
        XCTAssertEqual(hello["model_id"] as? String, "model-b")
    }

    /// The same, through `WarmSetBoot.promoteInSwapTurn` itself: a frame is
    /// rendered at every await the promotion makes (each member-info read
    /// and both sides of the provider-status switch in the handoff).
    func testFramesBuiltAtEveryAwaitOfAPromotionKeepEveryMemberAndOnePrimary() async throws {
        let rig = try await promotionRig()
        let rendered = PromotionFrames()
        let render: @Sendable (String) async -> Void = { label in
            await rendered.append(label, (try? await rig.frames()) ?? [])
        }
        let loader = WarmModelLoader(
            table: rig.table, budget: SharedModelMemoryBudget(), limitBytes: { Int.max / 4 }, idlePollNanoseconds: 1_000_000
        ) { spec in WarmFakeRuntime(memberID: 99, modelID: spec.modelID, hash: "x") }
        let boot = WarmSetBoot(
            table: rig.table, loader: loader, supportedModels: Array(PromotionRig.members),
            loadSpec: { WarmModelLoadSpec(modelID: $0, estimatedResidentBytes: 1, minimumRowKVBytes: 0) },
            memberInfo: { runtime in
                await render("member_info \(runtime.memoryBudgetMemberID)")
                return runtime.memoryBudgetMemberID == 1 ? PromotionRig.infoA : PromotionRig.infoB
            },
            primaryHandoff: { _, _ in
                await render("handoff_before_status")
                await rig.switchStatus()
                await render("handoff_after_status")
            },
            log: { _ in })
        await boot.runSwapTurn { try? await boot.promoteInSwapTurn("model-b") }
        await render("done")
        let all = await rendered.all
        XCTAssertEqual(all.map(\.0), [
            "member_info 1", "handoff_before_status", "handoff_after_status", "member_info 1", "done",
        ])
        for (label, frames) in all {
            XCTAssertEqual(frames.count, 2, label)
            for (kind, frame) in frames { try assertOneAgreeingPrimary(frame, "\(label) \(kind)") }
        }
        let heartbeatIDs = all.map { $0.1.last?.1["model_id"] as? String }
        XCTAssertEqual(heartbeatIDs, ["model-a", "model-a", "model-b", "model-b", "model-b"])
        // The demoted member's info was on the table before the status switch.
        XCTAssertEqual(rig.table.views.value.first { $0.modelID == "model-a" }?.info, PromotionRig.infoA)
    }

    /// The cross-language handshake contract: `warm_models` on the
    /// `auth_request` initial stage (with its `supported_models`) and on a
    /// legacy `hello`, as `ParseAuthRequest` / `ParseHello` read them
    /// (`TestWarmModelsContractHandshakesAreAccepted`).
    func testHandshakeWarmModelsMatchTheContractFixture() async throws {
        let rig = try await promotionRig()
        let auth = await rig.client.authInitialMessage(attempt: Tier2AuthAttempt())
        let hello = await rig.client.helloMessage()
        XCTAssertEqual((auth["warm_models"] as? [[String: Any]])?.count, 3)
        XCTAssertEqual((hello["warm_models"] as? [[String: Any]])?.count, 1)
        try assertMatchesContractFixture("provider-handshakes-v1.json", [
            "auth_request": Self.contractFields(auth, Self.contractHandshakeKeys),
            "hello": Self.contractFields(hello, Self.contractHandshakeKeys),
        ])
    }

    /// The cross-language heartbeat contract at the three instants a member
    /// changes state: a further member loading, a further member evicting,
    /// and the promotion instant (the provider status names the new primary,
    /// the demoted member has not yet published its info). The coordinator
    /// parses each (`TestWarmModelsContractHeartbeatTransitionsAreAccepted`).
    func testHeartbeatsAtMemberTransitionsMatchTheContractFixture() async throws {
        func heartbeat(_ rig: PromotionRig) async throws -> [String: Any] {
            let frames = try await rig.frames()
            let frame = try XCTUnwrap(frames.last { $0.0 == "heartbeat" }?.1)
            try assertOneAgreeingPrimary(frame, "heartbeat")
            return Self.contractFields(frame, Self.contractHeartbeatKeys)
        }
        let loading = try await promotionRig()
        let midLoad = try await heartbeat(loading)

        let evicting = try await promotionRig()
        _ = try evicting.table.beginEvicting(modelID: "model-b", allowPinned: true)
        let midEviction = try await heartbeat(evicting)

        let promoting = try await promotionRig()
        _ = try promoting.table.promote(modelID: "model-b")
        await promoting.switchStatus()
        let promotionInstant = try await heartbeat(promoting)

        let states = { (frame: [String: Any]) in
            (frame["warm_models"] as? [[String: Any]] ?? []).map { "\($0["model_id"] ?? ""):\($0["state"] ?? "")" }
        }
        XCTAssertEqual(states(midLoad), ["model-a:warm", "model-b:warm", "model-c:loading"])
        XCTAssertEqual(states(midEviction), ["model-a:warm", "model-b:evicting", "model-c:loading"])
        XCTAssertEqual(states(promotionInstant), ["model-b:warm", "model-a:warm", "model-c:loading"])
        try assertMatchesContractFixture("heartbeat-transitions-v1.json", [
            "supported_models": Array(PromotionRig.members).sorted(),
            "mid_load": midLoad,
            "mid_eviction": midEviction,
            "promotion_instant": promotionInstant,
        ])
    }

    /// The cross-language `model_not_loaded` contract: a dispatch naming no
    /// `warm` member is refused on the preflight ack, on the WebSocket end
    /// frame and on the HTTP-forwarded path, each as the provider renders it
    /// (`TestWarmModelsContractModelNotLoadedIsClassified`).
    func testModelNotLoadedRefusalsMatchTheContractFixture() async throws {
        let rig = try await promotionRig()
        let ack = CoordinatorClient.preflightAck(
            requestID: "req-not-loaded", estimatedTokens: 64,
            view: ProviderPreflightView(status: .ready, modelLoaded: true, maxContextTokens: 20_000),
            servedModelID: .some("model-c"), warmModels: rig.table.views.value, primaryNames: ["model-a"])
        let refusal: APIError
        do {
            let lease = try WarmModelRoute.lease(rig.table, servedModelID: "model-c", primaryNames: ["model-a"])
            lease.release()
            return XCTFail("a loading member was leased")
        } catch let error as APIError {
            refusal = error
        }
        let end = InferenceRelay.errorEndFrame(requestID: "req-not-loaded", error: refusal, chunksSent: 0)
        XCTAssertEqual(ack["reason"] as? String, "model_not_loaded")
        XCTAssertEqual(end["status"] as? String, "error_model_not_loaded")
        XCTAssertEqual(refusal.status, 503)
        try assertMatchesContractFixture("model-not-loaded-v1.json", [
            "preflight_ack": ack,
            "inference_response_end": end,
            "http": ["status": refusal.status, "body": refusal.envelope] as [String: Any],
        ])
    }

    /// The coordinator-rendered dispatch frames (`preflight`, the plain,
    /// relay-blind and encrypted `inference_request`, and the HTTP
    /// `X-MacProvider-Served-Model` header), written by the coordinator's own
    /// renderers in `TestWarmModelsContractCoordinatorDispatch`, each lease the
    /// member they name through the provider's own readers.
    func testCoordinatorDispatchFixtureLeasesTheNamedMember() async throws {
        let rig = try await promotionRig()
        let fixture = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: Self.contractFixtureURL("coordinator-dispatch-v1.json")))
                as? [String: Any])
        let served = try XCTUnwrap(fixture["served_model_id"] as? String)
        XCTAssertEqual(served, "model-b")

        let preflightText = String(decoding: try JSONSerialization.data(
            withJSONObject: try XCTUnwrap(fixture["preflight"])), as: UTF8.self)
        let preflight = try XCTUnwrap(CoordinatorClient.inboundPreflight(.string(preflightText)))
        XCTAssertEqual(preflight.servedModelID, .some(served))
        let ack = CoordinatorClient.preflightAck(
            requestID: preflight.requestID, estimatedTokens: preflight.estimatedTokens,
            view: ProviderPreflightView(status: .ready, modelLoaded: true, maxContextTokens: 20_000),
            servedModelID: preflight.servedModelID, warmModels: rig.table.views.value, primaryNames: ["model-a"])
        XCTAssertEqual(ack["accepted"] as? Bool, true, "\(ack)")

        for kind in ["inference_request", "inference_request_relay_blind", "inference_request_encrypted"] {
            let frame = try XCTUnwrap(fixture[kind] as? [String: Any], kind)
            XCTAssertEqual(frame["type"] as? String, "inference_request", kind)
            let lease = try InferenceRelay.warmServingLease(
                rig.table, servedModelWire: frame["served_model_id"], primaryNames: ["model-a"])
            XCTAssertEqual(lease.modelID, served, kind)
            XCTAssertFalse(lease.primary, kind)
            lease.release()
        }
        let encrypted = try XCTUnwrap(fixture["inference_request_encrypted"] as? [String: Any])
        XCTAssertEqual(encrypted["encrypted"] as? Bool, true)
        XCTAssertNil(encrypted["body"], "the encrypted frame carries no plaintext body")

        let header = try XCTUnwrap(fixture["served_model_header"] as? [String: Any])
        XCTAssertEqual(header["name"] as? String, WarmModelRoute.servedModelHeaderName)
        let headerLease = try RouterHandler.warmServingLease(
            rig.table, servedModelHeader: header["value"] as? String, local: false, bodyModel: "model-a",
            primaryNames: ["model-a"])
        XCTAssertEqual(headerLease.modelID, served)
        headerLease.release()
    }

    func testNoWarmSetSendsNoWarmModels() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(status: status, recorder: recorder)
        await client.setWebSocketForTest(FakeProviderWebSocketTask(receiveResults: []))
        try await client.sendHeartbeatBoundedForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last { $0["type"] as? String == "heartbeat" })
        XCTAssertNil(heartbeat["warm_models"])
        XCTAssertEqual(heartbeat["slots_free"] as? Int, 2)
        let hello = await client.helloMessage()
        XCTAssertNil(hello["warm_models"])
    }

    func testPreflightCellTracksStatusChanges() async {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        XCTAssertEqual(status.preflightCell.value, ProviderPreflightView(status: .ready, modelLoaded: true, maxContextTokens: 20_000))
        await status.setState(.draining, reason: "test")
        XCTAssertEqual(status.preflightCell.value.status, .draining)
        await status.completeTargetSwap(modelID: "model-b", modelHash: nil, maxContextTokens: 8_000)
        XCTAssertEqual(status.preflightCell.value.maxContextTokens, 8_000)
        let snapshot = await status.snapshot()
        XCTAssertEqual(status.preflightCell.value.modelLoaded, snapshot.modelLoaded)
        XCTAssertEqual(status.preflightCell.value.maxContextTokens, snapshot.capacity.maxContextTokens)
    }

    func testNativeMTPCanaryRequestUsesDedicatedResultCarrier() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-native-mtp",
            "heartbeat_interval_s": 30,
        ])
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())

        _ = try await waitForFrame(recorder, after: initialCount, type: "native_mtp_canary_result_v1")
        let frames = await recorder.frames.dropFirst(initialCount)
        XCTAssertEqual(frames.count, 1)
        let result = try XCTUnwrap(frames.first)
        XCTAssertEqual(result["type"] as? String, "native_mtp_canary_result_v1")
        XCTAssertEqual(result["provider_id"] as? String, "provider-test")
        XCTAssertEqual(result["assigned_id"] as? String, "assigned-native-mtp")
        XCTAssertEqual(result["request_digest"] as? String, String(repeating: "6", count: 64))
        XCTAssertNotEqual(result["result_digest"] as? String, result["request_digest"] as? String)
        XCTAssertEqual(result["target_generation"] as? Int, 7)
        XCTAssertEqual(result["provider_revision"] as? String, "provider-rev-a")
        XCTAssertEqual(result["runtime_revision"] as? String, "mlx-rev-a")
        XCTAssertEqual(result["challenge_id"] as? String, "challenge-a")
        XCTAssertEqual(result["challenge_bank_sha256"] as? String, String(repeating: "4", count: 64))
        XCTAssertEqual(result["native_mtp_runtime_tuple_sha256"] as? String, Self.nativeMTPRuntimeTupleSHA256)
        XCTAssertEqual(result["terminal_reason"] as? String, "inconclusive")
        XCTAssertEqual(result["actual_decode_path"] as? String, "unavailable")
        XCTAssertFalse(frames.contains { frame in
            frame["type"] as? String == "heartbeat" || frame["type"] as? String == "state_update"
        })
        XCTAssertNil(result["usage"])
        XCTAssertNil(result["receipt"])
    }

    func testNativeMTPCanaryRequestRejectsUnknownAccountingFields() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-native-mtp",
            "heartbeat_interval_s": 30,
        ])
        let initialCount = await recorder.frames.count
        var request = Self.nativeMTPCanaryRequest()
        request["usage"] = ["total_tokens": 1]

        try await client.handleCoordinatorPayloadForTest(request)

        let frames = await recorder.frames.dropFirst(initialCount)
        XCTAssertEqual(frames.first?["type"] as? String, "nak")
        XCTAssertEqual(frames.first?["in_reply_to"] as? String, "native_mtp_canary_request_v1")
    }

    // MARK: Issue #2404 detached, bounded native-MTP canary

    /// A canary result the provider would accept from a working probe.
    private static func passingNativeMTPCanaryResult(
        _ request: CoordinatorClient.NativeMTPCanaryRequestPayload
    ) -> CoordinatorClient.NativeMTPCanaryResultPayload {
        let counters = request.expectedCounters
        let digest = CoordinatorClient.nativeMTPCanaryResultDigest(
            requestID: request.requestID,
            providerID: request.providerID,
            assignedID: request.assignedID,
            requestDigest: request.requestDigest,
            targetGeneration: request.targetGeneration,
            providerRevision: request.providerRevision,
            runtimeRevision: request.runtimeRevision,
            challengeID: request.challengeID,
            challengeBankSHA256: request.challengeBankSHA256,
            nonce: request.nonce,
            nativeMTPRuntimeTupleSHA256: request.nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: request.expectedTokenIDSHA256,
            actualTokenIDSHA256: request.expectedTokenIDSHA256,
            terminalReason: "passed",
            counters: counters,
            committedStateSHA256: request.expectedCommittedStateSHA256,
            actualDecodePath: "native_mtp",
            fallbackUsed: false,
            runtimeTuple: request.runtimeTuple,
            diagnostic: nil
        )
        return CoordinatorClient.NativeMTPCanaryResultPayload(
            requestID: request.requestID,
            providerID: request.providerID,
            assignedID: request.assignedID,
            requestDigest: request.requestDigest,
            resultDigest: digest,
            targetGeneration: request.targetGeneration,
            providerRevision: request.providerRevision,
            runtimeRevision: request.runtimeRevision,
            challengeID: request.challengeID,
            challengeBankSHA256: request.challengeBankSHA256,
            nonce: request.nonce,
            nativeMTPRuntimeTupleSHA256: request.nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: request.expectedTokenIDSHA256,
            actualTokenIDSHA256: request.expectedTokenIDSHA256,
            terminalReason: "passed",
            counters: counters,
            committedStateSHA256: request.expectedCommittedStateSHA256,
            actualDecodePath: "native_mtp",
            fallbackUsed: false,
            runtimeTuple: request.runtimeTuple,
            diagnostic: nil
        )
    }

    /// Runs until cancelled, like a probe stuck on scheduler admission.
    private static func stuckNativeMTPCanaryExecutor(
        started: LockedBox<Int>,
        cancelled: LockedBox<Bool>
    ) -> CoordinatorClient.NativeMTPCanaryExecutor {
        { request in
            started.update { $0 += 1 }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            cancelled.set(true)
            return passingNativeMTPCanaryResult(request)
        }
    }

    private func makeNativeMTPCanaryClient(
        recorder: CoordinatorFrameRecorder,
        executor: @escaping CoordinatorClient.NativeMTPCanaryExecutor
    ) async throws -> CoordinatorClient {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, nativeMTPCanaryExecutor: executor)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-native-mtp",
            "heartbeat_interval_s": 30,
        ])
        return client
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<2_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("condition not met")
    }

    func testNativeMTPCanaryStuckProbeRepliesBeforeExpiryAndDoesNotBlockLaterFrames() async throws {
        let recorder = CoordinatorFrameRecorder()
        let started = LockedBox(0)
        let cancelled = LockedBox(false)
        let client = try await makeNativeMTPCanaryClient(
            recorder: recorder,
            executor: Self.stuckNativeMTPCanaryExecutor(started: started, cancelled: cancelled)
        )
        await client.setNativeMTPCanaryReplyMarginForTest(seconds: 2)
        let initialCount = await recorder.frames.count
        let formatter = ISO8601DateFormatter()
        let issued = Date()
        let expiry = issued.addingTimeInterval(6)
        var request = Self.nativeMTPCanaryRequest()
        request["issued_at"] = formatter.string(from: issued)
        request["expires_at"] = formatter.string(from: expiry)

        try await client.handleCoordinatorPayloadForTest(request)
        // The handler returned with the probe still running; an unrelated
        // control frame behind it is answered while the canary runs.
        try await client.handleCoordinatorPayloadForTest(["type": "unrelated_control_frame_2404"])
        let nak = try await waitForFrame(recorder, after: initialCount, type: "nak")
        XCTAssertEqual(nak["in_reply_to"] as? String, "unrelated_control_frame_2404")
        try await waitUntil { started.get() == 1 }
        let stillRunning = await client.nativeMTPCanaryInFlightForTest()
        XCTAssertTrue(stillRunning)
        let resultsBeforeDeadline = await recorder.frames.dropFirst(initialCount)
            .filter { $0["type"] as? String == "native_mtp_canary_result_v1" }
        XCTAssertTrue(resultsBeforeDeadline.isEmpty)

        var reply: [String: Any] = [:]
        for _ in 0..<2_000 {
            if let frame = await recorder.frames.dropFirst(initialCount)
                .first(where: { $0["type"] as? String == "native_mtp_canary_result_v1" }) {
                reply = frame
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let repliedAt = Date()
        XCTAssertLessThan(repliedAt, try XCTUnwrap(formatter.date(from: request["expires_at"] as! String)))
        XCTAssertEqual(reply["terminal_reason"] as? String, "inconclusive")
        XCTAssertEqual(reply["actual_decode_path"] as? String, "unavailable")
        XCTAssertEqual(reply["diagnostic"] as? String, "native MTP canary deadline: probe did not finish")
        XCTAssertEqual(reply["request_digest"] as? String, String(repeating: "6", count: 64))
        try await waitUntil { cancelled.get() }
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        // The probe's late result is never sent after the deadline reply.
        try await Task.sleep(nanoseconds: 50_000_000)
        let results = await recorder.frames.dropFirst(initialCount)
            .filter { $0["type"] as? String == "native_mtp_canary_result_v1" }
        XCTAssertEqual(results.count, 1)
    }

    /// Issue #2404: a variant bank entry's challenge id makes the provider's
    /// own cache namespace 133 bytes; 1.8.289 refused the request with
    /// `invalid_message` at its 128-byte bound.
    func testNativeMTPCanaryAcceptsAVariantLengthCacheNamespace() async throws {
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeNativeMTPCanaryClient(recorder: recorder) { request in
            Self.passingNativeMTPCanaryResult(request)
        }
        let initialCount = await recorder.frames.count
        let namespace = "native_mtp:" + String(repeating: "7", count: 64)
            + ":native-mtp-selftest-glm53-flash-0001-variant-f4215a95296e"
        XCTAssertEqual(namespace.utf8.count, 133)
        var request = Self.nativeMTPCanaryRequest()
        request["cache_namespace"] = namespace
        var tuple = Self.nativeMTPRuntimeTuple()
        tuple["cache_namespace"] = namespace
        request["runtime_tuple"] = tuple

        try await client.handleCoordinatorPayloadForTest(request)

        let result = try await waitForFrame(recorder, after: initialCount, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(result["terminal_reason"] as? String, "passed")
        let naks = await recorder.frames.dropFirst(initialCount).filter { $0["type"] as? String == "nak" }
        XCTAssertTrue(naks.isEmpty)
        let tooLong = "native_mtp:" + String(repeating: "7", count: 64) + ":" + String(repeating: "c", count: 129)
        var refused = Self.nativeMTPCanaryRequest()
        refused["cache_namespace"] = tooLong
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        let beforeRefused = await recorder.frames.count
        try await client.handleCoordinatorPayloadForTest(refused)
        let nak = try await waitForFrame(recorder, after: beforeRefused, type: "nak")
        XCTAssertEqual(nak["in_reply_to"] as? String, "native_mtp_canary_request_v1")
    }

    func testNativeMTPCanaryWorkingProbeReturnsItsResult() async throws {
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeNativeMTPCanaryClient(recorder: recorder) { request in
            Self.passingNativeMTPCanaryResult(request)
        }
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())

        let result = try await waitForFrame(recorder, after: initialCount, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(result["terminal_reason"] as? String, "passed")
        XCTAssertEqual(result["actual_decode_path"] as? String, "native_mtp")
        XCTAssertEqual(result["fallback_used"] as? Bool, false)
        XCTAssertNil(result["diagnostic"])
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        let frames = await recorder.frames.dropFirst(initialCount)
        XCTAssertEqual(frames.count, 1)
    }

    func testNativeMTPCanarySessionEndCancelsProbeAndDropsReply() async throws {
        let recorder = CoordinatorFrameRecorder()
        let started = LockedBox(0)
        let cancelled = LockedBox(false)
        let client = try await makeNativeMTPCanaryClient(
            recorder: recorder,
            executor: Self.stuckNativeMTPCanaryExecutor(started: started, cancelled: cancelled)
        )
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())
        try await waitUntil { started.get() == 1 }
        await client.cleanupConnectionForTest()

        try await waitUntil { cancelled.get() }
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        let results = await recorder.frames.dropFirst(initialCount)
            .filter { $0["type"] as? String == "native_mtp_canary_result_v1" }
        XCTAssertTrue(results.isEmpty)
    }

    func testNativeMTPCanarySecondRequestWhileRunningGetsBusyReply() async throws {
        let recorder = CoordinatorFrameRecorder()
        let started = LockedBox(0)
        let cancelled = LockedBox(false)
        let client = try await makeNativeMTPCanaryClient(
            recorder: recorder,
            executor: Self.stuckNativeMTPCanaryExecutor(started: started, cancelled: cancelled)
        )
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())
        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())

        // The busy reply is sent before the second handler returns.
        let frames = await recorder.frames.dropFirst(initialCount)
        let busy = try XCTUnwrap(frames.first { $0["type"] as? String == "native_mtp_canary_result_v1" })
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(busy["terminal_reason"] as? String, "inconclusive")
        XCTAssertEqual(busy["actual_decode_path"] as? String, "unavailable")
        XCTAssertEqual(busy["diagnostic"] as? String, "native MTP canary already running")
        try await waitUntil { started.get() == 1 }
        XCTAssertEqual(started.get(), 1)

        await client.cleanupConnectionForTest()
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
    }

    func testNativeMTPCanaryReplyDelayUsesTheRequestWindowNotTheWallClock() {
        let formatter = ISO8601DateFormatter()
        func delay(issued: TimeInterval, expires: TimeInterval) -> TimeInterval {
            // Dates far from this host's clock: skew must not matter.
            let base = Date(timeIntervalSince1970: 4_000_000_000)
            return CoordinatorClient.nativeMTPCanaryReplyDelay(
                issuedAt: formatter.string(from: base.addingTimeInterval(issued)),
                expiresAt: formatter.string(from: base.addingTimeInterval(expires)),
                margin: CoordinatorClient.nativeMTPCanaryReplyMarginDefaultSeconds
            )
        }
        XCTAssertEqual(delay(issued: 0, expires: 60), 50, accuracy: 0.001)
        XCTAssertEqual(delay(issued: -1_000, expires: -940), 50, accuracy: 0.001)
        XCTAssertEqual(delay(issued: 0, expires: 30), 20, accuracy: 0.001)
        // A window no longer than the margin: reply at once.
        XCTAssertEqual(delay(issued: 0, expires: 5), 0, accuracy: 0.001)
        // Not positive, absent or malformed: the default 60 s window.
        XCTAssertEqual(delay(issued: 60, expires: 0), 50, accuracy: 0.001)
        XCTAssertEqual(delay(issued: 0, expires: 0), 50, accuracy: 0.001)
        for (issued, expires) in [("", "2026-11-16T00:01:00Z"), ("2026-11-16T00:00:00Z", "not-a-date"), ("", "")] {
            XCTAssertEqual(CoordinatorClient.nativeMTPCanaryReplyDelay(
                issuedAt: issued,
                expiresAt: expires,
                margin: CoordinatorClient.nativeMTPCanaryReplyMarginDefaultSeconds
            ), 50, accuracy: 0.001)
        }
    }

    func testNativeMTPCanaryWindowShorterThanMarginRepliesAtOnce() async throws {
        let recorder = CoordinatorFrameRecorder()
        let started = LockedBox(0)
        let cancelled = LockedBox(false)
        let client = try await makeNativeMTPCanaryClient(
            recorder: recorder,
            executor: Self.stuckNativeMTPCanaryExecutor(started: started, cancelled: cancelled)
        )
        let initialCount = await recorder.frames.count
        let formatter = ISO8601DateFormatter()
        let issued = Date()
        var request = Self.nativeMTPCanaryRequest()
        request["issued_at"] = formatter.string(from: issued)
        request["expires_at"] = formatter.string(from: issued.addingTimeInterval(5))

        try await client.handleCoordinatorPayloadForTest(request)

        let reply = try await waitForFrame(recorder, after: initialCount, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(reply["actual_decode_path"] as? String, "unavailable")
        XCTAssertEqual(reply["diagnostic"] as? String, "native MTP canary deadline: probe did not finish")
        try await waitUntil { cancelled.get() }
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
    }

    func testNativeMTPCanaryLateResultAfterReconnectIsNotSentOnTheNewSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let release = LockedBox(false)
        let started = LockedBox(0)
        // Ignores cancellation: returns only when released.
        let client = try await makeNativeMTPCanaryClient(recorder: recorder) { request in
            started.update { $0 += 1 }
            while !release.get() {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return Self.passingNativeMTPCanaryResult(request)
        }
        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())
        try await waitUntil { started.get() == 1 }
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        let afterReconnect = await recorder.frames.count

        release.set(true)
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let results = await recorder.frames.dropFirst(afterReconnect)
            .filter { $0["type"] as? String == "native_mtp_canary_result_v1" }
        XCTAssertTrue(results.isEmpty)
    }

    func testNativeMTPCanaryProbeIgnoringCancellationStillGetsDeadlineReplyThenFreesTheSlot() async throws {
        let recorder = CoordinatorFrameRecorder()
        let release = LockedBox(false)
        let calls = LockedBox(0)
        let client = try await makeNativeMTPCanaryClient(recorder: recorder) { request in
            calls.update { $0 += 1 }
            if calls.get() == 1 {
                while !release.get() {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            return Self.passingNativeMTPCanaryResult(request)
        }
        await client.setNativeMTPCanaryReplyMarginForTest(seconds: 59)
        let initialCount = await recorder.frames.count
        let formatter = ISO8601DateFormatter()
        let issued = Date()
        var first = Self.nativeMTPCanaryRequest()
        first["issued_at"] = formatter.string(from: issued)
        first["expires_at"] = formatter.string(from: issued.addingTimeInterval(60))

        try await client.handleCoordinatorPayloadForTest(first)
        let deadline = try await waitForFrame(recorder, after: initialCount, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(deadline["diagnostic"] as? String, "native MTP canary deadline: probe did not finish")
        let afterDeadline = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())
        let busy = try await waitForFrame(recorder, after: afterDeadline, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(busy["diagnostic"] as? String, "native MTP canary already running")
        XCTAssertEqual(calls.get(), 1)

        release.set(true)
        try await waitUntil { await !client.nativeMTPCanaryInFlightForTest() }
        let afterRelease = await recorder.frames.count
        // The late first result is not sent; the slot is free for the next.
        await client.setNativeMTPCanaryReplyMarginForTest(seconds: 10)
        try await client.handleCoordinatorPayloadForTest(Self.nativeMTPCanaryRequest())
        let next = try await waitForFrame(recorder, after: afterRelease, type: "native_mtp_canary_result_v1")
        XCTAssertEqual(next["terminal_reason"] as? String, "passed")
        XCTAssertEqual(calls.get(), 2)
        let sinceRelease = await recorder.frames.dropFirst(afterRelease)
        XCTAssertEqual(sinceRelease.count, 1)
    }

    // MARK: SPEC-036 FR-21 compute scoring job

    private static func computeScoreRequest(
        assignedID: String = "assigned-score",
        modelID: String = "model-a",
        body: String = #"{"model":"model-a","messages":[{"role":"user","content":"hi"}]}"#,
        output: String = "hello there"
    ) -> [String: Any] {
        [
            "type": "compute_score_request_v1",
            "version": 1,
            "score_id": "score-1",
            "provider_id": "provider-test",
            "assigned_id": assignedID,
            "model_id": modelID,
            "weights_manifest_sha256": String(repeating: "a", count: 64),
            "body": body,
            "output_text": output,
            "reasoning_text": "",
            "issued_at": "2026-10-13T00:00:00Z",
            "expires_at": "2099-10-13T00:01:00Z",
        ]
    }

    private func waitForFrame(
        _ recorder: CoordinatorFrameRecorder,
        after initialCount: Int,
        type: String
    ) async throws -> [String: Any] {
        for _ in 0..<200 {
            if let frame = await recorder.frames.dropFirst(initialCount).first(where: { $0["type"] as? String == type }) {
                return frame
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("no \(type) frame")
        return [:]
    }

    func testComputeScoreRequestRunsExecutorAndReturnsAggregate() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, computeScoreExecutor: { request in
            ComputeScoreProtocol.Result(
                request: request,
                status: .ok,
                promptTokens: 12,
                scoredTokens: 20,
                top1Matches: 19,
                sumLogprob: -4.5
            )
        })
        await client.acceptAssignedSessionForTest(assignedID: "assigned-score")
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest())

        let result = try await waitForFrame(recorder, after: initialCount, type: "compute_score_result_v1")
        XCTAssertEqual(result["score_id"] as? String, "score-1")
        XCTAssertEqual(result["provider_id"] as? String, "provider-test")
        XCTAssertEqual(result["assigned_id"] as? String, "assigned-score")
        XCTAssertEqual(result["status"] as? String, "ok")
        XCTAssertEqual(result["scored_tokens"] as? Int, 20)
        XCTAssertEqual(result["top1_matches"] as? Int, 19)
        XCTAssertEqual(result["sum_logprob"] as? Double, -4.5)
        XCTAssertNil(result["body"])
        XCTAssertNil(result["output_text"])
    }

    // MARK: SPEC-036 FR-26 scorer-only reference session

    func testComputeScoreReferenceAdvertisesCapability() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, computeScoreReference: true)

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())

        let caps = try XCTUnwrap(auth["tier2_capabilities"] as? [String: Any])
        XCTAssertEqual(caps["compute_score_v1"] as? Bool, true)
        XCTAssertEqual(caps["compute_score_reference"] as? Bool, true)
    }

    func testComputeScoreReferenceRefusesBuyerRequestsAndStillScores() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, computeScoreExecutor: { request in
            ComputeScoreProtocol.Result(
                request: request,
                status: .ok,
                promptTokens: 12,
                scoredTokens: 20,
                top1Matches: 19,
                sumLogprob: -4.5
            )
        }, computeScoreReference: true)
        await client.acceptAssignedSessionForTest(assignedID: "assigned-score")
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest([
            "type": "inference_request",
            "request_id": "buyer-1",
            "stream": false,
            "body": #"{"model":"model-a","messages":[{"role":"user","content":"hi"}]}"#,
        ])

        let recorded = await recorder.frames
        let frames = Array(recorded.dropFirst(initialCount))
        let nak = try XCTUnwrap(frames.first)
        XCTAssertEqual(nak["type"] as? String, "nak")
        XCTAssertEqual(nak["in_reply_to"] as? String, "buyer-1")
        let error = try XCTUnwrap(nak["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "unknown_message_type")
        XCTAssertFalse(frames.contains { ($0["type"] as? String)?.hasPrefix("inference_") == true })

        let beforeShard = await recorder.frames.count
        try await client.handleCoordinatorPayloadForTest(["type": "shard_group_status", "group_id": "g-1"])
        let shardFrames = Array(await recorder.frames.dropFirst(beforeShard))
        let shardNAK = try XCTUnwrap(shardFrames.first)
        XCTAssertEqual(shardNAK["type"] as? String, "nak")
        XCTAssertEqual(shardNAK["in_reply_to"] as? String, "shard_group_status")
        XCTAssertFalse(shardFrames.contains { ($0["type"] as? String)?.hasPrefix("shard_") == true })

        let afterNAK = await recorder.frames.count
        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest())
        let result = try await waitForFrame(recorder, after: afterNAK, type: "compute_score_result_v1")
        XCTAssertEqual(result["status"] as? String, "ok")
    }

    func testComputeScoreOnRuntimeWithoutModelIsUnavailable() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // Default executor: the MLX runtime, here with no model loaded.
        let client = try await makeClient(status: status, recorder: recorder)
        await client.acceptAssignedSessionForTest(assignedID: "assigned-score")
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest())

        let result = try await waitForFrame(recorder, after: initialCount, type: "compute_score_result_v1")
        XCTAssertEqual(result["status"] as? String, "unavailable")
        XCTAssertEqual(result["scored_tokens"] as? Int, 0)
    }

    func testComputeScoreBodyForAnotherModelIsInvalid() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        await client.acceptAssignedSessionForTest(assignedID: "assigned-score")
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest(modelID: "other-model"))

        let result = try await waitForFrame(recorder, after: initialCount, type: "compute_score_result_v1")
        XCTAssertEqual(result["status"] as? String, "invalid")
    }

    func testComputeScoreRequestRejectsSessionMismatchAndAnswersTooLong() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, computeScoreExecutor: { request in
            XCTFail("executor must not run")
            return ComputeScoreProtocol.Result(request: request, status: .ok)
        })
        await client.acceptAssignedSessionForTest(assignedID: "assigned-score")
        let initialCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest(assignedID: "stale-session"))
        let tooLong = String(repeating: "x", count: ComputeScoreProtocol.maxOutputBytes + 1)
        try await client.handleCoordinatorPayloadForTest(Self.computeScoreRequest(output: tooLong))

        let frames = Array(await recorder.frames.dropFirst(initialCount))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0]["type"] as? String, "nak")
        XCTAssertEqual(frames[0]["in_reply_to"] as? String, "compute_score_request_v1")
        XCTAssertEqual(frames[1]["type"] as? String, "compute_score_result_v1")
        XCTAssertEqual(frames[1]["status"] as? String, "too_long")
    }

    func testNativeMTPRuntimeTupleIdentityMatchesGoVector() throws {
        let admission = String(repeating: "8", count: 64)
        let canonical = try RFC8785JCS.canonicalStringRawStrings(.object([
            "schema_version": .string("macprovider.native-mtp-runtime-tuple.v1"),
            "native_mtp_admission_tuple_sha256": .string(admission),
            "provider_id": .string("provider-a"),
            "assigned_id": .string("assigned-a"),
            "target_generation": .int(7),
            "served_snapshot_id": .string("snapshot-a"),
        ]))
        let digest = SHA256.hash(data: Data("macprovider.native-mtp-runtime-tuple.v1\n\(canonical)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(digest, "919d2f171e70f1cca3bc93b88cb4234f13fe4cda883ad69b976a4169a3a3bc24")
    }

    func testNativeMTPCanaryResultDigestMatchesGoVector() throws {
        let digest = try Self.nativeMTPGoVectorCanaryResultDigest()
        XCTAssertEqual(digest, "0e19abd8896de79b7fc46ad56630647d27551aafe57c95f579527eb02eab5e2f")
    }

    func testNativeMTPTupleDisableUsesDedicatedHandlerAndRejectsReplay() async throws {
        let recorder = CoordinatorFrameRecorder()
        let disableRecorder = NativeMTPTupleDisableRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            nativeMTPTupleDisableHandler: { payload in await disableRecorder.append(payload) }
        )
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-native-mtp",
            "heartbeat_interval_s": 30,
        ])
        let initialCount = await recorder.frames.count
        let disable = try Self.nativeMTPTupleDisable()

        try await client.handleCoordinatorPayloadForTest(disable)
        try await client.handleCoordinatorPayloadForTest(disable)

        let payloads = await disableRecorder.payloads
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].providerID, "provider-test")
        XCTAssertEqual(payloads[0].assignedID, "assigned-native-mtp")
        XCTAssertEqual(payloads[0].servedSnapshotID, "snapshot-a")
        XCTAssertEqual(payloads[0].nativeMTPRuntimeTupleSHA256, Self.nativeMTPRuntimeTupleSHA256)
        let frames = await recorder.frames.dropFirst(initialCount)
        XCTAssertEqual(frames.first?["type"] as? String, "nak")
        XCTAssertEqual(frames.first?["in_reply_to"] as? String, "native_mtp_tuple_disable_v1")
    }

    func testNativeMTPTupleDisableRejectsUnknownFields() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-native-mtp",
            "heartbeat_interval_s": 30,
        ])
        let initialCount = await recorder.frames.count
        var disable = try Self.nativeMTPTupleDisable()
        disable["usage"] = ["total_tokens": 1]

        try await client.handleCoordinatorPayloadForTest(disable)

        let frames = await recorder.frames.dropFirst(initialCount)
        XCTAssertEqual(frames.first?["type"] as? String, "nak")
        XCTAssertEqual(frames.first?["in_reply_to"] as? String, "native_mtp_tuple_disable_v1")
    }

    // SPEC-048-R016 v0.1.48: a coordinator `bank_mismatch` parks the tuple
    // (fenced, not torn down) and the provider offers it again without a
    // model reload, bounded to one offer per session or observed bank change.
    private func makeNativeMTPReofferClient(
        recorder: CoordinatorFrameRecorder,
        revocations: NativeMTPRevocationStub = NativeMTPRevocationStub(),
        sendOverride: CoordinatorClient.SendOverride? = nil,
        nativeMTPTupleDisableHandler: ((ModelRuntime) -> CoordinatorClient.NativeMTPTupleDisableHandler)? = nil,
        nativeMTPServedBankDigest: CoordinatorClient.NativeMTPServedBankDigest? = nil,
        nativeMTPTupleRestoreHandler: ((ModelRuntime) -> CoordinatorClient.NativeMTPTupleRestoreHandler)? = nil
    ) async throws -> (CoordinatorClient, ModelRuntime, NativeMTPPublishedTupleOffer) {
        let runtime = ModelRuntime(
            modelID: "model-a",
            maxBatch: 1,
            nativeMTPMode: .auto,
            warmSwapEnabled: false,
            loader: { _ in throw APIError(status: 503, message: "unused", type: "server_error", code: "unused") }
        )
        let offer = NativeMTPTupleReofferTests.offer()
        XCTAssertEqual(offer.nativeMTPAdmissionTupleSHA256, Self.nativeMTPAdmissionTupleSHA256)
        await runtime.installNativeMTPTupleOfferForTest(offer)
        await runtime.setNativeMTPRevocationPollerForTest(revocations.poller)
        await runtime.setNativeMTPRevokedSetReaderForTest(revocations.reader)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            modelRuntime: runtime,
            sendOverride: sendOverride,
            nativeMTPTupleDisableHandler: nativeMTPTupleDisableHandler?(runtime),
            nativeMTPServedBankDigest: nativeMTPServedBankDigest,
            nativeMTPTupleRestoreHandler: nativeMTPTupleRestoreHandler?(runtime)
        )
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        return (client, runtime, offer)
    }

    /// Waits (bounded) for an asynchronous chain the test cannot await directly.
    private func waitUntil(
        _ what: String,
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        _ condition: () async -> Bool
    ) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !(await condition()) {
            if DispatchTime.now().uptimeNanoseconds > deadline {
                XCTFail("timed out waiting for \(what)")
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // SPEC-048-R016: parking never pauses revocation. A feed naming the
    // parked tuple discards it and drops the client's re-offer at once.
    func testNativeMTPParkedTupleIsDiscardedWhenRevokedWhileParked() async throws {
        let recorder = CoordinatorFrameRecorder()
        let revocations = NativeMTPRevocationStub()
        let (client, runtime, _) = try await makeNativeMTPReofferClient(recorder: recorder, revocations: revocations)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        let watching = await runtime.nativeMTPRevocationWatcherActiveForTest()
        XCTAssertTrue(watching, "the revocation watcher stays active while the tuple is parked")
        await waitUntil("the parked watcher") { revocations.watchers > 0 }

        revocations.revoke()
        await waitUntil("the parked tuple discarded") { await !runtime.nativeMTPTupleIsParkedForTest() }
        await waitUntil("the re-offer dropped") { await !client.nativeMTPTupleAwaitingReofferForTest() }

        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "a tuple revoked while parked is never offered again")
        let published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertNil(published)
    }

    // Before a restore the runtime reads the latest revocation state: a
    // revoked tuple is discarded, never restored or offered.
    func testNativeMTPRestoreRefusesATupleTheLatestFeedRevokes() async throws {
        let recorder = CoordinatorFrameRecorder()
        let revocations = NativeMTPRevocationStub()
        let (client, runtime, _) = try await makeNativeMTPReofferClient(recorder: recorder, revocations: revocations)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        revocations.setRevokedSet([Self.nativeMTPAdmissionTupleSHA256])

        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "a revoked tuple is not re-offered")
        let parked = await runtime.nativeMTPTupleIsParkedForTest()
        XCTAssertFalse(parked, "a revoked tuple is discarded")
        let published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertNil(published)
        let awaiting = await client.nativeMTPTupleAwaitingReofferForTest()
        XCTAssertFalse(awaiting)
    }

    // With no verified revocation state at all, a restore fails closed: the
    // tuple stays parked and fenced, and a later session tries again.
    func testNativeMTPRestoreFailsClosedWithoutRevocationState() async throws {
        let recorder = CoordinatorFrameRecorder()
        let revocations = NativeMTPRevocationStub()
        let (client, runtime, offer) = try await makeNativeMTPReofferClient(recorder: recorder, revocations: revocations)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        revocations.setUnavailable(true)

        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        var offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "no re-offer without a verified revocation state")
        var published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertNil(published, "the tuple stays fenced")
        let parked = await runtime.nativeMTPTupleIsParkedForTest()
        XCTAssertTrue(parked, "the tuple stays parked")

        revocations.setUnavailable(false)
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "a later session re-offers once the state is readable")
        published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertEqual(published, offer)
    }

    // A disconnect while the runtime fences a `bank_mismatch` tuple: the
    // rejection belongs to the old session, so the new session is still due
    // its one re-offer.
    func testNativeMTPBankMismatchSpanningASessionChangeStaysDueForTheNewSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let interleaving = NativeMTPInterleaving()
        let (client, runtime, offer) = try await makeNativeMTPReofferClient(
            recorder: recorder,
            nativeMTPTupleDisableHandler: { runtime in
                { payload in
                    await runtime.parkNativeMTPTupleForReoffer(
                        admissionTupleSHA256: payload.nativeMTPAdmissionTupleSHA256,
                        servedSnapshotID: payload.servedSnapshotID,
                        targetGeneration: payload.targetGeneration
                    )
                    await interleaving.pause()
                }
            }
        )
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        let disable = try Self.nativeMTPTupleDisable(reason: "bank_mismatch")
        let rejection = Task { try await client.handleCoordinatorPayloadForTest(disable) }
        await interleaving.waitPaused()
        // The coordinator restarts while the handler is suspended.
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        interleaving.resume()
        try await rejection.value

        try await client.sendNativeMTPTupleOfferForTest()
        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "the new session re-offers the tuple rejected by the old one")
        let published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertEqual(published, offer)
    }

    // A load or warm swap that lands while the client awaits the restore (after
    // the runtime republished the tuple) must not let the stale tuple go out.
    func testNativeMTPSwapDuringRestoreSendsNoStaleOffer() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, runtime, _) = try await makeNativeMTPReofferClient(
            recorder: recorder,
            nativeMTPTupleRestoreHandler: { runtime in
                { offer in
                    let outcome = await runtime.restoreParkedNativeMTPTuple(offer)
                    // The swap runs after publication, before the client resumes.
                    await runtime.simulateNativeMTPTupleSwapForTest()
                    return outcome
                }
            }
        )
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()

        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "a tuple a swap replaced during the restore was offered")
        let awaiting = await client.nativeMTPTupleAwaitingReofferForTest()
        XCTAssertFalse(awaiting, "the stale due state is dropped")
        let published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertNil(published)
    }

    // A re-offer whose send fails while the session stays accepted is retried
    // on the same session (bounded backoff) until it goes out once.
    func testNativeMTPReofferSendFailureWithoutDisconnectIsRetried() async throws {
        let recorder = CoordinatorFrameRecorder()
        let failures = NativeMTPSendFailures(count: 1)
        let (client, runtime, offer) = try await makeNativeMTPReofferClient(
            recorder: recorder,
            sendOverride: { frame in
                if frame["type"] as? String == "native_mtp_tuple_offer_v1", failures.shouldFail() {
                    throw URLError(.networkConnectionLost)
                }
                await recorder.append(frame)
            }
        )
        defer { Task { await client.stop() } }
        await client.setNativeMTPTupleOfferRetryDelayForTest(nanoseconds: 1_000_000)

        failures.arm(0)
        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        failures.arm(1)
        do {
            try await client.sendNativeMTPTupleOfferForTest()
            XCTFail("the injected send failure did not surface")
        } catch {}
        var offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "the failed re-offer was not recorded")

        await waitUntil("the retried re-offer") { await self.nativeMTPOfferFrames(recorder).count == 2 }
        try? await Task.sleep(nanoseconds: 20_000_000)
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "the retry offers once, then stops")
        XCTAssertEqual(offers.last?["native_mtp_runtime_tuple_sha256"] as? String, Self.nativeMTPRuntimeTupleSHA256)
        let published = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertEqual(published, offer)
    }

    // A served-bank fetch still in flight when its poll is stopped (here by a
    // new session) must not observe the digest it returns.
    func testNativeMTPStoppedBankPollDoesNotObserveItsInFlightFetch() async throws {
        let recorder = CoordinatorFrameRecorder()
        let interleaving = NativeMTPInterleaving()
        let bank = NativeMTPTupleReofferTests.offer().challengeBankSHA256
        let (client, _, _) = try await makeNativeMTPReofferClient(
            recorder: recorder,
            nativeMTPServedBankDigest: {
                await interleaving.pause()
                return bank
            }
        )
        defer { Task { await client.stop() } }
        await client.setNativeMTPServedBankPollDelayForTest(nanoseconds: 1_000_000)

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        await interleaving.waitPaused()
        let poll = await client.nativeMTPServedBankPollTaskForTest()
        XCTAssertNotNil(poll)
        await client.cleanupConnectionForTest()
        interleaving.resume()
        await poll?.value

        let observed = await client.observedCoordinatorNativeMTPBankSHA256ForTest()
        XCTAssertNil(observed, "a stopped poll observed its in-flight fetch")
    }

    // An offer whose send completes after a disconnect must not record its
    // dedupe digest against the new session.
    func testNativeMTPOfferSendSpanningADisconnectDoesNotSuppressTheNewSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let interleaving = NativeMTPInterleaving()
        let gated = NativeMTPSendGate()
        let (client, _, _) = try await makeNativeMTPReofferClient(
            recorder: recorder,
            sendOverride: { frame in
                await recorder.append(frame)
                if frame["type"] as? String == "native_mtp_tuple_offer_v1", gated.takeFirst() {
                    await interleaving.pause()
                }
            }
        )
        defer { Task { await client.stop() } }

        let first = Task { try await client.sendNativeMTPTupleOfferForTest() }
        await interleaving.waitPaused()
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        interleaving.resume()
        try await first.value

        try await client.sendNativeMTPTupleOfferForTest()
        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "the new session sends its own first offer")
    }

    private func nativeMTPOfferFrames(_ recorder: CoordinatorFrameRecorder) async -> [[String: Any]] {
        await recorder.frames.filter { $0["type"] as? String == "native_mtp_tuple_offer_v1" }
    }

    func testNativeMTPBankMismatchParksTupleAndReoffersOnANewSession() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, runtime, offer) = try await makeNativeMTPReofferClient(recorder: recorder)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.sendNativeMTPTupleOfferForTest()
        var offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "identical offers are deduplicated per session")
        XCTAssertEqual(offers.first?["native_mtp_runtime_tuple_sha256"] as? String, Self.nativeMTPRuntimeTupleSHA256)

        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        let parked = await runtime.nativeMTPTupleIsParkedForTest()
        XCTAssertTrue(parked)
        let fenced = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertNil(fenced, "a parked tuple does not serve")
        let awaiting = await client.nativeMTPTupleAwaitingReofferForTest()
        XCTAssertTrue(awaiting)

        try await client.sendNativeMTPTupleOfferForTest()
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "the rejecting session does not re-offer")

        // The coordinator restarts: a new session re-offers without a reload.
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        try await client.sendNativeMTPTupleOfferForTest()
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2)
        XCTAssertEqual(offers.last?["challenge_bank_sha256"] as? String, offer.challengeBankSHA256)
        XCTAssertEqual(offers.last?["selftest_pass_digest"] as? String, offer.selftestPassDigest,
                       "the re-offer carries the original self-check; it is not re-run")
        let restored = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertEqual(restored, offer)
        let stillParked = await runtime.nativeMTPTupleIsParkedForTest()
        XCTAssertFalse(stillParked)
    }

    func testNativeMTPParkedTupleReoffersWhenTheCoordinatorServesItsBank() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, runtime, offer) = try await makeNativeMTPReofferClient(recorder: recorder)
        defer { Task { await client.stop() } }
        let stale = String(repeating: "c", count: 64)
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: stale)

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: String(repeating: "d", count: 64))
        var offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1, "a bank this provider did not qualify on is no trigger")

        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: offer.challengeBankSHA256)
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: offer.challengeBankSHA256)
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "one re-offer once the coordinator serves the offered bank")
        let restored = await runtime.currentSnapshot().nativeMTPTupleOffer
        XCTAssertEqual(restored, offer)
    }

    func testNativeMTPRepeatedBankMismatchDoesNotLoop() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, _, offer) = try await makeNativeMTPReofferClient(recorder: recorder)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "bank_mismatch"))
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: offer.challengeBankSHA256)
        var offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2)

        // Rejected again while the coordinator serves the same bank.
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(
            reason: "bank_mismatch",
            nonce: "0123456789abcdef0123456789abcdef"
        ))
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: String(repeating: "d", count: 64))
        await client.observeCoordinatorNativeMTPChallengeBankForTest(sha256: offer.challengeBankSHA256)
        try await client.sendNativeMTPTupleOfferForTest()
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 2, "no second re-offer in the same session for the same bank")

        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 3, "a later session tries once more")
    }

    func testNativeMTPTupleFailureDisableIsNotReoffered() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, runtime, _) = try await makeNativeMTPReofferClient(recorder: recorder)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "mismatch"))
        let parked = await runtime.nativeMTPTupleIsParkedForTest()
        XCTAssertFalse(parked, "a canary failure tears the tuple down")
        await client.cleanupConnectionForTest()
        await client.acceptAssignedSessionForTest(assignedID: "assigned-native-mtp")
        try await client.sendNativeMTPTupleOfferForTest()
        let offers = await nativeMTPOfferFrames(recorder)
        XCTAssertEqual(offers.count, 1)
    }

    // Issue #2404: a canary timeout read as `tuple_revoked` in the provider
    // status. The coordinator's reason now reaches `last_reason`.
    func testNativeMTPCoordinatorDisableReasonReachesStatusLastReason() async throws {
        let recorder = CoordinatorFrameRecorder()
        let (client, runtime, _) = try await makeNativeMTPReofferClient(recorder: recorder)
        defer { Task { await client.stop() } }

        try await client.sendNativeMTPTupleOfferForTest()
        try await client.handleCoordinatorPayloadForTest(try Self.nativeMTPTupleDisable(reason: "timeout"))
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.nativeMTPStatus.lastReason, .canaryTimeout)
        XCTAssertFalse(snapshot.nativeMTPStatus.enabled)
    }

    func testNativeMTPStatusReasonMapsEveryCoordinatorDisableReason() {
        let expected: [String: NativeMTPStatusReason] = [
            "mismatch": .canaryMismatch,
            "timeout": .canaryTimeout,
            "expired": .canaryExpired,
            "fallback": .canaryFallback,
            "ordinary_or_classic": .canaryOrdinaryOrClassic,
            "operator": .coordinatorOperator,
        ]
        for (reason, status) in expected {
            XCTAssertEqual(CoordinatorClient.nativeMTPStatusReason(forCoordinatorDisable: reason), status, reason)
        }
        XCTAssertEqual(CoordinatorClient.nativeMTPStatusReason(forCoordinatorDisable: "something_new"), .tupleRevoked)
    }

    func testNativeMTPCanaryLogLineIsOneSanitizedLine() {
        let line = CoordinatorClient.nativeMTPCanaryLogLine(
            event: "native_mtp_canary_result_sent",
            fields: [("challenge_id", "challenge-a"), ("diagnostic", "two words\ninjected=1")]
        )
        XCTAssertEqual(line, "event=native_mtp_canary_result_sent challenge_id=challenge-a diagnostic=two_words_injected=1\n")
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)
    }

    func testRequestCapacityTransitionsSendCoordinatorStateUpdates() async throws {
        let recorder = CoordinatorFrameRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "busy",
                      frame["reason"] as? String == "request_capacity_full",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 0 && metrics["slots_total"] as? Int == 1
            }
        }

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "ready",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 1 && metrics["slots_total"] as? Int == 1
            }
        }
        await client.stop()
    }

    func testRequestCapacitySlotDeltasSendCoordinatorStateUpdatesWithoutLifecycleEdge() async throws {
        let recorder = CoordinatorFrameRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let firstStartedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-1")
        let firstStartedAt = try XCTUnwrap(firstStartedAtCandidate)
        let secondStartedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-2")
        let secondStartedAt = try XCTUnwrap(secondStartedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "ready",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 2 && metrics["slots_total"] as? Int == 4
            }
        }

        await status.finishRequest(startedAt: secondStartedAt, completion: nil, failed: false, requestID: "req-capacity-2")
        await status.finishRequest(startedAt: firstStartedAt, completion: nil, failed: false, requestID: "req-capacity-1")
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "ready",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 4 && metrics["slots_total"] as? Int == 4
            }
        }
        await client.stop()
    }

    func testRequestCapacityStateUpdatesKeepTransitionOrderWhenSendIsBlocked() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = CapacityStateUpdateGate()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let sendOverride: CoordinatorClient.SendOverride = { frame in
            if frame["type"] as? String == "state_update",
               (frame["reason"] as? String)?.hasPrefix("request_capacity_") == true {
                await gate.waitUntilReleased()
            }
            await recorder.append(frame)
        }
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            sendOverride: sendOverride,
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            await gate.blockedCount >= 1
        }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        try await Task.sleep(nanoseconds: 50_000_000)
        let frameCountBeforeRelease = await recorder.frames.count
        XCTAssertEqual(frameCountBeforeRelease, initialFrameCount)

        await gate.release()
        try await Self.waitUntil {
            await recorder.frames.dropFirst(initialFrameCount).count >= 2
        }
        let frames = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        XCTAssertEqual(frames[0]["reason"] as? String, "request_capacity_full")
        XCTAssertEqual(frames[0]["state"] as? String, "busy")
        XCTAssertEqual((frames[0]["metrics_snapshot"] as? [String: Any])?["slots_free"] as? Int, 0)
        XCTAssertEqual(frames[1]["reason"] as? String, "request_capacity_available")
        XCTAssertEqual(frames[1]["state"] as? String, "ready")
        XCTAssertEqual((frames[1]["metrics_snapshot"] as? [String: Any])?["slots_free"] as? Int, 1)
        await client.stop()
    }

    func testRequestCapacityStateUpdatesDoNotOutliveOperatorPause() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = CapacityStateUpdateGate()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4)
        )
        let sendOverride: CoordinatorClient.SendOverride = { frame in
            if frame["type"] as? String == "state_update",
               (frame["reason"] as? String)?.hasPrefix("request_capacity_") == true {
                await gate.waitUntilReleased()
            }
            await recorder.append(frame)
        }
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            sendOverride: sendOverride,
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            await gate.blockedCount >= 1
        }

        let pauseTask = Task {
            await client.pauseByOperator()
        }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        await gate.release()
        let pauseResult = await pauseTask.value
        XCTAssertEqual(pauseResult, .accepted)

        try await Task.sleep(nanoseconds: 50_000_000)
        let frames = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
        let drainingIndex = try XCTUnwrap(
            frames.firstIndex { $0["reason"] as? String == "operator_pause_draining" },
            "expected draining frame in \(frames)"
        )
        XCTAssertTrue(frames.contains { $0["reason"] as? String == "operator_paused" }, "expected paused frame in \(frames)")
        XCTAssertFalse(
            frames.dropFirst(drainingIndex).contains { ($0["reason"] as? String)?.hasPrefix("request_capacity_") == true },
            "stale capacity frames must not outlive operator pause: \(frames)"
        )
        await client.stop()
    }

    func testStaleRequestCapacitySenderCannotDropFreshGenerationUpdate() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = FirstCapacityStateUpdateGate()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let sendOverride: CoordinatorClient.SendOverride = { frame in
            if frame["type"] as? String == "state_update",
               (frame["reason"] as? String)?.hasPrefix("request_capacity_") == true {
                await gate.waitOnFirstSend()
            }
            await recorder.append(frame)
        }
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            sendOverride: sendOverride,
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-stale-generation")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            await gate.blockedCount >= 1
        }

        await client.reinstallRequestCapacityStateUpdateHandlerForTest()
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-stale-generation")
        try await Task.sleep(nanoseconds: 50_000_000)
        await gate.release()

        try await Self.waitUntil {
            let stateUpdates = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
            return stateUpdates.contains { frame in
                guard frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 2 && metrics["slots_total"] as? Int == 2
            }
        }
        await client.stop()
    }

    func testRequestCapacityOperatorPauseDoesNotWaitBehindWedgedCapacityStateUpdate() async throws {
        let blocker = CapacitySendBlockRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(
            receiveResults: [],
            sendHook: { type, reason in
                if type == "state_update",
                   reason?.hasPrefix("request_capacity_") == true {
                    await blocker.recordBlockedSend()
                    try await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                }
            }
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID,
            useDefaultSendOverride: false
        )
        await client.start()
        await client.setWebSocketForTest(socket)
        await client.setCapacityStateUpdateSendTimeoutForTest(nanoseconds: 50_000_000)
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = socket.sentFrames().count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-wedged")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            await blocker.blockedCount >= 1
        }

        let pauseStarted = DispatchTime.now().uptimeNanoseconds
        let pauseTask = Task<ProviderControlCommandResult, Never> {
            await client.pauseByOperator()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity-wedged")

        let pauseResult = await pauseTask.value
        XCTAssertEqual(pauseResult, .accepted)
        let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - pauseStarted
        XCTAssertLessThan(elapsedNanoseconds, 1_000_000_000)

        let frames = socket.sentFrames().dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
        XCTAssertTrue(frames.contains { $0["reason"] as? String == "operator_pause_draining" }, "expected draining frame in \(frames)")
        XCTAssertTrue(frames.contains { $0["reason"] as? String == "operator_paused" }, "expected paused frame in \(frames)")
        XCTAssertFalse(
            frames.contains { ($0["reason"] as? String)?.hasPrefix("request_capacity_") == true },
            "wedged capacity frame should be dropped after timeout: \(frames)"
        )
        await client.stop()
    }

    func testRequestCapacityBaselineSyncsAfterLifecycleResumeSnapshot() async throws {
        let recorder = CoordinatorFrameRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let prePauseStartedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-pre-pause")
        let prePauseStartedAt = try XCTUnwrap(prePauseStartedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 3
            }
        }

        let pauseTask = Task {
            await client.pauseByOperator()
        }
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { $0["reason"] as? String == "operator_pause_draining" }
        }
        await status.finishRequest(startedAt: prePauseStartedAt, completion: nil, failed: false, requestID: "req-pre-pause")
        let pauseResult = await pauseTask.value
        XCTAssertEqual(pauseResult, .accepted)

        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["reason"] as? String == "operator_resumed",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 4
            }
        }
        let resumedFrameCount = await recorder.frames.count

        let postResumeStartedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-post-resume")
        let postResumeStartedAt = try XCTUnwrap(postResumeStartedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(resumedFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 3
            }
        }

        await status.finishRequest(startedAt: postResumeStartedAt, completion: nil, failed: false, requestID: "req-post-resume")
        await client.stop()
    }

    func testRequestCapacityStateUpdatesCoalesceWhenSendBlockedAndSkipDiagnostics() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = CapacityStateUpdateGate()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4)
        )
        let sendOverride: CoordinatorClient.SendOverride = { frame in
            if frame["type"] as? String == "state_update",
               (frame["reason"] as? String)?.hasPrefix("request_capacity_") == true {
                await gate.waitUntilReleased()
            }
            await recorder.append(frame)
        }
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            sendOverride: sendOverride,
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let firstCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-1")
        let first = try XCTUnwrap(firstCandidate)
        let secondCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-2")
        let second = try XCTUnwrap(secondCandidate)
        let thirdCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-3")
        let third = try XCTUnwrap(thirdCandidate)
        let fourthCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-4")
        let fourth = try XCTUnwrap(fourthCandidate)
        await status.finishRequest(startedAt: fourth, completion: nil, failed: false, requestID: "req-capacity-4")
        await status.finishRequest(startedAt: third, completion: nil, failed: false, requestID: "req-capacity-3")
        await status.finishRequest(startedAt: second, completion: nil, failed: false, requestID: "req-capacity-2")
        await status.finishRequest(startedAt: first, completion: nil, failed: false, requestID: "req-capacity-1")
        for _ in 0..<10 {
            await Task.yield()
        }
        try await Self.waitUntil {
            await gate.blockedCount >= 1
        }
        await gate.release()

        try await Self.waitUntil {
            let stateUpdates = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
            guard !stateUpdates.isEmpty,
                  let metrics = stateUpdates.last?["metrics_snapshot"] as? [String: Any]
            else { return false }
            return metrics["slots_free"] as? Int == 4
        }
        let frames = await recorder.frames.dropFirst(initialFrameCount)
        let stateUpdates = frames.filter { $0["type"] as? String == "state_update" }
        let capacityDiagnostics = frames.filter {
            $0["type"] as? String == "diagnostic_status" &&
                (($0["reason"] as? String)?.hasPrefix("request_capacity_") == true)
        }
        XCTAssertEqual(capacityDiagnostics.count, 0)
        XCTAssertLessThanOrEqual(stateUpdates.count, 2)
        XCTAssertEqual((stateUpdates.last?["metrics_snapshot"] as? [String: Any])?["slots_free"] as? Int, 4)
        await client.stop()
    }

    func testRequestCapacityStateUpdatesCoalesceFastBurstWithoutSendBackpressure() async throws {
        let recorder = CoordinatorFrameRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let firstCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-1")
        let first = try XCTUnwrap(firstCandidate)
        let secondCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-2")
        let second = try XCTUnwrap(secondCandidate)
        let thirdCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-3")
        let third = try XCTUnwrap(thirdCandidate)
        let fourthCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity-4")
        let fourth = try XCTUnwrap(fourthCandidate)
        await status.finishRequest(startedAt: fourth, completion: nil, failed: false, requestID: "req-capacity-4")
        await status.finishRequest(startedAt: third, completion: nil, failed: false, requestID: "req-capacity-3")
        await status.finishRequest(startedAt: second, completion: nil, failed: false, requestID: "req-capacity-2")
        await status.finishRequest(startedAt: first, completion: nil, failed: false, requestID: "req-capacity-1")

        try await Self.waitUntil {
            let stateUpdates = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
            guard let metrics = stateUpdates.last?["metrics_snapshot"] as? [String: Any] else { return false }
            return metrics["slots_free"] as? Int == 4
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let stateUpdates = await recorder.frames.dropFirst(initialFrameCount).filter { $0["type"] as? String == "state_update" }
        XCTAssertEqual(stateUpdates.count, 1)
        XCTAssertEqual((stateUpdates.last?["metrics_snapshot"] as? [String: Any])?["slots_free"] as? Int, 4)
        await client.stop()
    }

    func testRequestCapacityStateUpdateUsesFreshThermalSnapshotWithoutPriming() async throws {
        let recorder = CoordinatorFrameRecorder()
        let thermalProvider = CoordinatorMutableThermalProvider(initial: .nominal)
        let thermalGate = ThermalGate(stateProvider: thermalProvider)
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4),
            thermalGate: thermalGate
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        await thermalGate.inject(state: .serious)
        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt: Date = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "busy",
                      frame["reason"] as? String == "thermal_throttled",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 0 && metrics["slots_total"] as? Int == 4
            }
        }

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        await client.stop()
    }

    func testRequestCapacityStateUpdateUsesFreshThermalRecoverySnapshot() async throws {
        let recorder = CoordinatorFrameRecorder()
        let thermalProvider = CoordinatorMutableThermalProvider(initial: .nominal)
        let thermalGate = ThermalGate(stateProvider: thermalProvider)
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 4),
            thermalGate: thermalGate
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        await thermalGate.inject(state: .serious)
        _ = await status.snapshot()
        await thermalGate.inject(state: .nominal)
        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt: Date = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                guard frame["type"] as? String == "state_update",
                      frame["state"] as? String == "ready",
                      frame["reason"] as? String == "request_capacity_available",
                      let metrics = frame["metrics_snapshot"] as? [String: Any]
                else { return false }
                return metrics["slots_free"] as? Int == 3 && metrics["slots_total"] as? Int == 4
            }
        }

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        await client.stop()
    }

    func testRequestCapacityTransitionsIgnorePreAcceptedSequenceGaps() async throws {
        let recorder = CoordinatorFrameRecorder()
        let compatibilitySetID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            connectAndRunOverride: {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            },
            compatibilitySetIDOverride: compatibilitySetID
        )
        await client.start()
        defer {
            Task { await client.stop() }
        }

        let preAcceptedStartedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-pre-auth")
        let preAcceptedStartedAt = try XCTUnwrap(preAcceptedStartedAtCandidate)
        await status.finishRequest(startedAt: preAcceptedStartedAt, completion: nil, failed: false, requestID: "req-pre-auth")

        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": compatibilitySetID,
            "recommended_compatibility_set_id": compatibilitySetID,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)
        let initialFrameCount = await recorder.frames.count

        let startedAtCandidate = await status.beginRequestIfAccepting(requestID: "req-capacity")
        let startedAt = try XCTUnwrap(startedAtCandidate)
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                frame["type"] as? String == "state_update" &&
                    frame["reason"] as? String == "request_capacity_full" &&
                    frame["state"] as? String == "busy"
            }
        }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-capacity")
        try await Self.waitUntil {
            let frames = await recorder.frames.dropFirst(initialFrameCount)
            return frames.contains { frame in
                frame["type"] as? String == "state_update" &&
                    frame["reason"] as? String == "request_capacity_available" &&
                    frame["state"] as? String == "ready"
            }
        }
        await client.stop()
    }

    func testEncryptedLosslessnessProbeRejectsCarrierRequestIDMismatch() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, losslessnessProbeEnabled: true)
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                ],
            ],
        ], session: session)

        let payload: [String: Any] = [
            "probe_version": LosslessnessProbeProtocol.version,
            "probe_id": "payload-probe",
            "probe_nonce": "00112233445566778899aabbccddeeff",
            "expires_at": "2026-07-09T12:01:00Z",
            "model_id": "model-a",
            "target_model_hash": "sha256:target",
            "target_generation": 1,
            "draft_model_id": "draft-a",
            "draft_artifact_binding": [
                "draft_model_id": "draft-a",
                "draft_artifact_sha256": "sha256:draft",
                "tokenizer_identity": "tok-v1",
                "compatibility_check_digest": "sha256:compat",
            ],
            "draft_generation": 1,
            "tokenizer_identity": "tok-v1",
            "sampling_profile": [
                "temperature": 0.7,
                "top_p": 1.0,
            ],
            "corpus_version": "corpus-v1",
            "threshold_version": "threshold-v1",
            "prompts": [
                [
                    "prompt_id": "synthetic-1",
                    "prompt": "Synthetic coordinator-owned prompt.",
                    "coordinator_owned": true,
                    "buyer_origin": false,
                ],
            ],
            "measurement_positions": [4],
            "requested_k": 64,
            "support_selection": LosslessnessProbeProtocol.supportSelection,
            "max_prompts": 4,
            "max_stochastic_positions": 8,
            "timeout_ms": 60_000,
        ]
        let digest = try LosslessnessProbeProtocol.digest(payload: payload)
        let outer: [String: Any] = [
            "type": LosslessnessProbeProtocol.requestType,
            "probe_id": "payload-probe",
            "probe_request_digest": digest,
            "payload": payload,
        ]
        let encrypted = try Tier2ProviderSession.sealLosslessnessRequestForTest(
            session: session,
            requestID: "carrier-probe",
            outerEnvelope: outer
        )

        try await client.handleCoordinatorPayloadForTest(encrypted)

        let frames = await recorder.frames
        let nak = try XCTUnwrap(frames.last)
        XCTAssertEqual(nak["type"] as? String, "nak")
        XCTAssertEqual(nak["in_reply_to"] as? String, LosslessnessProbeProtocol.encryptedRequestType)
        let error = try XCTUnwrap(nak["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_message")
    }

    func testDrainWithNoInflightSendsCompleteAndResetsReady() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        try await client.drainFromCoordinator(reason: "test drain")

        let frames = await recorder.frames
        XCTAssertEqual(frames.map { $0["type"] as? String }, ["state_update", "drain_status", "drain_status", "drain_status"])
        XCTAssertEqual(frames.compactMap { $0["phase"] as? String }, ["starting", "in_progress", "complete"])
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .ready)
    }

    func testOperatorPauseSurvivesCoordinatorDrainAndReconnect() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let pauseResult = await client.pauseByOperator()
        XCTAssertEqual(pauseResult, .accepted)

        try await client.drainFromCoordinator(reason: "coordinator restart")
        let drainedSnapshot = await status.snapshot()
        XCTAssertEqual(drainedSnapshot.status, .unavailable, "a coordinator drain must not lift an operator pause")
        let drainedRequest = await status.beginRequestIfAccepting(requestID: "after-drain")
        XCTAssertNil(drainedRequest)

        let preReconnectCount = await recorder.frames.count
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])
        let reconnectStates = await recorder.frames.dropFirst(preReconnectCount)
            .filter { $0["type"] as? String == "state_update" }
        let firstState = try XCTUnwrap(reconnectStates.first, "missing post-admission state_update")
        XCTAssertEqual(firstState["state"] as? String, "unavailable")
        XCTAssertEqual(firstState["reason"] as? String, "operator_paused")
        XCTAssertFalse(reconnectStates.contains { ["ready", "busy"].contains($0["state"] as? String) })
        let reconnectedSnapshot = await status.snapshot()
        XCTAssertEqual(reconnectedSnapshot.status, .unavailable)
    }

    // #1880 audit R1: a model swap that completes after an accepted pause must
    // not make the provider routable, locally or in the heartbeat.
    func testModelSwapCompletingAfterOperatorPauseKeepsTheProviderUnavailable() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let pauseResult = await client.pauseByOperator()
        XCTAssertEqual(pauseResult, .accepted)

        await status.completeTargetSwap(modelID: "model-b", modelHash: nil)
        let swappedSnapshot = await status.snapshot()
        XCTAssertEqual(swappedSnapshot.status, .unavailable, "swap completion must not lift an operator pause")
        let swappedRequest = await status.beginRequestIfAccepting(requestID: "after-swap")
        XCTAssertNil(swappedRequest)
        await status.setState(.ready, reason: "stray_ready")
        let strayReady = await status.snapshot()
        XCTAssertEqual(strayReady.status, .unavailable)

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last { $0["type"] as? String == "heartbeat" })
        XCTAssertEqual(heartbeat["status"] as? String, "unavailable")

        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)
        let resumedSnapshot = await status.snapshot()
        XCTAssertEqual(resumedSnapshot.status, .ready)
    }

    // #1880 audit R2: a heartbeat built while ready and suspended across an
    // accepted pause must not publish the stale ready.
    func testHeartbeatSuspendedAcrossOperatorPauseSendsUnavailable() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        await client.setHeartbeatBeforeSendForTest {
            let paused = await client.pauseByOperator()
            XCTAssertEqual(paused, .accepted)
        }
        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last { $0["type"] as? String == "heartbeat" })
        XCTAssertEqual(heartbeat["status"] as? String, "unavailable")
    }

    // #1880 audit R2: a local-only (no coordinator client) pause fences a model
    // swap completion, and only a persisted resume lifts it.
    func testLocalOnlyOperatorPauseFencesSwapCompletionUntilResume() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let paused = await LocalOnlyOperatorPause.pause(providerStatus: status, drainTimeoutSeconds: 1, persist: {})
        XCTAssertEqual(paused, .accepted)
        await status.completeTargetSwap(modelID: "model-b", modelHash: nil)
        let swapped = await status.snapshot()
        XCTAssertEqual(swapped.status, .unavailable)
        let admitted = await status.beginRequestIfAccepting(requestID: "local-after-swap")
        XCTAssertNil(admitted)

        struct PersistFailed: Error {}
        let resumeRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: resumeRoot) }
        let resumeLeaseStore = ProviderLifecycleLeaseStore(url: resumeRoot.appendingPathComponent("operator-resume-lease.json"))
        let failedResume = await LocalOnlyOperatorPause.resume(providerStatus: status, resumeLeaseStore: resumeLeaseStore, persist: { throw PersistFailed() })
        XCTAssertEqual(failedResume, .rejected("lifecycle_state_persistence_failed"))
        XCTAssertEqual(resumeLeaseStore.inspect(), .missing, "failed persistence must withdraw grace")
        await status.setState(.ready, reason: "stray_ready")
        let stillPaused = await status.snapshot()
        XCTAssertEqual(stillPaused.status, .unavailable, "a failed resume must keep the fence")

        let resumed = await LocalOnlyOperatorPause.resume(providerStatus: status, resumeLeaseStore: resumeLeaseStore, persist: {})
        XCTAssertEqual(resumed, .accepted)
        let ready = await status.snapshot()
        XCTAssertEqual(ready.status, .ready)
        let firstGrace = resumeLeaseStore.inspect()
        let replay = await LocalOnlyOperatorPause.resume(
            providerStatus: status, resumeLeaseStore: resumeLeaseStore,
            persist: { XCTFail("unpaused local resume must not persist or renew grace") }
        )
        XCTAssertEqual(replay, .accepted)
        XCTAssertEqual(resumeLeaseStore.inspect(), firstGrace)
    }

    func testOperatorPausedProviderIgnoresWarmUpAndCapacityTransitions() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])
        let pauseResult = await client.pauseByOperator()
        XCTAssertEqual(pauseResult, .accepted)
        let pausedFrameCount = await recorder.frames.count

        try await client.handleCoordinatorPayloadForTest(["type": "warm_up"])
        // A capacity transition fired while paused (e.g. a direct local request
        // admitted before the fence) must not publish ready/busy either.
        let started = await status.beginRequest(requestID: "local-direct")
        await status.finishRequest(startedAt: started, completion: nil, failed: false, requestID: "local-direct")
        try await Task.sleep(nanoseconds: 100_000_000)

        let newStates = await recorder.frames.dropFirst(pausedFrameCount)
            .filter { $0["type"] as? String == "state_update" }
        XCTAssertFalse(newStates.isEmpty, "warm_up while paused should restate the pause")
        XCTAssertTrue(newStates.allSatisfy { $0["state"] as? String == "unavailable" }, "\(newStates)")
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .unavailable)
    }

    func testOperatorResumeAfterCoordinatorDrainPublishesReady() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        _ = await client.pauseByOperator()
        try await client.drainFromCoordinator(reason: "coordinator restart")

        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)
        let resumedSnapshot = await status.snapshot()
        XCTAssertEqual(resumedSnapshot.status, .ready)
        let lastState = await recorder.frames.last { $0["type"] as? String == "state_update" }
        XCTAssertEqual(lastState?["state"] as? String, "ready")
        XCTAssertEqual(lastState?["reason"] as? String, "operator_resumed")

        let preReconnectCount = await recorder.frames.count
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
        ])
        let firstState = await recorder.frames.dropFirst(preReconnectCount)
            .first { $0["type"] as? String == "state_update" }
        XCTAssertEqual(firstState?["state"] as? String, "ready")
    }

    func testDrainWaitsForInflightRequestBeforeResettingReady() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, drainTimeoutSeconds: 1)
        let startedAt = await status.beginRequest(requestID: "req-active")

        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "req-active")
        }

        try await client.drainFromCoordinator(reason: "test drain")

        let frames = await recorder.frames
        XCTAssertEqual(frames.compactMap { $0["phase"] as? String }, ["starting", "in_progress", "complete"])
        let inflightCounts = frames.compactMap { $0["inflight_requests"] as? Int }
        XCTAssertEqual(inflightCounts.first, 1)
        XCTAssertEqual(inflightCounts.last, 0)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .ready)
        XCTAssertEqual(snapshot.activeRequestIDCount, 0)
    }

    func testSignedRecoveryDrainDoesNotRequireCoordinatorWebSocket() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            sendOverride: { _ in throw CoordinatorClientTestError.sendStateUpdateFailed }
        )

        let drained = await client.autoupdateLocalDrainForTest(target: "1.8.41")

        XCTAssertTrue(drained)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .draining)
        XCTAssertEqual(snapshot.activeRequestIDCount, 0)
    }

    // SPEC-020-R005 (c): a persistently missing-target accepted session accumulates
    // the consecutive-failure counter across periodic PURE-OBSERVATION ticks (no
    // handleCoordinatorRecommendation, no mutation lock) and becomes eligible at the
    // threshold, then invokes the signed rail as an accepted-session recovery.
    func testAcceptedSessionMissingTargetReachesEligibilityAcrossTicks() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        // Newer version + no compatibility-set target => pure observation classifies
        // .missingTarget without touching the installer.
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        // consumer_user topology: pin off the headless divert so this exercises the
        // real missing-target accrual regardless of host launchd/manifest state.
        await client.setHeadlessTopologyOverrideForTest { false }
        await client.stubSignedRecoveryInvocationForTest()

        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        var count = await client.acceptedSessionRecoveryFailureCountForTest()
        var eligible = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertEqual(count, 1)
        XCTAssertFalse(eligible)

        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        eligible = await client.acceptedSessionRecoveryEligibleForTest()
        var invocations = await client.signedRecoveryInvocationCountForTest()
        XCTAssertEqual(count, 2)
        XCTAssertFalse(eligible)
        XCTAssertEqual(invocations, 0)

        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(800))
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        eligible = await client.acceptedSessionRecoveryEligibleForTest()
        invocations = await client.signedRecoveryInvocationCountForTest()
        let lastWasAccepted = await client.lastSignedRecoveryWasAcceptedRecoveryForTest()
        XCTAssertEqual(count, 3)
        XCTAssertTrue(eligible)
        XCTAssertGreaterThanOrEqual(invocations, 1)
        XCTAssertEqual(lastWasAccepted, true)
    }

    func testHeartbeatContinuesWhileAcceptedSessionRecoveryDownloadBlocks() async throws {
        actor HookGate {
            private var entered = false
            private var released = false
            private var continuation: CheckedContinuation<Void, Never>?

            func waitInHook() async {
                entered = true
                if released { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                }
            }

            func hasEntered() -> Bool { entered }

            func release() {
                released = true
                continuation?.resume()
                continuation = nil
            }
        }

        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "r005-hb-nonblocking",
            "heartbeat_interval_s": 1,
            "compatibility_policy": "unconfigured",
        ])

        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        await client.setHeadlessTopologyOverrideForTest { false }
        await client.stubSignedRecoveryInvocationForTest()

        let hookGate = HookGate()
        await client.setSignedRecoveryTestHookForTest {
            await hookGate.waitInHook()
        }

        let past = Date().addingTimeInterval(-800)
        await client.reobserveAcceptedSessionRecoveryForTest(now: past)
        await client.reobserveAcceptedSessionRecoveryForTest(now: past.addingTimeInterval(400))
        let countBefore = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(countBefore, 2)

        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            await hookGate.hasEntered()
        }
        let heartbeatsAtEntry = await recorder.frames.filter { $0["type"] as? String == "heartbeat" }.count

        // Heartbeat tick must keep firing while the signed-recovery download hook stays blocked.
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            let count = await recorder.frames.filter { $0["type"] as? String == "heartbeat" }.count
            return count >= heartbeatsAtEntry + 2
        }

        XCTAssertEqual(socket.cancelCountSnapshot(), 0)
        await hookGate.release()
        await client.stop()
    }

    func testReconnectBackoffResetsAfterAcceptedSessionDisconnects() async throws {
        actor AttemptProbe {
            private var attempts = 0
            private var attempt6FinishedAt: Date?
            private var attempt7StartedAt: Date?
            private weak var client: CoordinatorClient?

            func setClient(_ client: CoordinatorClient) {
                self.client = client
            }

            func runAttempt() async throws {
                attempts += 1
                let current = attempts
                if current <= 5 {
                    throw URLError(.cannotConnectToHost)
                }
                if current == 6 {
                    await client?.acceptAssignedSessionForTest(assignedID: "accepted-before-drop")
                    attempt6FinishedAt = Date()
                    throw URLError(.networkConnectionLost)
                }
                if current == 7 {
                    attempt7StartedAt = Date()
                }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw CancellationError()
            }

            func reconnectGapSeconds() -> TimeInterval? {
                guard let attempt6FinishedAt, let attempt7StartedAt else { return nil }
                return attempt7StartedAt.timeIntervalSince(attempt6FinishedAt)
            }
        }

        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let probe = AttemptProbe()
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            reconnectInitialBackoffNanoseconds: 20_000_000,
            connectAndRunOverride: {
                try await probe.runAttempt()
            }
        )
        await probe.setClient(client)
        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()

        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            await probe.reconnectGapSeconds() != nil
        }

        let observedGap = await probe.reconnectGapSeconds()
        let gap = try XCTUnwrap(observedGap)
        // Without resetting backoff on session acceptance, 5 failures grow backoff to 640ms.
        XCTAssertLessThan(gap, 0.20, "Accepted session disconnect must reset reconnect backoff to initial (20ms), got \(gap)s")
        await client.stop()
    }

    // SPEC-020 R-4.13: a headless_fleet / system-domain provider is operator-managed,
    // never "stuck." Its accepted-session re-observation MUST classify no stuck signal
    // (even a newer missing-target recommendation that would otherwise count), so the
    // R005 counter never increments and the signed rail is never pointlessly invoked —
    // matching the primary path's headless_operator_update_required skip.
    func testAcceptedSessionHeadlessProviderNeverAccruesR005() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            credentialStore: .protectedFile
        )
        await client.setHeadlessTopologyOverrideForTest { true }
        // Same newer + missing-target shape that reaches eligibility for a
        // consumer_user provider; the headless guard must suppress it entirely.
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        await client.stubSignedRecoveryInvocationForTest()

        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(800))

        let count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        let invocations = await client.signedRecoveryInvocationCountForTest()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(eligible)
        XCTAssertEqual(invocations, 0)
    }

    // SPEC-020-R005: a recorded cooldown for the recommended target is also a pure
    // observable stuck-signal and accumulates across ticks.
    func testAcceptedSessionCooldownObservationAccumulates() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // Isolate the marker store to a per-test home: this is the only accepted-recovery
        // test that depends on a PERSISTED cooldown surviving between calls. The default
        // shared marker store points at the real global cooldowns file, which other tests
        // in the full suite overwrite/clear — polluting the persisted cooldown and making
        // the observation return nil (count 0) under full-suite ordering. Create the
        // autoupdate root explicitly: recordCooldown does `try? atomicWrite`, which
        // silently no-ops if the directory is absent (a fresh temp home has no cooldown
        // written → activeCooldown nil → count 0), so the dir must exist for the
        // persisted cooldown to survive.
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-cooldown-observe-\(UUID().uuidString)", isDirectory: true)
        let autoupdateRoot = home.appendingPathComponent(".local/share/macprovider/autoupdate", isDirectory: true)
        try FileManager.default.createDirectory(at: autoupdateRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let markerStore = AutoUpdateMarkerStore(homeDirectory: home)
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            autoupdateMarkerStore: markerStore
        )
        // Compatibility-set target present (so not missing-target), but a recorded
        // cooldown keeps it unusable => .cooldownActive observation.
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: "set-x")
        await client.setRecordedCooldownForTest(target: "99.9.9", failureClass: .other)
        await client.setHeadlessTopologyOverrideForTest { false }
        await client.stubSignedRecoveryInvocationForTest()

        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(800))
        let count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertEqual(count, 3)
        XCTAssertTrue(eligible)
    }

    // SPEC-020-R005 round-8 HIGH (the exact regression): a has-compat-set target that
    // repeatedly fails must reach threshold across throttled re-observation ticks even
    // after its single ~300s cooldown has EXPIRED — the stuck signal is "attempted this
    // session and not progressed", not a momentary cooldown. Primary attempt records
    // count=1; the cooldown then expires; each later tick still increments to arm.
    func testRepeatedlyUnusableCompatSetTargetReachesThresholdAfterCooldownExpiry() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: "set-x")
        await client.stubSignedRecoveryInvocationForTest()

        // Primary attempt this session: the target is recorded as attempted and the
        // failure registers count=1. NO active cooldown is present at re-observation
        // time (it has expired) — the observation must rely on the attempted signal.
        await client.markTargetAttemptedForTest("99.9.9")
        await client.applyPrimaryRecommendationOutcomeForTest(.forwardProgressFailure, normalizedVersion: "99.9.9")
        var count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligibleEarly = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertEqual(count, 1)
        XCTAssertFalse(eligibleEarly)

        // Successive throttled ticks (cooldown long expired) still increment to arm.
        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 2)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertEqual(count, 3)
        XCTAssertTrue(eligible)
    }

    // SPEC-020-R005 round-8: a has-compat-set target that makes forward progress after
    // one failure does NOT keep counting — forward progress resets the tracker and
    // drops the cached recommendation, so the attempted signal is no longer observed.
    func testCompatSetTargetForwardProgressStopsAttemptedCounting() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: "set-x")
        await client.stubSignedRecoveryInvocationForTest()

        await client.markTargetAttemptedForTest("99.9.9")
        await client.applyPrimaryRecommendationOutcomeForTest(.forwardProgressFailure, normalizedVersion: "99.9.9")
        var interimCount = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(interimCount, 1)

        // Forward progress: reset + cache cleared.
        await client.applyPrimaryRecommendationOutcomeForTest(.forwardProgress, normalizedVersion: "99.9.9")
        interimCount = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(interimCount, 0)

        // Ticks find no cached recommendation (even though the target is still marked
        // attempted) and do not re-arm.
        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(800))
        let count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(eligible)
    }

    static func r005EligibleTrust() -> AutoUpdateTrustState {
        AutoUpdateTrustState(
            v2Accepted: true,
            tier: "pinned",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: true,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true
        )
    }

    static func r005IneligibleTrust() -> AutoUpdateTrustState {
        AutoUpdateTrustState(
            v2Accepted: false,
            tier: nil,
            encryptedLegValid: false,
            attestationRequired: false,
            attestationSatisfied: false,
            tokenConfigured: true,
            tokenValidated: false,
            bearerlessDuplicate: false,
            connected: false,
            stableReason: "attestation_degraded"
        )
    }

    private func primeAcceptedRecoveryEligible(_ client: CoordinatorClient, normalizedVersion: String) async {
        let compat = await client.recommendedCompatibilitySetIDForTest()
        let gen = await client.recommendationGenerationForTest()
        for _ in 0 ..< 3 {
            await client.registerRecommendationOutcomeForTest(
                .forwardProgressFailure,
                normalizedVersion: normalizedVersion,
                capturedCompatibilitySetID: compat,
                capturedGeneration: gen
            )
        }
    }

    // SPEC-020-R005 round-4 HIGH-2: an outcome computed against identity A must NOT
    // mutate the tracker if the live recommendation context changed (to B, or a new
    // generation) before the outcome resolves.
    func testStaleRecommendationOutcomeIsDiscarded() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: "set-A")

        // Capture identity A's context, then the coordinator payload changes to B.
        let capturedCompat = await client.recommendedCompatibilitySetIDForTest()
        let capturedGen = await client.recommendationGenerationForTest()
        await client.mutateRecommendedCompatibilitySetIDForTest("set-B")

        // A stale A-outcome must be discarded — neither A nor B counter is touched.
        let applied = await client.registerRecommendationOutcomeForTest(
            .forwardProgressFailure,
            normalizedVersion: "99.9.9",
            capturedCompatibilitySetID: capturedCompat,
            capturedGeneration: capturedGen
        )
        XCTAssertFalse(applied)
        var count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 0)

        // A fresh B-outcome (matching live context) IS applied.
        let compatB = await client.recommendedCompatibilitySetIDForTest()
        let genB = await client.recommendationGenerationForTest()
        let appliedB = await client.registerRecommendationOutcomeForTest(
            .forwardProgressFailure,
            normalizedVersion: "99.9.9",
            capturedCompatibilitySetID: compatB,
            capturedGeneration: genB
        )
        XCTAssertTrue(appliedB)
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 1)
    }

    // SPEC-020-R005 round-4 HIGH-1(a): the accepted-session signed rail is NOT
    // invoked when current autoupdate trust is lost, even at threshold eligibility.
    func testAcceptedRecoveryTrustLostBlocksSignedRailPreInvocation() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.stubSignedRecoveryInvocationForTest()
        await primeAcceptedRecoveryEligible(client, normalizedVersion: "99.9.9")
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertTrue(eligible)

        // Trust lost => no invocation despite eligibility.
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005IneligibleTrust() }
        await client.runSignedRecoveryDiscoveryForTest(now: Date())
        var invocations = await client.signedRecoveryInvocationCountForTest()
        XCTAssertEqual(invocations, 0)

        // Trust restored => the accepted-session recovery invokes.
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        await client.runSignedRecoveryDiscoveryForTest(now: Date().addingTimeInterval(1000))
        invocations = await client.signedRecoveryInvocationCountForTest()
        let lastWasAccepted = await client.lastSignedRecoveryWasAcceptedRecoveryForTest()
        XCTAssertEqual(invocations, 1)
        XCTAssertEqual(lastWasAccepted, true)
    }

    // SPEC-020-R005 round-4 HIGH-1(a)+(b): the pre-swap guard aborts on trust loss
    // and on primary-rail supersession (tracker no longer eligible).
    func testAcceptedRecoveryPreSwapGuardAbortsOnTrustLossAndSupersession() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await primeAcceptedRecoveryEligible(client, normalizedVersion: "99.9.9")

        // Trust eligible + tracker eligible => proceed.
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        var reason = await client.acceptedRecoveryPreSwapAbortReasonForTest()
        XCTAssertNil(reason)

        // Trust lost => abort.
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005IneligibleTrust() }
        reason = await client.acceptedRecoveryPreSwapAbortReasonForTest()
        XCTAssertEqual(reason, "trust_state_lost")

        // Trust restored but primary rail made forward progress (tracker reset) =>
        // abort as superseded.
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }
        await client.applyPrimaryRecommendationOutcomeForTest(.forwardProgress, normalizedVersion: "99.9.9")
        reason = await client.acceptedRecoveryPreSwapAbortReasonForTest()
        XCTAssertEqual(reason, "accepted_session_recovery_superseded_by_primary")
    }

    // SPEC-020-R005 round-5 HIGH: the pre-swap guard aborts on a recommendation-
    // context change (generation/identity) even while the tracker is still NOMINALLY
    // eligible for the OLD identity — eligibility lags a generation change by one
    // outcome registration, so the guard must not rely on tracker.isEligible alone.
    func testPreSwapGuardAbortsOnGenerationChangeDespiteStaleEligibility() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await primeAcceptedRecoveryEligible(client, normalizedVersion: "99.9.9")
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }

        // Capture the context at invocation (generation N, identity A).
        let capturedGen = await client.recommendationGenerationForTest()
        let capturedIdentityOpt = await client.acceptedSessionRecoveryIdentityForTest()
        let capturedIdentity = try XCTUnwrap(capturedIdentityOpt)

        // The coordinator context changes (reconnect / new recommendation B): the
        // generation bumps but the tracker is still eligible for identity A.
        await client.mutateRecommendedCompatibilitySetIDForTest("set-B")
        let stillEligibleForA = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertTrue(stillEligibleForA)

        // The guard, aware of the captured generation, aborts as superseded.
        let reason = await client.acceptedRecoveryPreSwapAbortReasonForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertEqual(reason, "accepted_session_recovery_superseded_by_primary")
    }

    // SPEC-020-R005 round-6 HIGH (the terminal fix): model the real temporal
    // sequence — the pre-drain early-out passes, the coordinator then accepts a new
    // recommendation DURING the drain await (generation bumps), and the authoritative
    // SWAP-BOUNDARY gate (evaluated after drain, at the swap) aborts as superseded
    // even though the tracker is still nominally eligible for the old identity.
    func testSwapBoundaryGateAbortsAfterMidDrainGenerationBump() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await primeAcceptedRecoveryEligible(client, normalizedVersion: "99.9.9")
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }

        // Invocation: capture (generation N, identity A).
        let capturedGen = await client.recommendationGenerationForTest()
        let capturedIdentityOpt = await client.acceptedSessionRecoveryIdentityForTest()
        let capturedIdentity = try XCTUnwrap(capturedIdentityOpt)

        // Pre-drain early-out passes (nothing has changed yet).
        let preDrain = await client.acceptedRecoveryPreSwapAbortReasonForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertNil(preDrain)
        var decision = await client.acceptedRecoverySwapBoundaryDecisionForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertEqual(decision, .proceed)

        // DURING the drain await, the coordinator accepts a new installable
        // recommendation B: the generation bumps; the tracker still reads eligible
        // for A (eligibility lags a generation by one outcome registration).
        await client.mutateRecommendedCompatibilitySetIDForTest("set-B")
        let stillEligibleForA = await client.acceptedSessionRecoveryEligibleForTest()
        XCTAssertTrue(stillEligibleForA)

        // The swap-boundary gate (evaluated after drain) aborts as superseded — the
        // signed rail will not swap under signed_release while the primary rail is
        // again viable.
        decision = await client.acceptedRecoverySwapBoundaryDecisionForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertEqual(decision, .abort(reason: "accepted_session_recovery_superseded_by_primary"))
    }

    // SPEC-020-R005 round-6 MEDIUM: re-observation must NOT count a stale cooldown
    // for a recommendation that is not newer than the running binary (a no-op
    // target, never an R005 stuck signal).
    func testNotNewerRecommendationWithCooldownDoesNotArmRecovery() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        // The recommended version equals the running binary version (not newer), and
        // it has an active cooldown from a prior failure.
        let running = CoordinatorClient.binaryVersion
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: running, compatibilitySetID: "set-x")
        await client.setRecordedCooldownForTest(target: running, failureClass: .other)
        // Even marked attempted, a not-newer target must never count (the newer guard
        // precedes the attempted signal — round-6 MEDIUM stays fixed under round-8).
        await client.markTargetAttemptedForTest(running)
        await client.stubSignedRecoveryInvocationForTest()

        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(800))
        let count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        let invocations = await client.signedRecoveryInvocationCountForTest()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(eligible)
        XCTAssertEqual(invocations, 0)
    }

    // SPEC-020-R005 round-5 MEDIUM: an accepted→disconnected transition after
    // invocation (no trust degradation) must NOT be blocked by the swap-boundary
    // gate. The gate permits the fallback: while accepted it proceeds, and after the
    // session drops it STILL proceeds (the disconnected R001 rail's swap does not
    // gate on coordinator-session trust).
    func testAcceptedToDisconnectedFallbackNotBlockedByTrustAtSwap() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await primeAcceptedRecoveryEligible(client, normalizedVersion: "99.9.9")
        await client.setAutoupdateTrustOverrideForTest { CoordinatorClientTests.r005EligibleTrust() }

        let capturedGen = await client.recommendationGenerationForTest()
        let capturedIdentityOpt = await client.acceptedSessionRecoveryIdentityForTest()
        let capturedIdentity = try XCTUnwrap(capturedIdentityOpt)

        // While still accepted: the swap-boundary gate proceeds.
        var decision = await client.acceptedRecoverySwapBoundaryDecisionForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertEqual(decision, .proceed)

        // Session drops (no attestation/token degradation): the swap-boundary gate
        // STILL proceeds — the disconnected R001 rail is not blocked.
        await client.configureAcceptedRecoveryForTest(accepted: false, recommendation: nil, compatibilitySetID: nil)
        decision = await client.acceptedRecoverySwapBoundaryDecisionForTest(
            capturedGeneration: capturedGen,
            capturedIdentity: capturedIdentity
        )
        XCTAssertEqual(decision, .proceed)
    }

    // SPEC-020-R005 (a) / re-audit HIGH-1: re-observation does NOT run and does NOT
    // count while the primary coordinator rail is in flight for the same identity.
    func testReobservationSkipsWhilePrimaryRailInFlight() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.stubSignedRecoveryInvocationForTest()

        // Primary rail owns this identity: the tick must be a complete no-op.
        await client.setCoordinatorRecommendationInFlightForTest("99.9.9")
        await client.reobserveAcceptedSessionRecoveryForTest(now: Date())
        var count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 0)

        // Once the primary rail releases the identity, observation resumes.
        await client.setCoordinatorRecommendationInFlightForTest(nil)
        await client.reobserveAcceptedSessionRecoveryForTest(now: Date().addingTimeInterval(400))
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 1)
    }

    // SPEC-020-R005 (b) / re-audit HIGH-2 / AC-V0.1-R005-3: after the primary rail
    // reaches forward progress, the resolved recommendation is dropped, so later
    // heartbeat ticks do NOT re-arm eligibility until a NEW recommendation arrives.
    func testForwardProgressClearsRecommendationAndPreventsReArm() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "v99.9.9", compatibilitySetID: nil)
        await client.stubSignedRecoveryInvocationForTest()

        let base = Date()
        await client.reobserveAcceptedSessionRecoveryForTest(now: base)
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(400))
        var count = await client.acceptedSessionRecoveryFailureCountForTest()
        XCTAssertEqual(count, 2)

        // Primary rail makes forward progress: counter resets AND the cached
        // recommendation is dropped.
        await client.applyPrimaryRecommendationOutcomeForTest(.forwardProgress, normalizedVersion: "99.9.9")
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        let cached = await client.currentCoordinatorRecommendationForTest()
        XCTAssertEqual(count, 0)
        XCTAssertNil(cached)

        // Subsequent ticks find no recommendation and do not re-arm.
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(1200))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(1600))
        await client.reobserveAcceptedSessionRecoveryForTest(now: base.addingTimeInterval(2000))
        count = await client.acceptedSessionRecoveryFailureCountForTest()
        let eligible = await client.acceptedSessionRecoveryEligibleForTest()
        let invocations = await client.signedRecoveryInvocationCountForTest()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(eligible)
        XCTAssertEqual(invocations, 0)
    }

    // SPEC-020-R005 / AC-V0.1-R005-4: an accepted-session recovery drains via the
    // coordinator-aware path (state_update draining + drain_status frames) so the
    // coordinator stops routing buyers.
    func testAcceptedSessionRecoveryDrainsViaCoordinatorAwarePath() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        // Live accepted session at drain time => coordinator-aware drain.
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: nil, compatibilitySetID: nil)

        let drained = await client.signedRecoveryDrainForTest(target: "1.9.0")
        XCTAssertTrue(drained)
        let frames = await recorder.frames
        XCTAssertTrue(frames.contains { ($0["type"] as? String) == "drain_status" }, "expected drain_status frame")
        XCTAssertTrue(
            frames.contains {
                ($0["type"] as? String) == "state_update" && ($0["state"] as? String) == "draining"
            },
            "expected state_update draining frame"
        )
    }

    func testDisconnectedRecoveryDrainSendsNoCoordinatorFrames() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // No accepted session (default) => local drain, no coordinator frames.
        let client = try await makeClient(status: status, recorder: recorder)

        let drained = await client.signedRecoveryDrainForTest(target: "1.9.0")
        XCTAssertTrue(drained)
        let frames = await recorder.frames
        XCTAssertFalse(frames.contains { ($0["type"] as? String) == "drain_status" })
        XCTAssertFalse(frames.contains { ($0["type"] as? String) == "state_update" })
    }

    // SPEC-020-R005 (d) / MEDIUM: if the accepted session drops before drain (the
    // coordinator-aware send throws), the drain falls back to the local drain and
    // still completes rather than failing.
    func testAcceptedSessionRecoveryDrainFallsBackToLocalWhenSendFails() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            sendOverride: { _ in throw CoordinatorClientTestError.sendStateUpdateFailed }
        )
        // Accepted at entry, but every coordinator send fails (session dropped).
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: nil, compatibilitySetID: nil)

        let drained = await client.signedRecoveryDrainForTest(target: "1.9.0")
        XCTAssertTrue(drained)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.activeRequestIDCount, 0)
    }

    // SPEC-020-R005 round-3 MEDIUM / AC-V0.1-R005-4: when the coordinator-aware
    // drain has already emitted state_update(draining) but a subsequent drain_status
    // send throws, the recovery must NOT silently local-drain. It must reconcile the
    // coordinator view by sending a terminal ready frame and abort the drain cycle.
    func testAcceptedSessionRecoveryReconcilesCoordinatorAfterPartialDrain() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // state_update frames succeed (coordinator-visible side effect fires), but
        // drain_status frames throw — simulating a socket that fails mid-drain after
        // the draining frame was already delivered.
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            sendOverride: { frame in
                if (frame["type"] as? String) == "drain_status" {
                    throw CoordinatorClientTestError.sendStateUpdateFailed
                }
                await recorder.append(frame)
            }
        )
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: nil, compatibilitySetID: nil)

        let drained = await client.signedRecoveryDrainForTest(target: "1.9.0")
        // Drain aborted (not completed) rather than proceeding to swap.
        XCTAssertFalse(drained)
        let frames = await recorder.frames
        // Coordinator saw the draining frame ...
        XCTAssertTrue(
            frames.contains {
                ($0["type"] as? String) == "state_update" && ($0["state"] as? String) == "draining"
            },
            "expected the draining side effect to have fired"
        )
        // ... and then a terminal ready frame reconciling the stale draining view.
        XCTAssertTrue(
            frames.contains {
                ($0["type"] as? String) == "state_update" && ($0["state"] as? String) == "ready"
            },
            "expected a terminal ready frame to reconcile the coordinator drain view"
        )
    }

    // SPEC-020-R005 round-4 MEDIUM-1: once a coordinator-visible drain side effect
    // fired, a transient failure of the compensating ready send must still ABORT the
    // cycle — never fall through to a local drain + swap while the coordinator may
    // still hold the stale draining view.
    func testAcceptedSessionRecoveryAbortsWhenReadyReconcileAlsoFails() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // The draining state_update succeeds (side effect fires); every other send —
        // including the compensating ready state_update and all drain_status — throws.
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            sendOverride: { frame in
                if (frame["type"] as? String) == "state_update",
                   (frame["state"] as? String) == "draining" {
                    await recorder.append(frame)
                    return
                }
                throw CoordinatorClientTestError.sendStateUpdateFailed
            }
        )
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: nil, compatibilitySetID: nil)

        let drained = await client.signedRecoveryDrainForTest(target: "1.9.0")
        // Aborted (no swap), even though the ready reconcile could not be delivered.
        XCTAssertFalse(drained)
        let frames = await recorder.frames
        XCTAssertTrue(
            frames.contains {
                ($0["type"] as? String) == "state_update" && ($0["state"] as? String) == "draining"
            },
            "expected the draining side effect to have fired"
        )
        // The ready reconcile threw, so no ready frame is recorded — but the cycle
        // still aborted rather than local-draining.
        XCTAssertFalse(
            frames.contains {
                ($0["type"] as? String) == "state_update" && ($0["state"] as? String) == "ready"
            }
        )
    }

    func testPostDrainReconnectLoopReentersConnectPath() async throws {
        let recorder = CoordinatorFrameRecorder()
        let attempts = ReconnectAttemptRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            reconnectGraceNanoseconds: 1_000_000,
            connectAndRunOverride: {
                let attempt = await attempts.recordAttempt()
                if attempt == 1 {
                    throw CoordinatorDrainComplete()
                }
                throw CancellationError()
            }
        )

        await client.start()
        try await Task.sleep(nanoseconds: 100_000_000)
        await client.stop()

        let attemptCount = await attempts.currentCount()
        XCTAssertEqual(attemptCount, 2)
    }

    func testTier2InvalidAuthRequestCloseIsClassifiedForRecovery() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(
            receiveResults: [.failure(CoordinatorClientTestError.closedByCoordinator)],
            closeCodeRawValue: 4001,
            closeReasonText: "invalid_auth_request: type\nforged\u{2028}line"
        )
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil }
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("invalid auth_request close should throw")
        } catch let CoordinatorAuthError.rejected(code, message) {
            XCTAssertEqual(code, "invalid_auth_request")
            XCTAssertEqual(message, "invalid_auth_request: type forged line")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTier2PreChallengeRejectedAuthResponseKeepsCoordinatorError() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejection = [
            "type": "auth_response",
            "version": 2,
            "status": "rejected",
            "error": [
                "code": "min_version_required",
                "message": "provider binary version v1.8.3 is below floor v1.8.4",
            ],
        ] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: rejection, options: [.withoutEscapingSlashes])
        let socket = FakeProviderWebSocketTask(receiveResults: [
            .success(.string(String(decoding: data, as: UTF8.self))),
        ])
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil }
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("pre-challenge auth_response rejection should throw")
        } catch let CoordinatorAuthError.rejected(code, message) {
            XCTAssertEqual(code, "min_version_required")
            XCTAssertEqual(message, "provider binary version v1.8.3 is below floor v1.8.4")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTier2ReferralCloseIsTypedWithoutEchoingRawCode() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "mp-0123456789abcdef0123456789abcdef"
        config.model = "model-a"
        let receiptKey = Curve25519.Signing.PrivateKey()
        let receiptPublicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(
            receiveResults: [.failure(CoordinatorClientTestError.closedByCoordinator)],
            closeCodeRawValue: 4005,
            closeReasonText: "referral_expired"
        )
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            providerReceiptPublicKey: receiptPublicKey,
            credentialBootstrap: true,
            bootstrapReceiptSigningKey: receiptKey,
            bootstrapReferralCode: "MAL1-S-key-issuer-secret-tag"
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("terminal referral close should throw")
        } catch let CoordinatorAuthError.rejected(code, message) {
            XCTAssertEqual(code, "referral_expired")
            XCTAssertEqual(message, "referral_expired")
            XCTAssertFalse(message.contains("MAL1"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testRepeatedInvalidAuthRequestFailuresFireRecoveryHook() async throws {
        let recorder = CoordinatorFrameRecorder()
        let attempts = ReconnectAttemptRecorder()
        let captured = CapturedWatchdogReason()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let preparationRan = LockedBox(false)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            reconnectInitialBackoffNanoseconds: 1_000_000,
            connectAndRunOverride: {
                _ = await attempts.recordAttempt()
                throw CoordinatorAuthError.rejected(
                    code: "invalid_auth_request",
                    message: "invalid auth_request"
                )
            },
            watchdogExitPreparation: {
                preparationRan.set(true)
            },
            watchdogExitHook: { reason in
                XCTAssertTrue(preparationRan.get(), "auth watchdog hook ran before synchronous cleanup")
                Task { await captured.set(reason) }
            }
        )

        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()
        try await Self.waitUntil(timeoutNanoseconds: 1_000_000_000) {
            await captured.value() != nil
        }
        await client.stop()

        let attemptCount = await attempts.currentCount()
        XCTAssertEqual(attemptCount, 3)
        let capturedReason = await captured.value()
        let reason = try XCTUnwrap(capturedReason)
        XCTAssertTrue(reason.contains("auth handshake failed 3 consecutive times"), reason)
        XCTAssertTrue(reason.contains("invalid_auth_request"), reason)
    }

    func testTransientReconnectFailureResetsAuthProtocolFailureStreak() async throws {
        let recorder = CoordinatorFrameRecorder()
        let attempts = ReconnectAttemptRecorder()
        let captured = CapturedWatchdogReason()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            reconnectInitialBackoffNanoseconds: 1_000_000,
            connectAndRunOverride: {
                let attempt = await attempts.recordAttempt()
                switch attempt {
                case 1, 2, 4, 5:
                    throw CoordinatorAuthError.rejected(
                        code: "invalid_auth_request",
                        message: "invalid auth_request"
                    )
                case 3:
                    throw CoordinatorClientTestError.closedByCoordinator
                default:
                    throw CancellationError()
                }
            },
            watchdogExitHook: { reason in
                Task { await captured.set(reason) }
            }
        )

        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()
        try await Self.waitUntil(timeoutNanoseconds: 1_000_000_000) {
            await attempts.currentCount() >= 6
        }
        await client.stop()

        let capturedReason = await captured.value()
        XCTAssertNil(capturedReason, "transient reconnect failures should reset the auth protocol failure streak")
        let attemptCount = await attempts.currentCount()
        XCTAssertGreaterThanOrEqual(attemptCount, 6)
    }

    // Regression: M1-1 / XSEC-1. When config.providerToken is set, the WS
    // connect attaches "Authorization: Bearer <token>". When unset, no
    // Authorization header is sent (preserves the legacy fleet's ability
    // to connect against a coordinator with require_provider_tokens=false).
    // Covers both v1 plaintext (wsTunneledMode=false) and v2 ECDH
    // (wsTunneledMode=true) connect paths via openWebSocket.
    func testWebSocketConnectAttachesBearerAuthorizationWhenTokenConfigured_v1Plaintext() async throws {
        let token = "test-token-deadbeef-deadbeef-deadbeef"
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        config.providerToken = token
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [.failure(CancellationError())])
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { factory.makeSocket(for: $0) }
        ))

        do {
            try await client.connectAndRunOnceForTest()
        } catch is CancellationError {
        } catch {
            // Other failures fine — we only care about the request handed to the factory.
        }

        let request = try XCTUnwrap(factory.lastRequest, "factory never received a URLRequest")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
    }

    func testWebSocketConnectAttachesBearerAuthorizationWhenTokenConfigured_v2Tier2() async throws {
        let token = "tier2-token-cafebabe-cafebabe-cafebabe"
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        config.providerToken = token
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [
            .failure(CoordinatorAuthError.invalidMessage("unrecognized auth message")),
        ])
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) }
        ))

        do {
            try await client.connectAndRunOnceForTest()
        } catch {
        }

        let request = try XCTUnwrap(factory.lastRequest, "factory never received a URLRequest")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
    }

    func testWebSocketConnectOmitsAuthorizationWhenTokenUnset() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        // providerToken intentionally not set
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [.failure(CancellationError())])
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { factory.makeSocket(for: $0) }
        ))

        do {
            try await client.connectAndRunOnceForTest()
        } catch {
        }

        let request = try XCTUnwrap(factory.lastRequest, "factory never received a URLRequest")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(socket.pingCountSnapshot(), 0, "provider auth must not wait for a coordinator PONG")
        XCTAssertTrue(socket.sentFrames().contains { $0["type"] as? String == "hello" })
    }

    func testInvalidInstallerBootstrapBearerRecoversWithSameKeyWithoutResendingStaleToken() async throws {
        let directory = try Self.makeTemporaryDirectory(prefix: "bootstrap-recovery-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.yaml")
        let providerID = "mp-0123456789abcdef0123456789abcdef"
        let staleToken = String(repeating: "a", count: 64)
        let recoveredToken = String(repeating: "b", count: 64)
        try Data("""
        model: model-a
        coordinator_url: wss://127.0.0.1:8444/ws/provider
        provider_id: \(providerID)
        provider_token: \(staleToken)
        """.utf8).write(to: configURL)

        var config = AppConfig.defaults(configPath: configURL.path)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = staleToken
        let receiptKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejected = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "invalid_token"
        )
        let responder = FakeTier2AuthResponder(
            outcome: .accepted,
            providerID: providerID,
            assignedProviderToken: recoveredToken
        )
        let recovered = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await responder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [rejected, recovered])
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(values: [providerID: staleToken])
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: receiptKey,
            providerCredentialStore: credentialStore
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("successful credential recovery should request an authenticated reconnect")
        } catch is CoordinatorAuthUpgradeReconnect {
        } catch {
            XCTFail("unexpected recovery error: \(error)")
        }

        let requests = factory.requestsSnapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(staleToken)")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        let onDisk = try String(contentsOf: configURL)
        XCTAssertFalse(onDisk.contains("provider_token:"))
        XCTAssertEqual(try credentialStore.load(providerID: providerID), recoveredToken)
        XCTAssertGreaterThan(recovered.cancelCountSnapshot(), 0)
    }

    func testLabScopedPrivacyIdentityCarriesIntoBootstrapRecoveryClient() async throws {
        let directory = try Self.makeRelayBlindSecureTemporaryDirectory(prefix: "bootstrap-recovery-lab-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateRoot = directory.appendingPathComponent("relay-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let configURL = directory.appendingPathComponent("config.yaml")
        let providerID = "mp-11223344556677889900aabbccddeeff"
        let staleToken = String(repeating: "1", count: 64)
        let recoveredToken = String(repeating: "2", count: 64)
        try Data("""
        model: model-a
        coordinator_url: ws://127.0.0.1:19080/v2/provider
        provider_id: \(providerID)
        provider_token: \(staleToken)
        relay_blind_enabled: true
        privacy_class_beta: true
        credential_store: protected_file
        relay_blind_state_directory: \(stateRoot.path)
        """.utf8).write(to: configURL)

        var config = AppConfig.defaults(configPath: configURL.path)
        config.coordinatorURL = "ws://127.0.0.1:19080/v2/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = staleToken
        config.relayBlindEnabled = true
        config.privacyClassBeta = true
        config.credentialStore = .protectedFile
        config.relayBlindStateDirectory = stateRoot.path
        let scope = try PrivacyLabIdentityScope.validated(config: config, isolateLifecycle: true)
        let receiptKey = Curve25519.Signing.PrivateKey()
        let privacySigner = try SELivenessTestSigning.generate()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejected = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "invalid_token"
        )
        let responder = FakeTier2AuthResponder(
            outcome: .accepted,
            providerID: providerID,
            assignedProviderToken: recoveredToken
        )
        let recovered = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await responder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [rejected, recovered])
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(values: [providerID: staleToken])
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            privacyPostureProbeOverride: CoordinatorClientGreenPrivacyPostureProbe(),
            privacySESignerOverride: privacySigner,
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: receiptKey,
            providerCredentialStore: credentialStore,
            privacyLabIdentityScope: scope
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("successful credential recovery should request an authenticated reconnect")
        } catch is CoordinatorAuthUpgradeReconnect {
        } catch {
            XCTFail("unexpected recovery error: \(error)")
        }

        let recoveredFrames = recovered.sentFrames()
        let initial = try XCTUnwrap(recoveredFrames.first)
        let enrollment = try XCTUnwrap(initial["privacy_enrollment"] as? [String: Any])
        XCTAssertEqual(enrollment["se_public_key"] as? String, privacySigner.publicKeyBase64)
        XCTAssertEqual(try credentialStore.load(providerID: providerID), recoveredToken)
    }

    /// #2537: a code-signature check that blocks in securityd must not hang
    /// reconnect. The attempt fails within the bound, before any socket or
    /// hello, and the next attempt after the check returns sends the hello
    /// with privacy key records.
    func testBlockingCodeSignatureCheckFailsReconnectAttemptClosedWithinBound() async throws {
        let directory = try Self.makeRelayBlindSecureTemporaryDirectory(prefix: "privacy-code-identity-pending-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateRoot = directory.appendingPathComponent("relay-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let configURL = directory.appendingPathComponent("config.yaml")
        let providerID = "mp-11223344556677889900aabbccddeeff"
        let token = String(repeating: "1", count: 64)
        try Data("""
        model: model-a
        coordinator_url: ws://127.0.0.1:19080/v2/provider
        provider_id: \(providerID)
        provider_token: \(token)
        relay_blind_enabled: true
        privacy_class_beta: true
        credential_store: protected_file
        relay_blind_state_directory: \(stateRoot.path)
        """.utf8).write(to: configURL)
        var config = AppConfig.defaults(configPath: configURL.path)
        config.coordinatorURL = "ws://127.0.0.1:19080/v2/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = token
        config.relayBlindEnabled = true
        config.privacyClassBeta = true
        config.credentialStore = .protectedFile
        config.relayBlindStateDirectory = stateRoot.path
        let scope = try PrivacyLabIdentityScope.validated(config: config, isolateLifecycle: true)

        let release = DispatchSemaphore(value: 0)
        let reader = PrivacyCodeIdentityReader(timeout: 0.2) {
            release.wait()
            return PrivacyCodeIdentity(
                signatureValid: true,
                cdhashHex: String(repeating: "cd", count: 20),
                teamID: "AB12CD34EF",
                signingIdentifier: "live.malibu.provider.cli",
                grantedEntitlements: []
            )
        }
        let probe = SystemPrivacyPostureProbe(syscalls: PrivacyPostureSyscalls(
            disableCoreDumps: { true },
            denyAttach: { true },
            processIsTraced: { false },
            codeSignStatus: { PrivacyPostureFlags.requiredStatus },
            readCodeIdentity: { reader.identity() },
            csrCheck: { _ in 1 },
            environment: { [:] }
        ))
        let socket = FakeProviderWebSocketTask(receiveResults: [.failure(CancellationError())])
        let spare = FakeProviderWebSocketTask(receiveResults: [.failure(CancellationError())])
        let factory = FakeProviderWebSocketFactory(sockets: [socket, spare])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            privacyPostureProbeOverride: probe,
            privacySESignerOverride: try SELivenessTestSigning.generate(),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: Curve25519.Signing.PrivateKey(),
            providerCredentialStore: InMemoryProviderCredentialStore(values: [providerID: token]),
            privacyLabIdentityScope: scope
        ))

        let started = Date()
        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("an attempt without a code-signature verdict must fail")
        } catch let error as PrivacyCodeIdentityPending {
            XCTAssertEqual(
                CoordinatorClient.lifecycleClassification(for: error).reasonCode,
                "privacy_code_identity_pending"
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertTrue(factory.requestsSnapshot().isEmpty, "no socket and no hello without a verdict")
        XCTAssertTrue(socket.sentFrames().isEmpty)

        release.signal()
        do {
            try await client.connectAndRunOnceForTest()
        } catch is PrivacyCodeIdentityPending {
            XCTFail("the attempt after the verdict must pass the gate")
        } catch {
        }
        XCTAssertFalse(factory.requestsSnapshot().isEmpty)
        let hello = try XCTUnwrap(socket.sentFrames().first)
        XCTAssertNotNil(hello["privacy_key_records"])
    }

    func testPrivacyOffLabScopeDoesNotRequireOrDefaultLoadSigningInjections() async throws {
        let directory = try Self.makeRelayBlindSecureTemporaryDirectory(prefix: "privacy-off-lab-scope-")
        defer { try? FileManager.default.removeItem(at: directory) }

        var config = AppConfig.defaults(configPath: directory.appendingPathComponent("config.yaml").path)
        config.coordinatorURL = "ws://127.0.0.1:19080/v2/provider"
        config.providerID = "provider-privacy-off-lab"
        config.model = "model-a"
        config.relayBlindEnabled = true
        config.privacyClassBeta = false
        config.credentialStore = .protectedFile
        config.relayBlindStateDirectory = directory.path
        let scope = try XCTUnwrap(PrivacyLabIdentityScope.validatedIfRequested(
            config: config,
            isolateLifecycle: true,
            requested: true
        ))
        let runtime = try await ModelRuntime(modelID: nil)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )

        XCTAssertNotNil(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            privacyLabIdentityScope: scope
        ))
        XCTAssertNotNil(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            privacyLabIdentityScope: scope
        ))
        XCTAssertNotNil(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            seLivenessSignerOverride: try SELivenessTestSigning.generate(),
            privacyLabIdentityScope: scope
        ))
    }

    func testPrivacyOffLabScopeWithoutLivenessOverrideIgnoresChallenge() async throws {
        let directory = try Self.makeRelayBlindSecureTemporaryDirectory(prefix: "privacy-off-lab-liveness-")
        defer { try? FileManager.default.removeItem(at: directory) }

        var config = AppConfig.defaults(configPath: directory.appendingPathComponent("config.yaml").path)
        config.coordinatorURL = "ws://127.0.0.1:19080/v2/provider"
        config.providerID = "provider-privacy-off-liveness"
        config.model = "model-a"
        config.relayBlindEnabled = true
        config.privacyClassBeta = false
        config.credentialStore = .protectedFile
        config.relayBlindStateDirectory = directory.path
        let scope = try XCTUnwrap(PrivacyLabIdentityScope.validatedIfRequested(
            config: config,
            isolateLifecycle: true,
            requested: true
        ))
        let runtime = try await ModelRuntime(modelID: nil)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sendOverride: { frame in await recorder.append(frame) },
            privacyLabIdentityScope: scope
        ))

        let challenge = [
            "type": "se_liveness_challenge",
            "version": 1,
            "nonce": "nonce-privacy-off-lab",
            "timestamp": "2026-10-07T00:00:00Z",
        ] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: challenge)
        try await client.handleForTest(.string(String(decoding: data, as: UTF8.self)))

        let frames = await recorder.frames
        XCTAssertFalse(frames.contains { $0["type"] as? String == "se_liveness_response" })
    }

    func testPrivacyOffLabScopeCarriesIntoBootstrapRecoveryClient() async throws {
        let directory = try Self.makeRelayBlindSecureTemporaryDirectory(prefix: "bootstrap-recovery-privacy-off-lab-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateRoot = directory.appendingPathComponent("relay-state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let providerID = "mp-00112233445566778899aabbccddeeff"
        let staleToken = String(repeating: "3", count: 64)
        let recoveredToken = String(repeating: "4", count: 64)
        var config = AppConfig.defaults(configPath: directory.appendingPathComponent("config.yaml").path)
        config.coordinatorURL = "ws://127.0.0.1:19080/v2/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = staleToken
        config.relayBlindEnabled = true
        config.privacyClassBeta = false
        config.credentialStore = .protectedFile
        config.relayBlindStateDirectory = stateRoot.path
        let scope = try XCTUnwrap(PrivacyLabIdentityScope.validatedIfRequested(
            config: config,
            isolateLifecycle: true,
            requested: true
        ))
        let receiptKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejected = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "invalid_token"
        )
        let responder = FakeTier2AuthResponder(
            outcome: .accepted,
            providerID: providerID,
            assignedProviderToken: recoveredToken
        )
        let recovered = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await responder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [rejected, recovered])
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(values: [providerID: staleToken])
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            seLivenessSignerOverride: try SELivenessTestSigning.generate(),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: receiptKey,
            providerCredentialStore: credentialStore,
            privacyLabIdentityScope: scope
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("successful credential recovery should request an authenticated reconnect")
        } catch is CoordinatorAuthUpgradeReconnect {
        } catch {
            XCTFail("unexpected recovery error: \(error)")
        }

        let recoveredFrames = recovered.sentFrames()
        let initial = try XCTUnwrap(recoveredFrames.first)
        XCTAssertNil(initial["privacy_enrollment"])
        XCTAssertEqual(try credentialStore.load(providerID: providerID), recoveredToken)
    }

    func testMalibuOriginDoesNotSuppressCLIOwnedBootstrapRecovery() async throws {
        let directory = try Self.makeTemporaryDirectory(prefix: "bootstrap-malibu-boundary-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.yaml")
        let providerID = "mp-00112233445566778899aabbccddeeff"
        let staleToken = String(repeating: "d", count: 64)
        let recoveredToken = String(repeating: "e", count: 64)
        try Data("""
        model: model-a
        coordinator_url: wss://127.0.0.1:8444/ws/provider
        provider_id: \(providerID)
        provider_token: \(staleToken)
        managed_by: malibu-app
        """.utf8).write(to: configURL)

        var config = AppConfig.defaults(configPath: configURL.path)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = staleToken
        config.managedBy = "malibu-app"
        let receiptKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejected = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "invalid_token"
        )
        let responder = FakeTier2AuthResponder(
            outcome: .accepted,
            providerID: providerID,
            assignedProviderToken: recoveredToken
        )
        let recovered = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await responder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [rejected, recovered])
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(values: [providerID: staleToken])
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: receiptKey,
            providerCredentialStore: credentialStore
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("successful credential recovery should request an authenticated reconnect")
        } catch is CoordinatorAuthUpgradeReconnect {
        } catch {
            XCTFail("unexpected recovery error: \(error)")
        }

        let requests = factory.requestsSnapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(staleToken)")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        let loaded = try ConfigLoader.load(
            cli: CLIOverrides(configPath: configURL.path),
            environment: [:]
        )
        XCTAssertNil(loaded.providerToken)
        XCTAssertEqual(try credentialStore.load(providerID: providerID), recoveredToken)
    }

    func testConfirmedInstallerBootstrapCredentialRecoveryFailsClosedWithoutMutation() async throws {
        let directory = try Self.makeTemporaryDirectory(prefix: "bootstrap-confirmed-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.yaml")
        let providerID = "mp-fedcba9876543210fedcba9876543210"
        let confirmedToken = String(repeating: "c", count: 64)
        try Data("""
        model: model-a
        coordinator_url: wss://127.0.0.1:8444/ws/provider
        provider_id: \(providerID)
        provider_token: \(confirmedToken)
        """.utf8).write(to: configURL)

        var config = AppConfig.defaults(configPath: configURL.path)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = providerID
        config.model = "model-a"
        config.providerToken = confirmedToken
        let receiptKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let rejectedBearer = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "invalid_token"
        )
        let rejectedRecovery = FakeProviderWebSocketTask(
            receiveResults: [.failure(CancellationError())],
            closeCodeRawValue: 4005,
            closeReasonText: "bootstrap_token_used"
        )
        let factory = FakeProviderWebSocketFactory(sockets: [rejectedBearer, rejectedRecovery])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            receiptIdentitySigningKey: receiptKey
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("confirmed credential mismatch must fail closed")
        } catch let CoordinatorAuthError.rejected(code, _) {
            XCTAssertEqual(code, "invalid_token")
        } catch {
            XCTFail("unexpected confirmed-credential error: \(error)")
        }

        let requests = factory.requestsSnapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(confirmedToken)")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        let loaded = try ConfigLoader.load(
            cli: CLIOverrides(configPath: configURL.path),
            environment: [:]
        )
        XCTAssertEqual(loaded.providerToken, confirmedToken)
    }

    func testCredentialBootstrapForcesV2WhenWSTunneledModeIsDisabled() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        let receiptKey = Curve25519.Signing.PrivateKey()
        let receiptPublicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [.failure(CancellationError())])
        let factory = FakeProviderWebSocketFactory(sockets: [socket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            providerReceiptPublicKey: receiptPublicKey,
            credentialBootstrap: true,
            bootstrapReceiptSigningKey: receiptKey
        ))

        do {
            try await client.connectAndRunOnceForTest()
        } catch {
        }

        let first = try XCTUnwrap(socket.sentFrames().first)
        XCTAssertEqual(first["type"] as? String, "auth_request")
        XCTAssertEqual(first["version"] as? Int, 2)
        XCTAssertEqual(first["stage"] as? String, "initial")
        XCTAssertEqual(first["credential_bootstrap"] as? Bool, true)
    }

    // Regression: M1-1 follow-up (codex security audit 2026-06-11). The
    // NoRedirectURLSessionDelegate refuses HTTP redirects on the provider
    // WS task so the Authorization: Bearer <token> header cannot leak to an
    // attacker-controlled redirect target. Pre-fix URLSession.shared
    // followed redirects with credential headers attached.
    func testNoRedirectURLSessionDelegateRefusesRedirect() {
        let delegate = NoRedirectURLSessionDelegate()
        let session = URLSession.shared
        let dummyURL = URL(string: "https://example.test/ws/provider")!
        let task = session.dataTask(with: dummyURL)
        let response = HTTPURLResponse(
            url: dummyURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://attacker.test/ws/provider"]
        )!
        let newRequest = URLRequest(url: URL(string: "https://attacker.test/ws/provider")!)

        var capturedRequest: URLRequest? = URLRequest(url: dummyURL) // non-nil sentinel
        let expectation = self.expectation(description: "completion called")
        delegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest
        ) { request in
            capturedRequest = request
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1.0)
        task.cancel()
        XCTAssertNil(capturedRequest, "delegate must call completion with nil to refuse the redirect")
    }

    // Keepalive sends a heartbeat TEXT frame on the sub-interval tick and sends
    // NO WebSocket control ping. A provider->coordinator control PING triggers
    // the coordinator's auto-PONG write onto a stale (never-cleared) write
    // deadline, which fails with i/o timeout and drops the session; control
    // frames also do not count as liveness on the coordinator. So keepalive must
    // be a text heartbeat, never a ping. See startHeartbeat doc-comment.
    func testCoordinatorSessionKeepaliveSendsHeartbeatTextFrameAndNoPing() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // The socket ends once the client has sent a heartbeat (or after a
        // generous bound), not after a fixed wall-clock window, so a loaded
        // runner cannot end it before the first keepalive tick.
        let receives = KeepaliveReceiveCounter()
        let socket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                if await receives.next() == 1 {
                    return .string("""
                    {"type":"hello_ack","assigned_id":"session-1","heartbeat_interval_s":1,"tier":"pinned","compatibility_policy":"unconfigured"}
                    """)
                }
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline, !socket.sentFrames().contains(where: { $0["type"] as? String == "heartbeat" }) {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                throw CancellationError()
            }
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { _ in socket },
            sleepAssertionFactory: { nil }
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("expected the fake coordinator socket to end")
        } catch let error as URLError {
            // Socket cancellation is a reconnectable transport failure; the
            // owning serving task has not been cancelled.
            XCTAssertEqual(error.code, .networkConnectionLost)
        }

        // A heartbeat text frame is emitted on the keepalive tick (interval 1s,
        // tick capped at <= interval)...
        XCTAssertTrue(socket.sentFrames().contains { $0["type"] as? String == "heartbeat" })
        // ...and no WebSocket control ping is ever sent.
        XCTAssertEqual(socket.pingCountSnapshot(), 0)
        await client.cleanupConnectionForTest()
    }

    func testHelloIncludesModelHashWhenAvailable() async throws {
        let recorder = CoordinatorFrameRecorder()
        let modelHash = String(repeating: "a", count: 64)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: modelHash
        )
        let client = try await makeClient(status: status, recorder: recorder)

        let hello = await client.helloMessage()

        XCTAssertEqual(hello["model_hash"] as? String, modelHash)
    }

    func testHelloOmitsModelHashWhenUnavailable() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        let hello = await client.helloMessage()

        XCTAssertNil(hello["model_hash"])
    }

    func testAdmissionMessagesIncludeInstalledSignedCompatibilitySetID() async throws {
        let recorder = CoordinatorFrameRecorder()
        let setID = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            compatibilitySetIDOverride: setID
        )

        let hello = await client.helloMessage()
        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())

        XCTAssertEqual(hello["compatibility_set_id"] as? String, setID)
        XCTAssertEqual(auth["compatibility_set_id"] as? String, setID)
    }

    func testConfiguredHelloAckMustEchoInstalledCompatibilitySetID() async throws {
        let recorder = CoordinatorFrameRecorder()
        let installed = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            compatibilitySetIDOverride: installed
        )

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-v1",
                "heartbeat_interval_s": 30,
            ])
            XCTFail("expected missing compatibility-set policy to fail")
        } catch let CoordinatorAuthError.invalidMessage(message) {
            XCTAssertTrue(message.contains("omitted explicit compatibility-set policy"), message)
        }

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-v1",
                "heartbeat_interval_s": 30,
                "compatibility_policy": "configured",
                "accepted_compatibility_set_id": target,
                "recommended_compatibility_set_id": target,
            ])
            XCTFail("expected mismatched compatibility-set acknowledgement to fail")
        } catch let CoordinatorAuthError.invalidMessage(message) {
            XCTAssertTrue(message.contains("compatibility-set acknowledgement"), message)
        }
    }

    func testExplicitlyUnconfiguredHelloAckRetainsLegacyAdmission() async throws {
        let recorder = CoordinatorFrameRecorder()
        let installed = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-compatibility-unconfigured-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let markerStore = AutoUpdateMarkerStore(homeDirectory: home)
        try markerStore.persistCompatibilityAdmission(
            acceptedCompatibilitySetID: installed,
            recommendedCompatibilitySetID: target
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            compatibilitySetIDOverride: installed,
            autoupdateMarkerStore: markerStore
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "unconfigured",
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerStore.compatibilityAdmissionURL.path))
        await client.stop()
    }

    func testConfiguredHelloAckPersistsFreshExactCompatibilityTargetUntilDisconnect() async throws {
        let recorder = CoordinatorFrameRecorder()
        let installed = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-compatibility-configured-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let markerStore = AutoUpdateMarkerStore(homeDirectory: home)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            compatibilitySetIDOverride: installed,
            autoupdateMarkerStore: markerStore
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-v1",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": installed,
            "recommended_compatibility_set_id": target,
        ])

        let admission = try markerStore.readCompatibilityAdmissionForTest()
        XCTAssertEqual(admission.acceptedCompatibilitySetID, installed)
        XCTAssertEqual(admission.recommendedCompatibilitySetID, target)
        await client.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerStore.compatibilityAdmissionURL.path))
    }

    // SPEC-020-R007: compatibility_set_revoked is bound to the accepted set (the
    // set this provider reported) and the recommended set; absent means not
    // revoked; a malformed or contradictory value fails the acknowledgement.
    func testCompatibilitySetRevokedBindsARevocationNoticeToTheAcceptedSession() async throws {
        let installed = "Augustas11/macprovider:v1.8.233@cccccccccccccccccccccccccccccccccccccccc"
        let target = "Augustas11/macprovider:v1.8.232@dddddddddddddddddddddddddddddddddddddddd"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        func ack(_ extra: [String: Any], policy: String = "configured") -> [String: Any] {
            var payload: [String: Any] = [
                "type": "hello_ack",
                "assigned_id": "assigned-v1",
                "heartbeat_interval_s": 30,
                "compatibility_policy": policy,
            ]
            if policy == "configured" {
                payload["accepted_compatibility_set_id"] = installed
                payload["recommended_compatibility_set_id"] = target
            }
            return payload.merging(extra) { _, new in new }
        }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-revocation-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let markerStore = AutoUpdateMarkerStore(homeDirectory: home)
        func makeRevocationClient() async throws -> CoordinatorClient {
            try await makeClient(
                status: status,
                recorder: CoordinatorFrameRecorder(),
                compatibilitySetIDOverride: installed,
                autoupdateMarkerStore: markerStore
            )
        }

        let client = try await makeRevocationClient()
        try await client.handleCoordinatorPayloadForTest(ack(["compatibility_set_revoked": true]))
        let notice = await client.coordinatorRevocationNoticeForTest()
        XCTAssertEqual(notice, CoordinatorRevocationNotice(revokedCompatibilitySetID: installed, recommendedCompatibilitySetID: target))
        await client.stop()
        let cleared = await client.coordinatorRevocationNoticeForTest()
        XCTAssertNil(cleared, "a disconnect must clear the revocation notice")

        for flag: Any? in [nil, false] {
            let other = try await makeRevocationClient()
            try await other.handleCoordinatorPayloadForTest(ack(flag.map { ["compatibility_set_revoked": $0] } ?? [:]))
            let none = await other.coordinatorRevocationNoticeForTest()
            XCTAssertNil(none, "no notice without compatibility_set_revoked: true (\(String(describing: flag)))")
            await other.stop()
        }

        for (extra, policy) in [
            (["compatibility_set_revoked": 1] as [String: Any], "configured"),
            (["compatibility_set_revoked": "true"], "configured"),
            (["compatibility_set_revoked": true], "unconfigured"),
        ] {
            let other = try await makeRevocationClient()
            do {
                try await other.handleCoordinatorPayloadForTest(ack(extra, policy: policy))
                XCTFail("expected \(extra) under \(policy) to fail the acknowledgement")
            } catch CoordinatorAuthError.invalidMessage {
            }
            let none = await other.coordinatorRevocationNoticeForTest()
            XCTAssertNil(none)
            await other.stop()
        }
    }

    func testConfiguredAuthResponseRejectsMismatchedCompatibilitySetBeforeSessionAcceptance() async throws {
        let recorder = CoordinatorFrameRecorder()
        let installed = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            compatibilitySetIDOverride: installed
        )
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )

        do {
            try await client.acceptAuthResponseForTest([
                "type": "auth_response",
                "version": 2,
                "status": "accepted",
                "assigned_id": "assigned-v2",
                "heartbeat_interval_s": 30,
                "compatibility_policy": "configured",
                "accepted_compatibility_set_id": target,
                "recommended_compatibility_set_id": target,
                "tier2_session": [
                    "encrypted_leg": [
                        "enabled": true,
                        "alg": Tier2ProviderSession.aeadSuite,
                        "kid": "kid-test",
                    ],
                ],
            ], session: session)
            XCTFail("expected mismatched compatibility-set acknowledgement to fail")
        } catch let CoordinatorAuthError.invalidMessage(message) {
            XCTAssertTrue(message.contains("compatibility-set acknowledgement"), message)
        }
        let acceptedKeyID = await client.tier2KeyIDForTest()
        XCTAssertNil(acceptedKeyID)
    }

    // #1354 S2: `wss` is required for production, but an insecure `ws` scheme is
    // allowed for loopback hosts only so isolated test/staging coordinators can be
    // reached (matching CoordinatorReadinessClient's loopback exemption). Any
    // other scheme is rejected — now with an explicit stderr diagnostic rather
    // than the previous misleading "check this Mac's internet connection".
    func testWSScheme_AllowsWSForLoopback_RejectsWSForRemote() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        var base = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        base.providerID = "provider-test"
        base.model = "model-a"

        // ws:// to a loopback coordinator is now accepted (isolated-coordinator onboarding).
        // NOTE: bracketed IPv6 `ws://[::1]` is intentionally NOT accepted — URLComponents
        // reports its host as "[::1]", and CoordinatorReadinessClient uses the identical
        // unbracketed "::1" loopback check, so accepting it only here would reintroduce the
        // WS-vs-readiness asymmetry S2 fixes. Loopback coordinators use 127.0.0.1/localhost.
        for loopback in ["ws://127.0.0.1:8444/ws/provider", "ws://localhost:8444/ws/provider"] {
            var cfg = base
            cfg.coordinatorURL = loopback
            XCTAssertNotNil(
                CoordinatorClient(config: cfg, modelRuntime: runtime, providerStatus: status),
                "expected ws:// loopback URL \(loopback) to be accepted")
        }

        // wss:// with a host is always accepted.
        var secure = base
        secure.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        XCTAssertNotNil(CoordinatorClient(config: secure, modelRuntime: runtime, providerStatus: status))

        // Every rejection case returns nil (with an explicit stderr diagnostic).
        let rejected = [
            "ws://coordinator.malibu.tech/ws/provider", // remote plaintext downgrade
            "wss:///ws/provider",                        // missing host
            "http://127.0.0.1:8444/ws/provider",         // unsupported scheme
            "ws://user@localhost:8444/ws/provider",      // userinfo smuggle on loopback
            "wss://user:pw@coordinator.malibu.tech/ws",  // userinfo smuggle on wss
        ]
        for bad in rejected {
            var cfg = base
            cfg.coordinatorURL = bad
            XCTAssertNil(
                CoordinatorClient(config: cfg, modelRuntime: runtime, providerStatus: status),
                "expected coordinator URL \(bad) to be rejected")
        }

        // A nil coordinator URL is rejected.
        var missing = base
        missing.coordinatorURL = nil
        XCTAssertNil(CoordinatorClient(config: missing, modelRuntime: runtime, providerStatus: status))
    }

    func testRequestPairOT_NeverEmitted_OnAdmissionFrames() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        let helloJSON = Self.jsonString(await client.helloMessage())
        let authJSON = Self.jsonString(await client.authInitialMessage(attempt: Tier2AuthAttempt()))

        XCTAssertFalse(helloJSON.contains("request_pair_ot"), helloJSON)
        XCTAssertFalse(authJSON.contains("request_pair_ot"), authJSON)
    }

    func testHelloAckAssignedProviderTokenTriggersAuthUpgradeReconnect() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-token-reconnect-")
        let configPath = dir.appendingPathComponent("config.yaml").path
        try "provider_id: provider-test\nmodel: model-a\n".write(
            toFile: configPath,
            atomically: true,
            encoding: .utf8
        )
        var config = AppConfig.defaults(configPath: configPath)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore()
        let credentialStatus = ProviderCredentialStatusRuntime(.unconfigured)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { _ in FakeProviderWebSocketTask(receiveResults: []) },
            sleepAssertionFactory: { nil },
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        ))

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "assigned_provider_token": "minted-provisional-token",
                "compatibility_policy": "unconfigured",
            ])
            XCTFail("expected CoordinatorAuthUpgradeReconnect")
        } catch is CoordinatorAuthUpgradeReconnect {
            // FR-C9.3: tokenless bootstrap must reconnect with Bearer before serving buyers.
        }
        XCTAssertEqual(try credentialStore.load(providerID: "provider-test"), "minted-provisional-token")
        let persistedCredentialStatus = await credentialStatus.snapshot()
        XCTAssertEqual(
            persistedCredentialStatus,
            ProviderCredentialStatus(source: .cliKeychain, state: .ready, restartSafe: true)
        )
    }

    func testHelloAckAssignedProviderTokenDoesNotAdoptOrWriteYAMLWhenKeychainFails() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-token-fallback-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configPath = dir.appendingPathComponent("config.yaml").path
        try "provider_id: provider-test\nmodel: model-a\n".write(
            toFile: configPath,
            atomically: true,
            encoding: .utf8
        )
        var config = AppConfig.defaults(configPath: configPath)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(
            replaceError: NSError(domain: "ProviderCredentialStoreTests", code: 1)
        )
        let credentialStatus = ProviderCredentialStatusRuntime(.unconfigured)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { _ in FakeProviderWebSocketTask(receiveResults: []) },
            sleepAssertionFactory: { nil },
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        ))

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "assigned_provider_token": "fallback-token",
                "compatibility_policy": "unconfigured",
            ])
            XCTFail("expected credential commit failure")
        } catch let error as CoordinatorAuthError {
            guard case .invalidMessage(let message) = error else {
                XCTFail("unexpected auth error: \(error)")
                return
            }
            XCTAssertEqual(message, "assigned provider credential could not be committed")
        }

        XCTAssertFalse(try String(contentsOfFile: configPath).contains("provider_token:"))
        let persistedCredentialStatus = await credentialStatus.snapshot()
        XCTAssertEqual(persistedCredentialStatus, .unconfigured)
    }

    func testHelloAckAssignedProviderTokenDoesNotAdoptAppManagedTokenWhenKeychainFails() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-token-managed-failure-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configPath = dir.appendingPathComponent("config.yaml").path
        let originalConfig = "provider_id: provider-test\nmanaged_by: malibu-app\nmodel: model-a\n"
        try originalConfig.write(toFile: configPath, atomically: true, encoding: .utf8)
        var config = AppConfig.defaults(configPath: configPath)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.managedBy = "malibu-app"
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(
            replaceError: NSError(domain: "ProviderCredentialStoreTests", code: 1)
        )
        let credentialStatus = ProviderCredentialStatusRuntime(.unconfigured)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            webSocketFactory: { _ in FakeProviderWebSocketTask(receiveResults: []) },
            sleepAssertionFactory: { nil },
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        ))

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "assigned_provider_token": "must-not-be-adopted",
                "compatibility_policy": "unconfigured",
            ])
        } catch let error as CoordinatorAuthError {
            guard case .invalidMessage(let message) = error else {
                XCTFail("unexpected auth error: \(error)")
                return
            }
            XCTAssertEqual(message, "assigned provider credential could not be committed")
        }

        XCTAssertEqual(try String(contentsOfFile: configPath), originalConfig)
        let persistedCredentialStatus = await credentialStatus.snapshot()
        XCTAssertEqual(persistedCredentialStatus, .unconfigured)
    }

    func testAcceptedKeychainBackedRestartRemovesMatchingLegacyYAMLToken() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-token-migration-commit-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configPath = dir.appendingPathComponent("config.yaml").path
        let token = "migration-token"
        try "provider_id: provider-test\nprovider_token: \(token)\nmodel: model-a\n".write(
            toFile: configPath,
            atomically: true,
            encoding: .utf8
        )
        var config = AppConfig.defaults(configPath: configPath)
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.providerToken = token
        config.model = "model-a"
        let runtime = try await ModelRuntime(modelID: nil)
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": token])
        let credentialStatus = ProviderCredentialStatusRuntime(ProviderCredentialStatus(
            source: .cliKeychain,
            state: .ready,
            restartSafe: true,
            migrationPending: true
        ))
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sendOverride: { _ in },
            sleepAssertionFactory: { nil },
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        ))

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 3_600,
            "compatibility_policy": "unconfigured",
        ])
        await client.stop()

        let onDisk = try String(contentsOfFile: configPath)
        XCTAssertFalse(onDisk.contains("provider_token:"))
        XCTAssertTrue(onDisk.contains("provider_id: provider-test"))
        let finalCredentialStatus = await credentialStatus.snapshot()
        XCTAssertEqual(
            finalCredentialStatus,
            ProviderCredentialStatus(source: .cliKeychain, state: .ready, restartSafe: true)
        )
    }

    func testHelloAckPairingMaterial_WritesClaimURLBeforeFailedOpen() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-claim-")
        let claimFile = ClaimURLFile(directory: dir)
        let pairingController = PairingController(
            claimURLFile: claimFile,
            browserOpener: BrowserOpener(
                hasControllingTTY: { true },
                environment: { _ in nil },
                spawn: { _ in throw BrowserOpenError.spawnFailed(errno: 9) }
            )
        )
        let client = try await makeClient(status: status, recorder: recorder, pairingController: pairingController)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "pair_ot": "PAIRSECRET",
            "claim_url": "https://portal.example/claim?ot=PAIRSECRET",
            "portal_base_url": "https://portal.example",
        ])

        let record = try XCTUnwrap(claimFile.read())
        XCTAssertEqual(record.pairOT, "PAIRSECRET")
        XCTAssertEqual(record.claimURL, "https://portal.example/claim?ot=PAIRSECRET")
        let attrs = try FileManager.default.attributesOfItem(atPath: claimFile.fileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testAcceptedAuthResponsePairingMaterial_WritesClaimURL() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-auth-claim-")
        let claimFile = ClaimURLFile(directory: dir)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            pairingController: PairingController(
                claimURLFile: claimFile,
                browserOpener: BrowserOpener(hasControllingTTY: { false })
            )
        )
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )

        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "pair_ot": "PAIRV2",
            "claim_url": "https://portal.example/claim?ot=PAIRV2",
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "kid-test",
                    "response_chunk_plaintext_envelope": true,
                ],
            ],
        ], session: session)

        let record = try XCTUnwrap(claimFile.read())
        XCTAssertEqual(record.pairOT, "PAIRV2")
        XCTAssertEqual(record.claimURL, "https://portal.example/claim?ot=PAIRV2")
        let response = try session.sealResponseChunk(requestID: "req-ack", stream: false, seq: 0, plaintext: "ack-body")
        XCTAssertEqual(try Tier2ProviderSession.openResponseChunkForTest(
            session: session,
            frame: response,
            requestID: "req-ack",
            stream: false
        ), "ack-body")
    }

    func testOwnershipStatusNeedsClaim_WritesStubWithoutOpeningBrowser() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-needs-claim-")
        let claimFile = ClaimURLFile(directory: dir)
        let opened = LockedBox(false)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            pairingController: PairingController(
                claimURLFile: claimFile,
                browserOpener: BrowserOpener(hasControllingTTY: { true }, spawn: { _ in opened.set(true) })
            )
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "ownership_status",
            "provider_id": "provider-test",
            "needs_claim": true,
        ])

        XCTAssertEqual(try String(contentsOf: claimFile.fileURL, encoding: .utf8), "needs_refresh=true\n")
        XCTAssertFalse(opened.get())
    }

    func testOwnershipEventBound_DeletesClaimURLAndWritesOwner() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let dir = try Self.makeTemporaryDirectory(prefix: "coordinator-owner-")
        let claimFile = ClaimURLFile(directory: dir)
        try claimFile.write(pairOT: "PAIR", claimURL: "https://portal.example/claim?ot=PAIR", expiresAt: Date().addingTimeInterval(600))
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            pairingController: PairingController(claimURLFile: claimFile, browserOpener: BrowserOpener(hasControllingTTY: { false }))
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "ownership_event",
            "provider_id": "provider-test",
            "github_login": "octo-user",
            "event": "bound",
        ])

        XCTAssertFalse(FileManager.default.fileExists(atPath: claimFile.fileURL.path))
        XCTAssertEqual(try String(contentsOf: claimFile.ownerURL, encoding: .utf8), "github_login=octo-user\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: claimFile.ownerURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testHeartbeatDisabledModeOmitsBothFields() async throws {
        // RFC-001 §7 / F5: make the golden-frame check hermetic. sendHeartbeat reads
        // SupervisorBeaconReader.lastWireObject() at the default beacon path
        // (MACPROVIDER_WATCHDOG_STATE_DIR, else ~/.local/share/macprovider-watchdog/state),
        // so on a dev Mac running a live watchdog a real supervisor-beacon.json would make
        // the heartbeat carry last_supervisor_event and break the exact-frame equality.
        // Point the reader at an empty temp dir for this test so the omitted-beacon
        // assertion is isolated, not dependent on ambient absence.
        let beaconStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("f5-hermetic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: beaconStateDir, withIntermediateDirectories: true)
        let priorBeaconStateDir = ProcessInfo.processInfo.environment["MACPROVIDER_WATCHDOG_STATE_DIR"]
        setenv("MACPROVIDER_WATCHDOG_STATE_DIR", beaconStateDir.path, 1)
        defer {
            if let priorBeaconStateDir {
                setenv("MACPROVIDER_WATCHDOG_STATE_DIR", priorBeaconStateDir, 1)
            } else {
                unsetenv("MACPROVIDER_WATCHDOG_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: beaconStateDir)
        }

        let recorder = CoordinatorFrameRecorder()
        let capacity = ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: capacity,
            modelHash: String(repeating: "a", count: 64)
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false)
        await AutoUpdateEventStore.shared.clear()

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        let hardwareSummary = try XCTUnwrap(heartbeat["hardware_summary"] as? [String: Any])
        XCTAssertTrue(
            hardwareSummary["cpu_cores_total"] != nil ||
                hardwareSummary["gpu_cores_total"] != nil ||
                hardwareSummary["bandwidth_gb_per_s"] != nil,
            "hardware_summary should publish at least one capacity field: \(hardwareSummary)"
        )
        let cache = try XCTUnwrap(heartbeat["conversation_cache"] as? [String: Any])
        XCTAssertEqual(Set(cache.keys), ["process_id", "models"])
        XCTAssertEqual(cache["process_id"] as? String, ConversationCacheCountersSnapshot.processID)
        XCTAssertNotNil(cache["models"] as? [[String: Any]])
        var heartbeatWithoutHardware = heartbeat
        heartbeatWithoutHardware.removeValue(forKey: "hardware_summary")
        // SPEC-001-R006: the engine profile rides every MLX heartbeat; its
        // chip and RAM classes depend on the host, so they are checked here.
        let engineProfile = try XCTUnwrap(heartbeatWithoutHardware.removeValue(forKey: "engine_profile") as? [String: Any])
        XCTAssertEqual(engineProfile["version"] as? String, "engine-profile-v1")
        XCTAssertEqual(engineProfile["engine_family"] as? String, "general_mlx")
        XCTAssertEqual(engineProfile["cb_granted_slots"] as? Int, 0)
        XCTAssertEqual(engineProfile["native_mtp_active"] as? Bool, false)
        XCTAssertEqual(engineProfile["max_stable_context_tokens"] as? Int, 20_000)
        XCTAssertEqual(engineProfile["ram_class_gb"] as? Int, EngineProfile.ramClass(capacity.ramGB))
        XCTAssertEqual(Set(engineProfile.keys), ["version", "engine_family", "cb_granted_slots", "native_mtp_active", "chip_class", "ram_class_gb", "max_stable_context_tokens"])
        let safetyTelemetry = try XCTUnwrap(heartbeatWithoutHardware.removeValue(forKey: "safety_telemetry") as? [String: Any])
        XCTAssertEqual(safetyTelemetry["schema_version"] as? Int, 1)
        XCTAssertEqual(safetyTelemetry["provider_id"] as? String, "provider-test")
        XCTAssertEqual(safetyTelemetry["model_id"] as? String, "model-a")
        XCTAssertEqual(safetyTelemetry["requests_queued"] as? Int, 0)
        XCTAssertTrue(["normal", "warning", "critical"].contains(try XCTUnwrap(safetyTelemetry["memory_pressure"] as? String)))
        XCTAssertTrue(["nominal", "fair", "serious", "critical"].contains(try XCTUnwrap(safetyTelemetry["thermal_state"] as? String)))
        XCTAssertNotNil(safetyTelemetry["observation_id"] as? String)
        // RFC-001 §7 / F5 (SPEC-001 §6.15.2, SPEC-025 §5.4): service_instance_id is
        // ALWAYS carried on the heartbeat — an opaque per-process UUID correlation
        // nonce that gates nothing. Strip its random value before the golden-frame
        // equality (asserting it is present and UUID-shaped), and confirm the
        // observability-only last_supervisor_event is omitted when no beacon exists.
        let serviceInstanceID = try XCTUnwrap(
            heartbeatWithoutHardware.removeValue(forKey: "service_instance_id") as? String,
            "heartbeat must always carry service_instance_id"
        )
        XCTAssertNotNil(UUID(uuidString: serviceInstanceID), "service_instance_id must be a UUID: \(serviceInstanceID)")
        XCTAssertNil(heartbeatWithoutHardware["last_supervisor_event"], "no beacon → last_supervisor_event omitted")
        // SPEC-001-R007: status metadata alone cannot claim a loaded runtime's
        // tool-selection support. This fixture's runtime has no loaded model.
        let heartbeatCapabilities = try XCTUnwrap(
            heartbeatWithoutHardware.removeValue(forKey: "tool_selection_capabilities") as? [[String: Any]]
        )
        XCTAssertTrue(heartbeatCapabilities.isEmpty)
        XCTAssertEqual(
            heartbeatWithoutHardware.removeValue(forKey: "verification_tier") as? String,
            "verified"
        )
        XCTAssertNotNil(heartbeatWithoutHardware.removeValue(forKey: "ehbp_key_config") as? String)
        XCTAssertNotNil(heartbeatWithoutHardware.removeValue(forKey: "ehbp_key_id") as? String)
        var helloWithoutCapabilities = await client.helloMessage()
        let helloCapabilities = try XCTUnwrap(
            helloWithoutCapabilities.removeValue(forKey: "tool_selection_capabilities") as? [[String: Any]]
        )
        XCTAssertTrue(helloCapabilities.isEmpty)
        XCTAssertEqual(
            helloWithoutCapabilities.removeValue(forKey: "verification_tier") as? String,
            "verified"
        )
        XCTAssertNotNil(helloWithoutCapabilities.removeValue(forKey: "ehbp_key_config") as? String)
        XCTAssertNotNil(helloWithoutCapabilities.removeValue(forKey: "ehbp_key_id") as? String)
        let heartbeatJSON = Self.jsonString(heartbeatWithoutHardware)
        let helloJSON = Self.jsonString(helloWithoutCapabilities)
        let expectedHeartbeat = """
        {"avg_latency_ms_since_last":null,"conversation_cache":{"models":[],"process_id":"\(ConversationCacheCountersSnapshot.processID)"},"decode_tps_since_last":null,"max_concurrency":1,"max_context_tokens":20000,"model_id":"model-a","model_params_b":0,"native_mtp_accepted_tokens_since_last":0,"native_mtp_proposed_tokens_since_last":0,"ram_gb":\(capacity.ramGB),"requests_served_since_last":0,"slots_free":1,"slots_total":1,"status":"ready","throughput_tps_estimate":0,"throughput_tps_since_last":null,"type":"heartbeat"}
        """
        let expectedHello = """
        {"attestation":null,"binary_version":"\(CoordinatorClient.binaryVersion)","hostname":"\(Host.current().localizedName ?? "unknown")","max_concurrency":1,"max_context_tokens":20000,"model_hash":"\(String(repeating: "a", count: 64))","model_id":"model-a","model_params_b":0,"provider_id":"provider-test","ram_gb":\(capacity.ramGB),"throughput_tps_estimate":0,"tier":1,"type":"hello","version":1}
        """

        XCTAssertFalse(heartbeatJSON.contains("\"model_hash\""), heartbeatJSON)
        XCTAssertFalse(heartbeatJSON.contains("\"loading\""), heartbeatJSON)
        XCTAssertFalse(helloJSON.contains("\"loading\""), helloJSON)
        XCTAssertEqual(heartbeatJSON, expectedHeartbeat)
        XCTAssertEqual(helloJSON, expectedHello)
    }

    func testCanonicalModelIdentityIsNamedAcrossAdmissionAndHeartbeat() async throws {
        let artifactHash = "3975387f249977e5e8bfb7ed0d352f8258ac3d630f961ce1dd952f428ee7216a"
        let weightsHash = "0baf13715db1eeb56e6d0806b0d764aa1c44497aaaaf8d2ba90c21128d9fe2fe"
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "mlx-community/Llama-3.2-3B-Instruct-4bit",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: artifactHash,
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1,
            weightsManifestSHA256: weightsHash
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false)
        await AutoUpdateEventStore.shared.clear()

        let hello = await client.helloMessage()
        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)

        for frame in [hello, auth, heartbeat] {
            XCTAssertEqual(frame["model_hash"] as? String, artifactHash)
            XCTAssertEqual(frame["model_hash_algorithm"] as? String, ModelArtifactIdentity.snapshotManifestV1)
            XCTAssertEqual(frame["weights_manifest_sha256"] as? String, weightsHash)
            XCTAssertEqual(frame["weights_manifest_algorithm"] as? String, ModelArtifactIdentity.safetensorsManifestV1)
        }
    }

    func testHeartbeatOmitsSpecDecodeTelemetryUnlessOperatorOptsIn() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            specDecodeDraftModelID: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit",
            specDecodeNumDraftTokens: 3
        )
        let startedAt = await status.beginRequest(requestID: "r-spec")
        let generation = await status.currentSpecDecodeGeneration()
        await status.finishRequest(
            startedAt: startedAt,
            completion: CompletionResult(
                content: "ok",
                finishReason: "stop",
                promptTokens: 2,
                completionTokens: 1,
                settlementDisposition: .eligibleOwner,
                specDecodeDraftedTokens: 12,
                specDecodeAcceptedTokens: 9,
                specDecodeGeneration: generation
            ),
            failed: false,
            requestID: "r-spec"
        )
        let client = try await makeClient(status: status, recorder: recorder)

        try await client.sendHeartbeatForTest()

        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        XCTAssertNil(heartbeat["spec_decode_enabled"])
        XCTAssertNil(heartbeat["spec_decode_draft_model_id"])
        XCTAssertNil(heartbeat["spec_decode_num_draft_tokens"])
        XCTAssertNil(heartbeat["spec_decode_drafted_tokens_since_last"])
        XCTAssertNil(heartbeat["spec_decode_accepted_tokens_since_last"])
        XCTAssertNil(heartbeat["spec_decode_acceptance_rate"])
    }

    func testHeartbeatPublishesSpecDecodeTelemetryOnlyWithOperatorOptIn() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            specDecodeDraftModelID: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit",
            specDecodeNumDraftTokens: 3
        )
        let startedAt = await status.beginRequest(requestID: "r-spec")
        let generation = await status.currentSpecDecodeGeneration()
        await status.finishRequest(
            startedAt: startedAt,
            completion: CompletionResult(
                content: "ok",
                finishReason: "stop",
                promptTokens: 2,
                completionTokens: 1,
                settlementDisposition: .eligibleOwner,
                specDecodeDraftedTokens: 12,
                specDecodeAcceptedTokens: 9,
                specDecodeGeneration: generation
            ),
            failed: false,
            requestID: "r-spec"
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            publishesSpecDecodeTelemetry: true
        )

        try await client.sendHeartbeatForTest()

        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        XCTAssertEqual(heartbeat["spec_decode_enabled"] as? Bool, true)
        XCTAssertEqual(heartbeat["spec_decode_draft_model_id"] as? String, "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit")
        XCTAssertEqual(heartbeat["spec_decode_num_draft_tokens"] as? Int, 3)
        XCTAssertEqual(heartbeat["spec_decode_drafted_tokens_since_last"] as? Int, 12)
        XCTAssertEqual(heartbeat["spec_decode_accepted_tokens_since_last"] as? Int, 9)
        XCTAssertEqual(try XCTUnwrap(heartbeat["spec_decode_acceptance_rate"] as? Double), 0.75, accuracy: 0.000_001)
    }

    func testHeartbeatPublishesDisabledSpecDecodeShapeDuringGenerationMismatch() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            specDecodeDraftModelID: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit",
            specDecodeNumDraftTokens: 3
        )
        await status.setSpecDecodeConfig(draftModelID: nil, numDraftTokens: nil)
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            publishesSpecDecodeTelemetry: true
        )

        try await client.sendHeartbeatForTest()

        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        XCTAssertEqual(heartbeat["spec_decode_enabled"] as? Bool, false)
        XCTAssertTrue(heartbeat["spec_decode_draft_model_id"] is NSNull)
        XCTAssertTrue(heartbeat["spec_decode_num_draft_tokens"] is NSNull)
        XCTAssertEqual(heartbeat["spec_decode_drafted_tokens_since_last"] as? Int, 0)
        XCTAssertEqual(heartbeat["spec_decode_accepted_tokens_since_last"] as? Int, 0)
        XCTAssertTrue(heartbeat["spec_decode_acceptance_rate"] is NSNull)
    }

    func testHeartbeatEnabledModeReadyEmitsLoadingFalse() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtimeHash = String(repeating: "1", count: 64)
        let runtime = makeRuntime(modelID: "model-b", modelHash: runtimeHash, warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        let json = Self.jsonString(heartbeat)

        XCTAssertEqual(heartbeat["model_id"] as? String, "model-b")
        XCTAssertEqual(heartbeat["model_hash"] as? String, runtimeHash)
        XCTAssertEqual(heartbeat["loading"] as? Bool, false)
        XCTAssertTrue(json.contains("\"\(runtimeHash)\""), json)
        XCTAssertTrue(json.contains("\"loading\":false"), json)
        XCTAssertNotNil(runtimeHash.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression))
    }

    func testHeartbeatEnabledModeLoadingEmitsLoadingTrue() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = SwapLoaderGate()
        let oldHash = String(repeating: "2", count: 64)
        let newHash = String(repeating: "3", count: 64)
        let runtime = makeRuntime(modelID: "model-a", modelHash: oldHash, warmSwapEnabled: true) { target in
            try await gate.waitForRelease()
            return (target, newHash)
        }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        let swapTask = try await runtime.beginSwap(targetModelID: "model-b")
        try await Self.waitUntil {
            await runtime.currentSnapshot().state == .loading
        }
        try await client.sendHeartbeatForTest()
        await gate.release()
        try await swapTask.value
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        let json = Self.jsonString(heartbeat)

        XCTAssertEqual(heartbeat["model_hash"] as? String, oldHash)
        XCTAssertEqual(heartbeat["loading"] as? Bool, true)
        XCTAssertTrue(json.contains("\"loading\":true"), json)
    }

    func testHeartbeatEnabledModeOmitsModelHashWhenNil() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: nil, modelHash: nil, warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: nil,
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        let json = Self.jsonString(heartbeat)

        XCTAssertNil(heartbeat["model_hash"])
        XCTAssertEqual(heartbeat["loading"] as? Bool, false)
        XCTAssertFalse(json.contains("\"model_hash\""), json)
        XCTAssertTrue(json.contains("\"loading\":false"), json)
    }

    func testHelloDisabledModeReadsFromProviderStatus() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-a", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false, modelRuntime: runtime)

        let hello = await client.helloMessage()
        let json = Self.jsonString(hello)

        XCTAssertEqual(hello["model_hash"] as? String, "boot-hash")
        XCTAssertTrue(json.contains("\"model_hash\":\"boot-hash\""), json)
        XCTAssertFalse(json.contains("runtime-hash"), json)
    }

    func testHeartbeatDisabledModeKeepsProviderStatusModelIDWhenRuntimeDiffers() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-b", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false, modelRuntime: runtime)

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)

        XCTAssertEqual(heartbeat["model_id"] as? String, "model-a")
        XCTAssertNil(heartbeat["loading"])
    }

    func testCoordinatorFramesUseCatalogModelIDForConfiguredModelKey() async throws {
        let recorder = CoordinatorFrameRecorder()
        let catalogModelID = "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit"
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: String(repeating: "a", count: 64)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: false,
            modelCatalogModelID: catalogModelID
        )

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        let hello = await client.helloMessage()
        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)
        let supportedModels = try XCTUnwrap(auth["supported_models"] as? [String])

        XCTAssertEqual(auth["model_id"] as? String, catalogModelID)
        XCTAssertEqual(hello["model_id"] as? String, catalogModelID)
        XCTAssertEqual(heartbeat["model_id"] as? String, catalogModelID)
        XCTAssertEqual(supportedModels, [catalogModelID])
    }

    func testTunneledAuthDeclaresLoopbackRuntimeSourceLikeLegacyHello() async throws {
        // #1690 M6: the default WS-tunneled session sends auth, not hello. A
        // loopback runtime must declare runtime_source there too, or the
        // coordinator records it as a native session and no Trusted Pool
        // runtime-allowlist binding can ever select it.
        for source in ["llamacpp_loopback", "ollama_loopback"] {
            let client = try await makeClient(
                status: ProviderStatus(
                    modelID: "model-a",
                    modelLoaded: true,
                    capacity: ProviderCapacity(maxContextOverride: 2048, maxConcurrencyOverride: 1)
                ),
                recorder: CoordinatorFrameRecorder(),
                runtimeSource: source
            )
            let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
            let hello = await client.helloMessage()
            XCTAssertEqual(auth["runtime_source"] as? String, source)
            XCTAssertEqual(hello["runtime_source"] as? String, source)
        }
        // The MLX path keeps its wire shape: no runtime_source field.
        let native = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 2048, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder()
        )
        let nativeAuth = await native.authInitialMessage(attempt: Tier2AuthAttempt())
        XCTAssertNil(nativeAuth["runtime_source"])
    }

    func testCatalogModelIDDoesNotMaskCompletedWarmSwapRuntimeModelID() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-b", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            modelCatalogModelID: "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit"
        )

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        let hello = await client.helloMessage()
        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.first)

        XCTAssertEqual(auth["model_id"] as? String, "model-b")
        XCTAssertEqual(hello["model_id"] as? String, "model-b")
        XCTAssertEqual(heartbeat["model_id"] as? String, "model-b")
    }

    func testHelloDisabledModeKeepsProviderStatusModelIDWhenRuntimeDiffers() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-b", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false, modelRuntime: runtime)

        let hello = await client.helloMessage()

        XCTAssertEqual(hello["model_id"] as? String, "model-a")
        XCTAssertEqual(hello["model_hash"] as? String, "boot-hash")
    }

    // Issue #189: a URLSessionWebSocketTask.send() that never returns
    // (TCP half-open) must surface as a throwable timeout, NOT a
    // silent hang. The bounded wrapper is the timeout boundary.
    func testHeartbeatBoundedSendThrowsWhenSendHangs() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        // sendOverride sleeps far longer than the 5s send-timeout; if the
        // bound is missing this test would hang for 30s and the harness
        // would surface that as a timeout failure.
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            sendOverride: { _ in
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
        )

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            try await client.sendHeartbeatBoundedForTest()
            XCTFail("expected CoordinatorHeartbeatSendTimeout")
        } catch is CoordinatorHeartbeatSendTimeout {
            // expected
        } catch is CancellationError {
            // also acceptable — the racing send task can lose the
            // cancellation race and surface as a CancellationError.
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start
        // Bound is 5s; allow 1s of slack on busy CI runners. The
        // important guarantee is that we did NOT wait the full 30s.
        XCTAssertLessThan(elapsedNs, 10 * 1_000_000_000, "bounded send should not block beyond ~5s, got \(elapsedNs)ns")
    }

    // Issue #2246: a heartbeat build that waits 8 s on busy runtime state
    // (long-context CB) must not trip the 5 s send bound and cancel a healthy
    // socket; the heartbeat still goes out once built.
    func testHeartbeatBoundedSlowBuildDoesNotCancelSocket() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        await client.setHeartbeatBeforeSendForTest {
            try? await Task.sleep(nanoseconds: 8 * 1_000_000_000)
        }

        try await client.sendHeartbeatBoundedForTest()

        let frames = await recorder.frames
        XCTAssertEqual(frames.last?["type"] as? String, "heartbeat")
        XCTAssertEqual(socket.cancelCountSnapshot(), 0)
    }

    // Issue #2246: with the build out of the timer, a send that hangs still
    // trips the 5 s bound and cancels the socket so reconnect can run.
    func testHeartbeatBoundedStalledSendCancelsSocket() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            sendOverride: { _ in
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            try await client.sendHeartbeatBoundedForTest()
            XCTFail("expected CoordinatorHeartbeatSendTimeout")
        } catch is CoordinatorHeartbeatSendTimeout {
            // expected
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start
        XCTAssertLessThan(elapsedNs, 10 * 1_000_000_000)
        XCTAssertEqual(socket.cancelCountSnapshot(), 1)
    }

    func testHeartbeatWatchdogRequestsReconnectWithoutExitingOrUnloadingModel() async throws {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let reason = LockedBox<String?>(nil)
        let client = try await makeClient(
            status: status, recorder: CoordinatorFrameRecorder(),
            watchdogExitHook: { reason.set($0) }
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        let recoveryPending = await client.heartbeatRecoveryPendingForTest()
        let snapshot = await status.snapshot()
        XCTAssertTrue(recoveryPending)
        XCTAssertEqual(socket.cancelCountSnapshot(), 1)
        XCTAssertNil(reason.get())
        XCTAssertTrue(snapshot.modelLoaded)
        // Repeated liveness checks must not keep extending the local deadline.
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        XCTAssertEqual(socket.cancelCountSnapshot(), 1)
        await client.cleanupConnectionForTest()
    }

    func testHeartbeatWatchdogHardFailsOnlyWhenLocalRecoveryRemainsWedged() async throws {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let reason = LockedBox<String?>(nil)
        let preparationRan = LockedBox(false)
        let client = try await makeClient(
            status: status, recorder: CoordinatorFrameRecorder(),
            watchdogExitPreparation: { preparationRan.set(true) },
            watchdogExitHook: {
                XCTAssertTrue(preparationRan.get(), "fatal recovery must prepare synchronous cleanup")
                reason.set($0)
            }
        )
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            await client.heartbeatRecoveryPendingForTest()
        }
        XCTAssertNil(reason.get(), "remote liveness loss must first request recovery")
        await client.seedHeartbeatRecoveryAgeForTest(ageNanoseconds: 59_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        XCTAssertNil(reason.get(), "local recovery must have its full grace period")
        await client.seedHeartbeatRecoveryAgeForTest(ageNanoseconds: 61_000_000_000)
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) { reason.get() != nil }
        XCTAssertTrue(reason.get()?.contains("local coordinator recovery wedged") == true)
        await client.cleanupConnectionForTest()
    }

    func testHeartbeatWatchdogReconnectsInsteadOfExitDuringAdmissionHold() async throws {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let reason = LockedBox<String?>(nil)
        let client = try await makeClient(
            status: status, recorder: CoordinatorFrameRecorder(),
            watchdogExitHook: { reason.set($0) }
        )
        let socket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(socket)
        await client.setAdmissionPendingHoldActiveForTest(true)
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        XCTAssertEqual(socket.cancelCountSnapshot(), 1)
        XCTAssertNil(reason.get(), "admission hold must reconnect instead of exiting")
        await client.cleanupConnectionForTest()
    }

    func testCompletedCleanupDisarmsRecoveryDuringCoordinatorOutage() async throws {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let reason = LockedBox<String?>(nil)
        let client = try await makeClient(
            status: status, recorder: CoordinatorFrameRecorder(),
            watchdogExitHook: { reason.set($0) }
        )
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        let oldGeneration = await client.heartbeatWatchdogGenerationForTest()
        await client.cleanupConnectionForTest()
        let recoveryPending = await client.heartbeatRecoveryPendingForTest()
        XCTAssertFalse(recoveryPending, "finished local teardown must disarm the recovery deadline")
        // Even a queued old observer cannot act during arbitrarily long backoff.
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 600_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1, generation: oldGeneration)
        XCTAssertNil(reason.get())
        let snapshot = await status.snapshot()
        XCTAssertTrue(snapshot.modelLoaded)
    }

    func testStaleHeartbeatRecoveryCannotCancelReplacementSession() async throws {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: CoordinatorFrameRecorder())
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        let oldGeneration = await client.heartbeatWatchdogGenerationForTest()
        await client.cleanupConnectionForTest()
        let newSocket = FakeProviderWebSocketTask(receiveResults: [])
        await client.setWebSocketForTest(newSocket)
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.requestHeartbeatRecoveryForTest(generation: oldGeneration)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1, generation: oldGeneration)
        XCTAssertEqual(newSocket.cancelCountSnapshot(), 0)
        let recoveryPending = await client.heartbeatRecoveryPendingForTest()
        XCTAssertFalse(recoveryPending)
        await client.cancelHeartbeatWatchdogForTest()
        await client.cleanupConnectionForTest()
    }

    func testSocketCancellationReconnectsThroughOutageAndRetainsLoadedModel() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = false
        config.autoUpdateEnabled = false
        config.autoupdateEnabled = false
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let firstReads = ReconnectAttemptRecorder()
        let restoredReads = ReconnectAttemptRecorder()
        let first = FakeProviderWebSocketTask(receiveResults: [], receiveOverride: { socket in
            if await firstReads.recordAttempt() == 1 {
                return .string("{\"type\":\"hello_ack\",\"heartbeat_interval_s\":5,\"compatibility_policy\":\"unconfigured\"}")
            }
            while socket.cancelCountSnapshot() == 0 {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            // A transport cancellation is not cancellation of the serving task.
            throw CancellationError()
        })
        let unavailable = FakeProviderWebSocketTask(receiveResults: [.failure(URLError(.cannotConnectToHost))])
        let restored = FakeProviderWebSocketTask(receiveResults: [], receiveOverride: { _ in
            if await restoredReads.recordAttempt() == 1 {
                return .string("{\"type\":\"hello_ack\",\"heartbeat_interval_s\":5,\"compatibility_policy\":\"unconfigured\"}")
            }
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        })
        let factory = FakeProviderWebSocketFactory(sockets: [first, unavailable, restored])
        let reason = LockedBox<String?>(nil)
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config, modelRuntime: runtime, providerStatus: status,
            reconnectInitialBackoffNanoseconds: 1_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            watchdogExitHook: { reason.set($0) }
        ))
        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            // Connected status is published before heartbeat startup. Wait for
            // the post-start acceptance frame before injecting staleness.
            guard first.sentFrames().contains(where: {
                $0["type"] as? String == "state_update"
                    && $0["reason"] as? String == "coordinator hello_ack received"
            }) else { return false }
            return await status.snapshot().coordinatorConnected
        }
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 5)
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            guard factory.requestsSnapshot().count == 3 else { return false }
            guard restored.sentFrames().contains(where: {
                $0["type"] as? String == "state_update"
                    && $0["reason"] as? String == "coordinator hello_ack received"
            }) else { return false }
            return await status.snapshot().coordinatorConnected
        }
        let snapshot = await status.snapshot()
        let recoveryPending = await client.heartbeatRecoveryPendingForTest()
        XCTAssertTrue(snapshot.modelLoaded)
        XCTAssertTrue(snapshot.coordinatorConnected)
        XCTAssertFalse(recoveryPending)
        XCTAssertNil(reason.get())
        XCTAssertGreaterThan(first.cancelCountSnapshot(), 0)
        XCTAssertEqual(restored.resumeCountSnapshot(), 1)
        await client.stop()
    }

    func testSignalShutdownOwnsExitWhileJoinedSelfCheckCleanupIsSuspended() async throws {
        actor CleanupGate {
            var entered = false
            var finished = false
            private var continuation: CheckedContinuation<Void, Never>?
            func suspendCleanup() async {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    entered = true
                }
                finished = true
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let watchdogFired = LockedBox(false)
        let selectedExit = LockedBox<Int32?>(nil)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            watchdogExitHook: { _ in watchdogFired.set(true) }
        )
        await client.acceptAssignedSessionForTest(assignedID: "joined-provider")
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 16_000_000_000)
        let gate = CleanupGate()
        let selfCheck = Task<Void, Never> {
            do {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            } catch {
                await gate.suspendCleanup()
            }
        }
        let shutdown = Task<Void, Never> {
            await client.beginSignalShutdown()
            await ContinuousBatchingSelfCheckDriver.cancelAndWait(selfCheck)
            await client.drainForExit(reason: "SIGTERM received")
            selectedExit.set(143)
        }
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) { await gate.entered }
        // Force the stale production evaluation without sleeping for a timer.
        // Also exercise an in-flight reconnect trying to re-arm its watchdog.
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        await client.evaluateHeartbeatWatchdogForTest(intervalSeconds: 1)
        XCTAssertFalse(watchdogFired.get(), "joined recovery must not replace signal shutdown")
        XCTAssertNil(selectedExit.get(), "exit must wait for self-check persistence")
        await gate.release()
        await shutdown.value
        let cleanupFinished = await gate.finished
        XCTAssertTrue(cleanupFinished)
        XCTAssertEqual(selectedExit.get(), 143)
        XCTAssertFalse(watchdogFired.get())
    }

    func testHeartbeatWatchdogToleranceExceedsBoundedSendTimeout() {
        let expected = UInt64(15 * 1_000_000_000)
        XCTAssertEqual(
            CoordinatorClient.heartbeatWatchdogToleranceNanosecondsForTest(intervalSeconds: 1),
            expected
        )
        XCTAssertEqual(
            CoordinatorClient.heartbeatWatchdogToleranceNanosecondsForTest(intervalSeconds: Int.max),
            expected
        )
    }

    // Issue #189 R1 security MEDIUM: inbound traffic must also count
    // as heartbeat liveness. Fresh inbound activity must keep it quiet
    // even when no sends have happened. The handler hook bumps
    // recordHeartbeatSuccess on every received frame.
    func testHandleBumpsHeartbeatSuccessOnInboundActivity() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        // Seed the success timestamp far in the past — well beyond
        // any plausible tolerance.
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 60 * 1_000_000_000)
        let staleAge = await client.nanosecondsSinceLastHeartbeatSuccessForTest()
        XCTAssertGreaterThan(staleAge, 30 * 1_000_000_000)

        // An inbound message must reset the watchdog clock. We can
        // route a valid coordinator JSON frame through the handle()
        // hook by invoking the public preflight test seam path; any
        // received frame is fine since the bump happens before the
        // switch on type. We use a malformed frame, which produces
        // a NAK send to the recorder but still trips the bump first.
        try await client.handleForTest(.string("{\"type\":\"hello_ack\",\"interval\":5,\"compatibility_policy\":\"unconfigured\"}"))
        let freshAge = await client.nanosecondsSinceLastHeartbeatSuccessForTest()
        XCTAssertLessThan(freshAge, 5 * 1_000_000_000, "inbound message did not bump heartbeat clock; age=\(freshAge)ns")
    }

    // Issue #189: while the heartbeat is healthy the watchdog must
    // NOT fire. A flapping watchdog would be worse than the bug it
    // tries to mitigate.
    func testHeartbeatWatchdogDoesNotFireWhenSendsAreRecent() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let captured = CapturedWatchdogReason()
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            watchdogExitHook: { reason in
                Task { await captured.set(reason) }
            }
        )

        // interval=1 → tolerance=15s. Seed last-success age WELL below
        // tolerance and run a couple of watchdog ticks; the hook must
        // not fire.
        await client.seedLastHeartbeatSuccessForTest(ageNanoseconds: 0)
        await client.startHeartbeatWatchdogForTest(intervalSeconds: 1)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let reason = await captured.value()
        XCTAssertNil(reason, "watchdog fired on a fresh heartbeat: \(reason ?? "")")
        await client.cancelHeartbeatWatchdogForTest()
    }

    func testHelloEnabledModeReadsFromModelRuntime() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-b", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        let hello = await client.helloMessage()
        let json = Self.jsonString(hello)

        XCTAssertEqual(hello["model_id"] as? String, "model-b")
        XCTAssertEqual(hello["model_hash"] as? String, "runtime-hash")
        XCTAssertTrue(json.contains("\"model_id\":\"model-b\""), json)
        XCTAssertTrue(json.contains("\"model_hash\":\"runtime-hash\""), json)
        XCTAssertFalse(json.contains("boot-hash"), json)
    }

    // Issue #203: authInitialMessage (v2 auth on connect/reconnect) must
    // source model_id and model_hash from ModelRuntime.currentSnapshot()
    // when warm-swap is enabled, exactly like helloMessage does. Without
    // this, a reconnect after a completed warm-swap re-admits the
    // provider with stale pre-swap metadata until the next regular
    // heartbeat corrects it — coordinator routing decisions in that
    // window use the wrong model_id.
    func testAuthInitialEnabledModeReadsFromModelRuntime() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-b", modelHash: "runtime-hash", warmSwapEnabled: true)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        let attempt = Tier2AuthAttempt()
        let auth = await client.authInitialMessage(attempt: attempt)
        let json = Self.jsonString(auth)

        XCTAssertEqual(auth["model_id"] as? String, "model-b",
                       "auth_request must publish runtime modelID, not ProviderStatus's pre-swap value")
        XCTAssertEqual(auth["model_hash"] as? String, "runtime-hash",
                       "auth_request must publish runtime modelHash, not ProviderStatus's boot-time value")
        let supportedModels = try XCTUnwrap(auth["supported_models"] as? [String])
        XCTAssertTrue(supportedModels.contains("model-b"),
                      "supported_models must validate against post-swap modelID: \(supportedModels)")
        XCTAssertFalse(json.contains("boot-hash"),
                       "auth payload must not leak the pre-swap boot hash: \(json)")
        XCTAssertFalse(json.contains("\"model_id\":\"model-a\""),
                       "auth payload must not leak the pre-swap modelID: \(json)")
    }

    // Counterpart to testHelloDisabledModeReadsFromProviderStatus —
    // when warm-swap is disabled, authInitialMessage continues to
    // source from ProviderStatus (no behavioral change for the
    // default path).
    func testAuthInitialDisabledModeReadsFromProviderStatus() async throws {
        let recorder = CoordinatorFrameRecorder()
        // Runtime would carry a different value, but warmSwapEnabled=false
        // makes authInitialMessage ignore it.
        let runtime = makeRuntime(modelID: "model-runtime", modelHash: "runtime-hash", warmSwapEnabled: false)
        let status = ProviderStatus(
            modelID: "model-status",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "status-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: false, modelRuntime: runtime)

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())

        XCTAssertEqual(auth["model_id"] as? String, "model-status")
        XCTAssertEqual(auth["model_hash"] as? String, "status-hash")
    }

    func testHelloDuringInFlightSwapReturnsOldHash() async throws {
        let recorder = CoordinatorFrameRecorder()
        let gate = SwapLoaderGate()
        let runtime = makeRuntime(modelID: "A", modelHash: "old-hash", warmSwapEnabled: true) { target in
            try await gate.waitForRelease()
            return (target, "new-hash")
        }
        let status = ProviderStatus(
            modelID: "A",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "boot-hash"
        )
        let client = try await makeClient(status: status, recorder: recorder, enableWarmSwap: true, modelRuntime: runtime)

        let swapTask = try await runtime.beginSwap(targetModelID: "B")
        try await Self.waitUntil {
            await runtime.currentSnapshot().state == .loading
        }
        let inFlightHello = await client.helloMessage()
        await gate.release()
        try await swapTask.value
        let completedHello = await client.helloMessage()

        XCTAssertEqual(inFlightHello["model_hash"] as? String, "old-hash")
        XCTAssertNotEqual(inFlightHello["model_hash"] as? String, "new-hash")
        XCTAssertEqual(completedHello["model_hash"] as? String, "new-hash")
    }

    func testSwapCompletionTriggersImmediateHeartbeat() async throws {
        let recorder = CoordinatorFrameRecorder()
        let newHash = String(repeating: "4", count: 64)
        let runtime = makeRuntime(modelID: "model-a", modelHash: String(repeating: "5", count: 64), warmSwapEnabled: true) { target in
            (target, newHash)
        }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            connectAndRunOverride: {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        )

        await client.start()
        await client.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        let swapTask = try await runtime.beginSwap(targetModelID: "model-b")
        try await swapTask.value
        try await Self.waitUntil(timeoutNanoseconds: 500_000_000) {
            let frames = await recorder.frames
            return frames.contains { frame in
                frame["type"] as? String == "heartbeat"
                    && frame["model_hash"] as? String == newHash
                    && frame["loading"] as? Bool == false
            }
        }
        await client.stop()

        let frames = await recorder.frames
        let matchingHeartbeats = frames.filter { $0["type"] as? String == "heartbeat" && $0["model_hash"] as? String == newHash }
        XCTAssertEqual(matchingHeartbeats.count, 1)
    }

    func testReceiptRotationTimeoutCancelsCandidateSocketAndRestartsReconnect() async throws {
        let committed = LockedBox(false)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let newKey = Curve25519.Signing.PrivateKey()
        let candidatePublicKey = Data(newKey.publicKey.rawRepresentation).base64EncodedString()
        let candidateResponder = FakeTier2AuthResponder(outcome: .accepted)
        let candidateResumed = LockedBox(false)
        let candidateSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverrideIgnoresCancellation: true,
            receiveOverride: { socket in
                // Outlasts the 1.5 s bound below: the rotation must return at
                // its timeout, not when this uncancellable receive finishes.
                let sleeper = Task.detached {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                await sleeper.value
                candidateResumed.set(true)
                return try await candidateResponder.receive(from: socket)
            }
        )
        let restoreResponder = FakeTier2AuthResponder(outcome: .accepted)
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await restoreResponder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [candidateSocket, restoreSocket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            // The restore handshake runs under this same timeout and must
            // finish inside it to send `state_update`; 20 ms timed out on a
            // loaded CI runner (#2410).
            receiptKeyRotationTimeoutNanoseconds: 250_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        let startedAt = Date()
        do {
            try await client.reconnectWithNewKey(newKey) {
                committed.set(true)
            }
            XCTFail("rotation should time out")
        } catch let error as CoordinatorReceiptRotationTimeout {
            XCTAssertLessThanOrEqual(error.timeoutSeconds, 0.25)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.5)
        XCTAssertFalse(committed.get())
        XCTAssertGreaterThan(candidateSocket.cancelCountSnapshot(), 0)
        XCTAssertTrue(restoreSocket.sentFrames().contains { frame in
            frame["type"] as? String == "state_update"
        })
        try await Task.sleep(nanoseconds: 250_000_000)
        let restoreFrames = restoreSocket.sentFrames()
        XCTAssertTrue(restoreFrames.contains { frame in
            frame["provider_receipt_public_key"] as? String == "old-receipt-public-key"
        })
        XCTAssertFalse(restoreFrames.contains { frame in
            frame["provider_receipt_public_key"] as? String == candidatePublicKey
        })
        XCTAssertTrue(candidateSocket.sentFrames().contains { frame in
            frame["provider_receipt_public_key"] as? String == candidatePublicKey
        })

        // The timed-out handshake resumes once the receive returns; it must
        // stop there, never committing the key or answering the challenge.
        let candidateFramesBeforeResume = candidateSocket.sentFrames().count
        let resumeDeadline = Date().addingTimeInterval(3)
        while !candidateResumed.get() && Date() < resumeDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(candidateResumed.get(), "the candidate receive never returned")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(committed.get())
        XCTAssertEqual(candidateSocket.sentFrames().count, candidateFramesBeforeResume)
        XCTAssertFalse(restoreSocket.sentFrames().contains { frame in
            frame["provider_receipt_public_key"] as? String == candidatePublicKey
        })
        await client.stop()
    }

    func testPreStagedSuccessSentinelMismatchDoesNotCleanupPendingOrBackup() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: CoordinatorClient.binaryVersion)
        let mismatchedUpdateID = "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        try fixture.store.writeSuccessSentinel(
            binaryURL: fixture.binary,
            updateID: mismatchedUpdateID,
            targetVersion: CoordinatorClient.binaryVersion
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(status: status, recorder: recorder)
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(binaryURL: fixture.binary, markerStore: fixture.store)

        XCTAssertEqual(try String(contentsOf: fixture.binary), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.lockURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.successSentinelPath(binaryURL: fixture.binary, updateID: mismatchedUpdateID).path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.orphanedSuccessSentinel.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "update_id_mismatch")
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty)
    }

    func testExpiredOrphanRecoveryFencesReloadHelpersBeforeRestoringBinary() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: "9.9.9")
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try Self.expireAutoupdateMarker(at: fixture.store.pendingURL)
        let fenceCalled = LockedBox(false)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            autoupdateReloadHelperFence: {
                XCTAssertEqual(try String(contentsOf: fixture.binary), "new")
                fenceCalled.set(true)
            }
        )
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertTrue(fenceCalled.get())
        XCTAssertEqual(try String(contentsOf: fixture.binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "orphaned_pending_marker_recovered")
    }

    func testExpiredOrphanRecoveryFailsClosedWhenReloadHelperFenceFails() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: "9.9.9")
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try Self.expireAutoupdateMarker(at: fixture.store.pendingURL)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            autoupdateReloadHelperFence: {
                throw UpdateError.processFailed("reload helper fence", EBUSY)
            }
        )
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertEqual(try String(contentsOf: fixture.binary), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "reload_helper_fence_failed")
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.other.rawValue)
    }

    func testExpiredOrphanRecoveryDoesNotRestoreBinaryWhenReloadHelperFenceTimesOut() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: "9.9.9")
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try Self.expireAutoupdateMarker(at: fixture.store.pendingURL)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            autoupdateReloadHelperFence: {
                throw UpdateError.processTimedOut("/bin/launchctl list", 5)
            }
        )
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertEqual(try String(contentsOf: fixture.binary), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "reload_helper_fence_failed")
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.other.rawValue)
    }

    func testSuccessFinalizeOnlyAfterCoordSendReturns() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: CoordinatorClient.binaryVersion)
        try fixture.store.writeSuccessSentinel(
            binaryURL: fixture.binary,
            updateID: fixture.marker.updateID,
            targetVersion: CoordinatorClient.binaryVersion
        )
        let sentinel = fixture.store.successSentinelPath(binaryURL: fixture.binary, updateID: fixture.marker.updateID)
        let gate = SentinelSendGate(sentinel: sentinel)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            sendOverride: { frame in
                if frame["type"] as? String == "state_update" {
                    await gate.markSendStarted()
                    await gate.waitForRelease()
                    await gate.markSendReturned()
                }
            }
        )
        await AutoUpdateEventStore.shared.clear()

        let recovery = Task {
            await client.runStartupAutoupdateRecoveryForTest(binaryURL: fixture.binary, markerStore: fixture.store)
        }
        try await Self.waitUntil(timeoutNanoseconds: 1_000_000_000) {
            await gate.started
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))

        await gate.release()
        await recovery.value

        let sendEvents = await gate.events
        XCTAssertEqual(sendEvents, ["send-start", "send-return"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
    }

    func testSignedStartupRecoveryCommitsStableLocalIdentityBeforeModelIsLoaded() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 90
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let sleepGate = LocalAutoupdateHealthSleepGate()
        let recorder = CoordinatorFrameRecorder()
        let expectedInstanceID = RouterHandler.serviceInstanceID
        let expectedPID = getpid()
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: setID,
                    compatibilitySetSHA256: setDigest,
                    instanceID: expectedInstanceID,
                    processID: expectedPID,
                    modelLoaded: false
                )
            },
            autoupdateLocalHealthSleep: {
                await sleepGate.waitForRelease()
            }
        )
        await AutoUpdateEventStore.shared.clear()

        let recovery = Task {
            await client.runStartupAutoupdateRecoveryForTest(
                binaryURL: fixture.binary,
                markerStore: fixture.store
            )
        }
        try await Self.waitUntil {
            await sleepGate.started
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.lockURL.path))

        await sleepGate.release()
        await recovery.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "local_signed_set_health_succeeded")
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty)
    }

    func testSignedStartupRecoveryRequiresPreviouslyActiveContinuousBatchingToRemainProtected() async throws {
        let previousStatus = Self.localAutoupdateStatus(
            version: "1.8.99",
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus(
                releaseID: "published-previous",
                tupleSHA256: String(repeating: "a", count: 64)
            )
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 90
        )
        let sleepGate = LocalAutoupdateHealthSleepGate()
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: false,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: recorder,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: setID,
                    compatibilitySetSHA256: setDigest,
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    modelLoaded: false,
                    continuousBatching: Self.protectedContinuousBatchingStatus(
                        releaseID: "published-successor",
                        tupleSHA256: String(repeating: "b", count: 64)
                    )
                )
            },
            autoupdateLocalHealthSleep: {
                await sleepGate.waitForRelease()
            }
        )
        await AutoUpdateEventStore.shared.clear()

        let recovery = Task {
            await client.runStartupAutoupdateRecoveryForTest(
                binaryURL: fixture.binary,
                markerStore: fixture.store
            )
        }
        try await Self.waitUntil {
            await sleepGate.started
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))

        await sleepGate.release()
        await recovery.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "local_signed_set_health_succeeded")
    }

    func testSignedStartupRecoveryKeepsRollbackArmedWhenContinuousBatchingFallsOff() async throws {
        let previousStatus = Self.localAutoupdateStatus(
            version: "1.8.99",
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 90
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: recorder,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: setID,
                    compatibilitySetSHA256: setDigest,
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    continuousBatching: nil
                )
            },
            autoupdateLocalHealthSleep: {
                XCTFail("continuous batching loss must fail on the first sample")
            }
        )
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.lockURL.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(
            event?["reason"] as? String,
            "continuous_batching_preservation_status_block_missing"
        )
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.postStartHealthFailed.rawValue)
    }

    func testSignedStartupRecoveryKeepsRollbackArmedWhenLocallyUnhealthy() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 90
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                nil
            },
            autoupdateLocalHealthSleep: {
                XCTFail("an unhealthy first sample must not wait or commit")
            }
        )
        await AutoUpdateEventStore.shared.clear()

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.lockURL.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertNil(event)
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty)
    }

    func testSignedStartupRecoveryRejectsDifferentLiveListenerInstance() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 90
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: setID,
                    compatibilitySetSHA256: setDigest,
                    instanceID: "different-provider-instance",
                    processID: getpid()
                )
            },
            autoupdateLocalHealthSleep: {
                XCTFail("a different listener instance must fail on the first sample")
            }
        )

        await client.runStartupAutoupdateRecoveryForTest(
            binaryURL: fixture.binary,
            markerStore: fixture.store
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.lockURL.path))
    }

    func testLocalAutoupdateHealthRequiresExactListenerEnvelope() {
        let expectedPID = getpid()
        let expectedInstanceID = RouterHandler.serviceInstanceID
        let status = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: "set-a",
            compatibilitySetSHA256: "digest-a",
            instanceID: expectedInstanceID,
            processID: expectedPID,
            modelLoaded: false
        )
        let expectedKey = "\(expectedPID):\(expectedInstanceID)"

        XCTAssertEqual(
            CoordinatorClient.localHealthyTargetInstanceKey(
                status,
                targetVersion: CoordinatorClient.binaryVersion,
                expectedCompatibilitySetID: "set-a",
                expectedCompatibilitySetSHA256: "digest-a",
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            ),
            expectedKey
        )
        for mismatch in [
            Self.localAutoupdateStatus(
                version: "wrong-version",
                compatibilitySetID: "set-a",
                compatibilitySetSHA256: "digest-a",
                instanceID: expectedInstanceID,
                processID: expectedPID
            ),
            Self.localAutoupdateStatus(
                version: CoordinatorClient.binaryVersion,
                compatibilitySetID: "wrong-set",
                compatibilitySetSHA256: "digest-a",
                instanceID: expectedInstanceID,
                processID: expectedPID
            ),
            Self.localAutoupdateStatus(
                version: CoordinatorClient.binaryVersion,
                compatibilitySetID: "set-a",
                compatibilitySetSHA256: "wrong-digest",
                instanceID: expectedInstanceID,
                processID: expectedPID
            ),
            Self.localAutoupdateStatus(
                version: CoordinatorClient.binaryVersion,
                compatibilitySetID: "set-a",
                compatibilitySetSHA256: "digest-a",
                instanceID: expectedInstanceID,
                processID: expectedPID + 1
            ),
        ] {
            XCTAssertNil(
                CoordinatorClient.localHealthyTargetInstanceKey(
                    mismatch,
                    targetVersion: CoordinatorClient.binaryVersion,
                    expectedCompatibilitySetID: "set-a",
                    expectedCompatibilitySetSHA256: "digest-a",
                    expectedServiceInstanceID: expectedInstanceID,
                    expectedProcessID: expectedPID
                )
            )
        }
    }

    func testLocalAutoupdateHealthPreservesContinuousBatchingStableTuple() throws {
        let expectedPID = getpid()
        let expectedInstanceID = RouterHandler.serviceInstanceID
        let previousStatus = Self.localAutoupdateStatus(
            version: "1.8.99",
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: expectedInstanceID,
            processID: expectedPID,
            continuousBatching: Self.protectedContinuousBatchingStatus(
                releaseID: "published-previous",
                tupleSHA256: String(repeating: "c", count: 64)
            )
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousStatus)
        )
        let currentStatus = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: "set-a",
            compatibilitySetSHA256: "digest-a",
            instanceID: expectedInstanceID,
            processID: expectedPID,
            continuousBatching: Self.protectedContinuousBatchingStatus(
                releaseID: "published-successor",
                tupleSHA256: String(repeating: "d", count: 64)
            )
        )
        XCTAssertEqual(
            CoordinatorClient.localHealthyTargetInstanceKey(
                currentStatus,
                targetVersion: CoordinatorClient.binaryVersion,
                expectedCompatibilitySetID: "set-a",
                expectedCompatibilitySetSHA256: "digest-a",
                previousContinuousBatching: previousContinuousBatching,
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            ),
            "\(expectedPID):\(expectedInstanceID)"
        )
        var missingContinuousBatching = currentStatus
        missingContinuousBatching.removeValue(forKey: "continuous_batching")
        XCTAssertNil(
            CoordinatorClient.localHealthyTargetInstanceKey(
                missingContinuousBatching,
                targetVersion: CoordinatorClient.binaryVersion,
                expectedCompatibilitySetID: "set-a",
                expectedCompatibilitySetSHA256: "digest-a",
                previousContinuousBatching: previousContinuousBatching,
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            )
        )
        XCTAssertEqual(
            AutoUpdateContinuousBatchingPreservationGate.failureEventReason(
                by: missingContinuousBatching,
                previous: previousContinuousBatching
            ),
            "continuous_batching_preservation_status_block_missing"
        )
        let modelHashChanged = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: "set-a",
            compatibilitySetSHA256: "digest-a",
            instanceID: expectedInstanceID,
            processID: expectedPID,
            modelHash: String(repeating: "e", count: 64),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        XCTAssertNil(
            CoordinatorClient.localHealthyTargetInstanceKey(
                modelHashChanged,
                targetVersion: CoordinatorClient.binaryVersion,
                expectedCompatibilitySetID: "set-a",
                expectedCompatibilitySetSHA256: "digest-a",
                previousContinuousBatching: previousContinuousBatching,
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            )
        )
        XCTAssertEqual(
            AutoUpdateContinuousBatchingPreservationGate.failureEventReason(
                by: modelHashChanged,
                previous: previousContinuousBatching
            ),
            "continuous_batching_preservation_model_hash_changed"
        )

        let rollbackFixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: "9.9.9",
            transactionState: .awaitingPreviousReadiness,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: rollbackFixture.home) }
        let restoredPreviousStatus = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: try XCTUnwrap(rollbackFixture.marker.previousCompatibilitySetID),
            compatibilitySetSHA256: try XCTUnwrap(rollbackFixture.marker.previousCompatibilitySetSHA256),
            instanceID: expectedInstanceID,
            processID: expectedPID,
            continuousBatching: Self.protectedContinuousBatchingStatus(
                releaseID: "published-restored-previous",
                tupleSHA256: String(repeating: "f", count: 64)
            )
        )
        XCTAssertTrue(
            CoordinatorClient.restoredPreviousContinuousBatchingSatisfied(
                restoredPreviousStatus,
                marker: rollbackFixture.marker,
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            )
        )
        XCTAssertFalse(
            CoordinatorClient.restoredPreviousContinuousBatchingSatisfied(
                missingContinuousBatching,
                marker: rollbackFixture.marker,
                expectedServiceInstanceID: expectedInstanceID,
                expectedProcessID: expectedPID
            )
        )
    }

    func testReceiptRotationRestoreTimeoutDoesNotHangAfterCandidateRejection() async throws {
        let committed = LockedBox(false)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let candidateResponder = FakeTier2AuthResponder(
            outcome: .rejected(code: "receipt_rotation_grace_active", message: "active previous-key grace")
        )
        let candidateSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await candidateResponder.receive(from: socket)
            }
        )
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [.success(.string("{}"))],
            receiveDelayNanoseconds: 1_000_000_000
        )
        let factory = FakeProviderWebSocketFactory(sockets: [candidateSocket, restoreSocket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            receiptKeyRotationTimeoutNanoseconds: 200_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        let startedAt = Date()
        do {
            try await client.reconnectWithNewKey(Curve25519.Signing.PrivateKey()) {
                committed.set(true)
            }
            XCTFail("rotation should surface coordinator rejection")
        } catch let CoordinatorAuthError.rejected(code, _) {
            XCTAssertEqual(code, "receipt_rotation_grace_active")
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 0.5)
        XCTAssertFalse(committed.get())
        XCTAssertGreaterThan(restoreSocket.cancelCountSnapshot(), 0)
        await client.stop()
    }

    func testReceiptRotationPostCommitRestoreTimeoutReportsCommittedUnconfirmed() async throws {
        let committed = LockedBox(false)
        let candidateResponder = FakeTier2AuthResponder(outcome: .accepted)
        let candidateSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            sendErrorTypes: ["state_update"],
            receiveOverride: { socket in
                try await candidateResponder.receive(from: socket)
            }
        )
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            // Exercise post-commit error classification, not the watchdog's
            // scheduling. A short shared deadline can expire during candidate
            // authentication, before this test reaches the commit at all.
            receiveOverride: { _ in
                throw CoordinatorReceiptRotationTimeout(timeoutSeconds: 55)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [candidateSocket, restoreSocket])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        do {
            try await client.reconnectWithNewKey(Curve25519.Signing.PrivateKey()) {
                committed.set(true)
            }
            XCTFail("rotation should report committed publication failure")
        } catch let error as CoordinatorReceiptRotationCommittedRecoveryFailed {
            XCTAssertTrue(error.description.contains("committed locally"), error.description)
            XCTAssertTrue(error.description.contains("timed out"), error.description)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertTrue(committed.get())
        XCTAssertGreaterThan(restoreSocket.cancelCountSnapshot(), 0)
        await client.stop()
    }

    func testReceiptRotationRejectsConcurrentRequests() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let firstSocket = FakeProviderWebSocketTask(
            receiveResults: [.success(.string("{}"))],
            receiveDelayNanoseconds: 1_000_000_000
        )
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [.success(.string("{}"))],
            receiveDelayNanoseconds: 1_000_000_000
        )
        let factory = FakeProviderWebSocketFactory(sockets: [firstSocket, restoreSocket])
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            receiptKeyRotationTimeoutNanoseconds: 1_000_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        let first = Task {
            try await client.reconnectWithNewKey(Curve25519.Signing.PrivateKey()) {}
        }
        try await Self.waitUntil(timeoutNanoseconds: 500_000_000) {
            firstSocket.resumeCountSnapshot() == 1
        }

        do {
            try await client.reconnectWithNewKey(Curve25519.Signing.PrivateKey()) {}
            XCTFail("second rotation should be rejected while first is in flight")
        } catch is CoordinatorReceiptRotationInProgress {
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        first.cancel()
        _ = try? await first.value
        await client.stop()
    }


    func testReceiptRotationPostCommitStateUpdateFailureRestoresNewKeyBeforeSuccess() async throws {
        let committed = LockedBox(false)
        let candidateResponder = FakeTier2AuthResponder(outcome: .accepted)
        let restoreResponder = FakeTier2AuthResponder(outcome: .accepted)
        let candidateSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            sendErrorTypes: ["state_update"],
            receiveOverride: { socket in
                try await candidateResponder.receive(from: socket)
            }
        )
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await restoreResponder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [candidateSocket, restoreSocket])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            receiptKeyRotationTimeoutNanoseconds: 1_000_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        let newKey = Curve25519.Signing.PrivateKey()
        let expectedPubkey = Data(newKey.publicKey.rawRepresentation).base64EncodedString()
        try await client.reconnectWithNewKey(newKey) {
            committed.set(true)
        }

        XCTAssertTrue(committed.get())
        XCTAssertGreaterThan(candidateSocket.cancelCountSnapshot(), 0)
        let restoreFrames = restoreSocket.sentFrames()
        XCTAssertTrue(restoreFrames.contains { frame in
            frame["type"] as? String == "auth_request"
                && frame["stage"] as? String == "initial"
                && frame["provider_receipt_public_key"] as? String == expectedPubkey
        })
        XCTAssertTrue(restoreFrames.contains { frame in
            frame["type"] as? String == "state_update"
        })
        await client.stop()
    }

    func testReceiptRotationRejectedCandidateAwaitsOldKeyRestore() async throws {
        let committed = LockedBox(false)
        let candidateResponder = FakeTier2AuthResponder(
            outcome: .rejected(code: "receipt_rotation_grace_active", message: "active previous-key grace")
        )
        let restoreResponder = FakeTier2AuthResponder(outcome: .accepted)
        let candidateSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await candidateResponder.receive(from: socket)
            }
        )
        let restoreSocket = FakeProviderWebSocketTask(
            receiveResults: [],
            receiveOverride: { socket in
                try await restoreResponder.receive(from: socket)
            }
        )
        let factory = FakeProviderWebSocketFactory(sockets: [candidateSocket, restoreSocket])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            reconnectGraceNanoseconds: 1_000_000,
            receiptKeyRotationTimeoutNanoseconds: 1_000_000_000,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) },
            sleepAssertionFactory: { nil },
            connectAndRunOverride: { throw CancellationError() },
            providerReceiptPublicKey: "old-receipt-public-key"
        ))

        do {
            try await client.reconnectWithNewKey(Curve25519.Signing.PrivateKey()) {
                committed.set(true)
            }
            XCTFail("rotation should surface coordinator rejection")
        } catch let CoordinatorAuthError.rejected(code, message) {
            XCTAssertEqual(code, "receipt_rotation_grace_active")
            XCTAssertTrue(message.contains("active previous-key grace"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertFalse(committed.get())
        XCTAssertEqual(restoreSocket.resumeCountSnapshot(), 1)
        let restoreInitial = try XCTUnwrap(restoreSocket.sentFrames().first)
        XCTAssertEqual(restoreInitial["provider_receipt_public_key"] as? String, "old-receipt-public-key")
        await client.stop()
    }

    func testAuthInitialUsesV2EncryptedLegCapabilitiesAndModelHash() async throws {
        let recorder = CoordinatorFrameRecorder()
        let modelHash = String(repeating: "b", count: 64)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: modelHash
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let attempt = Tier2AuthAttempt()

        let auth = await client.authInitialMessage(attempt: attempt)

        XCTAssertEqual(auth["type"] as? String, "auth_request")
        XCTAssertEqual(auth["version"] as? Int, 2)
        XCTAssertEqual(auth["stage"] as? String, "initial")
        XCTAssertNil(auth["tier"])
        XCTAssertNil(auth["attestation"])
        XCTAssertEqual(auth["provider_id"] as? String, "provider-test")
        XCTAssertEqual(auth["model_hash"] as? String, modelHash)
        XCTAssertEqual(auth["provider_ecdh_public_key"] as? String, attempt.publicKeyBase64URL)
        XCTAssertFalse(attempt.publicKeyBase64URL.contains("="))
        let caps = try XCTUnwrap(auth["tier2_capabilities"] as? [String: Any])
        XCTAssertEqual(caps["encrypted_leg"] as? Bool, true)
        XCTAssertEqual(caps["attestation"] as? Bool, true)
        XCTAssertEqual(caps["aead_suites"] as? [String], [Tier2ProviderSession.aeadSuite])
        XCTAssertEqual(caps["response_chunk_plaintext_envelope"] as? Bool, true)
        XCTAssertEqual(caps["in_band_aead_rekey_v1"] as? Bool, true)
        // SPEC-001 v1.9.21: this build holds through catalog_material_missing.
        XCTAssertEqual(caps["catalog_material_hold_v1"] as? Bool, true)
        // SPEC-001-R005: relay-blind settlement receipt support.
        XCTAssertEqual(caps["relay_blind_settlement_receipt_v1"] as? Bool, true)
        // SPEC-036 FR-21: the MLX runtime runs scoring jobs.
        XCTAssertEqual(caps["compute_score_v1"] as? Bool, true)
        // SPEC-036 FR-26: an ordinary provider is not scorer-only.
        XCTAssertNil(caps["compute_score_reference"])
        // SPEC-001-R012: the advertised coordinator-to-provider message limit.
        XCTAssertEqual(caps["ws_max_message_bytes"] as? Int, 64 * 1024 * 1024)
    }

    func testInBandAEADRekeyProvesFreshKeysBeforeSameSessionCutover() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let oldSession = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "old-kid",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response",
            "version": 2,
            "status": "accepted",
            "assigned_id": "assigned-v2",
            "heartbeat_interval_s": 30,
            "compatibility_policy": "unconfigured",
            "tier2_session": [
                "encrypted_leg": [
                    "enabled": true,
                    "alg": Tier2ProviderSession.aeadSuite,
                    "kid": "old-kid",
                    "in_band_aead_rekey_v1": true,
                ],
            ],
        ], session: oldSession)

        let coordinatorPrivate = Curve25519.KeyAgreement.PrivateKey()
        let coordinatorPublic = coordinatorPrivate.publicKey.rawRepresentation.base64URLUnpadded()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiresAt = formatter.string(from: Date().addingTimeInterval(30))
        let request: [String: Any] = [
            "type": "aead_rekey_request",
            "version": 1,
            "rekey_id": "rekey-1",
            "assigned_id": "assigned-v2",
            "reason": "request_threshold",
            "old_kid": "old-kid",
            "coordinator_ecdh_public_key": coordinatorPublic,
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "expires_at": expiresAt,
            "response_chunk_plaintext_envelope": true,
        ]
        try await client.handleCoordinatorPayloadForTest(request)

        let keyIDBeforeCommit = await client.tier2KeyIDForTest()
        let pendingIDBeforeCommit = await client.pendingAEADRekeyIDForTest()
        let framesBeforeCommit = await recorder.frames
        XCTAssertEqual(keyIDBeforeCommit, "old-kid", "request phase must not cut over early")
        XCTAssertEqual(pendingIDBeforeCommit, "rekey-1")
        let response = try XCTUnwrap(framesBeforeCommit.last { $0["type"] as? String == "aead_rekey_response" })
        let providerPublic = try XCTUnwrap(response["provider_ecdh_public_key"] as? String)
        let newKID = try XCTUnwrap(response["new_kid"] as? String)
        XCTAssertNotEqual(newKID, "old-kid")
        let coordinatorSession = try Tier2ProviderSession.coordinatorSessionForRekeyTest(
            coordinatorPrivateKey: coordinatorPrivate,
            providerID: "provider-test",
            assignedID: "assigned-v2",
            providerPublicKeyBase64URL: providerPublic,
            selectedAEAD: Tier2ProviderSession.aeadSuite
        )
        XCTAssertEqual(coordinatorSession.keyID, newKID)
        let proof: [String: Any] = [
            "type": "aead_rekey_proof",
            "version": 1,
            "rekey_id": "rekey-1",
            "provider_id": "provider-test",
            "assigned_id": "assigned-v2",
            "old_kid": "old-kid",
            "new_kid": newKID,
            "provider_ecdh_public_key": providerPublic,
            "coordinator_ecdh_public_key": coordinatorPublic,
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "expires_at": expiresAt,
        ]
        let proofData = try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
        let commitEnvelope = try Tier2ProviderSession.sealAEADRekeyCommitForTest(
            session: coordinatorSession,
            rekeyID: "rekey-1",
            proof: proofData
        )
        try await client.handleCoordinatorPayloadForTest([
            "type": "aead_rekey_commit",
            "version": 1,
            "rekey_id": "rekey-1",
            "assigned_id": "assigned-v2",
            "old_kid": "old-kid",
            "new_kid": newKID,
            "encrypted": true,
            "enc": commitEnvelope,
        ])

        let keyIDAfterCommit = await client.tier2KeyIDForTest()
        let pendingIDAfterCommit = await client.pendingAEADRekeyIDForTest()
        let countersAfterCommit = await client.tier2CountersForTest()
        let framesAfterCommit = await recorder.frames
        XCTAssertEqual(keyIDAfterCommit, newKID)
        XCTAssertNil(pendingIDAfterCommit)
        let counters = try XCTUnwrap(countersAfterCommit)
        XCTAssertEqual(counters.c2p, 1)
        XCTAssertEqual(counters.p2c, 1)
        let committed = try XCTUnwrap(framesAfterCommit.last { $0["type"] as? String == "aead_rekey_committed" })
        XCTAssertEqual(committed["assigned_id"] as? String, "assigned-v2")
        let committedProof = try Tier2ProviderSession.openAEADRekeyCommittedForTest(
            session: coordinatorSession,
            frame: committed,
            rekeyID: "rekey-1"
        )
        XCTAssertEqual(committedProof, proofData)
        await client.stop()
    }

    func testInBandAEADRekeyRejectsOverlappingAttemptWithoutChangingActiveEpoch() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let oldSession = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "old-kid",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response", "version": 2, "status": "accepted",
            "assigned_id": "assigned-v2", "heartbeat_interval_s": 30,
            "tier2_session": ["encrypted_leg": [
                "enabled": true,
                "alg": Tier2ProviderSession.aeadSuite,
                "kid": "old-kid",
                "in_band_aead_rekey_v1": true,
            ]],
        ], session: oldSession)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let baseRequest: [String: Any] = [
            "type": "aead_rekey_request", "version": 1, "rekey_id": "rekey-original",
            "assigned_id": "assigned-v2", "reason": "age_threshold", "old_kid": "old-kid",
            "coordinator_ecdh_public_key": Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64URLUnpadded(),
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "expires_at": formatter.string(from: Date().addingTimeInterval(30)),
        ]
        try await client.handleCoordinatorPayloadForTest(baseRequest)
        var overlapping = baseRequest
        overlapping["rekey_id"] = "rekey-overlap"
        do {
            try await client.handleCoordinatorPayloadForTest(overlapping)
            XCTFail("overlapping in-band rekey must be rejected")
        } catch {
            let activeKeyID = await client.tier2KeyIDForTest()
            let pendingRekeyID = await client.pendingAEADRekeyIDForTest()
            XCTAssertEqual(activeKeyID, "old-kid")
            XCTAssertEqual(pendingRekeyID, "rekey-original")
        }
        await client.stop()
    }

    func testInBandAEADRekeyRequiresNegotiatedCapability() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let oldSession = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "old-kid",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response", "version": 2, "status": "accepted",
            "assigned_id": "assigned-v2", "heartbeat_interval_s": 30,
            "tier2_session": ["encrypted_leg": [
                "enabled": true,
                "alg": Tier2ProviderSession.aeadSuite,
                "kid": "old-kid",
            ]],
        ], session: oldSession)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let request: [String: Any] = [
            "type": "aead_rekey_request", "version": 1, "rekey_id": "rekey-unnegotiated",
            "assigned_id": "assigned-v2", "reason": "age_threshold", "old_kid": "old-kid",
            "coordinator_ecdh_public_key": Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64URLUnpadded(),
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "expires_at": formatter.string(from: Date().addingTimeInterval(30)),
        ]

        do {
            try await client.handleCoordinatorPayloadForTest(request)
            XCTFail("unnegotiated in-band rekey must be rejected")
        } catch {
            let activeKeyID = await client.tier2KeyIDForTest()
            let pendingRekeyID = await client.pendingAEADRekeyIDForTest()
            XCTAssertEqual(activeKeyID, "old-kid")
            XCTAssertNil(pendingRekeyID)
            let frames = await recorder.frames
            XCTAssertFalse(frames.contains { $0["type"] as? String == "aead_rekey_response" })
        }
        await client.stop()
    }

    func testInBandAEADRekeyRejectsTamperedProofFieldWithoutCutover() async throws {
        let recorder = CoordinatorFrameRecorder()
        let prepared = try await prepareInBandAEADRekey(recorder: recorder)
        var proof = prepared.proof
        proof["assigned_id"] = "attacker-assigned-id"
        let proofData = try JSONSerialization.data(withJSONObject: proof, options: [.sortedKeys])
        let commitEnvelope = try Tier2ProviderSession.sealAEADRekeyCommitForTest(
            session: prepared.coordinatorSession,
            rekeyID: prepared.rekeyID,
            proof: proofData
        )

        do {
            try await prepared.client.handleCoordinatorPayloadForTest([
                "type": "aead_rekey_commit",
                "version": 1,
                "rekey_id": prepared.rekeyID,
                "assigned_id": "assigned-v2",
                "old_kid": "old-kid",
                "new_kid": prepared.newKID,
                "encrypted": true,
                "enc": commitEnvelope,
            ])
            XCTFail("tampered rekey proof field must be rejected")
        } catch {
            let activeKeyID = await prepared.client.tier2KeyIDForTest()
            let pendingRekeyID = await prepared.client.pendingAEADRekeyIDForTest()
            XCTAssertEqual(activeKeyID, "old-kid")
            XCTAssertEqual(pendingRekeyID, prepared.rekeyID)
        }
        await prepared.client.stop()
    }

    func testInBandAEADRekeyCommittedSendFailureNeverRollsBackOldEpoch() async throws {
        let recorder = CoordinatorFrameRecorder()
        let sendOverride: CoordinatorClient.SendOverride = { frame in
            await recorder.append(frame)
            if frame["type"] as? String == "aead_rekey_committed" {
                throw CoordinatorClientTestError.sendStateUpdateFailed
            }
        }
        let prepared = try await prepareInBandAEADRekey(recorder: recorder, sendOverride: sendOverride)
        let proofData = try JSONSerialization.data(withJSONObject: prepared.proof, options: [.sortedKeys])
        let commitEnvelope = try Tier2ProviderSession.sealAEADRekeyCommitForTest(
            session: prepared.coordinatorSession,
            rekeyID: prepared.rekeyID,
            proof: proofData
        )

        do {
            try await prepared.client.handleCoordinatorPayloadForTest([
                "type": "aead_rekey_commit",
                "version": 1,
                "rekey_id": prepared.rekeyID,
                "assigned_id": "assigned-v2",
                "old_kid": "old-kid",
                "new_kid": prepared.newKID,
                "encrypted": true,
                "enc": commitEnvelope,
            ])
            XCTFail("committed acknowledgement send failure must surface")
        } catch {
            let activeKeyID = await prepared.client.tier2KeyIDForTest()
            let pendingRekeyID = await prepared.client.pendingAEADRekeyIDForTest()
            XCTAssertEqual(activeKeyID, prepared.newKID)
            XCTAssertNil(pendingRekeyID)
        }
        await prepared.client.stop()
    }

    func testAuthInitialIncludesReceiptPublicKeyWhenConfigured() async throws {
        let recorder = CoordinatorFrameRecorder()
        let receiptPublicKey = Data(repeating: 0x42, count: 32).base64EncodedString()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: receiptPublicKey
        )

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())

        XCTAssertEqual(auth["stage"] as? String, "initial")
        XCTAssertEqual(auth["provider_receipt_public_key"] as? String, receiptPublicKey)
    }

    func testAuthInitialOmitsReceiptPublicKeyWhenUnavailableAndProofNeverIncludesIt() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let attempt = Tier2AuthAttempt()

        let auth = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-test",
            "attestation_challenge": Data(repeating: 0x11, count: 32).base64URLUnpadded(),
        ], attempt: attempt)

        XCTAssertNil(auth["provider_receipt_public_key"])
        XCTAssertNil(proof["provider_receipt_public_key"])
    }

    func testCredentialBootstrapIsExplicitAcrossHandshakeStages() async throws {
        let recorder = CoordinatorFrameRecorder()
        let receiptKey = Curve25519.Signing.PrivateKey()
        let receiptPublicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: receiptPublicKey,
            credentialBootstrap: true,
            bootstrapReceiptSigningKey: receiptKey,
            bootstrapReferralCode: "MAL1-S-key-issuer-tag"
        )
        let attempt = Tier2AuthAttempt()
        let hello = await client.helloMessage()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-bootstrap",
            "assigned_id": "assigned-bootstrap",
            "attestation_challenge": Data(repeating: 0x11, count: 32).base64URLUnpadded(),
            "attestation_formats": ["macprovider-se-p256-v1"],
            "coordinator_ecdh_public_key": Data(repeating: 0x22, count: 32).base64URLUnpadded(),
            "selected_aead_suite": Tier2ProviderSession.aeadSuite,
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "key_id": "bootstrap-kid",
            "expires_at": "2026-07-10T20:00:00Z",
        ], attempt: attempt, initialMessage: initial)

        XCTAssertNil(hello["credential_bootstrap"])
        XCTAssertEqual(initial["credential_bootstrap"] as? Bool, true)
        XCTAssertEqual(initial["referral_code"] as? String, "MAL1-S-key-issuer-tag")
        XCTAssertEqual(initial["provider_receipt_public_key"] as? String, receiptPublicKey)
        XCTAssertEqual(proof["credential_bootstrap"] as? Bool, true)
        XCTAssertEqual(proof["referral_code"] as? String, "MAL1-S-key-issuer-tag")
        XCTAssertNotNil(proof["identity_signature"] as? String)
        XCTAssertNotNil(proof["identity_signature_transcript_sha256"] as? String)
    }

    func testReferralCodeIsOmittedOutsideCredentialBootstrap() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            bootstrapReferralCode: "MAL1-S-key-issuer-tag"
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "ordinary-no-referral",
            "attestation_challenge": Data(repeating: 0x11, count: 32).base64URLUnpadded(),
        ], attempt: attempt, initialMessage: initial)

        XCTAssertNil(initial["referral_code"])
        XCTAssertNil(proof["referral_code"])
    }

    func testTerminalReferralRejectionStopsBootstrapReconnectLoop() async throws {
        let recorder = CoordinatorFrameRecorder()
        let receiptKey = Curve25519.Signing.PrivateKey()
        let receiptPublicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        let attempts = ReferralBootstrapConnectAttempts()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            reconnectInitialBackoffNanoseconds: 1_000_000,
            connectAndRunOverride: {
                await attempts.increment()
                throw CoordinatorAuthError.rejected(code: "referral_expired", message: "redacted")
            },
            providerReceiptPublicKey: receiptPublicKey,
            credentialBootstrap: true,
            bootstrapReceiptSigningKey: receiptKey,
            bootstrapReferralCode: "MAL1-S-key-issuer-tag"
        )

        await client.start()
        try await Self.waitUntil {
            await client.credentialBootstrapTerminalReferralFailure() != nil
        }
        let terminalFailure = await client.credentialBootstrapTerminalReferralFailure()
        XCTAssertEqual(terminalFailure, ReferralBootstrapFailure(kind: .expired))
        try await Task.sleep(nanoseconds: 10_000_000)
        let attemptCount = await attempts.value()
        XCTAssertEqual(attemptCount, 1)
        await client.stop()
    }

    func testOrdinaryBearerV2PublishesAndSignsWithSeparateAdmissionIdentity() async throws {
        let recorder = CoordinatorFrameRecorder()
        let receiptKey = Curve25519.Signing.PrivateKey()
        let admissionKey = Curve25519.Signing.PrivateKey()
        let receiptPublicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        let admissionPublicKey = Data(admissionKey.publicKey.rawRepresentation).base64EncodedString()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: receiptPublicKey,
            providerAdmissionPublicKey: admissionPublicKey,
            receiptIdentitySigningKey: admissionKey
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-receipt-identity",
            "attestation_challenge": Data(repeating: 0x11, count: 32).base64URLUnpadded(),
        ], attempt: attempt, initialMessage: initial)

        let transcript = try XCTUnwrap(proof["identity_signature_transcript_sha256"] as? String)
        let signatureBase64 = try XCTUnwrap(proof["identity_signature"] as? String)
        let signature = try XCTUnwrap(Data(base64Encoded: signatureBase64))
        let payload = try CoordinatorClient.receiptIdentityPayload(
            authAttemptID: "auth-receipt-identity",
            providerID: "provider-test",
            providerECDHPublicKey: attempt.publicKeyBase64URL,
            transcriptSHA256: transcript
        )
        XCTAssertEqual(initial["provider_receipt_public_key"] as? String, receiptPublicKey)
        XCTAssertEqual(initial["provider_admission_public_key"] as? String, admissionPublicKey)
        XCTAssertTrue(admissionKey.publicKey.isValidSignature(signature, for: payload))
        XCTAssertFalse(receiptKey.publicKey.isValidSignature(signature, for: payload))
        XCTAssertEqual(transcript, try CoordinatorClient.initialAuthTranscriptHashBase64(initial))
        XCTAssertNil(proof["credential_bootstrap"])
    }

    func testAdmissionIdentityRotationPublishesPendingKeySignsCoordinatorHintAndCommitsAcceptance() async throws {
        let recorder = CoordinatorFrameRecorder()
        let currentKey = Curve25519.Signing.PrivateKey()
        let pendingKey = Curve25519.Signing.PrivateKey()
        let currentPublicKey = Data(currentKey.publicKey.rawRepresentation).base64EncodedString()
        let pendingPublicKey = Data(pendingKey.publicKey.rawRepresentation).base64EncodedString()
        let currentDigest = SHA256.hash(data: Data(currentKey.publicKey.rawRepresentation))
            .map { String(format: "%02x", $0) }.joined()
        let pendingDigest = SHA256.hash(data: Data(pendingKey.publicKey.rawRepresentation))
            .map { String(format: "%02x", $0) }.joined()
        let commits = LockedBox<[Data]>([])
        let committedDeadlines = LockedBox<[Date?]>([])
        let previousValidUntil = "2031-07-21T12:00:00.000Z"
        let identityStatus = ProviderAdmissionIdentityStatusRuntime(.init(
            source: "cli_keychain",
            state: "rotation_pending",
            publicKeySHA256: currentDigest,
            pendingPublicKeySHA256: pendingDigest
        ))
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerAdmissionPublicKey: currentPublicKey,
            providerAdmissionNextPublicKey: pendingPublicKey,
            commitAdmissionIdentityPublicKey: { raw, deadline in
                commits.update { values in values.append(raw) }
                committedDeadlines.update { values in values.append(deadline) }
            },
            receiptIdentitySigningKeyCandidates: [currentKey, pendingKey],
            admissionIdentityStatusRuntime: identityStatus
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-rotation-response-loss",
            "attestation_challenge": Data(repeating: 0x41, count: 32).base64URLUnpadded(),
            "admission_identity_public_key": pendingPublicKey,
            "admission_identity_generation": 2,
        ], attempt: attempt, initialMessage: initial)

        XCTAssertEqual(initial["provider_admission_public_key"] as? String, currentPublicKey)
        XCTAssertEqual(initial["provider_admission_next_public_key"] as? String, pendingPublicKey)
        let transcript = try XCTUnwrap(proof["identity_signature_transcript_sha256"] as? String)
        let signature = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(proof["identity_signature"] as? String)))
        let payload = try CoordinatorClient.receiptIdentityPayload(
            authAttemptID: "auth-rotation-response-loss",
            providerID: "provider-test",
            providerECDHPublicKey: attempt.publicKeyBase64URL,
            transcriptSHA256: transcript
        )
        XCTAssertTrue(pendingKey.publicKey.isValidSignature(signature, for: payload))
        XCTAssertFalse(currentKey.publicKey.isValidSignature(signature, for: payload))

        try await client.reconcileAdmissionIdentityIfNeeded([
            "admission_identity_public_key": pendingPublicKey,
            "identity_admission_key_role": "current",
            "identity_generation": 2,
            "admission_identity_previous_valid_until": previousValidUntil,
        ])
        XCTAssertEqual(commits.get(), [Data(pendingKey.publicKey.rawRepresentation)])
        XCTAssertEqual(
            committedDeadlines.get().first.flatMap { $0 },
            CredentialRestartProver.parseISO8601(previousValidUntil)
        )
        var identitySnapshot = await identityStatus.snapshot()
        XCTAssertEqual(identitySnapshot.state, "ready")
        XCTAssertEqual(identitySnapshot.publicKeySHA256, pendingDigest)
        XCTAssertNil(identitySnapshot.pendingPublicKeySHA256)
        XCTAssertEqual(identitySnapshot.previousPublicKeySHA256, currentDigest)
        XCTAssertEqual(identitySnapshot.previousValidUntil, previousValidUntil)
        XCTAssertEqual(identitySnapshot.coordinatorGeneration, 2)
        XCTAssertEqual(identitySnapshot.coordinatorKeyRole, "current")
        XCTAssertEqual(identitySnapshot.recoveryAction, "none")
        // Once reconciled, the same authoritative response is idempotent.
        try await client.reconcileAdmissionIdentityIfNeeded([
            "admission_identity_public_key": pendingPublicKey,
            "identity_admission_key_role": "current",
            "identity_generation": 2,
            "admission_identity_previous_valid_until": previousValidUntil,
        ])
        XCTAssertEqual(commits.get().count, 1)
        identitySnapshot = await identityStatus.snapshot()
        XCTAssertEqual(identitySnapshot.publicKeySHA256, pendingDigest)
        XCTAssertEqual(identitySnapshot.previousPublicKeySHA256, currentDigest)
    }

    func testLegacySessionWithoutAdmissionIdentityOfferDoesNotRequireResponseContract() async throws {
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder()
        )

        try await client.reconcileAdmissionIdentityIfNeeded([:])
    }

    func testAdmissionIdentityOfferRequiresCompleteAuthoritativeResponseContract() async throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let publicKey = Data(currentKey.publicKey.rawRepresentation).base64EncodedString()
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            providerAdmissionPublicKey: publicKey,
            receiptIdentitySigningKeyCandidates: [currentKey]
        )

        do {
            try await client.reconcileAdmissionIdentityIfNeeded([:])
            XCTFail("an offered admission identity requires an authoritative response")
        } catch {
            XCTAssertEqual(
                error as? CoordinatorAuthError,
                .invalidMessage("coordinator omitted the admission identity contract")
            )
        }
        do {
            try await client.reconcileAdmissionIdentityIfNeeded([
                "admission_identity_public_key": publicKey,
            ])
            XCTFail("generation and key role are required")
        } catch {
            XCTAssertEqual(
                error as? CoordinatorAuthError,
                .invalidMessage("coordinator returned an incomplete admission identity contract")
            )
        }
        do {
            try await client.reconcileAdmissionIdentityIfNeeded([
                "admission_identity_public_key": publicKey,
                "identity_admission_key_role": "previous",
                "identity_generation": 2,
            ])
            XCTFail("an ordinary current-key proof cannot be accepted as previous")
        } catch {
            XCTAssertEqual(
                error as? CoordinatorAuthError,
                .invalidMessage("coordinator returned a mismatched admission identity role")
            )
        }
    }

    func testAdmissionIdentityRotationRejectsUnknownAcceptedKey() async throws {
        let recorder = CoordinatorFrameRecorder()
        let currentKey = Curve25519.Signing.PrivateKey()
        let pendingKey = Curve25519.Signing.PrivateKey()
        let identityStatus = ProviderAdmissionIdentityStatusRuntime(.init(
            source: "cli_keychain",
            state: "rotation_pending",
            publicKeySHA256: "current",
            pendingPublicKeySHA256: "pending"
        ))
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerAdmissionPublicKey: Data(currentKey.publicKey.rawRepresentation).base64EncodedString(),
            providerAdmissionNextPublicKey: Data(pendingKey.publicKey.rawRepresentation).base64EncodedString(),
            commitAdmissionIdentityPublicKey: { _, _ in },
            receiptIdentitySigningKeyCandidates: [currentKey, pendingKey],
            admissionIdentityStatusRuntime: identityStatus
        )

        do {
            try await client.reconcileAdmissionIdentityIfNeeded([
                "admission_identity_public_key": Data(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation).base64EncodedString(),
                "identity_admission_key_role": "current",
                "identity_generation": 3,
            ])
            XCTFail("unknown coordinator admission key must fail closed")
        } catch {
            XCTAssertEqual(
                error as? CoordinatorAuthError,
                .invalidMessage("coordinator accepted an unknown admission identity")
            )
        }
        let identitySnapshot = await identityStatus.snapshot()
        XCTAssertEqual(identitySnapshot.state, "recovery_required")
        XCTAssertEqual(identitySnapshot.transitionError, "coordinator_accepted_unknown_admission_identity")
        XCTAssertEqual(identitySnapshot.recoveryAction, "run_credentials_repair_or_recover_admission_identity")
    }

    func testAdmissionIdentityRotationRejectsMissingAuthoritativePreviousDeadline() async throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let pendingKey = Curve25519.Signing.PrivateKey()
        let currentPublicKey = Data(currentKey.publicKey.rawRepresentation).base64EncodedString()
        let pendingPublicKey = Data(pendingKey.publicKey.rawRepresentation).base64EncodedString()
        let identityStatus = ProviderAdmissionIdentityStatusRuntime(.init(
            source: "cli_keychain",
            state: "rotation_pending",
            publicKeySHA256: "current",
            pendingPublicKeySHA256: "pending"
        ))
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            providerAdmissionPublicKey: currentPublicKey,
            providerAdmissionNextPublicKey: pendingPublicKey,
            commitAdmissionIdentityPublicKey: { _, _ in
                XCTFail("a response without the coordinator deadline must not commit")
            },
            receiptIdentitySigningKeyCandidates: [currentKey, pendingKey],
            admissionIdentityStatusRuntime: identityStatus
        )

        do {
            try await client.reconcileAdmissionIdentityIfNeeded([
                "admission_identity_public_key": pendingPublicKey,
                "identity_admission_key_role": "current",
                "identity_generation": 2,
            ])
            XCTFail("rotation acceptance requires the coordinator-authoritative previous-key deadline")
        } catch {
            XCTAssertEqual(
                error as? CoordinatorAuthError,
                .invalidMessage("coordinator omitted the previous admission identity deadline")
            )
        }
        let snapshot = await identityStatus.snapshot()
        XCTAssertEqual(snapshot.transitionError, "coordinator_omitted_previous_identity_deadline")
    }

    func testAdmissionIdentityPreviousKeyProofAdoptsDegradedSessionWithoutChangingCustody() async throws {
        let recorder = CoordinatorFrameRecorder()
        let previousKey = Curve25519.Signing.PrivateKey()
        let authoritativeKey = Curve25519.Signing.PrivateKey()
        let previousPublicKey = Data(previousKey.publicKey.rawRepresentation).base64EncodedString()
        let authoritativePublicKey = Data(authoritativeKey.publicKey.rawRepresentation).base64EncodedString()
        let commits = LockedBox<[Data]>([])
        let identityStatus = ProviderAdmissionIdentityStatusRuntime(.init(
            source: "cli_keychain",
            state: "ready",
            publicKeySHA256: "previous"
        ))
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerAdmissionPublicKey: previousPublicKey,
            commitAdmissionIdentityPublicKey: { raw, _ in
                commits.update { values in values.append(raw) }
            },
            receiptIdentitySigningKeyCandidates: [previousKey],
            admissionIdentityStatusRuntime: identityStatus
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-previous-grace",
            "attestation_challenge": Data(repeating: 0x51, count: 32).base64URLUnpadded(),
            "admission_identity_public_key": previousPublicKey,
            "admission_identity_generation": 2,
        ], attempt: attempt, initialMessage: initial)

        let transcript = try XCTUnwrap(proof["identity_signature_transcript_sha256"] as? String)
        let signature = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(proof["identity_signature"] as? String)))
        let payload = try CoordinatorClient.receiptIdentityPayload(
            authAttemptID: "auth-previous-grace",
            providerID: "provider-test",
            providerECDHPublicKey: attempt.publicKeyBase64URL,
            transcriptSHA256: transcript
        )
        XCTAssertTrue(previousKey.publicKey.isValidSignature(signature, for: payload))

        try await client.reconcileAdmissionIdentityIfNeeded([
            "admission_identity_public_key": authoritativePublicKey,
            "identity_admission_key_role": "previous",
            "identity_generation": 2,
            "admission_identity_previous_valid_until": "2031-07-21T12:00:00.000Z",
        ])
        XCTAssertTrue(commits.get().isEmpty)
        let identitySnapshot = await identityStatus.snapshot()
        XCTAssertEqual(identitySnapshot.state, "degraded_previous_key")
        XCTAssertEqual(identitySnapshot.coordinatorGeneration, 2)
        XCTAssertEqual(identitySnapshot.coordinatorKeyRole, "previous")
        XCTAssertEqual(identitySnapshot.previousValidUntil, "2031-07-21T12:00:00.000Z")
        XCTAssertEqual(identitySnapshot.recoveryAction, "restore_current_key_or_run_recover_admission_identity")
    }

    func testOperatorAuthorizedAdmissionIdentityRecoveryPublishesAndCommitsStagedKey() async throws {
        let recorder = CoordinatorFrameRecorder()
        let recoveryKey = Curve25519.Signing.PrivateKey()
        let recoveryPublicKey = Data(recoveryKey.publicKey.rawRepresentation).base64EncodedString()
        let recoveryDigest = SHA256.hash(data: Data(recoveryKey.publicKey.rawRepresentation))
            .map { String(format: "%02x", $0) }.joined()
        let commits = LockedBox<[Data]>([])
        let identityStatus = ProviderAdmissionIdentityStatusRuntime(.init(
            source: "cli_keychain_pending",
            state: "recovery_pending",
            publicKeySHA256: recoveryDigest,
            pendingPublicKeySHA256: recoveryDigest,
            recoveryAction: "obtain_operator_recovery_approval_then_restart"
        ))
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerAdmissionPublicKey: recoveryPublicKey,
            providerAdmissionRecovery: true,
            commitAdmissionIdentityPublicKey: { raw, deadline in
                XCTAssertNil(deadline)
                commits.update { values in values.append(raw) }
            },
            receiptIdentitySigningKeyCandidates: [recoveryKey],
            admissionIdentityStatusRuntime: identityStatus
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        XCTAssertEqual(initial["provider_admission_recovery"] as? Bool, true)
        _ = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-recovery",
            "attestation_challenge": Data(repeating: 0x61, count: 32).base64URLUnpadded(),
            "admission_identity_public_key": recoveryPublicKey,
            "admission_identity_generation": 1,
        ], attempt: attempt, initialMessage: initial)

        try await client.reconcileAdmissionIdentityIfNeeded([
            "admission_identity_public_key": recoveryPublicKey,
            "identity_admission_key_role": "recovery",
            "identity_generation": 2,
        ])
        XCTAssertEqual(commits.get(), [Data(recoveryKey.publicKey.rawRepresentation)])
        let identitySnapshot = await identityStatus.snapshot()
        XCTAssertEqual(identitySnapshot.source, "cli_keychain")
        XCTAssertEqual(identitySnapshot.state, "ready")
        XCTAssertEqual(identitySnapshot.publicKeySHA256, recoveryDigest)
        XCTAssertNil(identitySnapshot.pendingPublicKeySHA256)
        XCTAssertEqual(identitySnapshot.coordinatorGeneration, 2)
        XCTAssertEqual(identitySnapshot.coordinatorKeyRole, "recovery")
        XCTAssertEqual(identitySnapshot.recoveryAction, "none")

        let nextInitial = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        XCTAssertNil(nextInitial["provider_admission_recovery"])
    }

    func testOrdinaryBearerV2SelectsHistoricalBootstrapIdentityFromChallengeHint() async throws {
        let recorder = CoordinatorFrameRecorder()
        let currentReceiptKey = Curve25519.Signing.PrivateKey()
        let originalBootstrapKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: Data(currentReceiptKey.publicKey.rawRepresentation).base64EncodedString(),
            receiptIdentitySigningKeyCandidates: [currentReceiptKey, originalBootstrapKey]
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-upgrade-identity",
            "attestation_challenge": Data(repeating: 0x21, count: 32).base64URLUnpadded(),
            "bootstrap_identity_public_key": Data(originalBootstrapKey.publicKey.rawRepresentation).base64EncodedString(),
        ], attempt: attempt, initialMessage: initial)

        let transcript = try XCTUnwrap(proof["identity_signature_transcript_sha256"] as? String)
        let signature = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(proof["identity_signature"] as? String)))
        let payload = try CoordinatorClient.receiptIdentityPayload(
            authAttemptID: "auth-upgrade-identity",
            providerID: "provider-test",
            providerECDHPublicKey: attempt.publicKeyBase64URL,
            transcriptSHA256: transcript
        )
        XCTAssertTrue(originalBootstrapKey.publicKey.isValidSignature(signature, for: payload))
        XCTAssertFalse(currentReceiptKey.publicKey.isValidSignature(signature, for: payload))
    }

    func testOrdinaryBearerV2RefusesCandidateThatDoesNotMatchDurableHint() async throws {
        let recorder = CoordinatorFrameRecorder()
        let unrelatedKey = Curve25519.Signing.PrivateKey()
        let durableKey = Curve25519.Signing.PrivateKey()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: Data(unrelatedKey.publicKey.rawRepresentation).base64EncodedString(),
            receiptIdentitySigningKeyCandidates: [unrelatedKey]
        )
        let attempt = Tier2AuthAttempt()
        let initial = await client.authInitialMessage(attempt: attempt)
        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-mismatched-identity",
            "attestation_challenge": Data(repeating: 0x31, count: 32).base64URLUnpadded(),
            "bootstrap_identity_public_key": Data(durableKey.publicKey.rawRepresentation).base64EncodedString(),
        ], attempt: attempt, initialMessage: initial)

        XCTAssertNil(proof["identity_signature"])
        XCTAssertNil(proof["identity_signature_transcript_sha256"])
    }

    func testBinaryVersion_AdvertisesSPEC020V17AcrossHandshakeFrames() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let attempt = Tier2AuthAttempt()

        let hello = await client.helloMessage()
        let auth = await client.authInitialMessage(attempt: attempt)

        // Advertise the live marketing version on both handshake frames; do not
        // hardcode the number so ordinary candidate bumps do not break this gate.
        XCTAssertFalse(CoordinatorClient.binaryVersion.isEmpty)
        XCTAssertEqual(MacProviderCLI.configuration.version, CoordinatorClient.binaryVersion)
        XCTAssertEqual(hello["binary_version"] as? String, CoordinatorClient.binaryVersion)
        XCTAssertEqual(auth["binary_version"] as? String, CoordinatorClient.binaryVersion)
    }

    // MARK: - #1705 SPEC-023-R010 in-process catalog envelope refresh

    private static func refreshedCatalogEnvelope(
        releaseID: String = "release-b",
        candidateSHA256: String = String(repeating: "c", count: 64),
        signerKeyID: String = "operator-2026-01",
        rowIdentity: String = String(repeating: "b", count: 64),
        modelSHA256: String = "model-hash"
    ) -> CoordinatorClient.CatalogEnvelope {
        CoordinatorClient.CatalogEnvelope(
            releaseID: releaseID,
            policyVersion: "policy-a",
            candidateSHA256: candidateSHA256,
            signerKeyID: signerKeyID,
            rowIdentity: rowIdentity,
            modelSHA256: modelSHA256
        )
    }

    private func makeCatalogRefreshClient(
        refreshCalls: ReconnectAttemptRecorder,
        refreshed: CoordinatorClient.CatalogEnvelope?,
        connectAndRunOverride: (@Sendable () async throws -> Void)? = nil
    ) async throws -> CoordinatorClient {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        return try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            reconnectInitialBackoffNanoseconds: 1_000_000,
            connectAndRunOverride: connectAndRunOverride,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "model-hash",
            catalogEnvelopeRefresher: {
                _ = await refreshCalls.recordAttempt()
                return refreshed
            }
        )
    }

    /// Drives the reconnect loop through `rejections` catalog_incompatible
    /// closes, then stops it with a cancellation.
    private func runCatalogIncompatibleRejections(
        _ rejections: Int,
        refreshed: CoordinatorClient.CatalogEnvelope?,
        code: String = "catalog_incompatible"
    ) async throws -> (client: CoordinatorClient, refreshCalls: Int) {
        let attempts = ReconnectAttemptRecorder()
        let refreshCalls = ReconnectAttemptRecorder()
        let client = try await makeCatalogRefreshClient(
            refreshCalls: refreshCalls,
            refreshed: refreshed,
            connectAndRunOverride: {
                if await attempts.recordAttempt() <= rejections {
                    throw CoordinatorAuthError.rejected(code: code, message: code)
                }
                throw CancellationError()
            }
        )
        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()
        try await Self.waitUntil(timeoutNanoseconds: 2_000_000_000) {
            await attempts.currentCount() > rejections
        }
        await client.stop()
        return (client, await refreshCalls.currentCount())
    }

    func testCatalogIncompatibleRefreshAdoptsSameRowEnvelopeForNextHello() async throws {
        let run = try await runCatalogIncompatibleRejections(1, refreshed: Self.refreshedCatalogEnvelope())
        XCTAssertEqual(run.refreshCalls, 1)

        let hello = await run.client.helloMessage()
        XCTAssertEqual(hello["catalog_release_id"] as? String, "release-b")
        XCTAssertEqual(hello["catalog_candidate_sha256"] as? String, String(repeating: "c", count: 64))
        XCTAssertEqual(hello["catalog_row_identity"] as? String, String(repeating: "b", count: 64))
        XCTAssertEqual(hello["catalog_policy_version"] as? String, "policy-a")
        XCTAssertEqual(hello["catalog_signer_key_id"] as? String, "operator-2026-01")
    }

    func testCatalogIncompatibleRefreshKeepsEnvelopeWhenRowChangedOrUnverified() async throws {
        // Same weights but a changed row identity (gate or structured policy
        // change) still needs a restart; so do changed weights and no
        // verified same-row document.
        for refreshed in [
            Self.refreshedCatalogEnvelope(modelSHA256: "different-model-hash"),
            Self.refreshedCatalogEnvelope(rowIdentity: String(repeating: "e", count: 64)),
            nil,
        ] {
            let run = try await runCatalogIncompatibleRejections(1, refreshed: refreshed)
            XCTAssertEqual(run.refreshCalls, 1)
            let hello = await run.client.helloMessage()
            XCTAssertEqual(hello["catalog_release_id"] as? String, "release-a")
            XCTAssertEqual(hello["catalog_candidate_sha256"] as? String, String(repeating: "a", count: 64))
            XCTAssertEqual(hello["catalog_row_identity"] as? String, String(repeating: "b", count: 64))
        }
    }

    func testCatalogIncompatibleRefreshAdoptsSameBytesUnderNewSigner() async throws {
        let run = try await runCatalogIncompatibleRejections(
            1,
            refreshed: Self.refreshedCatalogEnvelope(
                releaseID: "release-a",
                candidateSHA256: String(repeating: "a", count: 64),
                signerKeyID: "operator-2026-02"
            )
        )
        let hello = await run.client.helloMessage()
        XCTAssertEqual(hello["catalog_signer_key_id"] as? String, "operator-2026-02")
        XCTAssertEqual(hello["catalog_candidate_sha256"] as? String, String(repeating: "a", count: 64))
    }

    func testCompatibilitySetRejectionDoesNotRefreshCatalog() async throws {
        let run = try await runCatalogIncompatibleRejections(
            1,
            refreshed: Self.refreshedCatalogEnvelope(),
            code: "compatibility_set_unaccepted"
        )
        XCTAssertEqual(run.refreshCalls, 0)
        let hello = await run.client.helloMessage()
        XCTAssertEqual(hello["catalog_release_id"] as? String, "release-a")
    }

    func testCatalogIncompatibleRefreshIsRateLimited() async throws {
        let run = try await runCatalogIncompatibleRejections(3, refreshed: nil)
        XCTAssertEqual(run.refreshCalls, 1, "repeated catalog_incompatible closes must not re-fetch inside the interval")
    }

    /// SPEC-023 §3.6 (#2530): a hello ack on an older document whose
    /// refresh verifies a same-row envelope ends the accept before the session
    /// publishes any state, so the session re-hellos with the envelope instead
    /// of leaving it staged for a disconnect that a live session never has.
    /// (Before, this test asserted the accept completed and the envelope only
    /// waited for the next hello.)
    func testHelloAckOnOlderCatalogReHellosWithTheVerifiedEnvelope() async throws {
        let refreshCalls = ReconnectAttemptRecorder()
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: recorder,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "model-hash",
            catalogEnvelopeRefresher: {
                _ = await refreshCalls.recordAttempt()
                return CoordinatorClientTests.refreshedCatalogEnvelope()
            }
        )
        defer { Task { await client.stop() } }

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
                "catalog_release_id": "release-b",
                "catalog_candidate_sha256": String(repeating: "c", count: 64),
            ])
            XCTFail("a verified same-row envelope re-hellos the session")
        } catch is CoordinatorCatalogAdoptionReconnect {}
        let refreshCount = await refreshCalls.currentCount()
        XCTAssertEqual(refreshCount, 1)
        let frames = await recorder.frames
        XCTAssertFalse(frames.contains { $0["type"] as? String == "state_update" }, "the old session publishes nothing")

        let hello = await client.helloMessage()
        XCTAssertEqual(hello["catalog_release_id"] as? String, "release-b")
        XCTAssertEqual(hello["catalog_candidate_sha256"] as? String, String(repeating: "c", count: 64))
        XCTAssertEqual(hello["catalog_row_identity"] as? String, String(repeating: "b", count: 64))
    }

    /// A refresh with nothing to adopt (changed row, no verified document)
    /// leaves the accept to complete on the envelope it already advertises.
    func testHelloAckOnOlderCatalogKeepsTheSessionWhenNothingIsAdopted() async throws {
        for refreshed in [Self.refreshedCatalogEnvelope(rowIdentity: String(repeating: "e", count: 64)), nil] {
            let refreshCalls = ReconnectAttemptRecorder()
            let client = try await makeCatalogRefreshClient(refreshCalls: refreshCalls, refreshed: refreshed)
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
                "catalog_release_id": "release-b",
                "catalog_candidate_sha256": String(repeating: "c", count: 64),
            ])
            let refreshCount = await refreshCalls.currentCount()
            XCTAssertEqual(refreshCount, 1)
            let hello = await client.helloMessage()
            XCTAssertEqual(hello["catalog_release_id"] as? String, "release-a")
            await client.stop()
        }
    }

    /// End to end through the reconnect loop: the first session's hello ack
    /// reports release-b, and the very next hello, sent without a failure or
    /// a backoff, carries the adopted release-b envelope.
    func testHelloAckOnNewerReleaseIsAdoptedByTheNextHelloOfTheRunningClient() async throws {
        final class Hellos: @unchecked Sendable {
            private let lock = NSLock()
            weak var client: CoordinatorClient?
            private var _releases: [String] = []
            var releases: [String] { lock.lock(); defer { lock.unlock() }; return _releases }
            func append(_ release: String) { lock.lock(); _releases.append(release); lock.unlock() }
        }
        let hellos = Hellos()
        let attempts = ReconnectAttemptRecorder()
        let refreshCalls = ReconnectAttemptRecorder()
        let client = try await makeCatalogRefreshClient(
            refreshCalls: refreshCalls,
            refreshed: Self.refreshedCatalogEnvelope(),
            connectAndRunOverride: {
                guard let client = hellos.client else { throw CancellationError() }
                let hello = await client.helloMessage()
                hellos.append(hello["catalog_release_id"] as? String ?? "none")
                if await attempts.recordAttempt() == 1 {
                    try await client.handleCoordinatorPayloadForTest([
                        "type": "hello_ack",
                        "assigned_id": "assigned-a",
                        "heartbeat_interval_s": 30,
                        "catalog_compatible": true,
                        "catalog_release_id": "release-b",
                        "catalog_candidate_sha256": String(repeating: "c", count: 64),
                    ])
                }
                throw CancellationError()
            }
        )
        hellos.client = client
        await client.suppressSignedRecoveryDiscoveryForTest()
        await client.start()
        try await Self.waitUntil(timeoutNanoseconds: 2_000_000_000) { await attempts.currentCount() >= 2 }
        await client.stop()

        XCTAssertEqual(hellos.releases, ["release-a", "release-b"])
        let refreshCount = await refreshCalls.currentCount()
        XCTAssertEqual(refreshCount, 1)
    }

    func testHelloAckOnCurrentCatalogDoesNotRefresh() async throws {
        let refreshCalls = ReconnectAttemptRecorder()
        let client = try await makeCatalogRefreshClient(
            refreshCalls: refreshCalls,
            refreshed: Self.refreshedCatalogEnvelope()
        )
        defer { Task { await client.stop() } }

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "catalog_release_id": "release-a",
            "catalog_candidate_sha256": String(repeating: "a", count: 64),
        ])
        try await Task.sleep(nanoseconds: 50_000_000)

        let refreshCount = await refreshCalls.currentCount()
        XCTAssertEqual(refreshCount, 0)
        let hello = await client.helloMessage()
        XCTAssertEqual(hello["catalog_release_id"] as? String, "release-a")
    }

    // MARK: - Native-MTP admission delivered by a catalog release

    /// The static-feed origin serving one release's signed admission set,
    /// counting every member request.
    private final class NativeMTPAdmissionOriginStub: @unchecked Sendable {
        static let keyID = "streamvc-autotune-static-test"
        static let baseURL = URL(string: "https://feed.example.test")!
        let key = Curve25519.Signing.PrivateKey()
        private let members: [String: Data]
        private let lock = NSLock()
        private var requests = 0

        init(releaseID: String, modelID: String, artifactSHA256: String) throws {
            let sidecar = Data(
                #"{"entries":[{"artifact_hash":"\#(artifactSHA256)","model_key":"\#(modelID)"}],"release_id":"\#(releaseID)","signer_key_id":"\#(Self.keyID)"}"#.utf8
            )
            let signature = try JSONSerialization.data(withJSONObject: [
                "alg": "ed25519",
                "key_id": Self.keyID,
                "signature": try key.signature(for: sidecar).base64EncodedString(),
            ])
            members = [
                "native-mtp-admission": sidecar,
                "native-mtp-admission.sig": signature,
                "native-mtp-artifact-manifest": Data(#"{"manifest":1}"#.utf8),
                "native-mtp-selftest-bank": Data(#"{"bank":1}"#.utf8),
                "native-mtp-selftest-bank.sig": Data(#"{"alg":"ed25519"}"#.utf8),
            ]
        }

        var trustedPublicKeys: [String: String] {
            [Self.keyID: key.publicKey.rawRepresentation.base64EncodedString()]
        }

        var keyring: NativeMTPAdmissionSidecar.TrustedKeyring {
            NativeMTPAdmissionSidecar.TrustedKeyring(publicKeysByKeyID: trustedPublicKeys, requiredKeyID: Self.keyID)
        }

        var fetcher: NativeMTPAdmissionFeed.Fetcher {
            { url, _ in
                self.lock.lock()
                self.requests += 1
                self.lock.unlock()
                guard let body = self.members[url.lastPathComponent] else {
                    return NativeMTPAdmissionFeed.FetchResponse(statusCode: 404, body: Data())
                }
                return NativeMTPAdmissionFeed.FetchResponse(statusCode: 200, body: body)
            }
        }

        var requestCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }
    }

    /// Records what a pickup asked of its hooks and controls their answers.
    private final class NativeMTPAdmissionPickupProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var _checks: [String] = []
        private var _sleeps: [Double] = []
        private var _retrySleeps: [Double] = []
        private var _exits = 0
        private var _claimed: Set<String> = []
        private var sleepGate: AsyncStream<Void>.Continuation?
        private var sleepReleased = false
        var activatable: @Sendable (CoordinatorClient.CatalogEnvelope) async -> NativeMTPAdmissionPickup.Check = { _ in .activatable }
        var supervised = true
        var unit = 0.5
        var holdSleep = false
        var retryStartupRelease = false
        var maxWaitSeconds = NativeMTPAdmissionPickup.maxWaitSeconds
        var store: NativeMTPAdmissionPickupStore?

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var checks: [String] { locked { _checks } }
        var sleeps: [Double] { locked { _sleeps } }
        var retrySleeps: [Double] { locked { _retrySleeps } }
        var exits: Int { locked { _exits } }
        var claimed: Set<String> { locked { _claimed } }

        func releaseSleep() {
            let gate: AsyncStream<Void>.Continuation? = locked {
                sleepReleased = true
                return sleepGate
            }
            gate?.finish()
        }

        var hooks: NativeMTPAdmissionPickup.Hooks {
            var hooks = makeHooks()
            hooks.retryStartupRelease = retryStartupRelease
            hooks.maxWaitSeconds = maxWaitSeconds
            return hooks
        }

        private func makeHooks() -> NativeMTPAdmissionPickup.Hooks {
            var hooks = NativeMTPAdmissionPickup.Hooks(
                newlyActivatable: { envelope in
                    self.locked { self._checks.append(envelope.releaseID) }
                    return await self.activatable(envelope)
                },
                claim: { releaseID in
                    if let store = self.store { return store.claim(releaseID) }
                    return self.locked { self._claimed.insert(releaseID).inserted }
                },
                supervised: { self.supervised },
                randomUnit: { self.unit },
                sleep: { seconds in
                    self.locked { self._sleeps.append(seconds) }
                    guard self.holdSleep else { return }
                    let gate = AsyncStream<Void> { continuation in
                        let released: Bool = self.locked {
                            self.sleepGate = continuation
                            return self.sleepReleased
                        }
                        if released { continuation.finish() }
                    }
                    for await _ in gate {}
                },
                requestExit: { self.locked { self._exits += 1 } }
            )
            hooks.retrySleep = { seconds in
                // Records the backoff and waits only a moment, so a release
                // that stays unresolved is retried without a hot loop.
                self.locked { self._retrySleeps.append(seconds) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return hooks
        }
    }

    private func makeAdmissionPickupClient(
        probe: NativeMTPAdmissionPickupProbe,
        status: ProviderStatus,
        recorder: CoordinatorFrameRecorder,
        refreshed: @escaping @Sendable () async -> CoordinatorClient.CatalogEnvelope? = { CoordinatorClientTests.refreshedCatalogEnvelope() },
        hooks: NativeMTPAdmissionPickup.Hooks? = nil,
        refreshIntervalSeconds: Double = NativeMTPAdmissionPickup.refreshIntervalSeconds,
        warmSet: AdmissionPickupWarmSet? = nil
    ) async throws -> CoordinatorClient {
        try await makeClient(
            status: status,
            recorder: recorder,
            drainTimeoutSeconds: 1,
            enableWarmSwap: warmSet != nil,
            modelRuntime: warmSet?.boot,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "model-hash",
            catalogEnvelopeRefresher: refreshed,
            catalogEnvelopeRefreshMinimumInterval: 0,
            nativeMTPAdmissionPickup: hooks ?? probe.hooks,
            nativeMTPAdmissionRefreshIntervalSeconds: refreshIntervalSeconds,
            warmModels: warmSet?.table,
            supportedModels: warmSet == nil ? nil : ["model-a", "model-b"]
        )
    }

    /// A warm set whose primary is the client's boot runtime (`model-a`) and
    /// a warm `model-b`. `promote` performs SPEC-011 R-3.10.3 as
    /// `WarmSetBoot.promoteInSwapTurn` does: the table, the primary role
    /// with its swap-signal subscribers, then `completed`.
    private struct AdmissionPickupWarmSet {
        let table: WarmModelTable<ModelRuntime>
        let boot: ModelRuntime
        let member: ModelRuntime

        func promote(signal: Bool = true) async throws {
            _ = try table.promote(modelID: "model-b")
            _ = await boot.handOffPrimaryRole(to: member)
            if signal { await member.announceSwitchCompleted(target: "model-b") }
        }
    }

    private func admissionPickupWarmSet() throws -> AdmissionPickupWarmSet {
        let boot = makeRuntime(modelID: "model-a", warmSwapEnabled: true)
        let member = makeRuntime(modelID: "model-b", warmSwapEnabled: false)
        let table = WarmModelTable<ModelRuntime>()
        _ = try table.insertPrimary(modelID: "model-a", runtime: boot)
        let token = try table.beginLoading(modelID: "model-b", pinned: true)
        try table.finishLoading(token: token, runtime: member)
        return AdmissionPickupWarmSet(table: table, boot: boot, member: member)
    }

    /// The client hears its primary's swap signals, as `start()` arranges.
    private static func listenForSwapSignals(_ client: CoordinatorClient) async throws {
        await client.startSwapSignalConsumerForTest()
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    private static func admissionPickupStatus() -> ProviderStatus {
        ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2)
        )
    }

    /// One coordinator session accept that reports a newer catalog document,
    /// which is what makes a running provider refresh its catalog.
    /// The accept ends in a re-hello when the refresh stages an envelope
    /// (SPEC-023 §3.6); the pickup runs from that same refresh either way.
    private static func acceptSessionOnNewerCatalog(_ client: CoordinatorClient) async throws {
        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
                "catalog_release_id": "release-b",
                "catalog_candidate_sha256": String(repeating: "f", count: 64),
            ])
        } catch is CoordinatorCatalogAdoptionReconnect {}
    }

    private static func isDraining(_ frames: [[String: Any]]) -> Bool {
        frames.contains {
            $0["type"] as? String == "state_update" && $0["state"] as? String == "draining"
                && $0["reason"] as? String == NativeMTPAdmissionPickup.drainReason
        }
    }

    /// SPEC-048-R013: release-b newly admits native MTP for the loaded model
    /// and reaches a running provider through the catalog refresh. The
    /// provider fetches that release's admission set without touching the set
    /// it runs on, drains and exits for a restart, and the next start admits
    /// the model. (Before the pickup existed this test asserted the opposite:
    /// no fetch, no drain, admission only at an unrelated next start.)
    func testCatalogReleaseAdmittingNativeMTPRestartsRunningProviderIntoAdmission() async throws {
        let modelSHA256 = String(repeating: "d", count: 64)
        let origin = try NativeMTPAdmissionOriginStub(releaseID: "release-b", modelID: "model-a", artifactSHA256: modelSHA256)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-mtp-admission-pickup-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let admissionRoot = scratch.appendingPathComponent("admission", isDirectory: true)
        let probeRoot = scratch.appendingPathComponent("probe", isDirectory: true)
        @Sendable func admission(root: URL, release: String) -> SmallMRoute.NativeMTPAdmission {
            SmallMRoute.nativeMTPAdmission(
                sidecarURL: NativeMTPAdmissionFeed.releaseDirectory(root: root, releaseID: release)
                    .appendingPathComponent(NativeMTPAdmissionFeed.sidecarFileName),
                modelID: "model-a",
                modelRevision: modelSHA256,
                trustedKeyring: origin.keyring
            )
        }
        // This process started on release-a, whose set (still on disk for the
        // running process) admitted nothing for the model.
        let runningSet = NativeMTPAdmissionFeed.releaseDirectory(root: admissionRoot, releaseID: "release-a")
        try FileManager.default.createDirectory(at: runningSet, withIntermediateDirectories: true)
        XCTAssertEqual(admission(root: admissionRoot, release: "release-a"), .none)

        let probe = NativeMTPAdmissionPickupProbe()
        probe.activatable = { envelope in
            guard let fetched = try? await NativeMTPAdmissionFeed.fetchAndMaterialize(
                releaseID: envelope.releaseID,
                signerKeyID: NativeMTPAdmissionOriginStub.keyID,
                trustedPublicKeys: origin.trustedPublicKeys,
                fetcher: origin.fetcher,
                baseURL: NativeMTPAdmissionOriginStub.baseURL,
                root: probeRoot
            ) else { return .unavailable }
            return SmallMRoute.nativeMTPAdmission(
                sidecarURL: fetched, modelID: "model-a", modelRevision: modelSHA256, trustedKeyring: origin.keyring
            ) == .entryForModel ? .activatable : .notActivatable
        }
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder)
        defer { Task { await client.stop() } }

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.exits == 1 }

        // The running provider fetched release-b's set (five members) ...
        XCTAssertEqual(probe.checks, ["release-b"])
        XCTAssertEqual(origin.requestCount, 5)
        // ... into the probe root, leaving the set it runs on in place ...
        XCTAssertTrue(FileManager.default.fileExists(atPath: runningSet.path))
        XCTAssertEqual(admission(root: admissionRoot, release: "release-b"), .none)
        // ... waited its delay, refused new work, and asked for the restart.
        XCTAssertEqual(probe.sleeps, [NativeMTPAdmissionPickup.jitterSeconds(unit: 0.5)])
        let frames = await recorder.frames
        XCTAssertTrue(Self.isDraining(frames))
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .draining)
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.releaseID, "release-b")
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .waitingForIdle)
        XCTAssertEqual(probe.claimed, ["release-b"])

        // The simulated restart: the next start fetches release-b's set into
        // the root the loader reads, finds the entry, and takes the route on
        // which the drafter loads with the model.
        let fetched = try await NativeMTPAdmissionFeed.fetchAndMaterialize(
            releaseID: "release-b",
            signerKeyID: NativeMTPAdmissionOriginStub.keyID,
            trustedPublicKeys: origin.trustedPublicKeys,
            fetcher: origin.fetcher,
            baseURL: NativeMTPAdmissionOriginStub.baseURL,
            root: admissionRoot
        )
        XCTAssertEqual(fetched.deletingLastPathComponent(), NativeMTPAdmissionFeed.releaseDirectory(root: admissionRoot, releaseID: "release-b"))
        XCTAssertEqual(admission(root: admissionRoot, release: "release-b"), .entryForModel)
        let nextStart = SmallMRoute.decide(SmallMRoute.Inputs(
            continuousBatching: .off,
            continuousBatchingExplicitlyConfigured: true,
            nativeMTPMode: .auto,
            nativeMTPAdmission: admission(root: admissionRoot, release: "release-b"),
            draftConfigured: false,
            shardGroupRole: false,
            autotuneCandidate: false,
            otherSwitchTargets: false,
            selfCheckVerdict: .grantsNoBatching,
            operatorForcesRowInvariant: false
        ))
        XCTAssertEqual(nextStart, SmallMRoute.Decision(route: .rowInvariant, reason: "native_mtp_entry_for_model"))
        XCTAssertNil(ModelRuntime.nativeMTPActivationRefusal(mode: .auto, route: nextStart.route))
        // A process that starts on release-b never restarts for release-b.
        let restarted = NativeMTPAdmissionPickupProbe()
        let restartedClient = try await makeClient(
            status: Self.admissionPickupStatus(),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-b",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "model-hash",
            catalogEnvelopeRefresher: { Self.refreshedCatalogEnvelope() },
            catalogEnvelopeRefreshMinimumInterval: 0,
            nativeMTPAdmissionPickup: restarted.hooks
        )
        defer { Task { await restartedClient.stop() } }
        try await Self.acceptSessionOnNewerCatalog(restartedClient)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(restarted.checks, [])
        XCTAssertEqual(restarted.exits, 0)
    }

    func testAdmissionPickupChecksAReleaseOnceAndRestartsOnce() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let refreshes = ReconnectAttemptRecorder()
        let client = try await makeAdmissionPickupClient(
            probe: probe,
            status: Self.admissionPickupStatus(),
            recorder: CoordinatorFrameRecorder(),
            refreshed: {
                _ = await refreshes.recordAttempt()
                return CoordinatorClientTests.refreshedCatalogEnvelope()
            }
        )
        defer { Task { await client.stop() } }

        for round in 1...3 {
            try await Self.acceptSessionOnNewerCatalog(client)
            try await Self.waitUntil { await refreshes.currentCount() == round }
        }
        try await Self.waitUntil { probe.exits == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(probe.checks, ["release-b"], "one release is checked once, however often it is refreshed")
        XCTAssertEqual(probe.sleeps.count, 1)
        XCTAssertEqual(probe.exits, 1)
    }

    func testAdmissionPickupLeavesAProviderAloneWhenNothingNewIsActivatable() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.activatable = { $0.releaseID == "release-never" ? .activatable : .notActivatable }
        let release = LockedBox("release-b")
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(
            probe: probe,
            status: status,
            recorder: recorder,
            refreshed: { CoordinatorClientTests.refreshedCatalogEnvelope(releaseID: release.get()) }
        )
        defer { Task { await client.stop() } }

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.checks == ["release-b"] }
        try await Task.sleep(nanoseconds: 200_000_000)
        // The same release is not checked again once it has a definite answer.
        try await Self.acceptSessionOnNewerCatalog(client)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(probe.checks, ["release-b"])
        // A later release is still checked: a refused release does not end the pickup.
        release.set("release-c")
        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.checks == ["release-b", "release-c"] }
        try await Task.sleep(nanoseconds: 200_000_000)
        // The release this process started on is never checked.
        release.set("release-a")
        try await Self.acceptSessionOnNewerCatalog(client)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(probe.checks, ["release-b", "release-c"])
        XCTAssertEqual(probe.claimed, [])
        XCTAssertEqual(probe.sleeps, [])
        XCTAssertEqual(probe.exits, 0)
        let frames = await recorder.frames
        XCTAssertFalse(Self.isDraining(frames))
        let snapshot = await status.snapshot()
        XCTAssertNil(snapshot.nativeMTPAdmissionPending)
        XCTAssertNotEqual(snapshot.status, .draining)
    }

    /// No loop: a release that already cost one restart never costs another,
    /// even if a later process again starts on the older release.
    func testAdmissionPickupRestartsOncePerReleaseAcrossProcessStarts() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-mtp-admission-pickup-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: storeURL) }
        var exits: [Int] = []
        for _ in 1...2 {
            let probe = NativeMTPAdmissionPickupProbe()
            probe.store = NativeMTPAdmissionPickupStore(url: storeURL)
            let status = Self.admissionPickupStatus()
            let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: CoordinatorFrameRecorder())
            try await Self.acceptSessionOnNewerCatalog(client)
            try await Self.waitUntil { probe.checks == ["release-b"] }
            try await Task.sleep(nanoseconds: 300_000_000)
            exits.append(probe.exits)
            if probe.exits == 0 {
                // The spent release is reported, and the provider keeps serving.
                let snapshot = await status.snapshot()
                XCTAssertNotEqual(snapshot.status, .draining)
                XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .restartRequired)
                XCTAssertEqual(probe.sleeps, [])
            }
            await client.stop()
        }
        XCTAssertEqual(exits, [1, 0])
    }

    /// The random delay comes first, and the provider serves through it.
    func testAdmissionPickupServesThroughItsBoundedDelay() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.holdSleep = true
        probe.unit = 1
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder)
        defer { Task { await client.stop() } }

        let before = Date()
        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.sleeps.count == 1 }

        XCTAssertEqual(probe.sleeps, [NativeMTPAdmissionPickup.jitterRangeSeconds.upperBound])
        var snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .scheduled)
        let notBefore = try XCTUnwrap(snapshot.nativeMTPAdmissionPending?.drainNotBefore)
        XCTAssertGreaterThanOrEqual(notBefore.timeIntervalSince(before), NativeMTPAdmissionPickup.jitterRangeSeconds.lowerBound)
        XCTAssertLessThanOrEqual(notBefore.timeIntervalSince(before), NativeMTPAdmissionPickup.jitterRangeSeconds.upperBound + 5)
        XCTAssertNotEqual(snapshot.status, .draining)
        var frames = await recorder.frames
        XCTAssertFalse(Self.isDraining(frames))
        let admitted = await status.admitRequest(requestID: "during-delay")
        guard case .admitted(let startedAt) = admitted else { return XCTFail("the provider serves during the delay") }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        XCTAssertEqual(probe.exits, 0)

        probe.releaseSleep()
        try await Self.waitUntil { probe.exits == 1 }
        frames = await recorder.frames
        XCTAssertTrue(Self.isDraining(frames))
        snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .draining)
    }

    /// SPEC-048-R013 with SPEC-001-R016: the pickup was computed for the
    /// boot model, and a restart brings the boot model back as the primary.
    /// A promotion during the delay abandons the pickup: no drain, no exit,
    /// the admission reported pending.
    func testAdmissionPickupIsAbandonedWhenAWarmMemberIsPromotedDuringItsDelay() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.holdSleep = true
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let warmSet = try admissionPickupWarmSet()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder, warmSet: warmSet)
        defer { Task { await client.stop() } }
        try await Self.listenForSwapSignals(client)

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.sleeps.count == 1 }
        var snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .scheduled)

        try await warmSet.promote()
        try await Self.waitUntil {
            await status.snapshot().nativeMTPAdmissionPending?.phase == .restartRequired
        }
        probe.releaseSleep()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(probe.exits, 0)
        let frames = await recorder.frames
        XCTAssertFalse(Self.isDraining(frames))
        snapshot = await status.snapshot()
        XCTAssertNotEqual(snapshot.status, .draining)
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.releaseID, "release-b")
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .restartRequired)
        // The top level now describes model-b; the pending object names the
        // model the admission is for.
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.statusObject()["model_id"] as? String, "model-a")
        let admitted = await status.admitRequest(requestID: "after-promotion")
        guard case .admitted(let startedAt) = admitted else { return XCTFail("the provider serves after the promotion") }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
    }

    /// A promotion while the pickup waits for requests in flight abandons
    /// it through the same path as an expired wait: nothing is cut, the
    /// provider serves again, and the admission is reported pending.
    func testAdmissionPickupIsAbandonedWhenAWarmMemberIsPromotedDuringItsDrain() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let warmSet = try admissionPickupWarmSet()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder, warmSet: warmSet)
        defer { Task { await client.stop() } }
        try await Self.listenForSwapSignals(client)
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            await status.snapshot().nativeMTPAdmissionPending?.phase == .waitingForIdle
        }
        let draining = await status.snapshot().status
        XCTAssertEqual(draining, .draining)

        try await warmSet.promote()
        try await Self.waitUntil {
            await status.snapshot().nativeMTPAdmissionPending?.phase == .restartRequired
        }
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(probe.exits, 0)
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .ready)
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.releaseID, "release-b")
        let admitted = await status.admitRequest(requestID: "after-promotion")
        guard case .admitted(let next) = admitted else { return XCTFail("the provider serves again") }
        await status.finishRequest(startedAt: next, completion: nil, failed: false)
    }

    /// The check before the exit holds without a swap signal: a promotion
    /// that lands while the drain waits is seen when the wait ends.
    func testAdmissionPickupChecksThePrimaryAgainBeforeItsExit() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let status = Self.admissionPickupStatus()
        let warmSet = try admissionPickupWarmSet()
        let client = try await makeAdmissionPickupClient(
            probe: probe, status: status, recorder: CoordinatorFrameRecorder(), warmSet: warmSet)
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            await status.snapshot().nativeMTPAdmissionPending?.phase == .waitingForIdle
        }
        try await warmSet.promote(signal: false)
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        try await Self.waitUntil {
            await status.snapshot().nativeMTPAdmissionPending?.phase == .restartRequired
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(probe.exits, 0)
        let state = await status.snapshot().status
        XCTAssertEqual(state, .ready)
    }

    /// A warm set whose boot model stays the primary restarts exactly as a
    /// single-model provider does.
    func testAdmissionPickupWithAnUnpromotedWarmSetRestartsAsBefore() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let warmSet = try admissionPickupWarmSet()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder, warmSet: warmSet)
        defer { Task { await client.stop() } }
        try await Self.listenForSwapSignals(client)

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil { probe.exits == 1 }
        let frames = await recorder.frames
        XCTAssertTrue(Self.isDraining(frames))
        let phase = await status.snapshot().nativeMTPAdmissionPending?.phase
        XCTAssertEqual(phase, .waitingForIdle)
    }

    /// Requests in flight are never cut: the wait outlasts `drain_timeout_s`,
    /// new requests are refused, and the exit comes only at zero in flight.
    func testAdmissionPickupWaitsForRequestsInFlightPastTheDrainTimeout() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder)
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.status == .draining
        }
        let refused = await status.admitRequest(requestID: "new-request")
        XCTAssertEqual(refused, .pausedOrDraining)
        // drain_timeout_s is 1 s for this client; wait well past it.
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(probe.exits, 0, "the restart must not cut a request at drain_timeout_s")
        var snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.requestsInFlight, 1)
        XCTAssertEqual(snapshot.status, .draining)
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .waitingForIdle)
        // A coordinator drain or a new session inside the wait does not reopen routing.
        let framesBeforeReconnect = await recorder.frames.count
        try await client.drainFromCoordinator(reason: "coordinator_restart")
        try await Self.acceptSessionOnNewerCatalog(client)
        snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .draining)
        let stillRefused = await status.admitRequest(requestID: "after-reconnect")
        XCTAssertEqual(stillRefused, .pausedOrDraining)
        XCTAssertEqual(probe.exits, 0)
        let frames = await recorder.frames
        XCTAssertFalse(frames.dropFirst(framesBeforeReconnect).contains {
            $0["type"] as? String == "state_update" && ["ready", "busy"].contains($0["state"] as? String ?? "")
        })

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        try await Self.waitUntil { probe.exits == 1 }
    }

    /// A catalog activation leaves a session with an unchanged row connected,
    /// so no new session accept arrives: the timer alone must find the release.
    func testAdmissionPickupFindsAReleaseWithoutANewSession() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let client = try await makeAdmissionPickupClient(
            probe: probe,
            status: Self.admissionPickupStatus(),
            recorder: CoordinatorFrameRecorder(),
            refreshIntervalSeconds: 0.05
        )
        defer { Task { await client.stop() } }

        await client.startNativeMTPAdmissionRefreshForTest()
        try await Self.waitUntil { probe.exits == 1 }
        XCTAssertEqual(probe.checks, ["release-b"])
    }

    /// Inputs that cannot be resolved yet (a feed not published everywhere, a
    /// drafter download that timed out) are checked again; nothing restarts
    /// until a check says the release is activatable.
    func testAdmissionPickupChecksAgainAfterUnavailableInputs() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let attempts = LockedBox(0)
        probe.activatable = { _ in
            var attempt = 0
            attempts.update { $0 += 1; attempt = $0 }
            return attempt < 3 ? .unavailable : .activatable
        }
        let client = try await makeAdmissionPickupClient(
            probe: probe,
            status: Self.admissionPickupStatus(),
            recorder: CoordinatorFrameRecorder(),
            refreshIntervalSeconds: 0.05
        )
        defer { Task { await client.stop() } }

        await client.startNativeMTPAdmissionRefreshForTest()
        try await Self.waitUntil { probe.exits == 1 }
        XCTAssertEqual(probe.checks, ["release-b", "release-b", "release-b"])
        XCTAssertEqual(probe.claimed, ["release-b"])
        // #2530 2.2: the pickup retries on its own backoff, 1 minute doubling.
        XCTAssertEqual(probe.retrySleeps, [60, 120])
    }

    /// A creative-hold release or a finished swap publishes `ready` straight
    /// from the status; the restart fence keeps the provider draining.
    func testAdmissionPickupDrainHoldsAgainstDirectReadyTransitions() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: CoordinatorFrameRecorder())
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.status == .draining
        }
        await status.setState(.ready, reason: "some_other_path")
        await status.setState(.busy, reason: "some_other_path")
        await status.reopenLocalAdmission()
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .draining)
        let refused = await status.admitRequest(requestID: "new-request")
        XCTAssertEqual(refused, .pausedOrDraining)
        XCTAssertEqual(probe.exits, 0)

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        try await Self.waitUntil { probe.exits == 1 }
    }

    /// #2530 2.2: a fetch or transport failure is retried with a backoff of
    /// 1 minute doubling to 1 hour, without waiting for the next release.
    /// After `maxUnavailableChecks` checks the release is reported, and it is
    /// still retried at the cap.
    func testAdmissionPickupKeepsRetryingAnUnavailableReleaseAtACappedBackoff() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.activatable = { _ in .unavailable }
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(
            probe: probe,
            status: status,
            recorder: CoordinatorFrameRecorder()
        )
        defer { Task { await client.stop() } }

        try await Self.acceptSessionOnNewerCatalog(client)
        let checks = NativeMTPAdmissionPickup.maxUnavailableChecks + 2
        try await Self.waitUntil(timeoutNanoseconds: 5_000_000_000) { probe.checks.count >= checks }
        XCTAssertEqual(Array(probe.retrySleeps.prefix(7)), [60, 120, 240, 480, 960, 1920, 3600])
        XCTAssertTrue(probe.checks.allSatisfy { $0 == "release-b" })
        XCTAssertEqual(probe.exits, 0)
        XCTAssertEqual(probe.claimed, [])
        // The unresolved release is reported, not dropped silently.
        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .checkExhausted)
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.releaseID, "release-b")
        XCTAssertNotEqual(snapshot.status, .draining)
    }

    /// The wait is capped: past the cap the pickup is abandoned, nothing is
    /// cut, and the provider serves again and reports the pending admission.
    func testAdmissionPickupAbandonsADrainThatOutlastsItsCap() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.maxWaitSeconds = 0.4
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder)
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "never-ending")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.nativeMTPAdmissionPending?.phase == .restartRequired
        }
        // The abandon publishes the pending phase one step before it sets the
        // provider ready again; wait for that step so the read is not racing it.
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.status == .ready || snapshot.status == .busy
        }
        var snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.requestsInFlight, 1, "the capped wait cuts nothing")
        XCTAssertTrue(snapshot.status == .ready || snapshot.status == .busy)
        let admitted = await status.admitRequest(requestID: "after-abandon")
        guard case .admitted(let second) = admitted else { return XCTFail("the provider serves again") }
        XCTAssertEqual(probe.exits, 0)
        let frames = await recorder.frames
        XCTAssertTrue(Self.isDraining(frames))

        // Finishing the requests later does not exit: the pickup was given up.
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        await status.finishRequest(startedAt: second, completion: nil, failed: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(probe.exits, 0)
        snapshot = await status.snapshot()
        XCTAssertNotEqual(snapshot.status, .draining)
        // The same release does not start another pickup in this process.
        try await Self.acceptSessionOnNewerCatalog(client)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(probe.checks, ["release-b"])
    }

    /// Never restart while the operator pauses or has paused: the pickup
    /// waits and exits only after the operator resumes.
    func testAdmissionPickupDoesNotRestartDuringAnOperatorPause() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: CoordinatorFrameRecorder())
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.nativeMTPAdmissionPending?.phase == .waitingForIdle
        }
        // The operator pauses during the wait; its own drain is in progress
        // when the last request ends.
        let pause = Task { await client.pauseByOperator() }
        try await Task.sleep(nanoseconds: 200_000_000)
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        let pauseResult = await pause.value
        XCTAssertEqual(pauseResult, .accepted)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(probe.exits, 0, "no restart while paused")
        var snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.status, .unavailable)

        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)
        try await Self.waitUntil { probe.exits == 1 }
        snapshot = await status.snapshot()
        XCTAssertNotEqual(snapshot.status, .ready)
    }

    /// #2530 2.3: a pause longer than the wait cap does not spend the
    /// release. Pause time does not count toward the cap, so the pickup is
    /// not abandoned and the provider restarts into the admission after the
    /// operator resumes.
    func testAdmissionPickupOutlivesAnOperatorPauseLongerThanItsCap() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.maxWaitSeconds = 2
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: CoordinatorFrameRecorder())
        defer { Task { await client.stop() } }
        let startedAt = await status.beginRequest(requestID: "long-request")

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.nativeMTPAdmissionPending?.phase == .waitingForIdle
        }
        let pause = Task { await client.pauseByOperator() }
        try await Task.sleep(nanoseconds: 100_000_000)
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false)
        let pauseResult = await pause.value
        XCTAssertEqual(pauseResult, .accepted)
        // Paused for more than twice the cap.
        try await Task.sleep(nanoseconds: 4_500_000_000)
        XCTAssertEqual(probe.exits, 0, "no restart while paused")
        let pausedSnapshot = await status.snapshot()
        XCTAssertNotEqual(pausedSnapshot.nativeMTPAdmissionPending?.phase, .restartRequired, "the pause did not abandon the pickup")

        let resumeResult = await client.resumeByOperator()
        XCTAssertEqual(resumeResult, .accepted)
        try await Self.waitUntil { probe.exits == 1 }
        XCTAssertEqual(probe.checks, ["release-b"])
    }

    /// #2530 2.2: a process whose startup admission fetch failed checks the
    /// release it started on as well. Two offline boots on one release each
    /// recover once the network returns (the second used to stop at
    /// claim_refused), each later retry waits a longer backoff, and the
    /// retries stop after `maxStartupRetryRestarts`.
    func testAdmissionPickupRetriesTheStartupReleaseWithBackoffAcrossOfflineBoots() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-mtp-admission-pickup-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: storeURL) }
        var exits: [Int] = []
        var delays: [Double] = []
        for _ in 1...(NativeMTPAdmissionPickup.maxStartupRetryRestarts + 1) {
            let probe = NativeMTPAdmissionPickupProbe()
            probe.retryStartupRelease = true
            probe.unit = 0
            probe.store = NativeMTPAdmissionPickupStore(url: storeURL)
            // Offline at first: the release's inputs cannot be fetched; then
            // the network returns.
            let attempts = LockedBox(0)
            probe.activatable = { _ in
                var attempt = 0
                attempts.update { $0 += 1; attempt = $0 }
                return attempt < 2 ? .unavailable : .activatable
            }
            let client = try await makeAdmissionPickupClient(
                probe: probe,
                status: Self.admissionPickupStatus(),
                recorder: CoordinatorFrameRecorder(),
                refreshed: { CoordinatorClientTests.refreshedCatalogEnvelope(releaseID: "release-a") }
            )
            try await Self.acceptSessionOnNewerCatalog(client)
            try await Self.waitUntil { probe.checks == ["release-a", "release-a"] }
            try await Task.sleep(nanoseconds: 300_000_000)
            exits.append(probe.exits)
            delays.append(contentsOf: probe.sleeps)
            await client.stop()
        }
        XCTAssertEqual(exits, Array(repeating: 1, count: NativeMTPAdmissionPickup.maxStartupRetryRestarts) + [0])
        // Attempt 1 waits the plain jitter (60 s at unit 0); a later attempt
        // adds its backoff to the jitter.
        XCTAssertEqual(delays, [60, 180, 300, 540, 1020, 1980])
        let store = NativeMTPAdmissionPickupStore(url: storeURL)
        XCTAssertTrue(store.contains(NativeMTPAdmissionPickup.claimKey(releaseID: "release-a", startupRetry: true)))
        XCTAssertTrue(store.contains(NativeMTPAdmissionPickup.claimKey(releaseID: "release-a", startupRetry: true, attempt: 2)))
        XCTAssertFalse(store.contains("release-a"), "the ordinary record of that release is not spent")
    }

    func testAdmissionPickupWithoutASupervisorReportsAndKeepsServing() async throws {
        let probe = NativeMTPAdmissionPickupProbe()
        probe.supervised = false
        let recorder = CoordinatorFrameRecorder()
        let status = Self.admissionPickupStatus()
        let client = try await makeAdmissionPickupClient(probe: probe, status: status, recorder: recorder)
        defer { Task { await client.stop() } }

        try await Self.acceptSessionOnNewerCatalog(client)
        try await Self.waitUntil {
            let snapshot = await status.snapshot()
            return snapshot.nativeMTPAdmissionPending != nil
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        let snapshot = await status.snapshot()
        XCTAssertEqual(snapshot.nativeMTPAdmissionPending?.phase, .restartRequired)
        XCTAssertNotEqual(snapshot.status, .draining)
        XCTAssertEqual(probe.claimed, [])
        XCTAssertEqual(probe.sleeps, [])
        XCTAssertEqual(probe.exits, 0)
        let frames = await recorder.frames
        XCTAssertFalse(Self.isDraining(frames))
    }

    func testCatalogProviderRejectsCoordinatorWithoutAdmissionAcknowledgement() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "old-hash"
        )

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
            ])
            XCTFail("catalog-aware provider must fail closed against a coordinator without catalog admission")
        } catch let CoordinatorAuthError.invalidMessage(message) {
            XCTAssertTrue(message.contains("catalog"), message)
        }
    }

    func testCoordinatorAutoupdateKeepsRollbackArmedWithoutServingCapability() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: CoordinatorClient.binaryVersion)
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let configURL = fixture.home.appendingPathComponent("config.yaml")
        try "provider_id: provider-test\nprovider_token: migration-token\nmodel: model-a\n".write(
            to: configURL,
            atomically: true,
            encoding: .utf8
        )
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": "migration-token"])
        let credentialStatus = ProviderCredentialStatusRuntime(
            ProviderCredentialStatus(
                source: .cliKeychain,
                state: .ready,
                restartSafe: true,
                migrationPending: true
            )
        )
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            coordinatorReadiness: { _, _, _ in false },
            autoupdateMarkerStore: fixture.store,
            configPath: configURL.path,
            providerToken: "migration-token",
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(try String(contentsOf: configURL).contains("provider_token: migration-token"))
        let pendingStatus = await credentialStatus.snapshot()
        XCTAssertTrue(pendingStatus.migrationPending)
    }

    // SPEC-047-R003(iv) / R006: a session bound to a BYOM candidate whose
    // admission is pending is legitimately not buyer-serving, and it must
    // stay connected (settlement_capable needs this very session bound at
    // approval time). The coordinator names that hold on the readiness
    // verdict; the client holds through it and promotes on confirmation.
    private actor ReadinessScript {
        private var verdicts: [CoordinatorReadinessClient.Readiness]
        private var final: CoordinatorReadinessClient.Readiness
        private(set) var calls = 0

        init(_ verdicts: [CoordinatorReadinessClient.Readiness], then final: CoordinatorReadinessClient.Readiness) {
            self.verdicts = verdicts
            self.final = final
        }

        func next() -> CoordinatorReadinessClient.Readiness {
            calls += 1
            if verdicts.isEmpty { return final }
            return verdicts.removeFirst()
        }

        func setFinal(_ verdict: CoordinatorReadinessClient.Readiness) {
            final = verdict
        }
    }

    private struct LifecycleFixture {
        let root: URL
        let store: ProviderLifecycleStateStore
        let operationID = "serve:\(UUID().uuidString.lowercased())"

        init(initialState: ProviderLifecycleState = .locallyReadyConnecting) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("coordinator-client-lifecycle-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            store = ProviderLifecycleStateStore(
                url: root.appendingPathComponent("lifecycle", isDirectory: true).appendingPathComponent("state-v1.json")
            )
            // Seed where serve stands when the coordinator accepts the
            // session: locally ready, awaiting the readiness verdict.
            // Tests that race a restart pass `validatingCatalog`.
            _ = try store.transition(
                to: initialState,
                reasonCode: initialState == .locallyReadyConnecting
                    ? "local_http_ready_awaiting_coordinator"
                    : "startup_preflight",
                writer: .serve,
                providerID: "provider-test",
                modelID: "model-a",
                operationID: operationID
            )
        }

        func record() throws -> ProviderLifecycleStateRecord {
            guard case .valid(let record) = store.inspect() else {
                throw NSError(domain: "LifecycleFixture", code: 1)
            }
            return record
        }
    }

    private func makeHeldSessionClient(
        fixture: LifecycleFixture,
        script: ReadinessScript,
        status: ProviderStatus? = nil
    ) async throws -> CoordinatorClient {
        try await makeClient(
            status: status ?? ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            // No installed compatibility manifest: the hello_ack under test
            // carries no compatibility policy.
            installedCompatibilityManifest: { _, _ in nil },
            coordinatorReadiness: { _, _, _ in await script.next() },
            coordinatorReadinessAttempts: 3,
            admissionPendingReadinessPollNanoseconds: 20_000_000,
            lifecycleStateStore: fixture.store,
            lifecycleOperationID: fixture.operationID
        )
    }

    private func waitForLifecycleReason(_ fixture: LifecycleFixture, _ reason: String) async throws -> ProviderLifecycleStateRecord {
        for _ in 0 ..< 200 {
            let record = try fixture.record()
            if record.reasonCode == reason { return record }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return try fixture.record()
    }

    func testBYOMLoopbackSessionHoldsWithoutCatalogServingCapabilityCheck() async throws {
        // #1569 serve-flap fix: an uncatalogued BYOM loopback serve has no
        // signed catalog envelope, so the ordinary buyer-serving readiness
        // path would short-circuit to .unconfirmed and throw
        // ("coordinator buyer-serving readiness was not confirmed"),
        // flapping the accepted session. A BYOM loopback runtime_source must
        // instead hold the session WITHOUT ever consulting coordinator
        // serving capability.
        // All four SPEC-046 loopback adapters must hold identically, so a
        // regression dropping one from the classifier is caught.
        for source in ["ollama_loopback", "lmstudio_loopback", "llamacpp_loopback", "openai_compatible_loopback"] {
            let fixture = try LifecycleFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            // If serving capability were ever consulted this verdict would fail
            // the accept; the fix must never call it, so calls must stay 0.
            let script = ReadinessScript([.indeterminate], then: .indeterminate)
            let client = try await makeClient(
                status: ProviderStatus(
                    modelID: "ollama:gemma3:270m",
                    modelLoaded: true,
                    capacity: ProviderCapacity(maxContextOverride: 2048, maxConcurrencyOverride: 1)
                ),
                recorder: CoordinatorFrameRecorder(),
                // No catalog envelope: uncatalogued BYOM has no release/signer/row.
                runtimeSource: source,
                installedCompatibilityManifest: { _, _ in nil },
                coordinatorReadiness: { _, _, _ in await script.next() },
                coordinatorReadinessAttempts: 3,
                admissionPendingReadinessPollNanoseconds: 20_000_000,
                lifecycleStateStore: fixture.store,
                lifecycleOperationID: fixture.operationID
            )

            // The accept path must NOT throw: the BYOM loopback session is held,
            // not dropped for a missing catalog serving capability.
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-\(source)",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
            ])

            // The fix short-circuits before any coordinator serving-capability read.
            let calls = await script.calls
            XCTAssertEqual(calls, 0, "\(source) must not consult coordinator serving capability")
            // It never records the readiness-unconfirmed failure lifecycle.
            if case .valid(let record) = fixture.store.inspect() {
                XCTAssertNotEqual(record.reasonCode, "buyer_serving_readiness_unconfirmed")
            }
        }
    }

    /// #1816: a native model served as a signed pool entry has no catalog
    /// envelope, so it is held like a loopback session instead of flapping on
    /// the catalog readiness gate, and its pool id never becomes the hello
    /// model id.
    func testNativePoolEntrySessionHoldsWithoutCatalogServingCapabilityCheck() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript([.indeterminate], then: .indeterminate)
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 2048, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            poolModelID: "pool/AbCdEfGhIjKlMnOpQrStUv/model-a",
            installedCompatibilityManifest: { _, _ in nil },
            coordinatorReadiness: { _, _, _ in await script.next() },
            coordinatorReadinessAttempts: 3,
            admissionPendingReadinessPollNanoseconds: 20_000_000,
            lifecycleStateStore: fixture.store,
            lifecycleOperationID: fixture.operationID
        )
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-pool-native",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        let calls = await script.calls
        XCTAssertEqual(calls, 0)
        if case .valid(let record) = fixture.store.inspect() {
            XCTAssertNotEqual(record.reasonCode, "buyer_serving_readiness_unconfirmed")
        }
        let hello = await client.helloMessage()
        XCTAssertEqual(hello["model_id"] as? String, "model-a")
        XCTAssertNil(hello["runtime_source"], "native keeps no runtime_source")
        await client.cleanupConnectionForTest()
    }

    /// A timed-out receipt-rotation restore that fails later must not tear
    /// down the newer connection's state: its cleanup is gated on the
    /// connection epoch it started under.
    func testStaleRestoreCleanupDoesNotClearANewerConnection() async throws {
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder()
        )
        let target = "Augustas11/macprovider:v1.8.232@dddddddddddddddddddddddddddddddddddddddd"
        let staleEpoch = await client.connectionEpochForTest()
        await client.cleanupConnectionForTest()   // the timeout's own teardown
        await client.configureAcceptedRecoveryForTest(accepted: true, recommendation: "1.8.232", compatibilitySetID: target)
        await client.cleanupConnectionIfEpochForTest(staleEpoch)
        let kept = await client.recommendedCompatibilitySetIDForTest()
        XCTAssertEqual(kept, target, "a stale restore must not clear the newer connection")
        await client.cleanupConnectionIfEpochForTest(await client.connectionEpochForTest())
        let cleared = await client.recommendedCompatibilitySetIDForTest()
        XCTAssertNil(cleared)
        await client.stop()
    }

    /// SPEC-020-R007: an exactly revoked build is admitted update-only and can
    /// never confirm buyer serving. Its session is held (not dropped) so the
    /// coordinator recommendation, its only way back, runs.
    func testRevokedUpdateOnlySessionIsHeldInsteadOfDropped() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let installed = "Augustas11/macprovider:v1.8.233@cccccccccccccccccccccccccccccccccccccccc"
        let target = "Augustas11/macprovider:v1.8.232@dddddddddddddddddddddddddddddddddddddddd"
        let script = ReadinessScript([.notServing(hold: nil)], then: .notServing(hold: nil))
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            compatibilitySetIDOverride: installed,
            installedCompatibilityManifest: { _, _ in nil },
            coordinatorReadiness: { _, _, _ in await script.next() },
            coordinatorReadinessAttempts: 3,
            admissionPendingReadinessPollNanoseconds: 20_000_000,
            lifecycleStateStore: fixture.store,
            lifecycleOperationID: fixture.operationID,
            autoupdateMarkerStore: AutoUpdateMarkerStore(homeDirectory: fixture.root)
        )
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-revoked",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": installed,
            "recommended_compatibility_set_id": target,
            "compatibility_set_revoked": true,
        ])
        // Several readiness-watch intervals pass: the watch would close a
        // not-serving session, so it must not run for a revoked one.
        try await Task.sleep(nanoseconds: 150_000_000)
        let calls = await script.calls
        XCTAssertEqual(calls, 0, "a revoked update-only session never waits on or polls buyer-serving readiness")
        let notice = await client.coordinatorRevocationNoticeForTest()
        XCTAssertNotNil(notice, "the held session keeps its revocation notice")
        let record = try await waitForLifecycleReason(fixture, CoordinatorClient.revokedUpdateOnlyLifecycleReasonCode)
        XCTAssertEqual(record.reasonCode, CoordinatorClient.revokedUpdateOnlyLifecycleReasonCode)
        await client.cleanupConnectionForTest()
    }

    func testCatalogRuntimeStillRequiresServingCapabilityConfirmation() async throws {
        // Contrast: a non-loopback (catalog) runtime with an unconfirmable
        // readiness still fails closed — the fix is loopback-scoped.
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript([.indeterminate], then: .indeterminate)
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)
        await XCTAssertThrowsErrorAsync(
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-catalog",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
            ])
        )
    }

    func testCoordinatorSessionHoldsThroughPendingBYOMAdmissionThenPromotes() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript(
            [.notServing(hold: .modelAdmissionPending), .notServing(hold: .modelAdmissionPending)],
            then: .confirmed
        )
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        // The accept path must not throw: the session is held, not dropped.
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        let held = try fixture.record()
        XCTAssertEqual(held.state, .locallyReadyConnecting)
        XCTAssertEqual(held.reasonCode, CoordinatorClient.admissionPendingLifecycleReasonCode)
        // The hold is authoritative: one readiness read, no retry burn.
        let callsAtHold = await script.calls
        XCTAssertEqual(callsAtHold, 1)

        let promoted = try await waitForLifecycleReason(fixture, CoordinatorClient.admissionConfirmedLifecycleReasonCode)
        XCTAssertEqual(promoted.state, .servingBuyers)
        XCTAssertEqual(promoted.reasonCode, CoordinatorClient.admissionConfirmedLifecycleReasonCode)
        await client.cleanupConnectionForTest()
    }

    func testCoordinatorSessionHoldsThroughMissingCatalogMaterialThenPromotes() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript(
            [.notServing(hold: .catalogMaterialMissing), .notServing(hold: .catalogMaterialMissing)],
            then: .confirmed
        )
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        // SPEC-001 v1.9.21: only a network catalog update clears the hold, so
        // the accept path holds the session instead of throwing to reconnect.
        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        let held = try fixture.record()
        XCTAssertEqual(held.state, .locallyReadyConnecting)
        XCTAssertEqual(held.reasonCode, CoordinatorClient.catalogMaterialMissingLifecycleReasonCode)
        let callsAtHold = await script.calls
        XCTAssertEqual(callsAtHold, 1)

        let promoted = try await waitForLifecycleReason(fixture, CoordinatorClient.catalogMaterialConfirmedLifecycleReasonCode)
        XCTAssertEqual(promoted.state, .servingBuyers)
        await client.cleanupConnectionForTest()

        // The console line and autoupdate success reason name the hold that
        // ended, not model admission.
        let ended = CoordinatorClient.buyerServingHoldEnded(.catalogMaterialMissing)
        XCTAssertEqual(ended.lifecycleReasonCode, CoordinatorClient.catalogMaterialConfirmedLifecycleReasonCode)
        XCTAssertEqual(ended.autoupdateSuccessReason, "coordinator_admitted_serving_capability_confirmed_after_catalog_material")
        XCTAssertFalse(ended.consoleMessage.contains("model admission"), ended.consoleMessage)
        let admission = CoordinatorClient.buyerServingHoldEnded(.modelAdmissionPending)
        XCTAssertEqual(admission.autoupdateSuccessReason, "coordinator_admitted_serving_capability_confirmed_after_admission")
        XCTAssertEqual(admission.consoleMessage, "Coordinator confirmed buyer serving after model admission")
    }

    func testCoordinatorSessionStillFailsClosedWhenReadinessIsUnconfirmedWithoutAdmissionHold() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // An authoritative `false` with no hold keeps the pre-existing
        // fail-closed contract: the accept path throws and the reconnect loop
        // re-derives the session.
        let script = ReadinessScript([], then: .notServing(hold: nil))
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        do {
            try await client.handleCoordinatorPayloadForTest([
                "type": "hello_ack",
                "assigned_id": "assigned-a",
                "heartbeat_interval_s": 30,
                "catalog_compatible": true,
            ])
            XCTFail("unconfirmed readiness without a hold must fail closed")
        } catch {
            // expected
        }
        let record = try fixture.record()
        XCTAssertEqual(record.state, .locallyReadyConnecting)
        XCTAssertEqual(record.reasonCode, "buyer_serving_readiness_unconfirmed")
        // makeClient disables the retry interval, so the budget collapses to
        // one read; the point is that the hold path never ran (no promotion).
        let calls = await script.calls
        XCTAssertEqual(calls, 1)
        await client.cleanupConnectionForTest()
    }

    func testFirstTokenStallHoldKeepsTheSessionWhenReadinessReadsNotServing() async throws {
        // Issue #2364 (2026-11-16 Studio e2e): the stall hold publishes
        // `degraded`, the coordinator then answers a bare false, and the
        // readiness watch used to close the socket 13 s after the trip,
        // failing the held request with dead_ws_mid_inference.
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let script = ReadinessScript([], then: .confirmed)
        let client = try await makeHeldSessionClient(fixture: fixture, script: script, status: status)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        XCTAssertEqual(try fixture.record().state, .servingBuyers)

        await status.setFirstTokenStallHold(true)
        await script.setFinal(.notServing(hold: nil))
        let callsAtHold = await script.calls
        for _ in 0 ..< 200 {
            if await script.calls >= callsAtHold + 5 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let callsHeld = await script.calls
        XCTAssertGreaterThanOrEqual(callsHeld, callsAtHold + 5, "the watch kept polling")
        XCTAssertNotEqual(try fixture.record().reasonCode, "buyer_serving_readiness_unconfirmed")

        // 2026-11-16 e2e: after the recovery the coordinator stays degraded
        // while the request forwarded before it is still in flight, so the
        // watch keeps the session until that request ends.
        let startedAt = await status.beginRequest(requestID: "held")
        await status.setFirstTokenStallHold(false)
        let callsAtRecovery = await script.calls
        for _ in 0 ..< 200 {
            if await script.calls >= callsAtRecovery + 5 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let callsRecovered = await script.calls
        XCTAssertGreaterThanOrEqual(callsRecovered, callsAtRecovery + 5, "the watch kept polling after the recovery")
        XCTAssertNotEqual(try fixture.record().reasonCode, "buyer_serving_readiness_unconfirmed")

        // Control: once the request ended, the same false reconnects.
        await status.finishRequest(startedAt: startedAt, completion: nil, failed: true, requestID: "held")
        let ended = try await waitForLifecycleReason(fixture, "buyer_serving_readiness_unconfirmed")
        XCTAssertEqual(ended.reasonCode, "buyer_serving_readiness_unconfirmed")
        await client.cleanupConnectionForTest()
    }

    func testUnconfirmedReadinessDefersTheReconnectUntilInFlightRequestsEnd() async throws {
        // Issue #2497 (2026-11-25 live coding agent): a provider busy with a
        // 41K-token prefill read unconfirmed and the watch closed the socket,
        // failing the stream with ws_dead_mid_request. With a request in
        // flight the watch keeps the session; once it ends, the same false
        // reconnects.
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let script = ReadinessScript([], then: .confirmed)
        let client = try await makeHeldSessionClient(fixture: fixture, script: script, status: status)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        XCTAssertEqual(try fixture.record().state, .servingBuyers)

        let startedAt = await status.beginRequest(requestID: "long-prefill")
        await script.setFinal(.notServing(hold: nil))
        let callsAtFalse = await script.calls
        for _ in 0 ..< 200 {
            if await script.calls >= callsAtFalse + 5 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let callsHeld = await script.calls
        XCTAssertGreaterThanOrEqual(callsHeld, callsAtFalse + 5, "the watch kept polling")
        XCTAssertNotEqual(try fixture.record().reasonCode, "buyer_serving_readiness_unconfirmed",
                          "no reconnect while a request is in flight")

        await status.finishRequest(startedAt: startedAt, completion: nil, failed: false, requestID: "long-prefill")
        let ended = try await waitForLifecycleReason(fixture, "buyer_serving_readiness_unconfirmed")
        XCTAssertEqual(ended.state, .locallyReadyConnecting)
        await client.cleanupConnectionForTest()
    }

    func testCoordinatorHeldSessionReconnectsWhenAdmissionHoldEndsUnconfirmed() async throws {
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // The candidate went terminal (revoked) or another readiness gate now
        // applies: the hold disappears from an authoritative false, so the
        // held session is torn down for the ordinary reconnect path instead
        // of being promoted or held forever.
        let script = ReadinessScript([.notServing(hold: .modelAdmissionPending)], then: .notServing(hold: nil))
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        XCTAssertEqual(try fixture.record().reasonCode, CoordinatorClient.admissionPendingLifecycleReasonCode)

        let ended = try await waitForLifecycleReason(fixture, "buyer_serving_readiness_unconfirmed")
        XCTAssertEqual(ended.state, .locallyReadyConnecting)
        XCTAssertEqual(ended.reasonCode, "buyer_serving_readiness_unconfirmed")
        await client.cleanupConnectionForTest()
    }

    func testCoordinatorSessionHoldSurvivesLifecycleRaceFromValidatingCatalog() async throws {
        // Reconnect after a watchdog/KeepAlive restart can still be in
        // validating_catalog. Holding the accepted session is load-bearing
        // (SPEC-047-R003(iv)); the locally_ready_connecting predecessor
        // list includes validating_catalog so the hold is recorded.
        let fixture = try LifecycleFixture(initialState: .validatingCatalog)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript(
            [.notServing(hold: .modelAdmissionPending)],
            then: .confirmed
        )
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        let held = try fixture.record()
        XCTAssertEqual(held.state, .locallyReadyConnecting)
        XCTAssertEqual(held.reasonCode, CoordinatorClient.admissionPendingLifecycleReasonCode)
        await client.cleanupConnectionForTest()
    }

    func testCoordinatorSessionEntersAdmissionHoldAfterConfirmedAccept() async throws {
        // The physical journey starts the serve (ordinary catalog readiness)
        // before any offer. The hold must still engage when a later poll
        // names model_admission_pending, or the session is fail-closed and
        // settlement_capable can never bind THIS live session.
        let fixture = try LifecycleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let script = ReadinessScript(
            [.confirmed, .notServing(hold: .modelAdmissionPending)],
            then: .notServing(hold: .modelAdmissionPending)
        )
        let client = try await makeHeldSessionClient(fixture: fixture, script: script)

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])
        XCTAssertEqual(try fixture.record().state, .servingBuyers)

        let held = try await waitForLifecycleReason(fixture, CoordinatorClient.admissionPendingLifecycleReasonCode)
        XCTAssertEqual(held.state, .locallyReadyConnecting)

        await script.setFinal(.confirmed)
        let promoted = try await waitForLifecycleReason(fixture, CoordinatorClient.admissionConfirmedLifecycleReasonCode)
        XCTAssertEqual(promoted.state, .servingBuyers)
        await client.cleanupConnectionForTest()
    }

    func testCoordinatorAutoupdateCommitsAfterAuthoritativeServingCapability() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(targetVersion: CoordinatorClient.binaryVersion)
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let configURL = fixture.home.appendingPathComponent("config.yaml")
        try "provider_id: provider-test\nprovider_token: migration-token\nmodel: model-a\n".write(
            to: configURL,
            atomically: true,
            encoding: .utf8
        )
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": "migration-token"])
        let credentialStatus = ProviderCredentialStatusRuntime(
            ProviderCredentialStatus(
                source: .cliKeychain,
                state: .ready,
                restartSafe: true,
                migrationPending: true
            )
        )
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            coordinatorReadiness: { providerID, assignedID, envelope in
                CoordinatorReadinessClient.Readiness(buyerServing: providerID == "provider-test"
                    && assignedID == "assigned-a"
                    && envelope.releaseID == "release-a"
                    && envelope.policyVersion == "policy-a"
                    && envelope.candidateSHA256 == String(repeating: "a", count: 64)
                    && envelope.signerKeyID == "operator-2026-01"
                    && envelope.rowIdentity == String(repeating: "b", count: 64))
            },
            autoupdateMarkerStore: fixture.store,
            configPath: configURL.path,
            providerToken: "migration-token",
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertFalse(try String(contentsOf: configURL).contains("provider_token:"))
        let committedStatus = await credentialStatus.snapshot()
        XCTAssertFalse(committedStatus.migrationPending)
    }

    func testCoordinatorAutoupdateWithPreservedContinuousBatchingStillRequiresLocalHealthWhenServingConfirmed() async throws {
        let previousStatus = Self.localAutoupdateStatus(
            version: "1.8.99",
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            signedRelease: true,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let setID = try XCTUnwrap(fixture.marker.targetCompatibilitySetID)
        let setDigest = try XCTUnwrap(fixture.marker.targetCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: setID,
            envelopeSHA256: setDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 300
        )
        let configURL = fixture.home.appendingPathComponent("config.yaml")
        try "provider_id: provider-test\nprovider_token: migration-token\nmodel: model-a\n".write(
            to: configURL,
            atomically: true,
            encoding: .utf8
        )
        let sampleCount = LockedBox(0)
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": "migration-token"])
        let credentialStatus = ProviderCredentialStatusRuntime(
            ProviderCredentialStatus(
                source: .cliKeychain,
                state: .ready,
                restartSafe: true,
                migrationPending: true
            )
        )
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            compatibilitySetIDOverride: setID,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            coordinatorReadiness: { _, _, _ in true },
            autoupdateMarkerStore: fixture.store,
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                sampleCount.set(sampleCount.get() + 1)
                return Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: setID,
                    compatibilitySetSHA256: setDigest,
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    continuousBatching: nil
                )
            },
            autoupdateLocalHealthSleep: {},
            configPath: configURL.path,
            providerToken: "migration-token",
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        )
        await AutoUpdateEventStore.shared.clear()

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": setID,
            "recommended_compatibility_set_id": setID,
        ])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertEqual(sampleCount.get(), 2)
        XCTAssertTrue(try String(contentsOf: configURL).contains("provider_token: migration-token"))
        let retainedStatus = await credentialStatus.snapshot()
        XCTAssertTrue(retainedStatus.migrationPending)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.postStart.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "continuous_batching_preservation_status_block_missing")
    }

    func testCoordinatorAutoupdateNonLocalSignedMarkerWithPreservedContinuousBatchingRequiresLocalHealth() async throws {
        let previousStatus = Self.localAutoupdateStatus(
            version: "1.8.99",
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let configURL = fixture.home.appendingPathComponent("config.yaml")
        try "provider_id: provider-test\nprovider_token: migration-token\nmodel: model-a\n".write(
            to: configURL,
            atomically: true,
            encoding: .utf8
        )
        let sampleCount = LockedBox(0)
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": "migration-token"])
        let credentialStatus = ProviderCredentialStatusRuntime(
            ProviderCredentialStatus(
                source: .cliKeychain,
                state: .ready,
                restartSafe: true,
                migrationPending: true
            )
        )
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            coordinatorReadiness: { _, _, _ in true },
            autoupdateMarkerStore: fixture.store,
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                sampleCount.set(sampleCount.get() + 1)
                return Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: fixture.marker.targetCompatibilitySetID ?? "",
                    compatibilitySetSHA256: fixture.marker.targetCompatibilitySetSHA256 ?? "",
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    continuousBatching: nil
                )
            },
            autoupdateLocalHealthSleep: {},
            configPath: configURL.path,
            providerToken: "migration-token",
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        )
        await AutoUpdateEventStore.shared.clear()

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertEqual(sampleCount.get(), 2)
        XCTAssertTrue(try String(contentsOf: configURL).contains("provider_token: migration-token"))
        let retainedStatus = await credentialStatus.snapshot()
        XCTAssertTrue(retainedStatus.migrationPending)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.postStart.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "continuous_batching_preservation_status_block_missing")
    }

    func testSelfUpdateOwnedRollbackRetainsLegacyCredentialUntilParentCommits() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: CoordinatorClient.binaryVersion,
            commitOwner: "self_update"
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let configURL = fixture.home.appendingPathComponent("config.yaml")
        try "provider_id: provider-test\nprovider_token: migration-token\nmodel: model-a\n".write(
            to: configURL,
            atomically: true,
            encoding: .utf8
        )
        let credentialStore = InMemoryProviderCredentialStore(values: ["provider-test": "migration-token"])
        let credentialStatus = ProviderCredentialStatusRuntime(
            ProviderCredentialStatus(
                source: .cliKeychain,
                state: .ready,
                restartSafe: true,
                migrationPending: true
            )
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            coordinatorReadiness: { _, _, _ in
                XCTFail("self-update child must not claim its parent-owned rollback")
                return true
            },
            autoupdateMarkerStore: fixture.store,
            configPath: configURL.path,
            providerToken: "migration-token",
            providerCredentialStore: credentialStore,
            credentialStatusRuntime: credentialStatus
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
        ])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertTrue(try String(contentsOf: configURL).contains("provider_token: migration-token"))
        let retainedStatus = await credentialStatus.snapshot()
        XCTAssertTrue(retainedStatus.migrationPending)
    }

    func testRestoredPreviousSetCleanupWaitsForExactAdmissionAndBuyerServing() async throws {
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: "9.9.9",
            transactionState: .awaitingPreviousReadiness
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let previousID = try XCTUnwrap(fixture.marker.previousCompatibilitySetID)
        let previousDigest = try XCTUnwrap(fixture.marker.previousCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: previousID,
            envelopeSHA256: previousDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 300
        )
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(
            status: status,
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            compatibilitySetIDOverride: previousID,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            coordinatorReadiness: { _, _, _ in true },
            autoupdateMarkerStore: fixture.store
        )

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": previousID,
            "recommended_compatibility_set_id": previousID,
        ])

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.marker.releaseBackupPath ?? ""))
    }

    func testRestoredPreviousSetCleanupRequiresStableContinuousBatchingProof() async throws {
        let previousSnapshotStatus = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousSnapshotStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: "9.9.9",
            transactionState: .awaitingPreviousReadiness,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let previousID = try XCTUnwrap(fixture.marker.previousCompatibilitySetID)
        let previousDigest = try XCTUnwrap(fixture.marker.previousCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: previousID,
            envelopeSHA256: previousDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 300
        )
        let sampleCount = LockedBox(0)
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            compatibilitySetIDOverride: previousID,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            coordinatorReadiness: { _, _, _ in true },
            autoupdateMarkerStore: fixture.store,
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                let sample = sampleCount.get()
                sampleCount.set(sample + 1)
                return Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: previousID,
                    compatibilitySetSHA256: previousDigest,
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    continuousBatching: Self.protectedContinuousBatchingStatus(active: sample == 0)
                )
            },
            autoupdateLocalHealthSleep: {}
        )
        await AutoUpdateEventStore.shared.clear()

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": previousID,
            "recommended_compatibility_set_id": previousID,
        ])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertEqual(sampleCount.get(), 2)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.rollback.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "continuous_batching_preservation_inactive")
    }

    func testRestoredPreviousSetCleanupAcceptsStableContinuousBatchingProof() async throws {
        let previousSnapshotStatus = Self.localAutoupdateStatus(
            version: CoordinatorClient.binaryVersion,
            compatibilitySetID: "previous-set",
            compatibilitySetSHA256: String(repeating: "8", count: 64),
            instanceID: RouterHandler.serviceInstanceID,
            processID: getpid(),
            continuousBatching: Self.protectedContinuousBatchingStatus()
        )
        let previousContinuousBatching = try XCTUnwrap(
            AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: previousSnapshotStatus)
        )
        let fixture = try Self.makeAutoupdateRecoveryFixture(
            targetVersion: "9.9.9",
            transactionState: .awaitingPreviousReadiness,
            previousContinuousBatching: previousContinuousBatching
        )
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let previousID = try XCTUnwrap(fixture.marker.previousCompatibilitySetID)
        let previousDigest = try XCTUnwrap(fixture.marker.previousCompatibilitySetSHA256)
        let manifest = CompatibilitySetManifest(
            compatibilitySetID: previousID,
            envelopeSHA256: previousDigest,
            version: CoordinatorClient.binaryVersion,
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            maintenanceLeaseSeconds: 600,
            readinessTimeoutSeconds: 300
        )
        let sampleCount = LockedBox(0)
        let client = try await makeClient(
            status: ProviderStatus(
                modelID: "model-a",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
            ),
            recorder: CoordinatorFrameRecorder(),
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            compatibilitySetIDOverride: previousID,
            installedCompatibilityManifest: { _, version in
                version == CoordinatorClient.binaryVersion ? manifest : nil
            },
            coordinatorReadiness: { _, _, _ in true },
            autoupdateMarkerStore: fixture.store,
            autoupdateLocalHealthRequiredConsecutiveSamples: 2,
            autoupdateLocalStatusProbe: {
                sampleCount.set(sampleCount.get() + 1)
                return Self.localAutoupdateStatus(
                    version: CoordinatorClient.binaryVersion,
                    compatibilitySetID: previousID,
                    compatibilitySetSHA256: previousDigest,
                    instanceID: RouterHandler.serviceInstanceID,
                    processID: getpid(),
                    continuousBatching: Self.protectedContinuousBatchingStatus(
                        releaseID: "published-restored-previous"
                    )
                )
            },
            autoupdateLocalHealthSleep: {}
        )
        await AutoUpdateEventStore.shared.clear()

        try await client.handleCoordinatorPayloadForTest([
            "type": "hello_ack",
            "assigned_id": "assigned-a",
            "heartbeat_interval_s": 30,
            "catalog_compatible": true,
            "compatibility_policy": "configured",
            "accepted_compatibility_set_id": previousID,
            "recommended_compatibility_set_id": previousID,
        ])

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backup.path))
        XCTAssertEqual(sampleCount.get(), 2)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.rollback.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "previous_compatibility_set_admitted_and_buyer_serving")
    }

    func testCatalogWarmSwapNeverPublishesNewModelUnderBootRowIdentity() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-a", modelHash: "old-hash", warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "old-hash"
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            connectAndRunOverride: { XCTFail("catalog-invalidated client must not reconnect") },
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64)
        )
        let swap = try await runtime.beginSwap(targetModelID: "model-b")
        try await swap.value

        let hello = await client.helloMessage()
        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        XCTAssertEqual(hello["model_id"] as? String, "model-b")
        XCTAssertNil(hello["catalog_row_identity"])
        XCTAssertNil(auth["catalog_row_identity"])
        do {
            try await client.sendHeartbeatForTest()
            XCTFail("catalog-invalidated warm swap must not send a heartbeat")
        } catch {}
        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("catalog-invalidated warm swap must not reconnect")
        } catch {}
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty)
    }

    func testCatalogWarmSwapInvalidatesSameModelIDWhenArtifactHashChanges() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(modelID: "model-a", modelHash: "old-hash", warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "old-hash"
        )
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            connectAndRunOverride: { XCTFail("artifact-invalidated client must not reconnect") },
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "canonical-old-hash",
            catalogArtifactIdentity: { _ in "canonical-new-hash" }
        )
        let swap = try await runtime.beginSwap(targetModelID: "model-a")
        try await swap.value

        let hello = await client.helloMessage()
        XCTAssertNil(hello["catalog_row_identity"])
        do {
            try await client.sendHeartbeatForTest()
            XCTFail("same-ID different-hash warm swap must fail closed")
        } catch {}
        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("same-ID different-hash warm swap must not reconnect")
        } catch {}
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty)
    }

    func testCatalogWarmSwapBootTrustDoesNotCompareWeightManifestToCanonicalArtifactHash() async throws {
        let recorder = CoordinatorFrameRecorder()
        let runtime = makeRuntime(
            modelID: "model-a",
            modelHash: "runtime-safetensors-json-hash",
            warmSwapEnabled: true
        ) { target in
            (target, "runtime-safetensors-json-hash")
        }
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: "runtime-safetensors-json-hash"
        )
        let connected = LockedBox(false)
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            enableWarmSwap: true,
            modelRuntime: runtime,
            connectAndRunOverride: { connected.set(true) },
            catalogReleaseID: "release-a",
            catalogPolicyVersion: "policy-a",
            catalogCandidateSHA256: String(repeating: "a", count: 64),
            catalogSignerKeyID: "operator-2026-01",
            catalogRowIdentity: String(repeating: "b", count: 64),
            catalogModelSHA256: "canonical-all-files-hash",
            catalogArtifactIdentity: { _ in
                XCTFail("generation-zero boot trust must use completed startup preflight")
                return nil
            }
        )

        try await client.connectAndRunOnceForTest()

        XCTAssertTrue(connected.get())
    }

    func testAuthInitialDefaultsToSingleEntryCatalog() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-id-from-snapshot"
        config.supportedModels = nil
        config.publishesSupportedModels = false
        let status = ProviderStatus(
            modelID: "model-id-from-snapshot",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sleepAssertionFactory: { nil }
        ))

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        let json = Self.jsonString(auth)

        XCTAssertTrue(json.contains("\"supported_models\":[\"model-id-from-snapshot\"]"), json)
        XCTAssertFalse(json.contains("\"publishes_supported_models\""), json)
    }

    func testAuthInitialEmitsExplicitCatalogWhenSet() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "A"
        config.supportedModels = ["A", "B"]
        config.publishesSupportedModels = true
        let status = ProviderStatus(
            modelID: "A",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sleepAssertionFactory: { nil }
        ))

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        let json = Self.jsonString(auth)

        XCTAssertTrue(json.contains("\"supported_models\":[\"A\",\"B\"]"), json)
        XCTAssertTrue(json.contains("\"publishes_supported_models\":true"), json)
    }

    func testAuthInitialOmitsPublishesWhenFalse() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "A"
        config.supportedModels = ["A", "B"]
        config.publishesSupportedModels = false
        let status = ProviderStatus(
            modelID: "A",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sleepAssertionFactory: { nil }
        ))

        let auth = await client.authInitialMessage(attempt: Tier2AuthAttempt())
        let json = Self.jsonString(auth)

        XCTAssertTrue(json.contains("\"supported_models\":[\"A\",\"B\"]"), json)
        XCTAssertFalse(json.contains("\"publishes_supported_models\""), json)
    }

    func testHelloMessageUnchangedByPhase1A() async throws {
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "A"
        config.supportedModels = ["A", "B"]
        config.publishesSupportedModels = true
        let status = ProviderStatus(
            modelID: "A",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            sleepAssertionFactory: { nil }
        ))

        let hello = await client.helloMessage()
        let json = Self.jsonString(hello)

        XCTAssertFalse(json.contains("\"supported_models\""), json)
        XCTAssertFalse(json.contains("\"publishes_supported_models\""), json)
    }

    func testWsTunneledV2ChallengeFailureFailsClosed() async throws {
        let firstSocket = FakeProviderWebSocketTask(receiveResults: [
            .failure(CoordinatorAuthError.invalidMessage("unrecognized auth message")),
        ])
        let factory = FakeProviderWebSocketFactory(sockets: [firstSocket])
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "provider-test"
        config.model = "model-a"
        config.wsTunneledMode = true
        let runtime = try await ModelRuntime(modelID: nil)
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            webSocketFactory: { factory.makeSocket(for: $0) }
        ))

        do {
            try await client.connectAndRunOnceForTest()
            XCTFail("connectAndRunOnceForTest should fail closed on v2 challenge failure")
        } catch let CoordinatorAuthError.invalidMessage(message) {
            XCTAssertEqual(message, "unrecognized auth message")
        }

        let firstFrames = firstSocket.sentFrames()
        XCTAssertEqual(firstFrames.count, 1)
        XCTAssertEqual(firstFrames[0]["type"] as? String, "auth_request")
        XCTAssertEqual(firstFrames[0]["version"] as? Int, 2)
        XCTAssertEqual(firstFrames[0]["stage"] as? String, "initial")

        await client.stop()
    }

    func testAuthInitialReceiptKeyOverrideWinsDuringRotation() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let recorder = CoordinatorFrameRecorder()
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            providerReceiptPublicKey: "old-receipt-public-key"
        )

        let message = await client.authInitialMessage(
            attempt: Tier2AuthAttempt(),
            providerReceiptPublicKeyOverride: "new-receipt-public-key"
        )

        XCTAssertEqual(message["provider_receipt_public_key"] as? String, "new-receipt-public-key")
    }

    func testAuthProofUsesNullAttestationWhenGeneratorIsUnsupported() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder)
        let attempt = Tier2AuthAttempt()

        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-test",
            "attestation_challenge": Data(repeating: 0x11, count: 32).base64URLUnpadded(),
        ], attempt: attempt)

        XCTAssertEqual(proof["type"] as? String, "auth_request")
        XCTAssertEqual(proof["version"] as? Int, 2)
        XCTAssertEqual(proof["stage"] as? String, "proof")
        XCTAssertEqual(proof["auth_attempt_id"] as? String, "auth-test")
        XCTAssertEqual(proof["provider_id"] as? String, "provider-test")
        XCTAssertTrue(proof["attestation_token"] is NSNull)
    }

    func testAuthProofIncludesGeneratedAttestationToken() async throws {
        let recorder = CoordinatorFrameRecorder()
        let modelHash = String(repeating: "c", count: 64)
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: modelHash
        )
        let expectedToken: [String: Any] = [
            "format": ManagedDeviceAttestationGenerator.format,
            "token": Data("device-token".utf8).base64URLUnpadded(),
        ]
        let client = try await makeClient(
            status: status,
            recorder: recorder,
            attestationGenerator: StaticAttestationGenerator(token: expectedToken)
        )
        let attempt = Tier2AuthAttempt()

        let proof = try await client.authProofMessage(challenge: [
            "type": "auth_challenge",
            "version": 2,
            "auth_attempt_id": "auth-test",
            "attestation_challenge": Data(repeating: 0x22, count: 32).base64URLUnpadded(),
        ], attempt: attempt)

        let token = try XCTUnwrap(proof["attestation_token"] as? [String: Any])
        XCTAssertEqual(token["format"] as? String, ManagedDeviceAttestationGenerator.format)
        XCTAssertEqual(token["token"] as? String, Data("device-token".utf8).base64URLUnpadded())
    }

    func testManagedDeviceAttestationEnvelopeBindsChallengeAndProviderKey() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: String(repeating: "d", count: 64)
        )
        let snapshot = await status.snapshot()
        let issuedAt = Date(timeIntervalSince1970: 1_716_768_000)
        let challenge = Data(repeating: 0x33, count: 32).base64URLUnpadded()

        let token = ManagedDeviceAttestationGenerator.tokenEnvelope(
            tokenData: Data("device-token".utf8),
            challengeBase64URL: challenge,
            providerID: "provider-test",
            binaryVersion: CoordinatorClient.binaryVersion,
            snapshot: snapshot,
            providerECDHPublicKey: "provider-public-key",
            issuedAt: issuedAt
        )

        XCTAssertEqual(token["format"] as? String, ManagedDeviceAttestationGenerator.format)
        XCTAssertEqual(token["token"] as? String, Data("device-token".utf8).base64URLUnpadded())
        XCTAssertEqual(token["challenge"] as? String, challenge)
        XCTAssertEqual(token["issued_at"] as? String, "2024-05-27T00:00:00Z")
        XCTAssertEqual(token["expires_at"] as? String, "2024-05-27T00:10:00Z")
        XCTAssertEqual(token["provider_id"] as? String, "provider-test")
        XCTAssertEqual(token["binary_version"] as? String, CoordinatorClient.binaryVersion)
        let claimed = try XCTUnwrap(token["claimed"] as? [String: Any])
        XCTAssertEqual(claimed["ram_gb"] as? Int, snapshot.capacity.ramGB)
        XCTAssertEqual(claimed["model_id"] as? String, "model-a")
        XCTAssertEqual(claimed["model_hash"] as? String, String(repeating: "d", count: 64))
        let binding = try XCTUnwrap(token["key_binding"] as? [String: Any])
        XCTAssertEqual(binding["provider_ecdh_public_key"] as? String, "provider-public-key")
    }

    func testManagedDeviceAttestationGeneratorUsesConfiguredArtifact() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1),
            modelHash: String(repeating: "e", count: 64)
        )
        let snapshot = await status.snapshot()
        let challenge = Data(repeating: 0x44, count: 32).base64URLUnpadded()
        let artifactToken = Data("mda-token".utf8).base64URLUnpadded()
        let leafDER = Self.minimalDERSequenceBase64URL()
        let rootDER = Self.minimalDERSequencePEM(block: "CERTIFICATE")
        let csrDER = Self.minimalDERSequencePEM(block: "CERTIFICATE REQUEST")
        let artifact = Self.jsonData([
            "format": ManagedDeviceAttestationGenerator.format,
            "token": artifactToken,
            "certificate_chain": [leafDER, rootDER],
            "certificate_signing_request": csrDER,
        ])
        let generator = ManagedDeviceAttestationGenerator(
            artifactPath: "/tmp/mda-artifact.json",
            environment: [:],
            readFile: { path in
                guard path == "/tmp/mda-artifact.json" else {
                    throw NSError(domain: "ManagedDeviceAttestationGeneratorTest", code: 1)
                }
                return artifact
            },
            now: { Date(timeIntervalSince1970: 1_716_768_000) }
        )

        guard let token = await generator.makeAttestationToken(
            challengeBase64URL: challenge,
            authAttemptID: "auth-test",
            providerID: "provider-test",
            binaryVersion: CoordinatorClient.binaryVersion,
            snapshot: snapshot,
            providerECDHPublicKey: "provider-public-key"
        ) else {
            XCTFail("expected configured MDA artifact to produce an attestation token")
            return
        }

        XCTAssertEqual(token["format"] as? String, ManagedDeviceAttestationGenerator.format)
        XCTAssertEqual(token["token"] as? String, artifactToken)
        XCTAssertEqual(token["challenge"] as? String, challenge)
        XCTAssertEqual(token["issued_at"] as? String, "2024-05-27T00:00:00Z")
        XCTAssertEqual(token["expires_at"] as? String, "2024-05-27T00:10:00Z")
        XCTAssertEqual(token["certificate_chain"] as? [String], [leafDER, rootDER])
        XCTAssertEqual(token["certificate_signing_request"] as? String, csrDER)
        let claimed = try XCTUnwrap(token["claimed"] as? [String: Any])
        XCTAssertEqual(claimed["model_hash"] as? String, String(repeating: "e", count: 64))
        let binding = try XCTUnwrap(token["key_binding"] as? [String: Any])
        XCTAssertEqual(binding["provider_ecdh_public_key"] as? String, "provider-public-key")
    }

    func testManagedDeviceAttestationGeneratorFallsBackWhenArtifactIsMissingCSR() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let snapshot = await status.snapshot()
        let artifact = Self.jsonData([
            "certificate_chain": ["leaf-der"],
        ])
        let generator = ManagedDeviceAttestationGenerator(
            artifactPath: "/tmp/mda-artifact.json",
            environment: [:],
            readFile: { _ in artifact },
            now: { Date(timeIntervalSince1970: 1_716_768_000) }
        )

        let token = await generator.makeAttestationToken(
            challengeBase64URL: Data(repeating: 0x55, count: 32).base64URLUnpadded(),
            authAttemptID: "auth-test",
            providerID: "provider-test",
            binaryVersion: CoordinatorClient.binaryVersion,
            snapshot: snapshot,
            providerECDHPublicKey: "provider-public-key"
        )

        XCTAssertNil(token)
    }

    func testManagedDeviceAttestationGeneratorFallsBackWhenArtifactEvidenceIsNotDER() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let snapshot = await status.snapshot()
        let artifact = Self.jsonData([
            "certificate_chain": [Data("not-a-der-sequence".utf8).base64URLUnpadded()],
            "certificate_signing_request": Self.minimalDERSequenceBase64URL(),
        ])
        let generator = ManagedDeviceAttestationGenerator(
            artifactPath: "/tmp/mda-artifact.json",
            environment: [:],
            readFile: { _ in artifact },
            now: { Date(timeIntervalSince1970: 1_716_768_000) }
        )

        let token = await generator.makeAttestationToken(
            challengeBase64URL: Data(repeating: 0x66, count: 32).base64URLUnpadded(),
            authAttemptID: "auth-test",
            providerID: "provider-test",
            binaryVersion: CoordinatorClient.binaryVersion,
            snapshot: snapshot,
            providerECDHPublicKey: "provider-public-key"
        )

        XCTAssertNil(token)
    }

    func testConfigLoaderReadsTier2MDAArtifactPathFromYAMLAndEnvironment() throws {
        let yamlConfig = """
        tier2_mda_artifact_path: /var/lib/macprovider/mda.json
        """
        let fromYAML = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yamlConfig }
        )
        XCTAssertEqual(fromYAML.tier2MDAArtifactPath, "/var/lib/macprovider/mda.json")

        let fromEnvironment = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: ["MACPROVIDER_TIER2_MDA_ARTIFACT_PATH": "/tmp/env-mda.json"],
            fileExists: { _ in true },
            readFile: { _ in yamlConfig }
        )
        XCTAssertEqual(fromEnvironment.tier2MDAArtifactPath, "/tmp/env-mda.json")
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonData(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    private static func makeTemporaryDirectory(prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(prefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeRelayBlindSecureTemporaryDirectory(prefix: String) throws -> URL {
        var root = NSTemporaryDirectory()
        if root.hasPrefix("/var/") {
            root = "/private" + root
        } else if root == "/var" {
            root = "/private/var"
        }
        root = root.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let dir = URL(fileURLWithPath: "/" + root, isDirectory: true)
            .appendingPathComponent("\(prefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    private static func makeAutoupdateRecoveryFixture(
        targetVersion: String,
        commitOwner: String? = nil,
        transactionState: CompatibilitySetTransactionState? = nil,
        signedRelease: Bool = false,
        previousContinuousBatching: AutoUpdateContinuousBatchingPreservationSnapshot? = nil
    ) throws -> (home: URL, store: AutoUpdateMarkerStore, marker: AutoUpdatePendingMarker, binary: URL, backup: URL) {
        let home = try makeTemporaryDirectory(prefix: "coordinator-autoupdate-")
        let store = AutoUpdateMarkerStore(homeDirectory: home)
        try store.ensureTrustedRoot()
        try Data().write(to: store.lockURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: store.lockURL.path
        )
        let binaryDir = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let updateID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        let backup = binaryDir.appendingPathComponent(".macprovider-cli.rollback-\(updateID)")
        try Data("new".utf8).write(to: binary)
        try Data("old".utf8).write(to: backup)
        let releaseBackup = store.releaseRollbackBackupPath(binaryURL: binary, updateID: updateID)
        if transactionState != nil {
            try FileManager.default.createDirectory(
                at: releaseBackup,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let previousID = "Augustas11/macprovider:v\(CoordinatorClient.binaryVersion)@0123456789abcdef0123456789abcdef01234567"
        let targetCompatibilitySetID = signedRelease
            ? "Augustas11/macprovider:v\(targetVersion)@fedcba9876543210fedcba9876543210fedcba98"
            : "Augustas11/macprovider:v9.9.9@fedcba9876543210fedcba9876543210fedcba98"
        let marker = AutoUpdatePendingMarker(
            updateID: updateID,
            targetVersion: targetVersion,
            targetPath: binary.path,
            backupPath: backup.path,
            size: 3,
            mode: 0o755,
            sha256: AutoUpdateEvent.sha256Hex("old"),
            markerDeadline: ISO8601DateFormatter.coordinatorAutoupdateTest.string(from: Date().addingTimeInterval(300)),
            releaseBackupPath: transactionState == nil ? nil : releaseBackup.path,
            releaseBackupSHA256: transactionState == nil ? nil : AutoUpdateEvent.sha256Hex(""),
            commitOwner: commitOwner,
            targetCompatibilitySetID: transactionState == nil && !signedRelease
                ? nil
                : targetCompatibilitySetID,
            targetCompatibilitySetSHA256: transactionState == nil && !signedRelease
                ? nil
                : String(repeating: "9", count: 64),
            previousVersion: transactionState == nil ? nil : CoordinatorClient.binaryVersion,
            previousCompatibilitySetID: transactionState == nil ? nil : previousID,
            previousCompatibilitySetSHA256: transactionState == nil
                ? nil
                : String(repeating: "8", count: 64),
            discoveryHeadSequence: signedRelease ? 12 : nil,
            discoveryHeadSHA256: signedRelease ? String(repeating: "7", count: 64) : nil,
            updateAuthorityMode: signedRelease ? "signed_release" : nil,
            transactionState: transactionState,
            previousContinuousBatching: previousContinuousBatching
        )
        try store.writePending(marker)
        return (home, store, marker, binary, backup)
    }

    private static func expireAutoupdateMarker(at markerURL: URL) throws {
        let data = try Data(contentsOf: markerURL)
        guard var marker = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        marker["marker_deadline"] = "2000-01-01T00:00:00Z"
        let expired = try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
        try expired.write(to: markerURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: markerURL.path
        )
    }

    private static func minimalDERSequenceBase64URL() -> String {
        Data([0x30, 0x03, 0x02, 0x01, 0x05]).base64URLUnpadded()
    }

    private static func minimalDERSequencePEM(block: String) -> String {
        """
        -----BEGIN \(block)-----
        \(Data([0x30, 0x03, 0x02, 0x01, 0x05]).base64EncodedString())
        -----END \(block)-----
        """
    }

    private struct PreparedInBandAEADRekey {
        let client: CoordinatorClient
        let coordinatorSession: Tier2ProviderSession
        let rekeyID: String
        let newKID: String
        let proof: [String: Any]
    }

    private func prepareInBandAEADRekey(
        recorder: CoordinatorFrameRecorder,
        sendOverride: CoordinatorClient.SendOverride? = nil
    ) async throws -> PreparedInBandAEADRekey {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let client = try await makeClient(status: status, recorder: recorder, sendOverride: sendOverride)
        let oldSession = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-v2",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "old-kid",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data(repeating: 0x33, count: 4),
            p2cNonceBase: Data(repeating: 0x44, count: 4)
        )
        try await client.acceptAuthResponseForTest([
            "type": "auth_response", "version": 2, "status": "accepted",
            "assigned_id": "assigned-v2", "heartbeat_interval_s": 30,
            "tier2_session": ["encrypted_leg": [
                "enabled": true,
                "alg": Tier2ProviderSession.aeadSuite,
                "kid": "old-kid",
                "in_band_aead_rekey_v1": true,
            ]],
        ], session: oldSession)

        let rekeyID = "rekey-adversarial"
        let coordinatorPrivate = Curve25519.KeyAgreement.PrivateKey()
        let coordinatorPublic = coordinatorPrivate.publicKey.rawRepresentation.base64URLUnpadded()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiresAt = formatter.string(from: Date().addingTimeInterval(30))
        try await client.handleCoordinatorPayloadForTest([
            "type": "aead_rekey_request", "version": 1, "rekey_id": rekeyID,
            "assigned_id": "assigned-v2", "reason": "age_threshold", "old_kid": "old-kid",
            "coordinator_ecdh_public_key": coordinatorPublic,
            "selected_aead": Tier2ProviderSession.aeadSuite,
            "expires_at": expiresAt,
        ])
        let frames = await recorder.frames
        let response = try XCTUnwrap(frames.last { $0["type"] as? String == "aead_rekey_response" })
        let providerPublic = try XCTUnwrap(response["provider_ecdh_public_key"] as? String)
        let newKID = try XCTUnwrap(response["new_kid"] as? String)
        let coordinatorSession = try Tier2ProviderSession.coordinatorSessionForRekeyTest(
            coordinatorPrivateKey: coordinatorPrivate,
            providerID: "provider-test",
            assignedID: "assigned-v2",
            providerPublicKeyBase64URL: providerPublic,
            selectedAEAD: Tier2ProviderSession.aeadSuite
        )
        return PreparedInBandAEADRekey(
            client: client,
            coordinatorSession: coordinatorSession,
            rekeyID: rekeyID,
            newKID: newKID,
            proof: [
                "type": "aead_rekey_proof",
                "version": 1,
                "rekey_id": rekeyID,
                "provider_id": "provider-test",
                "assigned_id": "assigned-v2",
                "old_kid": "old-kid",
                "new_kid": newKID,
                "provider_ecdh_public_key": providerPublic,
                "coordinator_ecdh_public_key": coordinatorPublic,
                "selected_aead": Tier2ProviderSession.aeadSuite,
                "expires_at": expiresAt,
            ]
        )
    }

    /// SPEC-001-R011: local requests never reach heartbeat counters or the
    /// buyer slot count, even while one is running.
    func testHeartbeatExcludesLocalRequests() async throws {
        let recorder = CoordinatorFrameRecorder()
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 2),
            modelHash: String(repeating: "a", count: 64)
        )
        let client = try await makeClient(status: status, recorder: recorder)

        let finished = LocalPreemptionLease()
        guard case .admitted = await status.beginLocalRequest(finished) else { return XCTFail("local not admitted") }
        await status.finishLocalRequest(
            finished,
            completion: CompletionResult(content: "x", finishReason: "stop", promptTokens: 5, completionTokens: 9, settlementDisposition: .eligibleOwner),
            failed: false
        )
        let running = LocalPreemptionLease()
        guard case .admitted = await status.beginLocalRequest(running) else { return XCTFail("local not admitted") }
        let buyerStart = await status.beginRequest()
        await status.finishRequest(
            startedAt: buyerStart,
            completion: CompletionResult(content: "y", finishReason: "stop", promptTokens: 1, completionTokens: 2, settlementDisposition: .eligibleOwner),
            failed: false
        )

        try await client.sendHeartbeatForTest()
        let frames = await recorder.frames
        let heartbeat = try XCTUnwrap(frames.last)
        XCTAssertEqual(heartbeat["type"] as? String, "heartbeat")
        XCTAssertEqual(heartbeat["requests_served_since_last"] as? Int, 1)
        XCTAssertEqual(heartbeat["slots_free"] as? Int, 2)
        XCTAssertEqual(heartbeat["slots_total"] as? Int, 2)
        XCTAssertNil(heartbeat["local_usage"])
    }

    private func makeClient(
        status: ProviderStatus,
        recorder: CoordinatorFrameRecorder,
        drainTimeoutSeconds: Int = 1,
        reconnectGraceNanoseconds: UInt64 = 10 * 1_000_000_000,
        reconnectInitialBackoffNanoseconds: UInt64 = 1_000_000_000,
        receiptKeyRotationTimeoutNanoseconds: UInt64 = 55 * 1_000_000_000,
        enableWarmSwap: Bool = false,
        modelRuntime: ModelRuntime? = nil,
        attestationGenerator: Tier2AttestationTokenGenerating = StaticAttestationGenerator(token: nil),
        pairingController: PairingController? = nil,
        connectAndRunOverride: (@Sendable () async throws -> Void)? = nil,
        providerReceiptPublicKey: String? = nil,
        providerAdmissionPublicKey: String? = nil,
        providerAdmissionNextPublicKey: String? = nil,
        providerAdmissionRecovery: Bool = false,
        commitAdmissionIdentityPublicKey: (@Sendable (Data, Date?) throws -> Void)? = nil,
        sendOverride: CoordinatorClient.SendOverride? = nil,
        watchdogExitPreparation: (@Sendable () -> Void)? = nil,
        watchdogExitHook: (@Sendable (String) -> Void)? = nil,
        publishesSpecDecodeTelemetry: Bool = false,
        modelCatalogModelID: String? = nil,
        poolModelID: String? = nil,
        losslessnessProbeEnabled: Bool = false,
        credentialBootstrap: Bool = false,
        bootstrapReceiptSigningKey: Curve25519.Signing.PrivateKey? = nil,
        bootstrapReferralCode: String? = nil,
        receiptIdentitySigningKey: Curve25519.Signing.PrivateKey? = nil,
        receiptIdentitySigningKeyCandidates: [Curve25519.Signing.PrivateKey] = [],
        catalogReleaseID: String? = nil,
        catalogPolicyVersion: String? = nil,
        catalogCandidateSHA256: String? = nil,
        catalogSignerKeyID: String? = nil,
        catalogRowIdentity: String? = nil,
        runtimeSource: String? = nil,
        compatibilitySetIDOverride: String? = nil,
        installedCompatibilityManifest: CoordinatorClient.InstalledCompatibilityManifest? = nil,
        catalogModelSHA256: String? = nil,
        catalogArtifactIdentity: CoordinatorClient.CatalogArtifactIdentity? = nil,
        nativeMTPTupleDisableHandler: CoordinatorClient.NativeMTPTupleDisableHandler? = nil,
        nativeMTPServedBankDigest: CoordinatorClient.NativeMTPServedBankDigest? = nil,
        nativeMTPTupleRestoreHandler: CoordinatorClient.NativeMTPTupleRestoreHandler? = nil,
        nativeMTPCanaryExecutor: CoordinatorClient.NativeMTPCanaryExecutor? = nil,
        computeScoreExecutor: CoordinatorClient.ComputeScoreExecutor? = nil,
        computeScoreReference: Bool = false,
        catalogEnvelopeRefresher: CoordinatorClient.CatalogEnvelopeRefresher? = nil,
        catalogEnvelopeRefreshMinimumInterval: TimeInterval = 300,
        nativeMTPAdmissionPickup: NativeMTPAdmissionPickup.Hooks? = nil,
        nativeMTPAdmissionRefreshIntervalSeconds: Double = NativeMTPAdmissionPickup.refreshIntervalSeconds,
        coordinatorReadiness: CoordinatorClient.CoordinatorReadiness? = nil,
        coordinatorReadinessAttempts: Int = 1,
        admissionPendingReadinessPollNanoseconds: UInt64 = 15_000_000_000,
        lifecycleStateStore: ProviderLifecycleStateStore? = nil,
        operatorResumeLeaseStore: ProviderLifecycleLeaseStore? = nil,
        lifecycleOperationID: String? = nil,
        useDefaultSendOverride: Bool = true,
        autoupdateMarkerStore: AutoUpdateMarkerStore = AutoUpdateMarkerStore(),
        autoupdateLocalHealthRequiredConsecutiveSamples: Int = SelfUpdate.localHealthRequiredConsecutiveSamples,
        autoupdateLocalStatusProbe: (@Sendable () async -> [String: Any]?)? = nil,
        autoupdateLocalHealthSleep: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        },
        autoupdateReloadHelperFence: @escaping CoordinatorClient.ReloadHelperFence = {},
        configPath: String = "/tmp/macprovider-test.yaml",
        providerToken: String? = nil,
        credentialStore: ProviderCredentialStoreKind = .keychain,
        providerCredentialStore: any ProviderCredentialStoring = KeychainProviderCredentialStore(),
        credentialStatusRuntime: ProviderCredentialStatusRuntime = ProviderCredentialStatusRuntime(.unconfigured),
        admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime = ProviderAdmissionIdentityStatusRuntime(),
        coordinatorURL: String = "wss://127.0.0.1:8444/ws/provider",
        warmModels: (any WarmModelRouting)? = nil,
        supportedModels: [String]? = nil
    ) async throws -> CoordinatorClient {
        let resumeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("coordinator-resume-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: resumeRoot) }
        let isolatedResumeLeaseStore = operatorResumeLeaseStore ?? ProviderLifecycleLeaseStore(
            url: resumeRoot.appendingPathComponent("operator-resume-lease.json")
        )
        var config = AppConfig.defaults(configPath: configPath)
        config.credentialStore = credentialStore
        config.coordinatorURL = coordinatorURL
        config.providerID = "provider-test"
        config.providerToken = providerToken
        config.model = "model-a"
        config.modelCatalogModelID = modelCatalogModelID
        config.poolModelID = poolModelID
        config.drainTimeoutSeconds = drainTimeoutSeconds
        config.enableWarmSwap = enableWarmSwap
        config.publishesSpecDecodeTelemetry = publishesSpecDecodeTelemetry
        config.losslessnessProbeEnabled = losslessnessProbeEnabled
        config.computeScoreReference = computeScoreReference
        config.supportedModels = supportedModels
        let runtime: ModelRuntime
        if let modelRuntime {
            runtime = modelRuntime
        } else {
            runtime = try await ModelRuntime(modelID: nil)
        }
        let defaultSendOverride: CoordinatorClient.SendOverride = { frame in
            await recorder.append(frame)
        }
        let defaultWatchdogHook: @Sendable (String) -> Void = { _ in
            XCTFail("watchdog exit hook fired unexpectedly")
        }
        return try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            warmModels: warmModels,
            providerStatus: status,
            runtimeSource: runtimeSource,
            sendOverride: useDefaultSendOverride ? (sendOverride ?? defaultSendOverride) : sendOverride,
            reconnectGraceNanoseconds: reconnectGraceNanoseconds,
            reconnectInitialBackoffNanoseconds: reconnectInitialBackoffNanoseconds,
            receiptKeyRotationTimeoutNanoseconds: receiptKeyRotationTimeoutNanoseconds,
            attestationGenerator: attestationGenerator,
            sleepAssertionFactory: { nil },
            pairingController: pairingController,
            connectAndRunOverride: connectAndRunOverride,
            providerReceiptPublicKey: providerReceiptPublicKey,
            providerAdmissionPublicKey: providerAdmissionPublicKey,
            providerAdmissionNextPublicKey: providerAdmissionNextPublicKey,
            providerAdmissionRecovery: providerAdmissionRecovery,
            commitAdmissionIdentityPublicKey: commitAdmissionIdentityPublicKey,
            catalogReleaseID: catalogReleaseID,
            catalogPolicyVersion: catalogPolicyVersion,
            catalogCandidateSHA256: catalogCandidateSHA256,
            catalogSignerKeyID: catalogSignerKeyID,
            catalogRowIdentity: catalogRowIdentity,
            compatibilitySetIDOverride: compatibilitySetIDOverride,
            installedCompatibilityManifest: installedCompatibilityManifest ?? { _, _ in nil },
            catalogModelSHA256: catalogModelSHA256,
            catalogArtifactIdentity: catalogArtifactIdentity,
            nativeMTPCanaryExecutor: nativeMTPCanaryExecutor,
            nativeMTPTupleDisableHandler: nativeMTPTupleDisableHandler,
            nativeMTPTupleRestoreHandler: nativeMTPTupleRestoreHandler,
            nativeMTPServedBankDigest: nativeMTPServedBankDigest ?? { nil },
            computeScoreExecutor: computeScoreExecutor,
            catalogEnvelopeRefresher: catalogEnvelopeRefresher,
            catalogEnvelopeRefreshMinimumInterval: catalogEnvelopeRefreshMinimumInterval,
            nativeMTPAdmissionPickup: nativeMTPAdmissionPickup,
            nativeMTPAdmissionRefreshIntervalSeconds: nativeMTPAdmissionRefreshIntervalSeconds,
            coordinatorReadiness: coordinatorReadiness,
            coordinatorReadinessAttempts: coordinatorReadinessAttempts,
            coordinatorReadinessRetryNanoseconds: 0,
            admissionPendingReadinessPollNanoseconds: admissionPendingReadinessPollNanoseconds,
            autoupdateMarkerStore: autoupdateMarkerStore,
            autoupdateLocalHealthRequiredConsecutiveSamples: autoupdateLocalHealthRequiredConsecutiveSamples,
            autoupdateLocalStatusProbe: autoupdateLocalStatusProbe,
            autoupdateLocalHealthSleep: autoupdateLocalHealthSleep,
            autoupdateReloadHelperFence: autoupdateReloadHelperFence,
            credentialBootstrap: credentialBootstrap,
            bootstrapReceiptSigningKey: bootstrapReceiptSigningKey,
            bootstrapReferralCode: bootstrapReferralCode,
            receiptIdentitySigningKey: receiptIdentitySigningKey,
            receiptIdentitySigningKeyCandidates: receiptIdentitySigningKeyCandidates,
            providerCredentialStore: providerCredentialStore,
            credentialStatusRuntime: credentialStatusRuntime,
            admissionIdentityStatusRuntime: admissionIdentityStatusRuntime,
            lifecycleStateStore: lifecycleStateStore ?? ProviderLifecycleStateStore(),
            operatorResumeLeaseStore: isolatedResumeLeaseStore,
            lifecycleOperationID: lifecycleOperationID,
            watchdogExitPreparation: watchdogExitPreparation ?? {},
            watchdogExitHook: watchdogExitHook ?? defaultWatchdogHook
        ))
    }

    private static func localAutoupdateStatus(
        version: String,
        compatibilitySetID: String,
        compatibilitySetSHA256: String,
        instanceID: String,
        processID: pid_t,
        modelLoaded: Bool = true,
        modelID: String = "model-a",
        modelHash: String = String(repeating: "a", count: 64),
        modelHashAlgorithm: String? = ModelArtifactIdentity.snapshotManifestV1,
        continuousBatching: [String: Any]? = nil
    ) -> [String: Any] {
        var status: [String: Any] = [
            "binary_version": version,
            "compatibility_set_id": compatibilitySetID,
            "compatibility_set_sha256": compatibilitySetSHA256,
            "model": modelID,
            "model_hash": modelHash,
            "model_loaded": modelLoaded,
            "status": "ready",
            "service_instance": [
                "instance_id": instanceID,
                "pid": Int(processID),
            ],
        ]
        if let modelHashAlgorithm {
            status["model_hash_algorithm"] = modelHashAlgorithm
        }
        if let continuousBatching {
            status["continuous_batching"] = continuousBatching
        }
        return status
    }

    private static func protectedContinuousBatchingStatus(
        releaseID: String = "published-release",
        tupleSHA256: String = String(repeating: "b", count: 64),
        active: Bool = true,
        pagedKVDecision: String = "attached",
        loadStatus: String = ContinuousBatchingPolicyLoadStatus.liveVerified.rawValue,
        authorized: Bool = true,
        localProofResult: String = "passed",
        decisionReason: String = "authorized"
    ) -> [String: Any] {
        [
            "active": active,
            "mode": "canary",
            "cache_class": "mixed",
            "paged_kv_decision": pagedKVDecision,
            "policy": [
                "load_status": loadStatus,
                "authorized": authorized,
                "local_proof_result": localProofResult,
                "tuple_sha256": tupleSHA256,
                "decision_reason": decisionReason,
                "emergency_off_override": false,
                "release_id": releaseID,
            ],
        ]
    }

    private func makeRuntime(
        modelID: String?,
        modelHash: String? = nil,
        warmSwapEnabled: Bool,
        loader: @escaping @Sendable (String) async throws -> (String, String?) = { target in (target, nil) }
    ) -> ModelRuntime {
        ModelRuntime(
            modelID: modelID,
            modelHash: modelHash,
            warmSwapEnabled: warmSwapEnabled,
            loader: { _ in throw CoordinatorClientTestError.unexpectedContainerLoader },
            testLoader: loader
        )
    }

    private static func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ predicate: () async -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await predicate() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }

    // Regression: the system sleep assertion must be held for the whole serving
    // lifetime — acquired once, surviving per-connection cleanup (disconnect),
    // and released only on stop(). Previously it was torn down in
    // cleanupConnection() on every disconnect, letting a battery/8GB Mac sleep
    // during reconnect backoff and flap online only ~1 min every ~30 min.
    func testSleepAssertionSurvivesDisconnectAndReleasesOnStop() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "mp-0123456789abcdef0123456789abcdef"
        config.model = "model-a"

        let spy = SpySleepAssertionFactory()
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            sleepAssertionFactory: { spy.make() }
        ))

        // Serving intent acquires once (as the reconnect loop / session-accept does).
        await client.setSleepAssertionDesiredForTest(true)
        var held = await client.sleepAssertionIsHeldForTest()
        XCTAssertTrue(held)
        XCTAssertEqual(spy.startCount, 1)

        // Idempotent: a re-accept after reconnect must not churn the child.
        await client.setSleepAssertionDesiredForTest(true)
        XCTAssertEqual(spy.startCount, 1)
        XCTAssertEqual(spy.assertion.stopCount, 0)

        // A disconnect (cleanupConnection) must NOT release the assertion —
        // the reconnect backoff must keep the Mac awake.
        await client.cleanupConnectionForTest()
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertTrue(held, "sleep assertion must survive a disconnect")
        XCTAssertEqual(spy.assertion.stopCount, 0, "disconnect must not stop caffeinate")

        // Terminal shutdown releases it exactly once.
        await client.stop()
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertFalse(held)
        XCTAssertEqual(spy.assertion.stopCount, 1)
    }

    // Serving intent is the boundary, not "connected": clearing intent (operator
    // pause / terminal exit) releases the assertion so a paused provider may
    // sleep, and re-declaring it (resume) re-arms keep-awake. This pins the
    // audit fix for the operator-pause over-hold.
    func testSleepAssertionFollowsServingIntent() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "mp-0123456789abcdef0123456789abcdef"
        config.model = "model-a"

        let spy = SpySleepAssertionFactory()
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            sleepAssertionFactory: { spy.make() }
        ))

        // Serving → held.
        await client.setSleepAssertionDesiredForTest(true)
        var held = await client.sleepAssertionIsHeldForTest()
        XCTAssertTrue(held)
        XCTAssertEqual(spy.startCount, 1)

        // Pause / terminal exit clears intent → released (paused Mac may sleep).
        await client.setSleepAssertionDesiredForTest(false)
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertFalse(held, "cleared serving intent must let the Mac sleep")
        XCTAssertEqual(spy.assertion.stopCount, 1)

        // Resume re-declares intent → re-armed.
        await client.setSleepAssertionDesiredForTest(true)
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertTrue(held)
        XCTAssertEqual(spy.startCount, 2)

        await client.stop()
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertFalse(held)
        XCTAssertEqual(spy.assertion.stopCount, 2)
    }

    // stop() is a terminal latch: after shutdown, a late/reentrant arm request
    // (a suspended rotation/session-accept/resume resuming after stop) must NOT
    // re-hold the assertion — the Mac must be allowed to sleep once the provider
    // has permanently stopped serving. Pins the audit fix for the stop()
    // reentrancy race and the resume-after-terminal-exit over-hold.
    func testSleepAssertionRefusesReArmAfterStop() async throws {
        let status = ProviderStatus(
            modelID: "model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let runtime = try await ModelRuntime(modelID: nil)
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.coordinatorURL = "wss://127.0.0.1:8444/ws/provider"
        config.providerID = "mp-0123456789abcdef0123456789abcdef"
        config.model = "model-a"

        let spy = SpySleepAssertionFactory()
        let client = try XCTUnwrap(CoordinatorClient(
            config: config,
            modelRuntime: runtime,
            providerStatus: status,
            attestationGenerator: StaticAttestationGenerator(token: nil),
            sleepAssertionFactory: { spy.make() }
        ))

        await client.setSleepAssertionDesiredForTest(true)
        var held = await client.sleepAssertionIsHeldForTest()
        XCTAssertTrue(held)

        await client.stop()
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertFalse(held)
        XCTAssertEqual(spy.assertion.stopCount, 1)

        // A reentrant arm after stop must be refused (canServe == false).
        await client.setSleepAssertionDesiredForTest(true)
        held = await client.sleepAssertionIsHeldForTest()
        XCTAssertFalse(held, "stop() must latch: no re-arm after shutdown")
        XCTAssertEqual(spy.startCount, 1, "no new caffeinate child after stop")
        XCTAssertEqual(spy.assertion.stopCount, 1)
    }
}

private final class CoordinatorMutableThermalProvider: ThermalStateProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var state: ProcessInfo.ThermalState

    init(initial: ProcessInfo.ThermalState) {
        self.state = initial
    }

    func currentThermalState() -> ProcessInfo.ThermalState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }
}

private enum CoordinatorClientTestError: Error {
    case unexpectedContainerLoader
    case sendStateUpdateFailed
    case missingProviderECDHPublicKey
    case closedByCoordinator
}

// Spy sleep assertion + factory: count start()/stop() so a test can prove the
// assertion is held for the serving lifetime rather than churned per session.
private final class SpySleepAssertion: ProviderSleepAssertion, @unchecked Sendable {
    private let lock = NSLock()
    private var _stopCount = 0
    var stopCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _stopCount
    }
    func stop() {
        lock.lock(); _stopCount += 1; lock.unlock()
    }
}

private final class SpySleepAssertionFactory: @unchecked Sendable {
    let assertion = SpySleepAssertion()
    private let lock = NSLock()
    private var _startCount = 0
    var startCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _startCount
    }
    func make() -> ProviderSleepAssertion? {
        lock.lock(); _startCount += 1; lock.unlock()
        return assertion
    }
}

// Issue #189: thread-safe sink for the injected watchdog exit hook.
private actor CapturedWatchdogReason {
    private var reason: String?
    func set(_ value: String) { reason = value }
    func value() -> String? { reason }
}

private enum FakeTier2AuthOutcome: Sendable {
    case accepted
    case rejected(code: String, message: String)
}

private actor SentinelSendGate {
    private let sentinel: URL
    private(set) var started = false
    private(set) var events: [String] = []
    private var released = false

    init(sentinel: URL) {
        self.sentinel = sentinel
    }

    func markSendStarted() {
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        started = true
        events.append("send-start")
    }

    func waitForRelease() async {
        while !released {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func markSendReturned() {
        events.append("send-return")
    }

    func release() {
        released = true
    }
}

private actor LocalAutoupdateHealthSleepGate {
    private(set) var started = false
    private var released = false

    func waitForRelease() async {
        started = true
        while !released {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func release() {
        released = true
    }
}

private extension ISO8601DateFormatter {
    static let coordinatorAutoupdateTest: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
}

private actor FakeTier2AuthResponder {
    private let outcome: FakeTier2AuthOutcome
    private let assignedID: String
    private let providerID: String
    private let assignedProviderToken: String?
    private let coordinatorPrivateKey = Curve25519.KeyAgreement.PrivateKey()
    private var receiveCount = 0
    private var keyID: String?

    init(
        outcome: FakeTier2AuthOutcome,
        assignedID: String = "assigned-rotation",
        providerID: String = "provider-test",
        assignedProviderToken: String? = nil
    ) {
        self.outcome = outcome
        self.assignedID = assignedID
        self.providerID = providerID
        self.assignedProviderToken = assignedProviderToken
    }

    func receive(from socket: FakeProviderWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        receiveCount += 1
        switch receiveCount {
        case 1:
            guard let initial = socket.sentFrames().first else {
                throw CoordinatorClientTestError.missingProviderECDHPublicKey
            }
            guard let providerPublic = initial["provider_ecdh_public_key"] as? String else {
                throw CoordinatorClientTestError.missingProviderECDHPublicKey
            }
            let providerPublicRaw = try Data(base64URLUnpadded: providerPublic)
            let coordinatorPublicRaw = coordinatorPrivateKey.publicKey.rawRepresentation
            let derivedKeyID = fakeTier2KeyID(
                providerID: providerID,
                assignedID: assignedID,
                providerPublicKey: providerPublicRaw,
                coordinatorPublicKey: coordinatorPublicRaw,
                selectedAEAD: Tier2ProviderSession.aeadSuite
            )
            keyID = derivedKeyID
            return .string(Self.jsonString([
                "type": "auth_challenge",
                "version": 2,
                "auth_attempt_id": "attempt-rotation",
                "assigned_id": assignedID,
                "attestation_challenge": Data(repeating: 0x77, count: 32).base64URLUnpadded(),
                "attestation_formats": [],
                "coordinator_ecdh_public_key": coordinatorPublicRaw.base64URLUnpadded(),
                "selected_aead_suite": Tier2ProviderSession.aeadSuite,
                "key_id": derivedKeyID,
                "expires_at": "2026-06-22T00:00:00Z",
            ]))
        case 2:
            switch outcome {
            case .accepted:
                var response: [String: Any] = [
                    "type": "auth_response",
                    "version": 2,
                    "status": "accepted",
                    "assigned_id": assignedID,
                    "heartbeat_interval_s": 30,
                    "tier": "pinned",
                    "compatibility_policy": "unconfigured",
                    "tier2_session": [
                        "encrypted_leg": [
                            "enabled": true,
                            "alg": Tier2ProviderSession.aeadSuite,
                            "kid": keyID ?? "",
                        ],
                    ],
                ]
                if let assignedProviderToken {
                    response["assigned_provider_token"] = assignedProviderToken
                }
                return .string(Self.jsonString(response))
            case .rejected(let code, let message):
                return .string(Self.jsonString([
                    "type": "auth_response",
                    "version": 2,
                    "status": "rejected",
                    "error": [
                        "code": code,
                        "message": message,
                    ],
                ]))
            }
        default:
            throw CancellationError()
        }
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}

private func fakeTier2KeyID(
    providerID: String,
    assignedID: String,
    providerPublicKey: Data,
    coordinatorPublicKey: Data,
    selectedAEAD: String
) -> String {
    var data = Data("macprovider/spec008/pillar-b/transcript/v1".utf8)
    fakeAppendTranscriptField(label: "provider_id", value: Data(providerID.utf8), to: &data)
    fakeAppendTranscriptField(label: "assigned_id", value: Data(assignedID.utf8), to: &data)
    fakeAppendTranscriptField(label: "provider_public", value: providerPublicKey, to: &data)
    fakeAppendTranscriptField(label: "coordinator_public", value: coordinatorPublicKey, to: &data)
    fakeAppendTranscriptField(label: "selected_aead", value: Data(selectedAEAD.utf8), to: &data)
    let transcriptHash = Data(SHA256.hash(data: data))
    return Data(SHA256.hash(data: transcriptHash).prefix(16)).base64URLUnpadded()
}

private func fakeAppendTranscriptField(label: String, value: Data, to data: inout Data) {
    fakeAppendUInt32(UInt32(label.utf8.count), to: &data)
    data.append(Data(label.utf8))
    fakeAppendUInt32(UInt32(value.count), to: &data)
    data.append(value)
}

private func fakeAppendUInt32(_ value: UInt32, to data: inout Data) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func update(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&value)
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private actor SwapLoaderGate {
    private var released = false

    func waitForRelease() async throws {
        while !released {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release() {
        released = true
    }
}

private actor PromotionFrames {
    private(set) var all: [(String, [(String, [String: Any])])] = []
    func append(_ label: String, _ frames: [(String, [String: Any])]) { all.append((label, frames)) }
}

private actor CoordinatorFrameRecorder {
    private(set) var frames: [[String: Any]] = []

    func append(_ frame: [String: Any]) {
        frames.append(frame)
    }
}

/// A controllable native-MTP revocation feed: the watcher's poller waits for
/// `revoke()`, and the restore-time reader returns the configured set.
final class NativeMTPRevocationStub: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<Void>.Continuation] = []
    private var revokedSet: Set<String> = []
    private var unavailable = false

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var poller: ModelRuntime.NativeMTPRevocationPoller {
        { [self] _, onRevoked in
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            locked { continuations.append(continuation) }
            for await _ in stream {
                await onRevoked()
                return
            }
        }
    }

    var reader: ModelRuntime.NativeMTPRevokedSetReader {
        { [self] _, _ in
            try locked {
                if unavailable { throw NativeMTPRevocationFeedError.missingFeed }
                return revokedSet
            }
        }
    }

    var watchers: Int { locked { continuations.count } }

    func revoke() {
        locked { continuations.last }?.yield()
    }

    func setRevokedSet(_ set: Set<String>) {
        locked { revokedSet = set }
    }

    func setUnavailable(_ value: Bool) {
        locked { unavailable = value }
    }
}

/// A barrier at one suspension point: the code under test calls `pause()`,
/// the test waits for it with `waitPaused()`, interleaves, then `resume()`s.
final class NativeMTPInterleaving: @unchecked Sendable {
    private let paused = AsyncStream<Void>.makeStream()
    private let resumed = AsyncStream<Void>.makeStream()

    func pause() async {
        paused.continuation.yield()
        for await _ in resumed.stream { return }
    }

    func waitPaused() async {
        for await _ in paused.stream { return }
    }

    func resume() {
        resumed.continuation.yield()
        resumed.continuation.finish()
    }
}

/// Fails the next `count` gated sends once armed.
final class NativeMTPSendFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int

    init(count: Int) { remaining = count }

    func arm(_ count: Int) {
        lock.lock()
        remaining = count
        lock.unlock()
    }

    func shouldFail() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
    }
}

/// True exactly once, for the first gated send.
final class NativeMTPSendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func takeFirst() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

private actor NativeMTPTupleDisableRecorder {
    private(set) var payloads: [CoordinatorClient.NativeMTPTupleDisablePayload] = []

    func append(_ payload: CoordinatorClient.NativeMTPTupleDisablePayload) {
        payloads.append(payload)
    }
}

private actor CapacityStateUpdateGate {
    private(set) var blockedCount = 0
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func waitUntilReleased() async {
        if released { return }
        blockedCount += 1
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor FirstCapacityStateUpdateGate {
    private(set) var blockedCount = 0
    private var released = false
    private var blockedFirstSend = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func waitOnFirstSend() async {
        if blockedFirstSend { return }
        blockedFirstSend = true
        if released { return }
        blockedCount += 1
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor CapacitySendBlockRecorder {
    private(set) var blockedCount = 0

    func recordBlockedSend() {
        blockedCount += 1
    }
}

private actor ReconnectAttemptRecorder {
    private var count = 0

    func recordAttempt() -> Int {
        count += 1
        return count
    }

    func currentCount() -> Int {
        count
    }
}

private struct CoordinatorClientGreenPrivacyPostureProbe: PrivacyPostureProbe {
    func observe() -> PrivacyPostureObservation {
        PrivacyPostureObservation(
            hardenedRuntime: true,
            libraryValidation: true,
            getTaskAllow: false,
            csDebugged: false,
            pTraced: false,
            ptDenyAttachApplied: true,
            coreDumpsDisabled: true,
            sipEnabled: true,
            diagnosticEnvClear: true,
            kvDiskTierDisabled: true,
            runtimeSource: PrivacyClassConstants.runtimeSource,
            codeCDHash: String(repeating: "cd", count: 20),
            teamID: "AB12CD34EF",
            signingIdentifier: "live.malibu.provider.cli",
            binaryVersion: CoordinatorClient.binaryVersion,
            failureReasons: []
        )
    }

    func isTracedOrDebugged() -> Bool { false }
}

private struct StaticAttestationGenerator: Tier2AttestationTokenGenerating, @unchecked Sendable {
    let token: [String: Any]?

    func makeAttestationToken(
        challengeBase64URL: String?,
        authAttemptID: String,
        providerID: String,
        binaryVersion: String,
        snapshot: ProviderSnapshot,
        providerECDHPublicKey: String
    ) async -> [String: Any]? {
        token
    }
}

private actor ReferralBootstrapConnectAttempts {
    private var count = 0

    func increment() {
        count += 1
    }

    func value() -> Int {
        count
    }
}

private final class FakeProviderWebSocketFactory: @unchecked Sendable {
    private let queue = DispatchQueue(label: "FakeProviderWebSocketFactory")
    private var sockets: [FakeProviderWebSocketTask]
    private var requests: [URLRequest] = []

    init(sockets: [FakeProviderWebSocketTask]) {
        self.sockets = sockets
    }

    private(set) var lastRequest: URLRequest?

    func makeSocket(for request: URLRequest) -> ProviderWebSocketTask {
        queue.sync {
            lastRequest = request
            requests.append(request)
            precondition(!sockets.isEmpty, "fake web socket factory exhausted")
            return sockets.removeFirst()
        }
    }

    func requestsSnapshot() -> [URLRequest] {
        queue.sync { requests }
    }
}

private actor KeepaliveReceiveCounter {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private final class FakeProviderWebSocketTask: ProviderWebSocketTask, @unchecked Sendable {
    private let queue = DispatchQueue(label: "FakeProviderWebSocketTask")
    private var receiveResults: [Result<URLSessionWebSocketTask.Message, Error>]
    private let receiveDelayNanoseconds: UInt64
    private var sent: [[String: Any]] = []
    private var cancelled = false
    private(set) var resumeCount = 0
    private(set) var cancelCount = 0
    private var pingCount = 0
    let closeCodeRawValueForDiagnostics: Int?
    let closeReasonTextForDiagnostics: String?
    private let sendErrorTypes: Set<String>
    private let sendHook: (@Sendable (String?, String?) async throws -> Void)?
    private let receiveOverrideIgnoresCancellation: Bool
    private let receiveOverride: (@Sendable (FakeProviderWebSocketTask) async throws -> URLSessionWebSocketTask.Message)?

    init(
        receiveResults: [Result<URLSessionWebSocketTask.Message, Error>],
        receiveDelayNanoseconds: UInt64 = 0,
        closeCodeRawValue: Int? = nil,
        closeReasonText: String? = nil,
        sendErrorTypes: Set<String> = [],
        sendHook: (@Sendable (String?, String?) async throws -> Void)? = nil,
        receiveOverrideIgnoresCancellation: Bool = false,
        receiveOverride: (@Sendable (FakeProviderWebSocketTask) async throws -> URLSessionWebSocketTask.Message)? = nil
    ) {
        self.receiveResults = receiveResults
        self.receiveDelayNanoseconds = receiveDelayNanoseconds
        self.closeCodeRawValueForDiagnostics = closeCodeRawValue
        self.closeReasonTextForDiagnostics = closeReasonText
        self.sendErrorTypes = sendErrorTypes
        self.sendHook = sendHook
        self.receiveOverrideIgnoresCancellation = receiveOverrideIgnoresCancellation
        self.receiveOverride = receiveOverride
    }

    func resume() {
        queue.sync {
            resumeCount += 1
        }
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        let text: String
        switch message {
        case .string(let value):
            text = value
        case .data(let data):
            text = String(decoding: data, as: UTF8.self)
        @unknown default:
            text = "{}"
        }
        let data = Data(text.utf8)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let type = object["type"] as? String
        let reason = object["reason"] as? String
        if let sendHook {
            try await sendHook(type, reason)
        }
        queue.sync {
            sent.append(object)
        }
        if let type, sendErrorTypes.contains(type) {
            throw CoordinatorClientTestError.sendStateUpdateFailed
        }
    }

    func sendPing() async throws {
        queue.sync {
            pingCount += 1
        }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        if receiveDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: receiveDelayNanoseconds)
        }
        if let receiveOverride {
            let isCancelled = queue.sync { cancelled }
            if isCancelled && !receiveOverrideIgnoresCancellation {
                throw CancellationError()
            }
            return try await receiveOverride(self)
        }
        let result = queue.sync {
            if cancelled {
                return Result<URLSessionWebSocketTask.Message, Error>.failure(CancellationError())
            }
            return receiveResults.isEmpty ? Result<URLSessionWebSocketTask.Message, Error>.failure(CancellationError()) : receiveResults.removeFirst()
        }
        return try result.get()
    }

    func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
        queue.sync {
            cancelCount += 1
            cancelled = true
        }
    }

    func sentFrames() -> [[String: Any]] {
        queue.sync {
            sent
        }
    }

    func pingCountSnapshot() -> Int {
        queue.sync {
            pingCount
        }
    }

    func resumeCountSnapshot() -> Int {
        queue.sync {
            resumeCount
        }
    }

    func cancelCountSnapshot() -> Int {
        queue.sync {
            cancelCount
        }
    }
}

private actor DelayedCreativeReloads {
    private var allowed = false
    func allowRestoration() { allowed = true }
    func load(_ model: String) throws -> (modelID: String, modelHash: String) {
        guard allowed else { throw CocoaError(.fileReadUnknown) }
        return (model, "fixture-hash")
    }
}

private struct DelayedCreativeFailingBackend: LocalImageBackend {
    func prepare(quantized: Bool, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        throw CocoaError(.fileReadUnknown)
    }
    func generate(_ request: LocalImageRequest) async throws -> Data { Data() }
    func unload() async {}
}

/// Blocks the ProviderStatus actor inside snapshot() for `stallSeconds`, the
/// way a busy runtime holds it under long-context CB (issue #2246).
private final class StallingWorkloadTelemetryProvider: ProviderWorkloadTelemetryProviding, @unchecked Sendable {
    let stallSeconds = LockedBox<Double>(0)

    func currentWorkloadTelemetry() -> ProviderWorkloadTelemetry {
        let seconds = stallSeconds.get()
        if seconds > 0 { Thread.sleep(forTimeInterval: seconds) }
        return ProviderWorkloadTelemetry(
            cpuUtilizationPercent: nil,
            gpuUtilizationPercent: nil,
            gpuUtilizationScope: "none",
            powerSource: .unknown
        )
    }
}
