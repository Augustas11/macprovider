import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import MalibuEngineProtocol
import NIO
import NIOHTTP1
import XCTest
@testable import MacProviderCLILib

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

    func testExternalTenantMidStreamDisconnectChargesTokensAgainstTPMCap() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = SplitPhase2StreamingDelegate()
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client
        )
        let spec = EngineTenantSpec(
            tenantID: "tenant-disc",
            tokenSHA256: EngineExternalTenantStore.sha256Hex(token: "tok-disc"),
            maxSlots: 1,
            rpmCap: 20,
            tpmCap: 1,
            enabled: true
        )
        let store = EngineExternalTenantStore(specs: [spec])
        let arbiter = EngineAdmissionArbiter(totalSlots: 1, reservedMalibuSlots: 0, tenantStore: store)
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { ch in
                ch.pipeline.configureHTTPServerPipeline().flatMap {
                    ch.pipeline.addHandler(RouterHandler(
                        modelID: "mlx-community/Test-Model",
                        providerID: "fixture-provider",
                        coordinatorURL: nil,
                        modelRuntime: remote,
                        providerStatus: status,
                        warmSwapEnabled: false,
                        maxBodyBytes: 1_000_000,
                        receiptBuilder: nil,
                        externalTenantStore: store,
                        admissionArbiter: arbiter
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(channel.localAddress?.port)

        do {
            // Connect with raw TCP socket so we can drop mid-stream after first SSE chunk.
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var sa = sockaddr_in()
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = in_port_t(port).bigEndian
            sa.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connRC = withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(connRC, 0)
            let body = #"{"model":"mlx-community/Test-Model","stream":true,"messages":[{"role":"user","content":"please stream partial response tokens before disconnect"}]}"#
            let rawReq = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer tok-disc\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let reqData = Data(rawReq.utf8)
            _ = reqData.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, reqData.count, 0) }
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            _ = withUnsafePointer(to: &timeout) {
                Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
            }
            var received = Data()
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                received.append(contentsOf: buf.prefix(n))
                if String(data: received, encoding: .utf8)?.contains("partial token chunk") == true {
                    break
                }
            }
            XCTAssertTrue(String(data: received, encoding: .utf8)?.contains("partial token chunk") == true)
            Darwin.close(fd)

            // Wait for channelInactive cancellation & slot release to charge tokens against tpmCap=1.
            var hitTPMLimit = false
            for _ in 0..<80 {
                switch store.tryReserveSlot(for: spec) {
                case .rateLimitTPM:
                    hitTPMLimit = true
                case nil:
                    store.releaseSlot(tenantID: spec.tenantID, completed: true, promptTokens: 0, completionTokens: 0)
                default:
                    break
                }
                if hitTPMLimit { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertTrue(hitTPMLimit, "Mid-stream external tenant disconnect must still charge tokens against tpmCap")
        } catch {
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            await remote.detach(keepWarm: true)
            throw error
        }
        try? await channel.close().get()
        try? await group.shutdownGracefully()
        await remote.detach(keepWarm: true)
    }

    func testControlSocketKVPurgeSkipsLegacyWhenEngineUnavailableAndRunsLegacyWhenEnginePurges() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let unavailableCalled = SplitPhase2LockedFlag()
        let sockURL1 = dir.appendingPathComponent("engine-unavail.sock")
        let nonceURL1 = dir.appendingPathComponent("engine-unavail.nonce")
        let delegate1 = MockSplitPhase2IPCDelegate(kvPurgeUnavailable: true)
        let server1 = EngineIPCServer(
            socketURL: sockURL1,
            nonceURL: nonceURL1,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()
        defer { server1.stop() }

        let client1 = EngineIPCClient(
            socketURL: sockURL1,
            nonceURL: nonceURL1,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client1.connect()
        let remote1 = RemoteEngineRuntime(
            socketURL: sockURL1,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client1
        )

        let ctlSocket1 = dir.appendingPathComponent("control-unavail.sock")
        let ctlServer1 = ControlSocketServer(
            socketPath: ctlSocket1,
            modelRuntime: remote1,
            idleTimeoutSeconds: 0.2,
            legacyProviderKVPurge: { _, _ in
                unavailableCalled.set()
                return (entriesRemoved: 3, bytesFreed: 128, failed: false)
            }
        )
        try await ctlServer1.start()
        let conn1 = try await ControlSocketClient.connect(socketPath: ctlSocket1)
        try await conn1.send(.kvCachePurgeRequest(mode: "all", key: nil))
        let response1 = try await conn1.receive(timeout: 2)
        await conn1.close()
        await ctlServer1.stop()
        await remote1.detach(keepWarm: true)

        guard case let .kvCachePurgeResponse(status1, entriesRemoved1, bytesFreed1, detail1) = response1 else {
            return XCTFail("Expected kvCachePurgeResponse, got \(response1)")
        }
        XCTAssertEqual(status1, "unavailable")
        XCTAssertEqual(entriesRemoved1, 0)
        XCTAssertEqual(bytesFreed1, 0)
        XCTAssertEqual(detail1, "disk_tier_disabled")
        XCTAssertFalse(unavailableCalled.value, "legacyProviderKVPurge must not run when engine reports unavailable")

        let legacyCalledWhenOK = SplitPhase2LockedFlag()
        let sockURL2 = dir.appendingPathComponent("engine-ok.sock")
        let nonceURL2 = dir.appendingPathComponent("engine-ok.nonce")
        let delegate2 = MockSplitPhase2IPCDelegate(kvPurgeOKEntriesRemoved: 2, kvPurgeOKBytesFreed: 64)
        let server2 = EngineIPCServer(
            socketURL: sockURL2,
            nonceURL: nonceURL2,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        defer { server2.stop() }

        let client2 = EngineIPCClient(
            socketURL: sockURL2,
            nonceURL: nonceURL2,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack2 = try await client2.connect()
        let remote2 = RemoteEngineRuntime(
            socketURL: sockURL2,
            cliVersion: "1.8.320",
            initialSnapshot: ack2.snapshot,
            client: client2
        )

        let ctlSocket2 = dir.appendingPathComponent("control-ok.sock")
        let ctlServer2 = ControlSocketServer(
            socketPath: ctlSocket2,
            modelRuntime: remote2,
            idleTimeoutSeconds: 0.2,
            legacyProviderKVPurge: { _, _ in
                legacyCalledWhenOK.set()
                return (entriesRemoved: 3, bytesFreed: 128, failed: false)
            }
        )
        try await ctlServer2.start()
        let conn2 = try await ControlSocketClient.connect(socketPath: ctlSocket2)
        try await conn2.send(.kvCachePurgeRequest(mode: "all", key: nil))
        let response2 = try await conn2.receive(timeout: 2)
        await conn2.close()
        await ctlServer2.stop()
        await remote2.detach(keepWarm: true)

        guard case let .kvCachePurgeResponse(status2, entriesRemoved2, bytesFreed2, _) = response2 else {
            return XCTFail("Expected kvCachePurgeResponse, got \(response2)")
        }
        XCTAssertTrue(legacyCalledWhenOK.value)
        XCTAssertEqual(status2, "purge_ok")
        XCTAssertEqual(entriesRemoved2, 5)
        XCTAssertEqual(bytesFreed2, 192)
    }

    func testKVCacheEngineNamespaceFootprintUsesTruncatedSHA256Digest() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let config = KVDiskCacheConfig(directory: dir.path)
        let literalDir = dir.appendingPathComponent("malibu-engine", isDirectory: true)
        try FileManager.default.createDirectory(at: literalDir, withIntermediateDirectories: true)
        XCTAssertFalse(KVCacheCommandSupport.hasEngineNamespaceFootprint(config: config))

        let digestDir = dir.appendingPathComponent(KVCacheCommandSupport.engineNamespaceDigest(), isDirectory: true)
        try FileManager.default.createDirectory(at: digestDir, withIntermediateDirectories: true)
        XCTAssertTrue(KVCacheCommandSupport.hasEngineNamespaceFootprint(config: config))
    }

    func testRemoteEngineRuntimeDetachFinishesSwapSignalsWithDetachedFailure() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockSplitPhase2IPCDelegate(allowSwitchModel: true)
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client
        )

        let stream = await remote.swapSignals()
        let swapTask = try await remote.beginSwap(
            targetModelID: "mlx-community/Target-Model",
            adoptionKnobs: nil,
            adoptionTransactionID: nil,
            now: Date(),
            creativeRestore: false
        )

        let collector = Task<[SwapSignal], Never> {
            var collected: [SwapSignal] = []
            for await signal in stream {
                collected.append(signal)
            }
            return collected
        }

        try? await Task.sleep(nanoseconds: 50_000_000)
        await remote.detach(keepWarm: true)

        let collected = await collector.value
        XCTAssertTrue(collected.contains {
            if case .failed(let reason) = $0.outcome { return reason == "runtime_detached" }
            return false
        }, "Expected .failed(reason: \"runtime_detached\"), got \(collected)")
        do {
            _ = try await swapTask.value
            XCTFail("Expected swapTask to fail after detach")
        } catch {
            // expected
        }
    }

    func testSelfUpdateReloadRestoredEngineLaunchdHandlesStageBReloadAndStageABootout() throws {
        let home = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        let enginePlist = launchAgents.appendingPathComponent("live.malibu.engine.plist")
        try Data("<plist/>".utf8).write(to: enginePlist)

        var calls: [[String]] = []
        var waited = false
        try SelfUpdate.reloadRestoredEngineLaunchdIfNeeded(
            homeDirectory: home,
            uid: 501,
            serviceLoaded: { _ in true },
            servicePresent: { _ in false },
            runLaunchctl: { args, _ in calls.append(args) },
            waitForEngineSocket: { _, _ in waited = true }
        )
        XCTAssertEqual(calls, [
            ["bootout", "gui/501/live.malibu.engine"],
            ["bootstrap", "gui/501", enginePlist.path],
        ])
        XCTAssertTrue(waited)

        // Stage B -> Stage A rollback: engine plist is absent, loaded engine must still be booted out.
        try FileManager.default.removeItem(at: enginePlist)
        calls.removeAll()
        waited = false
        try SelfUpdate.reloadRestoredEngineLaunchdIfNeeded(
            homeDirectory: home,
            uid: 501,
            serviceLoaded: { _ in true },
            servicePresent: { _ in false },
            runLaunchctl: { args, _ in calls.append(args) },
            waitForEngineSocket: { _, _ in waited = true }
        )
        XCTAssertEqual(calls, [
            ["bootout", "gui/501/live.malibu.engine"],
        ])
        XCTAssertFalse(waited)
    }

    func testProviderConflictDetectorIsolatesProviderAndEngineLaunchdLabels() {
        let sample = """
        -\t0\tlive.malibu.engine
        4321\t0\tlive.malibu.provider-helper
        """
        XCTAssertEqual(ProviderConflictDetector.parseLaunchdManagedPID(from: sample).found, false)
        XCTAssertNil(ProviderConflictDetector.parseLaunchdManagedPID(from: sample).pid)
        XCTAssertEqual(ProviderConflictDetector.parseEngineLaunchdPID(from: sample).found, true)
        XCTAssertNil(ProviderConflictDetector.parseEngineLaunchdPID(from: sample).pid)

        let running = "9876\t0\tlive.malibu.engine\n5432\t0\tlive.malibu.provider\n"
        XCTAssertEqual(ProviderConflictDetector.parseLaunchdManagedPID(from: running).pid, 5432)
        XCTAssertEqual(ProviderConflictDetector.parseEngineLaunchdPID(from: running).pid, 9876)
    }

    func testUninstallCommandPurgeKVDiskCacheBestEffortRunsEngineCleanupWithoutProviderID() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cacheDir = dir.appendingPathComponent("kv-cache", isDirectory: true)
        let engineNamespaceDir = cacheDir.appendingPathComponent(KVCacheCommandSupport.engineNamespaceDigest(), isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)
        try FileManager.default.createDirectory(at: engineNamespaceDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engineNamespaceDir.path)
        let sentinelFile = engineNamespaceDir.appendingPathComponent("shard.kv")
        try Data("encrypted-kv".utf8).write(to: sentinelFile)

        let configPath = dir.appendingPathComponent("config.yaml")
        let yaml = """
        model: mlx-community/Test-Model
        kv_disk_cache:
          enabled: false
          directory: \(cacheDir.path)
        """
        try Data(yaml.utf8).write(to: configPath)

        let previous = getenv("MACPROVIDER_CONFIG").map { String(cString: $0) }
        setenv("MACPROVIDER_CONFIG", configPath.path, 1)
        defer {
            if let previous { setenv("MACPROVIDER_CONFIG", previous, 1) } else { unsetenv("MACPROVIDER_CONFIG") }
        }
        XCTAssertNil(UninstallCommand.makeKVDiskTierForUninstall())
        XCTAssertNotNil(UninstallCommand.makeEngineKVDiskTierForUninstall())

        var warnings: [String] = []
        await UninstallCommand.purgeKVDiskCacheBestEffort(warnings: &warnings)
        XCTAssertTrue(warnings.contains { $0.contains("kv-cache cleanup skipped") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelFile.path))
    }

    func testEngineRuntimeSnapshotToRemoteRuntimeSnapshotPreservesCBAndMTPTelemetry() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let mtpStatus = EngineNativeMTPStatusSnapshot(
            supported: true,
            enabled: true,
            mode: "active",
            family: "glm5",
            proposalDepth: 3,
            requestsSinceReset: 4,
            proposedTokens: 12,
            acceptedTokens: 9,
            rejectedTokens: 3,
            bonusTokens: 2,
            committedTokens: 11,
            targetForwards: 5,
            mtpForwards: 4,
            preoutputFallbacks: 0,
            postoutputFailures: 0,
            capacityRejections: 0,
            acceptedByPosition: [4, 3, 2],
            verificationOverheadMS: 7,
            throughputDeltaPPM: 125_000,
            resetGeneration: 2,
            lastReason: "active"
        )
        let richSnap = EngineRuntimeSnapshot(
            instanceID: "eng-rich",
            snapshotSequence: 9,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 12,
            state: "ready",
            modelID: "mlx-community/GLM-Test",
            modelLoaded: true,
            modelHash: "hash-rich",
            modelHashAlgorithm: "sha256",
            weightsManifestSHA256: "wm-rich",
            weightsManifestAlgorithm: "manifest-v1",
            decodePathDigest: DecodePathIdentity.digest,
            privacyEligible: true,
            slotsTotal: 4,
            slotsFree: 2,
            continuousBatchingMode: "on",
            continuousBatchingActive: true,
            cbPolicyLoadStatus: "verified",
            cbPolicyAuthorized: true,
            cbPolicyReleaseID: "cb-rel-42",
            cbPolicyVersion: "3",
            cbPolicySHA256: "cb-sha",
            cbPolicySignerKeyID: "signer-1",
            cbPolicyExpiresAt: nil,
            cbPolicyTupleSHA256: "cb-tuple-sha",
            cbPolicyCachedTurnsAuthorized: true,
            cbPolicyEmergencyOffOverride: false,
            cbLocalProofResult: "passed",
            cbDecisionReason: "policy_admitted",
            cbPagedKVDecision: "paged_kv_enabled",
            cbCacheClass: "kv_cache_quantized",
            cbSchedulerWaitingCount: 2,
            cbSchedulerSharedForwardCalls: 18,
            cbSchedulerMaxObservedBatchDepth: 4,
            smallMRoute: "split_small_m",
            smallMRouteReason: "allow_small_m",
            smallMRouteMixed: true,
            smallMRouteRequests: ["split": 5],
            smallMRouteAdmissions: ["split": 4],
            specDecodeDraftModelID: "mlx-community/GLM-Draft",
            specDecodeNumDraftTokens: 4,
            hasTargetCompatibleDraft: true,
            nativeMTPSupported: true,
            nativeMTPMode: "active",
            nativeMTPStatus: mtpStatus
        )
        let delegate = MockSplitPhase2IPCDelegate(customSnapshot: richSnap)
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client
        )
        defer { Task { await remote.detach(keepWarm: true) } }

        let runtimeSnap = await remote.currentSnapshot()
        XCTAssertEqual(runtimeSnap.draftModelID, "mlx-community/GLM-Draft")
        XCTAssertEqual(runtimeSnap.draftTargetModelID, "mlx-community/GLM-Test")
        XCTAssertEqual(runtimeSnap.numDraftTokens, 4)
        let cb = try XCTUnwrap(runtimeSnap.continuousBatching)
        XCTAssertTrue(cb.active)
        XCTAssertEqual(cb.pagedKVDecision, "paged_kv_enabled")
        XCTAssertEqual(cb.policy.releaseID, "cb-rel-42")
        let scheduler = try XCTUnwrap(cb.scheduler)
        XCTAssertEqual(scheduler.activeDecodeRows, 2)
        XCTAssertEqual(scheduler.waitingCount, 2)
        XCTAssertEqual(scheduler.maxObservedBatchDepth, 4)
        XCTAssertEqual(scheduler.sharedForwardCalls, 18)
        XCTAssertEqual(runtimeSnap.nativeMTPStatus.family, "glm5")
        XCTAssertEqual(runtimeSnap.nativeMTPStatus.committedTokens, 11)
        XCTAssertEqual(runtimeSnap.nativeMTPStatus.acceptedByPosition, [4, 3, 2])
        let wireSnap = await remote.cachedEngineSnapshot()
        XCTAssertEqual(wireSnap?.smallMRoute, "split_small_m")
        XCTAssertEqual(wireSnap?.smallMRouteReason, "allow_small_m")
        XCTAssertEqual(wireSnap?.smallMRouteMixed, true)
        XCTAssertEqual(wireSnap?.smallMRouteRequests, ["split": 5])
        XCTAssertEqual(wireSnap?.smallMRouteAdmissions, ["split": 4])
    }

    func testSelfUpdateReloadCompatibilityLaunchdJobsHandlesStageBEnginePlist() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("stageb-reload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        for label in [SelfUpdate.watchdogLaunchdLabel, SelfUpdate.launchdLabel, SelfUpdate.engineLaunchdLabel] {
            try Data("plist".utf8).write(to: launchAgents.appendingPathComponent("\(label).plist"))
        }
        var commands: [([String], Bool)] = []
        try SelfUpdate.reloadCompatibilityLaunchdJobs(
            homeDirectory: home,
            uid: 501,
            serviceLoaded: { label in
                label == SelfUpdate.watchdogLaunchdLabel || label == SelfUpdate.engineLaunchdLabel
            },
            servicePresent: { _ in false },
            loadedServiceLabels: { [SelfUpdate.engineLaunchdLabel] },
            runLaunchctl: { commands.append(($0, $1)) },
            waitForEngineSocket: { _, _ in }
        )

        let rendered = commands.map { $0.0.joined(separator: " ") }
        XCTAssertTrue(rendered.contains { $0.contains("bootout gui/501/\(SelfUpdate.engineLaunchdLabel)") })
        XCTAssertTrue(rendered.contains {
            $0.contains("bootstrap gui/501 \(launchAgents.appendingPathComponent("\(SelfUpdate.engineLaunchdLabel).plist").path)")
        })
        XCTAssertTrue(rendered.contains {
            $0.contains("bootstrap gui/501 \(launchAgents.appendingPathComponent("\(SelfUpdate.watchdogLaunchdLabel).plist").path)")
        })
        XCTAssertTrue(rendered.contains {
            $0.contains("bootstrap gui/501 \(launchAgents.appendingPathComponent("\(SelfUpdate.providerReloadLaunchdLabel).plist").path)")
        })
    }

    func testProviderConflictDetectorIgnoresMalibuEngineServeProcess() {
        XCTAssertFalse(ProviderConflictDetector.isForegroundServe(argv: ["/opt/malibu/malibu-engine", "serve", "--config", "/tmp/c.yaml"]))
        XCTAssertTrue(ProviderConflictDetector.isForegroundServe(argv: ["/opt/malibu/macprovider-cli", "serve", "--config", "/tmp/c.yaml"]))
    }

    func testProviderStatusServedSlotsObserverUpdatesEngineAdmissionArbiter() async {
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 1)
        )
        let tenantSpec = EngineTenantSpec(tenantID: "t1", tokenSHA256: String(repeating: "a", count: 64), maxSlots: 2)
        let arbiter = EngineAdmissionArbiter(
            totalSlots: 1,
            reservedMalibuSlots: 1,
            tenantStore: EngineExternalTenantStore(specs: [tenantSpec])
        )
        await status.setServedSlotsObserver { newSlots in
            await arbiter.updateCapacity(totalSlots: max(1, newSlots))
        }
        await status.updateServedSlots(3, stamp: 1)
        let ext1 = await arbiter.admitExternal(tenant: tenantSpec, preemptLocal: {})
        guard case .admitted = ext1 else {
            return XCTFail("Expected external admission after servedSlots promotion to 3, got \(ext1)")
        }
        let statusSnap = await status.snapshot()
        XCTAssertEqual(statusSnap.capacity.maxConcurrency, 3)
    }

    func testRemoteEngineRuntimePropagatesCBSelfCheckReportMaxContextSourceAndDisconnectUnavailable() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let reportSnap = EngineCBSelfCheckReportSnapshot(
            decision: "granted",
            servedSlots: 4,
            verifiedSlots: 4,
            deferrals: 0,
            modelSHA256: String(repeating: "a", count: 64),
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "kern-1",
            hardwareClass: "M3Ultra",
            osBuild: "25A1",
            runtimeBuild: "mlx-1",
            decodeWindow: 16
        )
        let initialSnap = EngineRuntimeSnapshot(
            instanceID: "eng-cb-1",
            snapshotSequence: 2,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 10,
            state: "warm",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            maxContextTokens: 16384,
            slotsTotal: 4,
            slotsFree: 4,
            continuousBatchingMode: "on",
            continuousBatchingActive: true,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: Date().addingTimeInterval(30).timeIntervalSince1970,
            cbSelfCheckReport: reportSnap,
            maxContextSourceRaw: MaxContextSource.recommendationAdoption.rawValue
        )
        let delegate = MockSplitPhase2IPCDelegate(customSnapshot: initialSnap)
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client,
            attachTimeoutSeconds: 0.2
        )
        await remote.attachEventObserver()

        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 1)
        )
        await remote.setProviderStatus(status)
        let syncedStatus = await status.snapshot()
        XCTAssertEqual(syncedStatus.capacity.maxContextTokens, 16384)
        XCTAssertEqual(syncedStatus.capacity.maxContextSource, .recommendationAdoption)
        XCTAssertEqual(syncedStatus.capacity.maxConcurrency, 4)
        let cbHold = await status.selfCheckAdmissionHoldStatus()
        XCTAssertTrue(cbHold.active)

        let runtimeSnap = await remote.currentSnapshot()
        XCTAssertEqual(runtimeSnap.continuousBatching?.selfCheck?.servedSlots, 4)
        XCTAssertEqual(runtimeSnap.continuousBatching?.selfCheck?.decision, "granted")
        let servedCtx = await remote.servedContext()
        XCTAssertEqual(servedCtx?.tokens, 16384)
        XCTAssertEqual(servedCtx?.source, MaxContextSource.recommendationAdoption)

        server.stop()
        for _ in 0..<40 {
            if await status.snapshot().status == .unavailable { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let unavailableSnap = await status.snapshot()
        XCTAssertEqual(unavailableSnap.status, .unavailable)
    }

    func testSelfUpdateDefaultWaitForEngineSocketThrowsOnUnloadedOrTimedOutEngine() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertThrowsError(try SelfUpdate.defaultWaitForEngineSocket(
            homeDirectory: dir,
            uid: 501,
            timeoutSeconds: 0.1,
            serviceLoaded: { _ in false }
        )) { error in
            XCTAssertTrue("\(error)".contains("service_not_loaded"), "\(error)")
        }

        XCTAssertThrowsError(try SelfUpdate.defaultWaitForEngineSocket(
            homeDirectory: dir,
            uid: 501,
            timeoutSeconds: 0.1,
            serviceLoaded: { _ in true }
        )) { error in
            XCTAssertTrue("\(error)".contains("(timeout)"), "\(error)")
        }
    }

    func testProviderStatusResumeReconcilesPendingRemoteCBHold() async throws {
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        let holdObserverFired = Phase2LockedBool()
        let capacityEvents = Phase2LockedCapacityEvents()
        await status.setCBAdmissionHoldObserver {
            holdObserverFired.set()
        }
        await status.setRequestCapacityChangeHandler { snap in
            capacityEvents.append(snap)
        }

        await status.setOperatorPauseFence(true)
        let expectedEnd = Date().addingTimeInterval(20)
        await status.syncRemoteRuntimeMetadata(
            modelID: "mlx-community/Test-Model",
            modelHash: nil,
            modelHashAlgorithm: nil,
            weightsManifestSHA256: nil,
            maxContextTokens: 8192,
            maxContextSource: nil,
            slotsTotal: 2,
            specDecodeDraftModelID: nil,
            specDecodeNumDraftTokens: nil,
            modelLoaded: true,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: expectedEnd
        )
        let heldWhilePaused = await status.selfCheckAdmissionHoldStatus()
        XCTAssertFalse(heldWhilePaused.active)

        await status.setOperatorPauseFence(false)
        await status.setState(.ready, reason: "operator_resumed")

        let resumedSnap = await status.snapshot()
        let heldAfterResume = await status.selfCheckAdmissionHoldStatus()
        XCTAssertTrue(heldAfterResume.active)
        XCTAssertEqual(resumedSnap.status, .busy)
        XCTAssertEqual(resumedSnap.slotsFree, 0)
        XCTAssertEqual(resumedSnap.transitionReason, "cb_self_check_admission_hold")
        let emitted = capacityEvents.items
        XCTAssertEqual(emitted.last?.state, .busy)
        XCTAssertEqual(emitted.last?.slotsFree, 0)
        for _ in 0..<20 {
            if holdObserverFired.value { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(holdObserverFired.value)
    }

    func testRemoteEngineRuntimeSyncsSpecDecodeGenOrderedSnapshotsAndStreamEndSwapError() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockSplitPhase2IPCDelegate(allowSwitchModel: true)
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client,
            attachTimeoutSeconds: 0.2
        )
        await remote.attachEventObserver()

        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 1)
        )
        await remote.setProviderStatus(status)

        // Emit snapshot sequence 5 (gen=4), then stale seq 3 (gen=2), then seq 6 (gen=7, unchanged draft ID/tokens).
        let snap5 = EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 5,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 5,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            specDecodeGeneration: 4,
            externalSlotsOccupied: 1,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 1,
            specDecodeDraftModelID: "mlx-community/Draft-A",
            specDecodeNumDraftTokens: 4
        )
        let snapStale3 = EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 3,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 3,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            specDecodeGeneration: 2,
            externalSlotsOccupied: 0,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 2,
            specDecodeDraftModelID: "mlx-community/Draft-Old",
            specDecodeNumDraftTokens: 2
        )
        let snap6 = EngineRuntimeSnapshot(
            instanceID: "eng-p2",
            snapshotSequence: 6,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 6,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            specDecodeGeneration: 7,
            externalSlotsOccupied: 0,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 2,
            specDecodeDraftModelID: "mlx-community/Draft-A",
            specDecodeNumDraftTokens: 4
        )
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: snap5))
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: snapStale3))
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: snap6))
        for _ in 0..<40 {
            if await status.snapshot().specDecodeGeneration == 7 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let synced = await status.snapshot()
        XCTAssertEqual(synced.specDecodeGeneration, 7)
        XCTAssertEqual(synced.specDecodeDraftModelID, "mlx-community/Draft-A")
        XCTAssertEqual(synced.slotsFree, 2)

        // beginSwap must throw rather than succeeding if IPC channel drops before terminal swap outcome.
        let swapTask = try await remote.beginSwap(targetModelID: "mlx-community/Target-B")
        server.stop()
        do {
            try await swapTask.value
            XCTFail("expected beginSwap task to throw when channel closes without terminal event")
        } catch let EngineIPCClientError.controlFailed(code, _) {
            XCTAssertTrue(code == "swap_failed" || code == "swap_stream_ended", "unexpected code: \(code ?? "nil")")
        }
    }

    func testProviderStatusUnloadedModelCannotTransitionToReadyOrBusy() async throws {
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        await status.setState(.ready, reason: "spurious_ready")
        let initial = await status.snapshot()
        XCTAssertEqual(initial.status, .unavailable)
        XCTAssertEqual(initial.transitionReason, "model_not_loaded")

        await status.syncRemoteRuntimeMetadata(
            modelID: "mlx-community/Test-Model",
            modelHash: nil,
            modelHashAlgorithm: nil,
            weightsManifestSHA256: nil,
            maxContextTokens: 8192,
            maxContextSource: .operatorConfig,
            slotsTotal: 2,
            specDecodeDraftModelID: "mlx-community/Draft-A",
            specDecodeNumDraftTokens: 4,
            specDecodeGeneration: 1,
            modelLoaded: true
        )
        let loadedSnap = await status.snapshot()
        XCTAssertEqual(loadedSnap.status, .ready)

        await status.syncRemoteRuntimeMetadata(
            modelID: "mlx-community/Test-Model",
            modelHash: nil,
            modelHashAlgorithm: nil,
            weightsManifestSHA256: nil,
            maxContextTokens: 8192,
            maxContextSource: .operatorConfig,
            slotsTotal: 2,
            specDecodeDraftModelID: "mlx-community/Draft-A",
            specDecodeNumDraftTokens: 4,
            specDecodeGeneration: 1,
            modelLoaded: false
        )
        await status.setState(.ready, reason: "operator_resumed")
        let unloadedSnap = await status.snapshot()
        XCTAssertEqual(unloadedSnap.status, .unavailable)
        XCTAssertNil(unloadedSnap.specDecodeDraftModelID)
    }

    func testRemoteEngineRuntimeReconnectAppliesCBHoldBeforeExposingReady() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client,
            attachTimeoutSeconds: 3.0
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        let capacityEvents = Phase2LockedCapacityEvents()
        await status.setRequestCapacityChangeHandler { snap in
            capacityEvents.append(snap)
        }
        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        // Restart engine server on same socket with an active CB admission hold in its hello snapshot.
        server1.stop()
        for _ in 0..<40 {
            if await status.snapshot().status == .unavailable { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let heldSnap = EngineRuntimeSnapshot(
            instanceID: "eng-p2-hold",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "warm",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 2,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: Date().addingTimeInterval(20).timeIntervalSince1970
        )
        let delegate2 = MockSplitPhase2IPCDelegate(customSnapshot: heldSnap)
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        defer { server2.stop() }

        for _ in 0..<80 {
            if await status.snapshot().status == .busy,
               await status.selfCheckAdmissionHoldStatus().active {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let reconnected = await status.snapshot()
        let holdState = await status.selfCheckAdmissionHoldStatus()
        XCTAssertEqual(reconnected.status, .busy)
        XCTAssertEqual(reconnected.slotsFree, 0)
        XCTAssertTrue(holdState.active)
        XCTAssertFalse(capacityEvents.items.contains { $0.state == .ready })
    }

    func testAttachEngineRejectsRelayBlindWithoutPrivacyClassBeta() throws {
        let stateDir = "/tmp/mp-rb-test"
        var reexecCalls = 0
        var hardenCalls = 0

        XCTAssertThrowsError(try ServeCommand.resolveAndValidateServeConfig(
            attachEngine: true,
            load: { _ in
                var cfg = AppConfig.defaults(configPath: "/tmp/provider.yaml")
                cfg.relayBlindEnabled = true
                cfg.privacyClassBeta = false
                cfg.relayBlindStateDirectory = stateDir
                return cfg
            },
            canonicalReexec: { _ in reexecCalls += 1 },
            harden: { _ in hardenCalls += 1 }
        ))
        XCTAssertEqual(reexecCalls, 0)
        XCTAssertEqual(hardenCalls, 0)

        XCTAssertThrowsError(try ServeCommand.resolveAndValidateServeConfig(
            attachEngine: true,
            load: { _ in
                var cfg = AppConfig.defaults(configPath: "/tmp/provider.yaml")
                cfg.relayBlindEnabled = false
                cfg.privacyClassBeta = true
                cfg.relayBlindStateDirectory = stateDir
                return cfg
            },
            canonicalReexec: { _ in reexecCalls += 1 },
            harden: { _ in hardenCalls += 1 }
        ))
        XCTAssertEqual(reexecCalls, 0)
        XCTAssertEqual(hardenCalls, 0)

        XCTAssertThrowsError(try ServeCommand.resolveAndValidateServeConfig(
            attachEngine: true,
            load: { resolveCredentials in
                var cfg = AppConfig.defaults(configPath: "/tmp/provider.yaml")
                cfg.privacyClassBeta = false
                cfg.relayBlindEnabled = resolveCredentials
                cfg.relayBlindStateDirectory = resolveCredentials ? stateDir : nil
                return cfg
            },
            canonicalReexec: { _ in },
            harden: { _ in }
        ))

        XCTAssertNoThrow(try ServeCommand.resolveAndValidateServeConfig(
            attachEngine: false,
            load: { _ in
                var cfg = AppConfig.defaults(configPath: "/tmp/provider.yaml")
                cfg.relayBlindEnabled = true
                cfg.privacyClassBeta = false
                cfg.relayBlindStateDirectory = stateDir
                return cfg
            },
            canonicalReexec: { _ in },
            harden: { _ in }
        ))

        XCTAssertNoThrow(try ServeCommand.resolveAndValidateServeConfig(
            attachEngine: true,
            load: { _ in
                var cfg = AppConfig.defaults(configPath: "/tmp/provider.yaml")
                cfg.relayBlindEnabled = false
                cfg.privacyClassBeta = false
                return cfg
            },
            canonicalReexec: { _ in },
            harden: { _ in }
        ))
    }

    func testDisconnectClearsModelLoadedAndPostHelloSnapshotClearsEndedCBHoldAndResolvesReconnectRace() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client,
            attachTimeoutSeconds: 3.0
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        // M-3 Trace A: disconnecting clears modelLoaded so setState(.ready) during reconnect window stays unavailable.
        server1.stop()
        for _ in 0..<40 {
            let s = await status.snapshot()
            if s.status == .unavailable && !s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let disconnectedSnap = await status.snapshot()
        XCTAssertEqual(disconnectedSnap.status, .unavailable)
        XCTAssertFalse(disconnectedSnap.modelLoaded)
        await status.setState(.ready, reason: "operator_resumed")
        let stillUnavailable = await status.snapshot()
        XCTAssertEqual(stillUnavailable.status, .unavailable)
        XCTAssertFalse(stillUnavailable.modelLoaded)

        // M-4 + M-3 Trace B: helloAck captures seq=1 (CB hold active), then post-registration push delivers seq=2 (hold ended).
        let staleAckHold = EngineRuntimeSnapshot(
            instanceID: "eng-m4",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "warm",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 0,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: Date().addingTimeInterval(30).timeIntervalSince1970
        )
        let freshPushHoldEnded = EngineRuntimeSnapshot(
            instanceID: "eng-m4",
            snapshotSequence: 2,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 2,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 2,
            cbSelfCheckAdmissionHoldActive: false
        )
        let sequenceDelegate = SequenceSplitPhase2IPCDelegate(snapshots: [staleAckHold, freshPushHoldEnded])
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: sequenceDelegate
        )
        try server2.start()
        defer { server2.stop() }

        for _ in 0..<80 {
            let s = await status.snapshot()
            let hold = await status.selfCheckAdmissionHoldStatus()
            if s.status == .ready && s.slotsFree == 2 && !hold.active { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let recovered = await status.snapshot()
        let holdAfter = await status.selfCheckAdmissionHoldStatus()
        XCTAssertEqual(recovered.status, .ready)
        XCTAssertTrue(recovered.modelLoaded)
        XCTAssertEqual(recovered.slotsFree, 2)
        XCTAssertFalse(holdAfter.active)
    }

    func testSplitModeAdvertisesFleetCacheProtocolWithoutCLIFlockContention() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("fleet-cache-revocations.json")
        let owner1 = FleetConversationCacheAuthority(storageURL: storageURL)
        let contended2 = FleetConversationCacheAuthority(storageURL: storageURL)
        XCTAssertTrue(owner1.isAvailable)
        XCTAssertFalse(contended2.isAvailable)

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let fleetReadySnap = EngineRuntimeSnapshot(
            instanceID: "eng-fleet",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            fleetCachePurgeReady: true,
            maxContextTokens: 8192,
            slotsTotal: 1,
            slotsFree: 1
        )
        let delegate = MockSplitPhase2IPCDelegate(customSnapshot: fleetReadySnap)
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
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client,
            attachTimeoutSeconds: 0.2
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 1)
        )
        var cfg = AppConfig.defaults(configPath: dir.appendingPathComponent("config.yaml").path)
        cfg.coordinatorURL = "wss://coordinator.test/ws/provider"
        cfg.providerID = "prov-fleet-split"
        cfg.providerToken = "tok-fleet-split"
        let coordinator = try XCTUnwrap(CoordinatorClient(
            config: cfg,
            modelRuntime: remote,
            providerStatus: status,
            fleetConversationCacheAuthority: contended2
        ))
        let hello = await coordinator.helloMessage()
        XCTAssertEqual(hello["fleet_cache_protocol"] as? Int, 1)

        let localRuntime = try await ModelRuntime(modelID: nil)
        let localTier = KVDiskTier(
            config: KVDiskCacheConfig(enabled: false, directory: dir.appendingPathComponent("mono-kv").path),
            namespaceID: "prov-fleet-mono",
            keychain: KVInMemoryKeychain()
        )
        await localRuntime.registerKVDiskTierForPurge(localTier)
        let monolithic = try XCTUnwrap(CoordinatorClient(
            config: cfg,
            modelRuntime: localRuntime,
            providerStatus: status,
            fleetConversationCacheAuthority: contended2
        ))
        let monoHello = await monolithic.helloMessage()
        XCTAssertNil(monoHello["fleet_cache_protocol"])
    }

    func testEngineRegistersKVDiskPurgeTierWhenDisabledAndReportsPurgeReady() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("fleet-cache-revocations.json")
        let fleetAuth = FleetConversationCacheAuthority(storageURL: storageURL)
        XCTAssertTrue(fleetAuth.isAvailable)

        let runtime = try await ModelRuntime(modelID: nil)
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 1)
        )
        let arbiter = EngineAdmissionArbiter(totalSlots: 1, reservedMalibuSlots: 1)
        let bridge = EngineServerBridge(
            enginePort: 18080,
            modelRuntime: runtime,
            providerStatus: status,
            kvDiskTier: nil,
            admissionArbiter: arbiter,
            fleetCacheAuthority: fleetAuth,
            throughputEstimate: 0
        )

        let preSnap = await bridge.currentEngineSnapshot()
        XCTAssertEqual(preSnap.fleetCachePurgeReady, false)
        let preStatusResp = await bridge.handleControlRequest(
            EngineControlRequest(requestID: "s1", controllerEpoch: 1, action: "fleet_cache_status")
        )
        XCTAssertTrue(preStatusResp.ok)
        let preObj = try JSONSerialization.jsonObject(with: try XCTUnwrap(preStatusResp.payloadJSON)) as? [String: Any]
        XCTAssertEqual(preObj?["ready"] as? Bool, false)

        let disabledConfig = KVDiskCacheConfig(
            enabled: false,
            directory: dir.appendingPathComponent("kv-cache", isDirectory: true).path
        )
        let attached = await MalibuEngineServeCommand.configureEngineKVDiskTier(
            config: disabledConfig,
            modelRuntime: runtime,
            keychain: KVInMemoryKeychain()
        )
        XCTAssertNil(attached)
        let purgeReady = await runtime.isFleetCachePurgeReady()
        XCTAssertTrue(purgeReady)

        let postSnap = await bridge.currentEngineSnapshot()
        XCTAssertEqual(postSnap.fleetCachePurgeReady, true)
        let postStatusResp = await bridge.handleControlRequest(
            EngineControlRequest(requestID: "s2", controllerEpoch: 1, action: "fleet_cache_status")
        )
        XCTAssertTrue(postStatusResp.ok)
        let postObj = try JSONSerialization.jsonObject(with: try XCTUnwrap(postStatusResp.payloadJSON)) as? [String: Any]
        XCTAssertEqual(postObj?["ready"] as? Bool, true)

        let purgeArgs = try JSONSerialization.data(withJSONObject: ["key": "conv-disabled-test"])
        let purgeResp = await bridge.handleControlRequest(
            EngineControlRequest(requestID: "p1", controllerEpoch: 1, action: "purge_fleet_conversation", argumentsJSON: purgeArgs)
        )
        XCTAssertTrue(purgeResp.ok)
        let purgeObj = try JSONSerialization.jsonObject(with: try XCTUnwrap(purgeResp.payloadJSON)) as? [String: Any]
        XCTAssertEqual(purgeObj?["purged"] as? Bool, true)
    }

    func testDrainingStatePreservedAcrossEngineDisconnectAndReconnect() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client,
            attachTimeoutSeconds: 3.0
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        await status.setState(.draining, reason: "autoupdate_to_1.8.50")
        server1.stop()
        for _ in 0..<40 {
            let s = await status.snapshot()
            if !s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let disconnectedSnap = await status.snapshot()
        XCTAssertEqual(disconnectedSnap.status, .draining)
        XCTAssertEqual(disconnectedSnap.transitionReason, "autoupdate_to_1.8.50")
        XCTAssertFalse(disconnectedSnap.modelLoaded)

        let delegate2 = MockSplitPhase2IPCDelegate()
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        defer { server2.stop() }

        for _ in 0..<80 {
            let s = await status.snapshot()
            if s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let reconnectedSnap = await status.snapshot()
        XCTAssertTrue(reconnectedSnap.modelLoaded)
        XCTAssertEqual(reconnectedSnap.status, .draining)
        XCTAssertEqual(reconnectedSnap.transitionReason, "autoupdate_to_1.8.50")
    }

    func testUpdaterEngineReloadSuppressesCLISelfSIGTERMOnDisconnect() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client,
            attachTimeoutSeconds: 0.4
        )
        let lostFlag = SplitPhase2LockedFlag()
        await remote.setConnectionLostHandler {
            lostFlag.set()
        }
        await remote.attachEventObserver()
        await remote.setUpdaterEngineReloadInProgress(true)

        server1.stop()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(lostFlag.value)

        await remote.setUpdaterEngineReloadInProgress(false)
        for _ in 0..<80 {
            if lostFlag.value { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(lostFlag.value)
    }

    func testAttachEventObserverAppliesCachedClientSnapshotPushedBeforeRegistration() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let staleAckHold = EngineRuntimeSnapshot(
            instanceID: "eng-l4",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "warm",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 0,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: Date().addingTimeInterval(30).timeIntervalSince1970
        )
        let freshPushHoldEnded = EngineRuntimeSnapshot(
            instanceID: "eng-l4",
            snapshotSequence: 2,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 2,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            privacyEligible: true,
            maxContextTokens: 8192,
            slotsTotal: 2,
            slotsFree: 2,
            cbSelfCheckAdmissionHoldActive: false
        )
        let sequenceDelegate = SequenceSplitPhase2IPCDelegate(snapshots: [staleAckHold, freshPushHoldEnded])
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: sequenceDelegate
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
        XCTAssertEqual(ack.snapshot?.snapshotSequence, 1)

        // Wait for the post-hello snapshot push (seq=2) to update client cache BEFORE observer registration.
        for _ in 0..<80 {
            if client.latestSnapshot()?.snapshotSequence == 2 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(client.latestSnapshot()?.snapshotSequence, 2)

        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client,
            attachTimeoutSeconds: 1.0
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        await status.syncRemoteRuntimeMetadata(
            modelID: staleAckHold.modelID,
            modelHash: nil,
            modelHashAlgorithm: nil,
            weightsManifestSHA256: nil,
            maxContextTokens: 8192,
            maxContextSource: nil,
            slotsTotal: 2,
            specDecodeDraftModelID: nil,
            specDecodeNumDraftTokens: nil,
            modelLoaded: true,
            cbSelfCheckAdmissionHoldActive: true,
            cbSelfCheckAdmissionHoldExpectedEndAt: Date().addingTimeInterval(30)
        )
        let holdBefore = await status.selfCheckAdmissionHoldStatus()
        XCTAssertTrue(holdBefore.active)

        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        let recovered = await status.snapshot()
        let holdAfter = await status.selfCheckAdmissionHoldStatus()
        XCTAssertEqual(recovered.status, .ready)
        XCTAssertEqual(recovered.slotsFree, 2)
        XCTAssertFalse(holdAfter.active)
    }

    func testOperatorPauseDisconnectResumeReconnectRestoresReady() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client,
            attachTimeoutSeconds: 3.0
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2)
        )
        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        // R3-M-1 Trace A: operator pause -> engine disconnect -> operator resume -> reconnect.
        await status.setOperatorPauseFence(true)
        let pausedSnap = await status.snapshot()
        XCTAssertEqual(pausedSnap.status, .unavailable)
        XCTAssertEqual(pausedSnap.transitionReason, "operator_paused")

        server1.stop()
        for _ in 0..<40 {
            let s = await status.snapshot()
            if !s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let disconnectedSnap = await status.snapshot()
        XCTAssertFalse(disconnectedSnap.modelLoaded)
        XCTAssertEqual(disconnectedSnap.status, .unavailable)
        XCTAssertEqual(disconnectedSnap.transitionReason, "operator_paused")

        await status.setOperatorPauseFence(false)
        await status.setState(.ready, reason: "operator_resumed")
        let resumedWhileDisconnected = await status.snapshot()
        XCTAssertEqual(resumedWhileDisconnected.status, .unavailable)

        let delegate2 = MockSplitPhase2IPCDelegate()
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        defer {
            server2.stop()
            withExtendedLifetime(delegate2) {}
        }

        for _ in 0..<80 {
            let s = await status.snapshot()
            if s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let reconnectedSnap = await status.snapshot()
        XCTAssertTrue(reconnectedSnap.modelLoaded)
        XCTAssertEqual(reconnectedSnap.status, .ready)
    }

    func testThermalReasonChangeDuringDisconnectStillRestoresReadyOnReconnect() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client,
            attachTimeoutSeconds: 3.0
        )
        let thermalGate = ThermalGate(stateProvider: SplitPhase2NominalThermalProvider())
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 8192, maxConcurrencyOverride: 2),
            thermalGate: thermalGate
        )
        await thermalGate.inject(state: .serious)
        _ = await status.snapshot()

        await remote.setProviderStatus(status)
        await remote.attachEventObserver()

        server1.stop()
        for _ in 0..<40 {
            let s = await status.snapshot()
            if !s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // R3-M-1 Trace B: thermal transition during disconnect overwrites transitionReason without changing state.
        await thermalGate.inject(state: .nominal)
        let midSnap = await status.snapshot()
        XCTAssertEqual(midSnap.status, .unavailable)
        XCTAssertEqual(midSnap.transitionReason, "thermal_recovered")

        let delegate2 = MockSplitPhase2IPCDelegate()
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        defer {
            server2.stop()
            withExtendedLifetime(delegate2) {}
        }

        for _ in 0..<80 {
            let s = await status.snapshot()
            if s.modelLoaded { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let reconnectedSnap = await status.snapshot()
        XCTAssertTrue(reconnectedSnap.modelLoaded)
        XCTAssertEqual(reconnectedSnap.status, .ready)
    }

    func testMaintenanceLeaseAndBoundedSuppressionDeadlineGovernCLISelfSIGTERM() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let leaseURL = dir.appendingPathComponent("lifecycle/lease.json")
        let leaseStore = ProviderLifecycleLeaseStore(url: leaseURL)
        let lease = try leaseStore.acquire(kind: .maintenance, operationID: "manual-update-r3-l1", duration: 120)

        let delegate1 = MockSplitPhase2IPCDelegate()
        let server1 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate1
        )
        try server1.start()

        let client1 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client1.connect()
        let remote1 = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack1.snapshot,
            client: client1,
            attachTimeoutSeconds: 0.3,
            maintenanceLeaseActive: {
                if case .valid(let record) = leaseStore.inspect(),
                   record.kind == .maintenance {
                    return true
                }
                return false
            }
        )
        let lost1 = SplitPhase2LockedFlag()
        await remote1.setConnectionLostHandler {
            lost1.set()
        }
        await remote1.attachEventObserver()

        server1.stop()
        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertFalse(lost1.value)

        _ = try leaseStore.clear(ifLeaseID: lease.leaseID)
        for _ in 0..<80 {
            if lost1.value { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(lost1.value)

        // R3-L-2: explicit suppression deadline expires on its own without a false toggle.
        let delegate2 = MockSplitPhase2IPCDelegate()
        let server2 = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate2
        )
        try server2.start()
        let client2 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack2 = try await client2.connect()
        let remote2 = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack2.snapshot,
            client: client2,
            attachTimeoutSeconds: 0.25
        )
        let lost2 = SplitPhase2LockedFlag()
        await remote2.setConnectionLostHandler {
            lost2.set()
        }
        await remote2.attachEventObserver()
        await remote2.setUpdaterEngineReloadInProgress(true, maxDurationSeconds: 0.25)

        server2.stop()
        for _ in 0..<80 {
            if lost2.value { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(lost2.value)
    }

    func testValidateStagedMalibuBundleVerifiesEmbeddedEngineParity() throws {
        let tempRoot = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        func buildAppBundle(
            at appURL: URL,
            fixture: CompatibilityManifestFixture,
            cliBytes: Data,
            engineBytes: Data?
        ) throws {
            let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
            let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
            let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": "tech.malibu.app",
                "CFBundleShortVersionString": fixture.malibuAppVersion,
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
            let manifestData = try Data(
                contentsOf: fixture.root.appendingPathComponent(CompatibilitySetManifest.fileName)
            )
            try manifestData.write(to: resourcesURL.appendingPathComponent(CompatibilitySetManifest.fileName))
            try cliBytes.write(to: macOSURL.appendingPathComponent("macprovider-cli"))
            if let engineBytes {
                try engineBytes.write(to: macOSURL.appendingPathComponent("malibu-engine"))
            }
        }

        // Stage B bundle with matching Contents/MacOS/malibu-engine passes.
        let stageBDir = tempRoot.appendingPathComponent("stage-b", isDirectory: true)
        try FileManager.default.createDirectory(at: stageBDir, withIntermediateDirectories: true)
        let stageBFixture = try CompatibilityManifestFixture(
            root: stageBDir,
            populateResources: true,
            includeEngine: true
        )
        let stageBManifest = try CompatibilitySetManifest.loadValidated(
            from: stageBDir,
            expectedProviderVersion: stageBFixture.providerCLIVersion,
            publicKeyPEM: stageBFixture.privateKey.publicKey.pemRepresentation
        )
        let cliBytes = Data("cli-binary-bytes".utf8)
        let stageBCLI = stageBDir.appendingPathComponent("macprovider-cli")
        try cliBytes.write(to: stageBCLI)
        let engineBytes = try Data(contentsOf: stageBDir.appendingPathComponent("malibu-engine"))
        let stageBApp = tempRoot.appendingPathComponent("MalibuStageB.app", isDirectory: true)
        try buildAppBundle(at: stageBApp, fixture: stageBFixture, cliBytes: cliBytes, engineBytes: engineBytes)
        XCTAssertNoThrow(try SelfUpdate.validateStagedMalibuBundleForTest(
            stageBApp,
            compatibilityManifest: stageBManifest,
            newBinary: stageBCLI
        ))

        // Stage B bundle with tampered or missing Contents/MacOS/malibu-engine fails.
        let embeddedEngine = stageBApp.appendingPathComponent("Contents/MacOS/malibu-engine")
        try Data("tampered-engine".utf8).write(to: embeddedEngine)
        XCTAssertThrowsError(try SelfUpdate.validateStagedMalibuBundleForTest(
            stageBApp,
            compatibilityManifest: stageBManifest,
            newBinary: stageBCLI
        ))
        try FileManager.default.removeItem(at: embeddedEngine)
        XCTAssertThrowsError(try SelfUpdate.validateStagedMalibuBundleForTest(
            stageBApp,
            compatibilityManifest: stageBManifest,
            newBinary: stageBCLI
        ))

        // Stage A bundle carrying an unexpected Contents/MacOS/malibu-engine fails.
        let stageADir = tempRoot.appendingPathComponent("stage-a", isDirectory: true)
        try FileManager.default.createDirectory(at: stageADir, withIntermediateDirectories: true)
        let stageAFixture = try CompatibilityManifestFixture(
            root: stageADir,
            populateResources: true,
            includeEngine: false
        )
        let stageAManifest = try CompatibilitySetManifest.loadValidated(
            from: stageADir,
            expectedProviderVersion: stageAFixture.providerCLIVersion,
            publicKeyPEM: stageAFixture.privateKey.publicKey.pemRepresentation
        )
        let stageACLI = stageADir.appendingPathComponent("macprovider-cli")
        try cliBytes.write(to: stageACLI)
        let stageAApp = tempRoot.appendingPathComponent("MalibuStageA.app", isDirectory: true)
        try buildAppBundle(at: stageAApp, fixture: stageAFixture, cliBytes: cliBytes, engineBytes: engineBytes)
        XCTAssertThrowsError(try SelfUpdate.validateStagedMalibuBundleForTest(
            stageAApp,
            compatibilityManifest: stageAManifest,
            newBinary: stageACLI
        ))
    }
}

