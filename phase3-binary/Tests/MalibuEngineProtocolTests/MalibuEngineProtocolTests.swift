import Darwin
import Foundation
import NIOCore
import NIOEmbedded
import XCTest
@testable import MalibuEngineProtocol

final class MalibuEngineProtocolTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        // Darwin sockaddr_un.sun_path is limited to 104 bytes; use /tmp with a short suffix.
        let dir = URL(fileURLWithPath: "/tmp/mp-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func testFramingRoundTripAndBounds() throws {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        try channel.pipeline.addHandlers([
            ByteToMessageHandler(EngineFrameDecoder()),
            MessageToByteHandler(EngineFrameEncoder())
        ]).wait()

        let payload = Data("{\"hello\":\"world\"}".utf8)
        let frame = EngineWireFrame(streamID: 42, opcode: .inferChunk, flags: [.endOfStream], payload: payload)
        try channel.writeOutbound(frame)
        var encoded: ByteBuffer = try XCTUnwrap(channel.readOutbound())
        try channel.writeInbound(encoded)
        let decoded: EngineWireFrame = try XCTUnwrap(channel.readInbound())
        XCTAssertEqual(decoded, frame)

        // Reject oversized payload header cleanly.
        var bad = channel.allocator.buffer(capacity: 14)
        bad.writeInteger(UInt32(EngineWireFrame.maxPayloadBytes + 1))
        bad.writeInteger(UInt64(1))
        bad.writeInteger(EngineFrameOpcode.ping.rawValue)
        bad.writeInteger(UInt8(0))
        XCTAssertThrowsError(try channel.writeInbound(bad))
        encoded.clear()
    }

    func testAuditTokenVerificationRejectsUIDMismatchAndBadTeam() throws {
        var token = audit_token_t()
        // token.val.1 is EUID.
        token.val.1 = UInt32(bitPattern: Int32(geteuid() + 1))
        token.val.5 = UInt32(bitPattern: getpid())
        XCTAssertThrowsError(try EnginePeerAuthenticator.verifyAuditToken(
            token,
            expectedSignedIdentifier: EnginePeerSigningIdentifiers.cli,
            expectedEUID: geteuid(),
            localTeamIDOverride: .some(nil)
        )) { error in
            guard case EnginePeerAuthError.uidMismatch = error else {
                return XCTFail("Expected uidMismatch, got \(error)")
            }
        }

        // Same EUID with simulated Developer ID team rejects unsigned/mismatched current process.
        token.val.1 = UInt32(bitPattern: Int32(geteuid()))
        XCTAssertThrowsError(try EnginePeerAuthenticator.verifyAuditToken(
            token,
            expectedSignedIdentifier: "live.malibu.nonexistent.id",
            expectedEUID: geteuid(),
            localTeamIDOverride: .some("YF7XNRJUG4")
        ))
    }

    func testExternalTenantStoreAuthPermissionsAndKVNamespacing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tenantsURL = dir.appendingPathComponent("external-tenants.json")
        let token = "antseed_secret_token_123"
        let hash = EngineExternalTenantStore.sha256Hex(token: token)
        let hashUpper = hash.uppercased()
        let disabledToken = "disabled_secret_token"
        let disabledHash = EngineExternalTenantStore.sha256Hex(token: disabledToken)
        let json = """
        {"tenants":[
          {"tenant_id":" antseed ","token_sha256":"\(hashUpper)","max_slots":0,"rpm_cap":10,"enabled":true},
          {"tenant_id":"disabled-t","token_sha256":"\(disabledHash)","max_slots":1,"enabled":false}
        ]}
        """
        try json.write(to: tenantsURL, atomically: true, encoding: .utf8)

        // 0644 permissions must be rejected fail-closed.
        _ = chmod(tenantsURL.path, 0o644)
        XCTAssertThrowsError(try EngineExternalTenantStore.loadIfPresent(at: tenantsURL))

        // 0600 loads cleanly, normalizes specs, and rejects disabled tenants.
        _ = chmod(tenantsURL.path, 0o600)
        let store = try EngineExternalTenantStore.loadIfPresent(at: tenantsURL)
        let tenant = try XCTUnwrap(store.authenticate(bearerToken: token))
        XCTAssertEqual(tenant.tenantID, "antseed")
        XCTAssertEqual(tenant.maxSlots, 1)
        XCTAssertNil(store.authenticate(bearerToken: disabledToken))
        XCTAssertNil(store.authenticate(bearerToken: "wrong_token"))

        let key1 = EngineExternalTenantStore.namespacedConversationKey("conv_abc", tenantID: "antseed")
        XCTAssertNotNil(key1)
        XCTAssertTrue(key1?.hasPrefix("conv:ext-") == true)
        XCTAssertTrue(key1?.hasSuffix(":conv_abc") == true)
        XCTAssertNotEqual(
            EngineExternalTenantStore.namespacedConversationKey("x", tenantID: "a:b"),
            EngineExternalTenantStore.namespacedConversationKey("x", tenantID: "a_b")
        )
    }

    func testStaleControllerEpochIsRejectedByServer() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockEngineIPCDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        let client1 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client1.connect()
        XCTAssertEqual(ack1.controllerEpoch, 1)

        let client1Disconnected = LockedFlag()
        client1.setDisconnectHandler {
            client1Disconnected.set()
        }

        // M3: A second attaching CLI without explicit forceTakeover must be refused
        // without disconnecting the active serving controller.
        let unforcedClient = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        do {
            _ = try await unforcedClient.connect()
            XCTFail("Expected controller_already_attached rejection without forceTakeover")
        } catch let EngineIPCClientError.handshakeRejected(reason) {
            XCTAssertEqual(reason, "controller_already_attached")
        }
        XCTAssertFalse(client1Disconnected.value)
        _ = try await client1.control(action: "snapshot", timeoutSeconds: 2)

        // Explicit forceTakeover succeeds, takes epoch 2, and disconnects client1 cleanly.
        let client2 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack2 = try await client2.connect(forceTakeover: true)
        XCTAssertEqual(ack2.controllerEpoch, 2)
        defer { Task { await client2.detach(keepWarm: true) } }

        // Superseded client1 cannot run control commands or streams anymore and saw disconnect.
        do {
            _ = try await client1.control(action: "snapshot", timeoutSeconds: 2)
            XCTFail("superseded client1 must fail")
        } catch {
            // expected streamClosed or stale_controller_epoch
        }
        for _ in 0..<20 where !client1Disconnected.value {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(client1Disconnected.value)
    }

    func testSingleSlotExternalTenantYieldsToContendedMalibuBuyer() async throws {
        let token = "antseed_tok"
        let spec = EngineTenantSpec(
            tenantID: "antseed",
            tokenSHA256: EngineExternalTenantStore.sha256Hex(token: token),
            maxSlots: 1,
            rpmCap: 2,
            enabled: true
        )
        let store = EngineExternalTenantStore(specs: [spec])
        let arbiter = EngineAdmissionArbiter(
            totalSlots: 1,
            reservedMalibuSlots: 1,
            singleSlotMalibuYieldWindowSeconds: 5.0,
            tenantStore: store
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Idle GPU allows Tier 1 external request.
        guard case .admitted(let extLease1) = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0) else {
            return XCTFail("Expected initial Tier 1 external admission on idle single-slot GPU")
        }

        // Tier 0 Malibu arrives and contends while Tier 1 holds the sole slot.
        let malibuContended = await arbiter.admitMalibu(preemptLocal: {}, now: t0.addingTimeInterval(0.5))
        XCTAssertNil(malibuContended)

        // External finishes at t0 + 1.0 -> single-slot yield window holds until t0 + 6.0.
        await arbiter.release(extLease1, completed: true, promptTokens: 10, completionTokens: 5, now: t0.addingTimeInterval(1.0))

        // Queued external retry at t0 + 2.0 must be rejected .capacityBusy WITHOUT burning RPM or requestsFailed (L7).
        let extRetry = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0.addingTimeInterval(2.0))
        XCTAssertEqual(extRetry, .rejected(.capacityBusy))
        let usageAfterYieldReject = try XCTUnwrap(store.usageSnapshot(for: "antseed"))
        XCTAssertEqual(usageAfterYieldReject.requestsFailed, 0)
        XCTAssertEqual(usageAfterYieldReject.requestsRejectedBusy, 1)

        // Contended Malibu buyer now acquires the freed slot at t0 + 2.0.
        let malibuAdmitted = await arbiter.admitMalibu(preemptLocal: {}, now: t0.addingTimeInterval(2.0))
        XCTAssertNotNil(malibuAdmitted)
        if let malibuAdmitted {
            await arbiter.release(malibuAdmitted, now: t0.addingTimeInterval(3.0))
        }

        // After yield window passes and Malibu is idle (t0 + 7.0), external admits again (proving RPM was not burned).
        guard case .admitted(let extLease2) = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0.addingTimeInterval(7.0)) else {
            return XCTFail("Expected Tier 1 external admission after Malibu released and yield window elapsed")
        }
        await arbiter.release(extLease2, completed: true, now: t0.addingTimeInterval(8.0))
    }

    func testSingleSlotExternalReleaseEnforcesUnconditionalMalibuCooldownWithoutPriorBuyerRefusal() async throws {
        let token = "antseed_tok_f1"
        let spec = EngineTenantSpec(
            tenantID: "antseed",
            tokenSHA256: EngineExternalTenantStore.sha256Hex(token: token),
            maxSlots: 1,
            rpmCap: 2,
            enabled: true
        )
        let store = EngineExternalTenantStore(specs: [spec])
        let arbiter = EngineAdmissionArbiter(
            totalSlots: 1,
            reservedMalibuSlots: 1,
            singleSlotMalibuYieldWindowSeconds: 5.0,
            tenantStore: store
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        guard case .admitted(let extLease1) = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0) else {
            return XCTFail("Expected initial Tier 1 external admission on idle single-slot GPU")
        }

        // External finishes WITHOUT any prior admitMalibu call (the coordinator held off at slotsFree == 0).
        await arbiter.release(extLease1, completed: true, promptTokens: 12, completionTokens: 6, now: t0.addingTimeInterval(1.0))
        let freeAfterRelease = await arbiter.malibuSlotsFree
        XCTAssertEqual(freeAfterRelease, 1)

        // Back-to-back external retry at t0 + 1.1 must be rejected .capacityBusy during cool-off without burning RPM (L7).
        let extImmediateRetry = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0.addingTimeInterval(1.1))
        XCTAssertEqual(extImmediateRetry, .rejected(.capacityBusy))
        let usage = try XCTUnwrap(store.usageSnapshot(for: "antseed"))
        XCTAssertEqual(usage.requestsFailed, 0)
        XCTAssertEqual(usage.requestsRejectedBusy, 1)

        // Newly routed Malibu buyer succeeds on the first try with zero 503 refusals.
        let malibuFirstTry = await arbiter.admitMalibu(preemptLocal: {}, now: t0.addingTimeInterval(1.2))
        XCTAssertNotNil(malibuFirstTry)
        if let malibuFirstTry {
            await arbiter.release(malibuFirstTry, now: t0.addingTimeInterval(2.0))
        }

        // Once cool-off expires at t0 + 6.5 (no Malibu waiting), external can admit again cleanly.
        guard case .admitted(let extLease2) = await arbiter.admitExternal(tenant: spec, preemptLocal: {}, now: t0.addingTimeInterval(6.5)) else {
            return XCTFail("Expected Tier 1 external admission after single-slot cool-off elapsed")
        }
        await arbiter.release(extLease2, completed: true, now: t0.addingTimeInterval(7.0))
    }

    func testControlRequestCancelReachesServerHandler() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockEngineIPCDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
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
        _ = try await client.connect()
        defer { Task { await client.detach(keepWarm: true) } }

        // Trigger caller cancellation via shouldCancel closure and confirm server sees controlCancel.
        let callerCancelled = LockedFlag()
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            callerCancelled.set()
        }
        do {
            _ = try await client.control(action: "cancellable_wait", timeoutSeconds: 5, shouldCancel: { callerCancelled.value })
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        for _ in 0..<40 where !delegate.controlObservedCancel.value {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(delegate.controlObservedCancel.value)
    }

    func testThreeTierAdmissionArbiterPolicies() async throws {
        let token = "antseed_tok"
        let spec = EngineTenantSpec(
            tenantID: "antseed",
            tokenSHA256: EngineExternalTenantStore.sha256Hex(token: token),
            maxSlots: 1,
            enabled: true
        )
        let store = EngineExternalTenantStore(specs: [spec])
        let arbiter = EngineAdmissionArbiter(totalSlots: 2, reservedMalibuSlots: 1, tenantStore: store)

        let preempted = LockedFlag()
        // Tier 2 local occupies 1 slot.
        let local1 = await arbiter.admitLocal()
        XCTAssertNotNil(local1)

        // Tier 1 external admits into unreserved slot (total=2, reserved=1 -> allowed=1), preempts local if needed.
        let extResult = await arbiter.admitExternal(tenant: spec, preemptLocal: { preempted.set() })
        guard case .admitted(let extLease) = extResult else {
            return XCTFail("Expected Tier 1 admission, got \(extResult)")
        }
        let occupied1 = await arbiter.externalSlotsOccupied
        let free1 = await arbiter.malibuSlotsFree
        XCTAssertEqual(occupied1, 1)
        XCTAssertEqual(free1, 1)

        // Second Tier 1 request for same tenant hits max_slots = 1 cleanly.
        let extResult2 = await arbiter.admitExternal(tenant: spec, preemptLocal: {})
        XCTAssertEqual(extResult2, .rejected(.slotLimitReached))

        // Tier 0 Malibu arrives: preempts Tier 2 local, NEVER aborts admitted Tier 1!
        let malibuLease = await arbiter.admitMalibu(preemptLocal: { preempted.set() })
        XCTAssertNotNil(malibuLease)
        XCTAssertTrue(preempted.value)
        let occupied2 = await arbiter.externalSlotsOccupied
        let free2 = await arbiter.malibuSlotsFree
        XCTAssertEqual(occupied2, 1)
        XCTAssertEqual(free2, 0)

        await arbiter.release(extLease, completed: true, promptTokens: 100, completionTokens: 50)
        if let malibuLease { await arbiter.release(malibuLease) }
        if let local1 { await arbiter.release(local1) }
        let usage = store.usageSnapshot(for: "antseed")
        XCTAssertEqual(usage?.requestsCompleted, 1)
        XCTAssertEqual(usage?.promptTokensTotal, 100)
        XCTAssertEqual(usage?.completionTokensTotal, 50)
    }

    func testIPCServerAndClientHandshakeControlAndStreamCancelWithoutReload() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")

        let delegate = MockEngineIPCDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        // Socket must be 0600.
        var st = stat()
        XCTAssertEqual(stat(sockURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Wrong nonce fails closed.
        let badClient = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: dir.appendingPathComponent("wrong.nonce"),
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let wrongNonce = String(repeating: "a", count: 64)
        try wrongNonce.write(to: dir.appendingPathComponent("wrong.nonce"), atomically: true, encoding: .utf8)
        _ = chmod(dir.appendingPathComponent("wrong.nonce").path, 0o600)
        do {
            _ = try await badClient.connect()
            XCTFail("Expected wrong nonce rejection")
        } catch {
            // Expected.
        }

        // Valid client connects, streams tokens, detaches warm, and a second client attaches with epoch + 1.
        let client1 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack1 = try await client1.connect()
        XCTAssertTrue(ack1.accepted)
        XCTAssertEqual(ack1.controllerEpoch, 1)
        XCTAssertEqual(ack1.snapshot?.modelID, "mlx-community/Qwen3-8B-4bit")

        let received = LockedStrings()
        let complete = try await client1.runInferenceStream(
            tier: .paidMalibu,
            isLocal: false,
            stream: true,
            requestID: "req-1",
            model: "mlx-community/Qwen3-8B-4bit",
            rawRequestJSON: Data("{}".utf8),
            conversationKey: nil,
            conversationCacheOnly: false,
            ingestProvenance: "relay",
            isRelayBlind: false,
            onAdmitted: { _ in },
            onChunk: { chunk in
                if let text = chunk.text { received.append(text) }
            },
            shouldCancel: { false }
        )
        XCTAssertEqual(received.joined(), "hello world")
        XCTAssertEqual(complete.content, "hello world")

        await client1.detach(keepWarm: true)
        XCTAssertTrue(delegate.keptWarmOnDetach)

        let client2 = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.321",
            localTeamIDOverride: .some(nil)
        )
        let ack2 = try await client2.connect()
        XCTAssertTrue(ack2.accepted)
        XCTAssertEqual(ack2.controllerEpoch, 2)
        await client2.detach(keepWarm: true)
    }

    func testEngineRuntimeSnapshotVerifiedArtifactSHA256RoundTrips() throws {
        let sha = String(repeating: "a", count: 64)
        let snapshot = EngineRuntimeSnapshot(
            instanceID: "engine-sha-test",
            snapshotSequence: 7,
            pid: 4242,
            binaryVersion: "1.8.320",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            uptimeSeconds: 12,
            state: "warm",
            modelID: "aug11/Inkling-2-Mini-oQ4e-mtp-uncensored",
            modelLoaded: true,
            engineTeamID: "YF7XNRJUG4",
            engineSigningIdentifier: EnginePeerSigningIdentifiers.engine,
            privacyEligible: true,
            fleetCachePurgeReady: true,
            verifiedArtifactSHA256: sha
        )
        let encoded = try EngineJSONCodec.encode(snapshot)
        let decoded = try EngineJSONCodec.decode(EngineRuntimeSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.verifiedArtifactSHA256, sha)
        XCTAssertEqual(decoded.snapshotSequence, 7)
        XCTAssertEqual(decoded.engineTeamID, "YF7XNRJUG4")
        XCTAssertEqual(decoded.engineSigningIdentifier, EnginePeerSigningIdentifiers.engine)
        XCTAssertEqual(decoded.privacyEligible, true)
        XCTAssertEqual(decoded.fleetCachePurgeReady, true)
        XCTAssertEqual(decoded.statusJSONObject()["verified_artifact_sha256"] as? String, sha)
        XCTAssertEqual(decoded.statusJSONObject()["snapshot_seq"] as? UInt64, 7)
        XCTAssertEqual(decoded.statusJSONObject()["privacy_eligible"] as? Bool, true)
    }

    func testF10PreparePrivateSocketDirectoryRejectsNon0700() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("loose-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = chmod(sub.path, 0o755)
        XCTAssertThrowsError(try EnginePeerAuthenticator.preparePrivateSocketDirectory(sub))

        _ = chmod(sub.path, 0o700)
        XCTAssertNoThrow(try EnginePeerAuthenticator.preparePrivateSocketDirectory(sub))
    }

    func testF6SelfSigningModeFailsClosedOnInvalidOverride() {
        let mode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: .some("BAD"))
        guard case .signedSelfVerificationFailed = mode else {
            return XCTFail("Expected signedSelfVerificationFailed for invalid team override, got \(mode)")
        }
        let devMode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: .some(nil))
        XCTAssertEqual(devMode, .unsignedDev)
    }

    func testNonHardenedSelfSigningClassificationHandlesAppleSiliconAdhocFlags() {
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0x2202_0201,
                staticCodeFlags: 0x0002_0002,
                observedTeamID: nil
            ),
            .unsignedDev
        )
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0x2200_0201,
                staticCodeFlags: 0x0000_0002,
                observedTeamID: nil
            ),
            .unsignedDev
        )
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0,
                staticCodeFlags: nil,
                observedTeamID: nil
            ),
            .unsignedDev
        )
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0x2200_0201,
                staticCodeFlags: 0x0000_0000,
                observedTeamID: "YF7XNRJUG4"
            ),
            .signedSelfVerificationFailed("non_hardened_signed_binary_invalid")
        )
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0x2200_0201,
                staticCodeFlags: 0x0000_0000,
                observedTeamID: nil
            ),
            .signedSelfVerificationFailed("non_hardened_signed_binary_invalid")
        )
        XCTAssertEqual(
            EnginePeerAuthenticator.classifyNonHardenedSelfSigningMode(
                kernelCSFlags: 0x2200_0201,
                staticCodeFlags: 0x0000_0002,
                observedTeamID: "YF7XNRJUG4"
            ),
            .signedSelfVerificationFailed("non_hardened_signed_binary_invalid")
        )
    }

    func testF9ExternalTenantStoreCountsFailedTokensAndPrunesRPMTimestampsWhenNilCap() throws {
        let token = "tok_f9"
        let spec = EngineTenantSpec(
            tenantID: "tenant-f9",
            tokenSHA256: EngineExternalTenantStore.sha256Hex(token: token),
            maxSlots: 2,
            rpmCap: nil,
            tpmCap: 100,
            enabled: true
        )
        let store = EngineExternalTenantStore(specs: [spec])
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(store.tryReserveSlot(for: spec, now: now))
        // Failed request still consumes tokens against tpm_cap (F-9).
        store.releaseSlot(
            tenantID: spec.tenantID,
            completed: false,
            promptTokens: 50,
            completionTokens: 55,
            now: now.addingTimeInterval(1)
        )
        XCTAssertEqual(store.tryReserveSlot(for: spec, now: now.addingTimeInterval(2)), .rateLimitTPM)
    }

    func testPreAuthPayloadLimitRejectsOversizedHelloFrame() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockEngineIPCDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = sockURL.path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, buf.count - 1)
            }
        }
        let connectRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connectRC, 0)

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }

        // Frame header claiming 70_000 bytes > maxPreAuthPayloadBytes (65_536) before authentication.
        var header = Data(count: 14)
        var lenBE = UInt32(70_000).bigEndian
        memcpy(&header[0], &lenBE, 4)
        header[12] = EngineFrameOpcode.hello.rawValue
        _ = header.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, header.count, 0) }
        let junk = Data(repeating: 0x41, count: 1024)
        _ = junk.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, junk.count, 0) }

        var readBuf = [UInt8](repeating: 0, count: 256)
        var totalBytes = 0
        var sawClose = false
        for _ in 0..<8 {
            let n = Darwin.recv(fd, &readBuf, readBuf.count, 0)
            if n <= 0 {
                sawClose = (n == 0)
                break
            }
            totalBytes += n
            if totalBytes > 512 {
                break
            }
        }
        XCTAssertTrue(sawClose, "Server must close connection on oversized pre-auth frame (drained \(totalBytes) bytes)")
    }

    private func encodeWireFrame(_ frame: EngineWireFrame) -> Data {
        var data = Data()
        var len = UInt32(frame.payload.count).bigEndian
        var sid = frame.streamID.bigEndian
        data.append(Data(bytes: &len, count: 4))
        data.append(Data(bytes: &sid, count: 8))
        data.append(frame.opcode.rawValue)
        data.append(frame.flags.rawValue)
        data.append(frame.payload)
        return data
    }

    private func readNextWireFrame(fd: Int32) throws -> EngineWireFrame {
        func readExact(_ count: Int) throws -> Data {
            var out = Data()
            out.reserveCapacity(count)
            var buf = [UInt8](repeating: 0, count: count)
            while out.count < count {
                let remaining = count - out.count
                let n = Darwin.recv(fd, &buf, remaining, 0)
                if n <= 0 {
                    throw EngineIPCClientError.streamClosed
                }
                out.append(contentsOf: buf.prefix(n))
            }
            return out
        }
        let header = try readExact(14)
        let length = header.withUnsafeBytes { ptr in
            UInt32(bigEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        }
        let streamID = header.withUnsafeBytes { ptr in
            UInt64(bigEndian: ptr.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        guard let opcode = EngineFrameOpcode(rawValue: header[12]) else {
            throw EngineFramingError.unknownOpcode(header[12])
        }
        let flags = EngineFrameFlags(rawValue: header[13])
        let payload = length > 0 ? try readExact(Int(length)) : Data()
        return EngineWireFrame(streamID: streamID, opcode: opcode, flags: flags, payload: payload)
    }

    private func connectRawUnixSocket(to sockURL: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = sockURL.path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, buf.count - 1)
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw EngineIPCClientError.streamClosed
        }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        return fd
    }

    func testEarlyInferCancelBeforeInferStartCancelsStreamImmediately() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = EarlyCancelDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            expectedClientIdentifier: EnginePeerSigningIdentifiers.cli,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        let nonce = try String(contentsOf: nonceURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fd = try connectRawUnixSocket(to: sockURL)
        defer { Darwin.close(fd) }

        let clientNonce = EnginePeerAuthenticator.generateRandomHex(byteCount: 32)
        let helloReq = EngineHelloRequest(
            cliVersion: "1.8.320",
            cliPID: Int(getpid()),
            authNonceHex: nonce,
            clientNonceHex: clientNonce
        )
        let helloData = encodeWireFrame(EngineWireFrame(streamID: 0, opcode: .hello, payload: try EngineJSONCodec.encode(helloReq)))
        _ = helloData.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, helloData.count, 0) }

        let challengeFrame = try readNextWireFrame(fd: fd)
        XCTAssertEqual(challengeFrame.opcode, .helloChallenge)
        let challenge = try EngineJSONCodec.decode(EngineHelloChallenge.self, from: challengeFrame.payload)
        let keyMaterial = Data(nonce.utf8)
        let mac = EnginePeerAuthenticator.computeHandshakeMAC(
            keyMaterial: keyMaterial,
            serverChallengeHex: challenge.serverChallengeHex,
            clientNonceHex: clientNonce,
            cliPID: Int(getpid()),
            enginePID: challenge.enginePID,
            protocolVersion: EngineProtocolConstants.protocolVersion
        )
        let respData = encodeWireFrame(EngineWireFrame(
            streamID: 0,
            opcode: .helloResponse,
            payload: try EngineJSONCodec.encode(EngineHelloResponse(responseMACHex: mac, cliPID: Int(getpid())))
        ))
        _ = respData.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, respData.count, 0) }
        let ackFrame = try readNextWireFrame(fd: fd)
        XCTAssertEqual(ackFrame.opcode, .helloAck)
        let ack = try EngineJSONCodec.decode(EngineHelloAck.self, from: ackFrame.payload)
        XCTAssertTrue(ack.accepted)

        // Send inferCancel BEFORE inferStart for stream 77.
        let cancelFrame = encodeWireFrame(EngineWireFrame(streamID: 77, opcode: .inferCancel, flags: [.endOfStream], payload: Data()))
        _ = cancelFrame.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, cancelFrame.count, 0) }
        try await Task.sleep(nanoseconds: 50_000_000)

        let inferReq = EngineInferRequest(
            controllerEpoch: ack.controllerEpoch,
            tier: .paidMalibu,
            isLocal: false,
            stream: true,
            requestID: "early-cancel-req",
            model: "mlx-community/Test-Model",
            rawRequestJSON: Data("{}".utf8)
        )
        let startFrame = encodeWireFrame(EngineWireFrame(streamID: 77, opcode: .inferStart, payload: try EngineJSONCodec.encode(inferReq)))
        _ = startFrame.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, startFrame.count, 0) }

        var inferErr: EngineInferError?
        for _ in 0..<6 {
            let f = try readNextWireFrame(fd: fd)
            if f.opcode == .inferError {
                inferErr = try EngineJSONCodec.decode(EngineInferError.self, from: f.payload)
                break
            }
        }
        XCTAssertEqual(inferErr?.code, "request_cancelled")
        XCTAssertEqual(inferErr?.cancelled, true)
        XCTAssertFalse(delegate.didInvokeInference.value, "Early-cancelled stream must short-circuit before invoking runInferenceStream")
    }

    func testPreAuth64KiBDecoderCapRejectsBefore32MiBBufferingAndRaisesPostAuth() throws {
        let decoder = EngineFrameDecoder(initialMaxPayloadBytes: 65_536)
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        try channel.pipeline.addHandler(ByteToMessageHandler(decoder)).wait()

        // 65_537 bytes exceeds default pre-auth 64 KiB cap immediately on header inspection.
        var headerBuf = channel.allocator.buffer(capacity: 14)
        headerBuf.writeInteger(UInt32(65_537))
        headerBuf.writeInteger(UInt64(0))
        headerBuf.writeInteger(EngineFrameOpcode.hello.rawValue)
        headerBuf.writeInteger(UInt8(0))
        XCTAssertThrowsError(try channel.writeInbound(headerBuf)) { error in
            XCTAssertEqual(error as? EngineFramingError, .payloadTooLarge(65_537))
        }

        // Fresh decoder raised post-auth accepts 70_000-byte payload.
        let postAuthDecoder = EngineFrameDecoder(initialMaxPayloadBytes: 65_536)
        let postChannel = EmbeddedChannel()
        defer { _ = try? postChannel.finish() }
        try postChannel.pipeline.addHandler(ByteToMessageHandler(postAuthDecoder)).wait()
        postAuthDecoder.raiseMaxPayloadBytes(EngineWireFrame.maxPayloadBytes)
        let bigPayload = Data(repeating: 0x42, count: 70_000)
        var okBuf = postChannel.allocator.buffer(capacity: 14 + bigPayload.count)
        okBuf.writeInteger(UInt32(bigPayload.count))
        okBuf.writeInteger(UInt64(1))
        okBuf.writeInteger(EngineFrameOpcode.inferStart.rawValue)
        okBuf.writeInteger(UInt8(0))
        okBuf.writeBytes(bigPayload)
        XCTAssertNoThrow(try postChannel.writeInbound(okBuf))
        let decoded = try XCTUnwrap(try postChannel.readInbound(as: EngineWireFrame.self))
        XCTAssertEqual(decoded.payload.count, 70_000)
    }

    func testUnsignedDevClientRejectsServerNonceMismatchInHelloAck() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let expectedNonce = String(repeating: "a", count: 64)
        let wrongNonce = String(repeating: "b", count: 64)
        try expectedNonce.write(to: nonceURL, atomically: true, encoding: .utf8)
        _ = chmod(nonceURL.path, 0o600)

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { Darwin.close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = sockURL.path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, buf.count - 1)
            }
        }
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 2), 0)

        let encodeFrame = self.encodeWireFrame
        let readFrame = self.readNextWireFrame
        let serverDone = expectation(description: "mock server handled handshake")
        DispatchQueue.global().async {
            defer { serverDone.fulfill() }
            let connFD = Darwin.accept(listenFD, nil, nil)
            guard connFD >= 0 else { return }
            defer { Darwin.close(connFD) }
            guard (try? readFrame(connFD)) != nil else { return }
            let challenge = EngineHelloChallenge(
                serverChallengeHex: EnginePeerAuthenticator.generateRandomHex(byteCount: 32),
                enginePID: Int(getpid()),
                engineBinaryVersion: "1.8.320"
            )
            if let data = try? EngineJSONCodec.encode(challenge) {
                let frame = encodeFrame(EngineWireFrame(streamID: 0, opcode: .helloChallenge, payload: data))
                _ = frame.withUnsafeBytes { Darwin.send(connFD, $0.baseAddress, frame.count, 0) }
            }
            guard (try? readFrame(connFD)) != nil else { return }
            let badAck = EngineHelloAck(
                accepted: true,
                controllerEpoch: 1,
                privacyEligible: false,
                snapshot: nil,
                serverNonceHex: wrongNonce
            )
            if let data = try? EngineJSONCodec.encode(badAck) {
                let frame = encodeFrame(EngineWireFrame(streamID: 0, opcode: .helloAck, payload: data))
                _ = frame.withUnsafeBytes { Darwin.send(connFD, $0.baseAddress, frame.count, 0) }
            }
        }

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        do {
            _ = try await client.connect()
            XCTFail("Expected EnginePeerAuthError.nonceMismatch")
        } catch let error as EnginePeerAuthError {
            XCTAssertEqual(error, .nonceMismatch)
        }
        await fulfillment(of: [serverDone], timeout: 3.0)
    }

    func testClientMonotonicSnapshotSequenceIgnoresStaleSnapshots() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockEngineIPCDelegate(initialSnapshotSequence: 10)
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
        XCTAssertEqual(ack.snapshot?.snapshotSequence, 10)

        let stale = EngineRuntimeSnapshot(
            instanceID: "engine-test-1",
            snapshotSequence: 7,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "stale",
            modelID: "mlx-community/Qwen3-8B-4bit",
            modelLoaded: true
        )
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: stale))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(client.latestSnapshot()?.snapshotSequence, 10)
        XCTAssertEqual(client.latestSnapshot()?.state, "warm")

        let newer = EngineRuntimeSnapshot(
            instanceID: "engine-test-1",
            snapshotSequence: 12,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 8,
            state: "ready_12",
            modelID: "mlx-community/Qwen3-8B-4bit",
            modelLoaded: true
        )
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: newer))
        for _ in 0..<30 {
            if client.latestSnapshot()?.snapshotSequence == 12 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(client.latestSnapshot()?.snapshotSequence, 12)
        XCTAssertEqual(client.latestSnapshot()?.state, "ready_12")
        await client.close()
    }

    func testClientAcceptsLowerSnapshotSequenceAcrossEngineInstanceRestart() async throws {
        let dir = URL(fileURLWithPath: "/tmp/mep-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = MockEngineIPCDelegate(initialSnapshotSequence: 50)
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
        _ = try await client.connect()
        XCTAssertEqual(client.latestSnapshot()?.snapshotSequence, 50)
        XCTAssertEqual(client.latestSnapshot()?.instanceID, "engine-test-1")

        let restartedSnap = EngineRuntimeSnapshot(
            instanceID: "engine-test-2",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "warm",
            modelID: "mlx-community/Qwen3-8B-4bit",
            modelLoaded: true
        )
        server.broadcastEvent(EngineEventPush(kind: "snapshot", snapshot: restartedSnap))
        for _ in 0..<100 {
            if client.latestSnapshot()?.instanceID == "engine-test-2" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(client.latestSnapshot()?.instanceID, "engine-test-2")
        XCTAssertEqual(client.latestSnapshot()?.snapshotSequence, 1)
        await client.close()
    }
}

private final class EarlyCancelDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    let didInvokeInference = LockedFlag()

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        EngineRuntimeSnapshot(
            instanceID: "early-cancel-test",
            snapshotSequence: 1,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "warm",
            modelID: "mlx-community/Test-Model",
            modelLoaded: true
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
        didInvokeInference.set()
        if shouldCancel() {
            throw CancellationError()
        }
        return EngineInferComplete(
            content: "unexpected",
            finishReason: "stop",
            promptTokens: 1,
            completionTokens: 1,
            modelHashObserved: nil,
            settlementDisposition: "eligible_owner"
        )
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {}
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    func joined() -> String { lock.lock(); defer { lock.unlock() }; return items.joined() }
}

private final class MockEngineIPCDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    private let keptWarmFlag = LockedFlag()
    var keptWarmOnDetach: Bool { keptWarmFlag.value }
    let controlObservedCancel = LockedFlag()
    private let initialSnapshotSequence: UInt64

    init(initialSnapshotSequence: UInt64 = 1) {
        self.initialSnapshotSequence = initialSnapshotSequence
    }

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        EngineRuntimeSnapshot(
            instanceID: "engine-test-1",
            snapshotSequence: initialSnapshotSequence,
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 5,
            state: "warm",
            modelID: "mlx-community/Qwen3-8B-4bit",
            modelLoaded: true,
            modelHash: "abc123",
            kvCacheWarm: true,
            slotsTotal: 2,
            slotsFree: 2
        )
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        EngineControlResponse(requestID: request.requestID, ok: true)
    }

    func handleControlRequest(_ request: EngineControlRequest, shouldCancel: @escaping @Sendable () -> Bool) async -> EngineControlResponse {
        if request.action == "cancellable_wait" {
            for _ in 0..<200 {
                if shouldCancel() {
                    controlObservedCancel.set()
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "cancelled", errorMessage: "cancelled")
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        return EngineControlResponse(requestID: request.requestID, ok: true)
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
            modelHash: "abc123",
            modelHashAlgorithm: "sha256",
            weightsManifestSHA256: nil,
            weightsManifestAlgorithm: nil
        ))
        await onChunk(EngineInferChunk(seq: 0, kind: .content, text: "hello "))
        await onChunk(EngineInferChunk(seq: 1, kind: .content, text: "world"))
        return EngineInferComplete(
            content: "hello world",
            finishReason: "stop",
            promptTokens: 5,
            completionTokens: 2,
            modelHashObserved: "abc123",
            settlementDisposition: "eligible_owner"
        )
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {
        if keepWarm {
            keptWarmFlag.set()
        }
    }
}
