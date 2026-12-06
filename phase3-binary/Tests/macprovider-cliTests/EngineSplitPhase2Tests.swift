import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import MalibuEngineProtocol
import NIO
import NIOHTTP1
import XCTest
@testable import macprovider_cli

final class EngineSplitPhase2Tests: XCTestCase {
    private func makeShortTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/mp-p2-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func testF8ValidateAttachedEngineModelPinsDecodePathDigestWhenJoiningCoordinator() throws {
        let expectedSHA = String(repeating: "b", count: 64)
        let missingDigestSnap = EngineRuntimeSnapshot(
            instanceID: "eng-1",
            pid: 101,
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 5,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            decodePathDigest: nil,
            verifiedArtifactSHA256: expectedSHA
        )
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "mlx-community/Test-Model",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: expectedSHA,
            joiningCoordinator: true,
            engineSnapshot: missingDigestSnap
        ))

        let mismatchedDigestSnap = EngineRuntimeSnapshot(
            instanceID: "eng-1",
            pid: 101,
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 5,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            decodePathDigest: String(repeating: "0", count: 64),
            verifiedArtifactSHA256: expectedSHA
        )
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "mlx-community/Test-Model",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: expectedSHA,
            joiningCoordinator: true,
            engineSnapshot: mismatchedDigestSnap
        ))

        // Non-coordinator local attach tolerates digest absence.
        XCTAssertNoThrow(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "mlx-community/Test-Model",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: expectedSHA,
            joiningCoordinator: false,
            engineSnapshot: mismatchedDigestSnap
        ))

        let matchingDigestSnap = EngineRuntimeSnapshot(
            instanceID: "eng-1",
            pid: 101,
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 5,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            decodePathDigest: DecodePathIdentity.digest,
            verifiedArtifactSHA256: expectedSHA
        )
        XCTAssertNoThrow(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "mlx-community/Test-Model",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: expectedSHA,
            joiningCoordinator: true,
            engineSnapshot: matchingDigestSnap
        ))
    }

    func testF5AndF11RemoteEngineRuntimeMonotonicSnapshotSequenceAndNonDisconnectError() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockSplitPhase2IPCDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack = try await client.connect()
        XCTAssertTrue(ack.accepted)
        XCTAssertTrue(ack.snapshot?.privacyEligible == true)

        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client
        )
        let disconnectCalled = Phase2LockedBool()
        await remote.setConnectionLostHandler {
            disconnectCalled.set()
        }
        await remote.attachEventObserver()
        defer {
            Task { await remote.detach(keepWarm: true) }
        }

        // F-5: Push seq=5 then out-of-order seq=3 -> seq=5 must win cleanly.
        let newerSnap = EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 5,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 10,
            state: "ready_seq_5",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true
        )
        let staleSnap = EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 3,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 9,
            state: "stale_seq_3",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true
        )
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: newerSnap))
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: staleSnap))
        for _ in 0..<40 {
            if let snap = await remote.latestSnapshotForTest, snap.snapshotSequence == 5 {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let appliedSnap = await remote.latestSnapshotForTest
        XCTAssertEqual(appliedSnap?.snapshotSequence, 5)
        XCTAssertEqual(appliedSnap?.state, "ready_seq_5")

        // F-11: Application control error (controlFailed) must NOT trigger disconnect handler.
        do {
            _ = try await remote.runInternalWarmup(maxTokens: 1, prompt: "Hi", shouldCancel: { false })
            XCTFail("Expected simulated_control_error from MockSplitPhase2IPCDelegate")
        } catch {
            // Expected application-level control error
        }
        XCTAssertFalse(disconnectCalled.value)
        XCTAssertTrue(client.isConnected)
    }

    func testL8LoopbackHTTPRejectsBuyerAndCoordinatorHeadersOnEngineServer() async throws {
        let store = EngineExternalTenantStore(specs: [])
        let arbiter = EngineAdmissionArbiter(totalSlots: 1, reservedMalibuSlots: 1, tenantStore: store)
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            warmSwapEnabled: false,
            loader: { _ in throw CancellationError() },
            testLoader: { target in (target, "hash") }
        )
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { ch in
                ch.pipeline.configureHTTPServerPipeline().flatMap {
                    ch.pipeline.addHandler(RouterHandler(
                        modelID: "fixture-model",
                        providerID: "fixture-provider",
                        coordinatorURL: nil,
                        modelRuntime: runtime,
                        providerStatus: status,
                        warmSwapEnabled: false,
                        maxBodyBytes: 1_000_000,
                        receiptBuilder: nil,
                        admissionArbiter: arbiter
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(channel.localAddress?.port)

        do {
            for (headerName, headerValue) in [
                (RouterHandler.settlementMetadataHeaderName, "signed-meta"),
                (RouterHandler.requestOriginHeaderName, RouterHandler.coordinatorOriginValue),
            ] {
                var req = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")))
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(headerValue, forHTTPHeaderField: headerName)
                req.httpBody = Data(#"{"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}"#.utf8)
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                let (data, resp) = try await session.data(for: req)
                let http = try XCTUnwrap(resp as? HTTPURLResponse)
                XCTAssertEqual(http.statusCode, 403)
                let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let err = try XCTUnwrap(obj["error"] as? [String: Any])
                XCTAssertEqual(err["code"] as? String, "engine_http_buyer_headers_forbidden")
            }
        } catch {
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }

    func testRelayBlindPreparedMetadataWireAndFleetCacheWireRoundTrip() throws {
        let meta = RelayBlindPreparedMetadataWire(
            inputTokens: 17,
            modelID: "mlx-community/Test-Model",
            modelHash: "hash-123",
            modelHashAlgorithm: "sha256",
            weightsManifestSHA256: "weights-456",
            weightsManifestAlgorithm: "manifest-v1",
            templateSupportsThinkingToggle: true,
            templateSupportsPreserveThinking: true,
            specDecodeGeneration: 3
        )
        let data = try JSONEncoder().encode(meta)
        let decoded = try JSONDecoder().decode(RelayBlindPreparedMetadataWire.self, from: data)
        XCTAssertEqual(decoded, meta)

        let grant = ChatCompletionRequestWire.FleetCacheGrantWire(
            conversationKey: "conv-1",
            generation: 7
        )
        let req = try ChatCompletionRequest.parse(
            data: Data(#"{"model":"mlx-community/Test-Model","messages":[{"role":"user","content":"hi"}]}"#.utf8)
        )
        let wire = ChatCompletionRequestWire(
            req,
            isPrivacyClass: false,
            remoteFleetCacheGrant: grant
        )
        let wireData = try JSONEncoder().encode(wire)
        let wireDecoded = try JSONDecoder().decode(ChatCompletionRequestWire.self, from: wireData)
        XCTAssertEqual(wireDecoded.isPrivacyClass, false)
        XCTAssertEqual(wireDecoded.fleetCacheGrant, grant)

        let privacyWire = ChatCompletionRequestWire(
            req,
            isPrivacyClass: true,
            remoteFleetCacheGrant: grant
        )
        XCTAssertTrue(privacyWire.isPrivacyClass)
        XCTAssertNil(privacyWire.fleetCacheGrant)
        XCTAssertNil(privacyWire.conversationKey)
    }

    func testProviderReleasePayloadTransactionActivatesAndRemovesOptionalMalibuEngine() throws {
        let tempRoot = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let installDir = tempRoot.appendingPathComponent("install", isDirectory: true)
        try FileManager.default.createDirectory(at: installDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let oldStage = try CompatibilityManifestFixture(root: installDir, populateResources: true, includeEngine: false)
        _ = oldStage
        let currentBinary = installDir.appendingPathComponent("macprovider-cli")
        try Data("#!/bin/sh\necho 1.8.40\n".utf8).write(to: currentBinary)
        _ = chmod(currentBinary.path, 0o755)
        try Data("metal".utf8).write(to: installDir.appendingPathComponent("mlx.metallib"))
        try Data("notices".utf8).write(to: installDir.appendingPathComponent("THIRD-PARTY-NOTICES.txt"))
        try FileManager.default.createDirectory(
            at: installDir.appendingPathComponent("mlx-swift_Cmlx.bundle"),
            withIntermediateDirectories: true
        )

        let markerStore = AutoUpdateMarkerStore(homeDirectory: tempRoot.appendingPathComponent("markers", isDirectory: true))
        let tx = try ProviderReleasePayloadTransaction(currentBinary: currentBinary, markerStore: markerStore)
        defer { tx.cleanup() }

        let newPayload = tempRoot.appendingPathComponent("stage-b", isDirectory: true)
        try FileManager.default.createDirectory(at: newPayload, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let stageBFixture = try CompatibilityManifestFixture(
            root: newPayload,
            version: "1.8.43",
            providerCLIVersion: "1.8.43",
            malibuAppVersion: "1.8.43",
            populateResources: true,
            includeEngine: true
        )
        _ = stageBFixture
        let newBinary = newPayload.appendingPathComponent("macprovider-cli")
        try Data("#!/bin/sh\necho 1.8.43\n".utf8).write(to: newBinary)
        _ = chmod(newBinary.path, 0o755)
        try Data("metal2".utf8).write(to: newPayload.appendingPathComponent("mlx.metallib"))
        try Data("notices2".utf8).write(to: newPayload.appendingPathComponent("THIRD-PARTY-NOTICES.txt"))
        try FileManager.default.createDirectory(
            at: newPayload.appendingPathComponent("mlx-swift_Cmlx.bundle"),
            withIntermediateDirectories: true
        )

        try tx.activate(from: newPayload, newBinary: newBinary)
        let installedEngine = installDir.appendingPathComponent("malibu-engine")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedEngine.path))
        var st = stat()
        XCTAssertEqual(stat(installedEngine.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o111, 0o111)

        // Rolling back to a Stage A backup removes the newly introduced malibu-engine.
        try tx.restore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedEngine.path))
    }
}

private final class Phase2LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

private final class MockSplitPhase2IPCDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true
        )
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        EngineControlResponse(
            requestID: request.requestID,
            ok: false,
            errorCode: "simulated_control_error",
            errorMessage: "non-disconnect failure"
        )
    }

    func runInferenceStream(
        _ request: EngineInferRequest,
        streamID: UInt64,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) async -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) async -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete {
        await onAdmitted(EngineInferAdmitted(
            modelID: request.model,
            modelHash: nil,
            modelHashAlgorithm: nil,
            weightsManifestSHA256: nil,
            weightsManifestAlgorithm: nil
        ))
        return EngineInferComplete(
            content: "ok",
            finishReason: "stop",
            promptTokens: 1,
            completionTokens: 1,
            modelHashObserved: nil,
            settlementDisposition: "eligible_owner"
        )
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {}
}