private struct SplitPhase2NominalThermalProvider: ThermalStateProviding {
    func currentThermalState() -> ProcessInfo.ThermalState { .nominal }
}

private final class SequenceSplitPhase2IPCDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [EngineRuntimeSnapshot]
    private var index = 0

    init(snapshots: [EngineRuntimeSnapshot]) {
        self.snapshots = snapshots
    }

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let snap = snapshots[min(index, snapshots.count - 1)]
        if index + 1 < snapshots.count {
            index += 1
        }
        return snap
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        EngineControlResponse(requestID: request.requestID, ok: true)
    }

    func runInferenceStream(
        _ request: EngineInferRequest,
        streamID: UInt64,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) async -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) async -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete {
        EngineInferComplete(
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

private final class Phase2LockedCapacityEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [RequestCapacityTransitionSnapshot] = []
    var items: [RequestCapacityTransitionSnapshot] {
        lock.lock(); defer { lock.unlock() }; return entries
    }
    func append(_ snap: RequestCapacityTransitionSnapshot) {
        lock.lock(); entries.append(snap); lock.unlock()
    }
}

private final class Phase2LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

private final class SplitPhase2LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

private final class MockSplitPhase2IPCDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    private let kvPurgeUnavailable: Bool
    private let kvPurgeOKEntriesRemoved: Int?
    private let kvPurgeOKBytesFreed: Int?
    private let allowSwitchModel: Bool
    private let customSnapshot: EngineRuntimeSnapshot?

    init(
        kvPurgeUnavailable: Bool = false,
        kvPurgeOKEntriesRemoved: Int? = nil,
        kvPurgeOKBytesFreed: Int? = nil,
        allowSwitchModel: Bool = false,
        customSnapshot: EngineRuntimeSnapshot? = nil
    ) {
        self.kvPurgeUnavailable = kvPurgeUnavailable
        self.kvPurgeOKEntriesRemoved = kvPurgeOKEntriesRemoved
        self.kvPurgeOKBytesFreed = kvPurgeOKBytesFreed
        self.allowSwitchModel = allowSwitchModel
        self.customSnapshot = customSnapshot
    }

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        customSnapshot ?? EngineRuntimeSnapshot(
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
        if kvPurgeUnavailable && request.action == "kv_cache_purge" {
            let payload = Data(#"{"status":"unavailable","entries_removed":0,"bytes_freed":0,"detail":"disk_tier_disabled"}"#.utf8)
            return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)
        }
        if request.action == "kv_cache_purge",
           let entries = kvPurgeOKEntriesRemoved,
           let bytes = kvPurgeOKBytesFreed {
            let payload = Data(#"{"status":"purge_ok","entries_removed":\#(entries),"bytes_freed":\#(bytes)}"#.utf8)
            return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)
        }
        if allowSwitchModel && request.action == "switch_model" {
            return EngineControlResponse(requestID: request.requestID, ok: true)
        }
        return EngineControlResponse(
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

private final class SplitPhase2StreamingDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        EngineRuntimeSnapshot(
            instanceID: "eng-stream",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "ready",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            slotsTotal: 1,
            slotsFree: 1
        )
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        EngineControlResponse(requestID: request.requestID, ok: true)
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
        await onChunk(EngineInferChunk(seq: 0, kind: .content, text: "partial token chunk "))
        for _ in 0..<80 {
            if shouldCancel() {
                throw CancellationError()
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return EngineInferComplete(
            content: "partial token chunk done",
            finishReason: "stop",
            promptTokens: 8,
            completionTokens: 4,
            modelHashObserved: nil,
            settlementDisposition: "eligible_owner"
        )
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {}
}
