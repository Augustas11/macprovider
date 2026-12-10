import Darwin
import Foundation
import XCTest
@testable import Malibu

final class IPCDecouple2735Tests: XCTestCase {
    // MARK: - 1. MalibuIPCProtocol ControlFrame Codec Parity

    func testControlFrameConfigUpdateAndServiceStatusRoundTrip() throws {
        let cfgReq = ControlFrame.configUpdateRequest(
            ControlConfigUpdateRequest(
                action: .setWarmModels,
                warmModels: ["mlx-community/Qwen3-8B-4bit"]
            )
        )
        XCTAssertEqual(try ControlCodec.decode(try ControlCodec.encode(cfgReq)), cfgReq)

        let cfgReply = ControlFrame.configUpdateResponse(
            ControlConfigUpdateReply(
                action: .enableLocalAPIKey,
                status: "ok",
                localAPIKeyPath: "/tmp/malibu-local-api.key"
            )
        )
        XCTAssertEqual(try ControlCodec.decode(try ControlCodec.encode(cfgReply)), cfgReply)

        XCTAssertEqual(
            try ControlCodec.decode(try ControlCodec.encode(.serviceStatusRequest)),
            .serviceStatusRequest
        )

        let svcReply = ControlFrame.serviceStatusResponse(
            ControlServiceStatusReply(
                providerPID: 1001,
                enginePID: 1002,
                programPath: "/Applications/Malibu.app/Contents/MacOS/macprovider-cli",
                configPath: "/tmp/config.yaml",
                httpPort: 8080,
                localOnly: false,
                currentModelID: "mlx-community/Qwen3-8B-4bit",
                runtimeState: "ready"
            )
        )
        XCTAssertEqual(try ControlCodec.decode(try ControlCodec.encode(svcReply)), svcReply)
    }

    // MARK: - 2. ctl.sock-first Config Routing + Offline Fallback

    func testEnableLocalAPIKeyRoutesThroughControlSocketWhenDaemonRunning() async throws {
        let tempDir = try makeTempDir("cfg-ctl")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = makeTestPaths(root: tempDir)
        let configDir = paths.configFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let daemonKeyURL = configDir.appendingPathComponent("local-api.key")
        let expectedKey = try LocalAPIKeyStore.loadOrCreate(path: daemonKeyURL.path)

        let recorder = RequestRecorder()
        let key = try await ProviderConfig.enableLocalAPIKeyViaControlSocketOrLocal(
            paths: paths,
            requester: { request, socketPath in
                await recorder.record(request: request, socketPath: socketPath)
                return ControlConfigUpdateReply(
                    action: .enableLocalAPIKey,
                    status: "ok",
                    localAPIKeyPath: daemonKeyURL.path
                )
            }
        )

        XCTAssertEqual(key, expectedKey)
        let recorded = await recorder.last()
        XCTAssertEqual(recorded?.request.action, .enableLocalAPIKey)
        XCTAssertEqual(recorded?.socketPath, paths.controlSocket.path)
        // Crucial: Malibu.app did NOT touch config.yaml directly when ctl.sock handled it.
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.configFile.path))
    }

    func testEnableLocalAPIKeyRejectsReplyPathOutsideConfigDir() async throws {
        let tempDir = try makeTempDir("cfg-escape")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = makeTestPaths(root: tempDir)
        let outsideKeyURL = tempDir.appendingPathComponent("outside-local-api.key")

        let key = try await ProviderConfig.enableLocalAPIKeyViaControlSocketOrLocal(
            paths: paths,
            requester: { _, _ in
                ControlConfigUpdateReply(
                    action: .enableLocalAPIKey,
                    status: "ok",
                    localAPIKeyPath: outsideKeyURL.path
                )
            }
        )

        XCTAssertTrue(key.hasPrefix(LocalAPIKeyStore.keyPrefix))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideKeyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.configFile.path))
    }

    func testEnableLocalAPIKeyFallsBackToLocalFileWhenDaemonStopped() async throws {
        let tempDir = try makeTempDir("cfg-fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = makeTestPaths(root: tempDir)

        let key = try await ProviderConfig.enableLocalAPIKeyViaControlSocketOrLocal(
            paths: paths,
            requester: { _, _ in
                throw POSIXError(.ENOENT)
            }
        )

        XCTAssertTrue(key.hasPrefix(LocalAPIKeyStore.keyPrefix))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.configFile.path))
        XCTAssertNotNil(ProviderConfig.readLocalAPIKeyPath(paths: paths))
    }

    func testUpdateWarmModelsRoutesThroughControlSocketWhenDaemonRunning() async throws {
        let tempDir = try makeTempDir("warm-ctl")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = makeTestPaths(root: tempDir)

        let recorder = RequestRecorder()
        let updated = try await ProviderConfig.updateWarmModelsViaControlSocketOrLocal(
            ["mlx-community/Qwen3-8B-4bit"],
            paths: paths,
            requester: { request, socketPath in
                await recorder.record(request: request, socketPath: socketPath)
                return ControlConfigUpdateReply(
                    action: .setWarmModels,
                    status: "ok",
                    warmModels: request.warmModels
                )
            }
        )

        XCTAssertEqual(updated, ["mlx-community/Qwen3-8B-4bit"])
        let recorded = await recorder.last()
        XCTAssertEqual(recorded?.request.action, .setWarmModels)
        XCTAssertEqual(recorded?.request.warmModels, ["mlx-community/Qwen3-8B-4bit"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.configFile.path))
    }

    // MARK: - 3. ctl.sock-first Service Status Query (No launchctl When Daemon Running)

    func testInstalledProviderMonitorPrefersControlSocketOverLaunchctl() throws {
        let socketURL = try makeShortTempSocketURL("svc")
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }

        let server = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            if case .serviceStatusRequest = frame {
                return .serviceStatusResponse(
                    ControlServiceStatusReply(
                        providerPID: 55101,
                        enginePID: 55102,
                        programPath: "/usr/local/bin/macprovider-cli",
                        configPath: "/tmp/config.yaml",
                        httpPort: 8080,
                        localOnly: false,
                        currentModelID: "mlx-community/Qwen3-8B-4bit",
                        runtimeState: "ready"
                    )
                )
            }
            return nil
        }
        defer { server.stop() }

        let nonexistentLaunchctl = URL(fileURLWithPath: "/nonexistent/launchctl")
        let providerPID = InstalledProviderMonitor.launchdServicePID(
            launchctlURL: nonexistentLaunchctl,
            controlSocketPath: socketURL.path
        )
        let enginePID = InstalledProviderMonitor.launchdEnginePID(
            launchctlURL: nonexistentLaunchctl,
            controlSocketPath: socketURL.path
        )

        XCTAssertEqual(providerPID, 55101)
        XCTAssertEqual(enginePID, 55102)
    }

    // MARK: - 4. Startup App-Attest Build-Fingerprint Rotation Before Attestor Readiness

    @MainActor
    func testStartupBuildFingerprintRotationRunsEnrollmentBeforeAdvertisingAttestorReadiness() async throws {
        let suiteName = "tech.malibu.tests.attest-startup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppAttestEnrollmentStore(defaults: defaults)
        let providerID = "prov-sparkle-2735"
        let oldKeyID = Data(repeating: 0xAA, count: 32).base64EncodedString()
        let newKeyID = Data(repeating: 0xBB, count: 32).base64EncodedString()
        store.setKeyID(oldKeyID, for: providerID)
        store.setEnrolledBuild("cdhash:oldbuild00000000000000000000000000000000", for: providerID)
        store.markDone(providerID)

        let events = EventTimeline()
        let fakeKeyService = FakeAppAttestKeyService(generatedKeyID: newKeyID)
        let enrollment = AppAttestEnrollment(
            keyService: fakeKeyService,
            runCLI: { arguments, _ in
                events.append("cli:\(arguments.joined(separator: " "))")
                if arguments.contains("challenge") {
                    let payload: [String: Any] = [
                        "provider_id": providerID,
                        "status": "challenge",
                        "challenge": Data("nonce-2735".utf8).base64EncodedString(),
                        "client_data": "client-data-2735",
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    return AppAttestCLIResult(stdout: data, stderr: Data(), status: 0)
                }
                let payload: [String: Any] = [
                    "provider_id": providerID,
                    "status": "recorded",
                    "key_id": newKeyID,
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                return AppAttestCLIResult(stdout: data, stderr: Data(), status: 0)
            },
            store: store,
            buildFingerprint: { "cdhash:newbuild11111111111111111111111111111111" }
        )

        XCTAssertTrue(enrollment.needsBuildRotation(providerID: providerID))

        let agent = MalibuAgent(
            appAttestEnrollment: enrollment,
            privacyCodeBoundAttestorFactory: {
                events.append("attestor_started")
                return nil
            }
        )

        agent.scheduleStartupAppAttestRotationIfNeeded(providerIDOverride: providerID)
        await agent.awaitAppAttestEnrollmentForTesting()

        let recorded = events.snapshot()
        guard let challengeIdx = recorded.firstIndex(of: "cli:app-attest challenge --rotate"),
              let attestorIdx = recorded.firstIndex(of: "attestor_started") else {
            XCTFail("Expected both rotation challenge and attestor start; got \(recorded)")
            return
        }
        XCTAssertLessThan(challengeIdx, attestorIdx, "App Attest rotation must complete before attestor advertises readiness")
        XCTAssertEqual(store.keyID(providerID), newKeyID)
        XCTAssertEqual(store.enrolledBuild(providerID), "cdhash:newbuild11111111111111111111111111111111")
    }

    // MARK: - 5. Sparkle UI Restart Leaves live.malibu.provider and live.malibu.engine PIDs Uninterrupted

    @MainActor
    func testUIRestartLeavesProviderAndEnginePIDsUninterrupted() async throws {
        // Spawn two lightweight standalone background processes representing
        // live.malibu.provider and live.malibu.engine.
        let providerProc = Process()
        providerProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        providerProc.arguments = ["60"]
        try providerProc.run()
        defer { if providerProc.isRunning { providerProc.terminate() } }

        let engineProc = Process()
        engineProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        engineProc.arguments = ["60"]
        try engineProc.run()
        defer { if engineProc.isRunning { engineProc.terminate() } }

        let providerPID = Int(providerProc.processIdentifier)
        let enginePID = Int(engineProc.processIdentifier)

        let socketURL = try makeShortTempSocketURL("restart")
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }

        let server = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            switch frame {
            case .serviceStatusRequest:
                return .serviceStatusResponse(
                    ControlServiceStatusReply(
                        providerPID: providerPID,
                        enginePID: enginePID,
                        programPath: "/usr/local/bin/macprovider-cli",
                        configPath: "/tmp/config.yaml",
                        httpPort: 8080,
                        localOnly: false,
                        currentModelID: "mlx-community/Qwen3-8B-4bit",
                        runtimeState: "ready"
                    )
                )
            case .statusRequest:
                return .statusResponse(currentModelID: "mlx-community/Qwen3-8B-4bit", runtimeState: "ready")
            default:
                return nil
            }
        }
        defer { server.stop() }

        // First UI instance attaches to ctl.sock, then shuts down (Sparkle UI restart).
        let uiBefore = MalibuAgent()
        let statusBefore = InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path)
        XCTAssertEqual(statusBefore?.providerPID, providerPID)
        XCTAssertEqual(statusBefore?.enginePID, enginePID)

        await uiBefore.shutdown(gracefulSeconds: 1)

        // Fresh UI instance comes up after Sparkle restart and queries ctl.sock.
        let _ = MalibuAgent()
        let statusAfter = InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path)
        XCTAssertEqual(statusAfter?.providerPID, providerPID)
        XCTAssertEqual(statusAfter?.enginePID, enginePID)

        // Both background daemons remain alive with unchanged PIDs.
        XCTAssertEqual(Darwin.kill(pid_t(providerPID), 0), 0)
        XCTAssertEqual(Darwin.kill(pid_t(enginePID), 0), 0)
    }

    // MARK: - #2773 Older daemons that reject service_status_request

    func testRejectedServiceStatusRequestIsNotResentUntilTheDaemonRestarts() async throws {
        let socketURL = try makeShortTempSocketURL("rej")
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }
        let support = ControlServiceStatusSupport()
        let requests = EventTimeline()

        // An older daemon logs a decode error and closes without answering.
        let oldDaemon = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            requests.append(String(describing: frame))
            return nil
        }
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, timeout: 2, support: support))
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support))
        let asyncStatus = await InstalledProviderMonitor.serviceStatusViaControlSocketAsync(
            socketPath: socketURL.path, support: support)
        XCTAssertNil(asyncStatus)
        XCTAssertEqual(requests.snapshot().count, 1, "a rejected request must not be repeated on every poll")
        oldDaemon.stop()

        // A restart or upgrade binds a new socket at the same path.
        let newDaemon = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            requests.append(String(describing: frame))
            guard case .serviceStatusRequest = frame else { return nil }
            return .serviceStatusResponse(Self.serviceStatusReply)
        }
        defer { newDaemon.stop() }
        let status = InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support)
        XCTAssertEqual(status?.providerPID, Self.serviceStatusReply.providerPID)
        XCTAssertEqual(requests.snapshot().count, 2)
    }

    func testAsyncRejectionAlsoSuppressesTheSyncPoll() async throws {
        let socketURL = try makeShortTempSocketURL("arej")
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }
        let support = ControlServiceStatusSupport()
        let requests = EventTimeline()
        let oldDaemon = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            requests.append(String(describing: frame))
            return nil
        }
        defer { oldDaemon.stop() }

        let first = await InstalledProviderMonitor.serviceStatusViaControlSocketAsync(
            socketPath: socketURL.path, connectTimeout: 1, responseTimeout: 1, support: support)
        XCTAssertNil(first)
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support))
        XCTAssertEqual(requests.snapshot().count, 1)
    }

    func testUnexpectedReplyOrMissingSocketIsNotARejection() throws {
        let socketURL = try makeShortTempSocketURL("odd")
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }
        let support = ControlServiceStatusSupport()

        // No daemon listening: nothing to remember.
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support))
        XCTAssertNotNil(support.daemonToQuery(socketPath: socketURL.path))

        let requests = EventTimeline()
        let daemon = try MockControlSocketServer(socketPath: socketURL.path) { frame in
            requests.append(String(describing: frame))
            return .statusResponse(currentModelID: "fixture-model", runtimeState: "ready")
        }
        defer { daemon.stop() }
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support))
        XCTAssertNil(InstalledProviderMonitor.serviceStatusViaControlSocket(socketPath: socketURL.path, support: support))
        XCTAssertEqual(requests.snapshot().count, 2, "only a close without a reply marks the daemon")
    }

    func testRejectionIsKeyedByDaemonIdentity() {
        let current = IdentityBox(ControlServiceStatusSupport.SocketIdentity(
            device: 1, inode: 10, birthSeconds: 100, birthNanoseconds: 0))
        let support = ControlServiceStatusSupport(identify: { _ in current.value })

        let daemon = try? XCTUnwrap(support.daemonToQuery(socketPath: "/ctl.sock"))
        support.recordRejected(socketPath: "/ctl.sock", daemon: daemon ?? .init(identity: nil))
        XCTAssertNil(support.daemonToQuery(socketPath: "/ctl.sock"))
        XCTAssertNotNil(support.daemonToQuery(socketPath: "/other.sock"))

        // A rejection observed against a daemon that has since restarted is
        // never pinned on the new one.
        let stale = ControlServiceStatusSupport.Daemon(identity: .init(device: 1, inode: 9, birthSeconds: 90, birthNanoseconds: 0))
        current.value = .init(device: 1, inode: 11, birthSeconds: 200, birthNanoseconds: 0)
        XCTAssertNotNil(support.daemonToQuery(socketPath: "/ctl.sock"))
        support.recordRejected(socketPath: "/ctl.sock", daemon: stale)
        XCTAssertNotNil(support.daemonToQuery(socketPath: "/ctl.sock"))

        support.recordRejected(socketPath: "/ctl.sock", daemon: .init(identity: current.value))
        XCTAssertNil(support.daemonToQuery(socketPath: "/ctl.sock"))
        support.reset()
        XCTAssertNotNil(support.daemonToQuery(socketPath: "/ctl.sock"))
    }

    private static let serviceStatusReply = ControlServiceStatusReply(
        providerPID: 55101,
        enginePID: 55102,
        programPath: "/usr/local/bin/macprovider-cli",
        configPath: "/tmp/config.yaml",
        httpPort: 8080,
        localOnly: false,
        currentModelID: "mlx-community/Qwen3-8B-4bit",
        runtimeState: "ready"
    )

    // MARK: - Helpers

    private func makeTestPaths(root: URL) -> ProviderPaths {
        let configRoot = root.appendingPathComponent(".config/macprovider", isDirectory: true)
        let appSupport = root.appendingPathComponent("Library/Application Support/Malibu", isDirectory: true)
        return ProviderPaths(
            configFile: configRoot.appendingPathComponent("config.yaml"),
            controlSocket: appSupport.appendingPathComponent("ctl.sock"),
            cliLogFile: root.appendingPathComponent("Library/Logs/malibu-cli.log"),
            launchdStdoutLog: root.appendingPathComponent("Library/Logs/macprovider.out.log"),
            launchdStderrLog: root.appendingPathComponent("Library/Logs/macprovider.err.log"),
            appSupport: appSupport,
            appMarkerFile: appSupport.appendingPathComponent(".installed-by-app"),
            onboardingStateFile: appSupport.appendingPathComponent("onboarding.json"),
            downloadsDirectory: appSupport.appendingPathComponent("Downloads", isDirectory: true)
        )
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-2735-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Short path in /tmp so sockaddr_un.sun_path (104 bytes on macOS) never overflows.
    private func makeShortTempSocketURL(_ prefix: String) throws -> URL {
        let token = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp/m2735-\(prefix)-\(token)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("ctl.sock")
    }
}

private actor RequestRecorder {
    private var entries: [(request: ControlConfigUpdateRequest, socketPath: String)] = []

    func record(request: ControlConfigUpdateRequest, socketPath: String) {
        entries.append((request, socketPath))
    }

    func last() -> (request: ControlConfigUpdateRequest, socketPath: String)? {
        entries.last
    }
}

private final class IdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ControlServiceStatusSupport.SocketIdentity?
    init(_ value: ControlServiceStatusSupport.SocketIdentity?) { current = value }
    var value: ControlServiceStatusSupport.SocketIdentity? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

private final class EventTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.withLock { events.append(event) }
    }

    func snapshot() -> [String] {
        lock.withLock { events }
    }
}

private struct FakeAppAttestKeyService: AppAttestKeyService {
    let generatedKeyID: String
    var isSupported: Bool { true }
    func generateKey() async throws -> String { generatedKeyID }
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { Data("attestation".utf8) }
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data { Data("assertion".utf8) }
}

private final class MockControlSocketServer: @unchecked Sendable {
    private let listenerFD: Int32
    private let socketPath: String
    private let queue = DispatchQueue(label: "malibu.tests.mock-ctl-sock")
    private let lock = NSLock()
    private var stopped = false

    init(socketPath: String, handler: @escaping @Sendable (ControlFrame) -> ControlFrame?) throws {
        self.socketPath = socketPath
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        socketPath.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                    _ = strncpy(dst, src, cap - 1)
                }
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        self.listenerFD = fd

        queue.async { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(fd, nil, nil)
                if clientFD < 0 { break }
                defer { Darwin.close(clientFD) }
                var buffer = Data()
                var raw = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = raw.withUnsafeMutableBufferPointer { Darwin.read(clientFD, $0.baseAddress, $0.count) }
                    if n <= 0 { break }
                    buffer.append(raw, count: n)
                    if let lines = try? ControlSocketLineFraming.extractLines(from: &buffer),
                       let line = lines.first,
                       let req = try? ControlCodec.decode(line) {
                        if let reply = handler(req),
                           let encoded = try? ControlCodec.encode(reply),
                           let framed = try? ControlSocketLineFraming.framePayload(encoded) {
                            _ = framed.withUnsafeBytes { buf in
                                Darwin.write(clientFD, buf.baseAddress, buf.count)
                            }
                        }
                        break
                    }
                }
                let isStopped = self.lock.withLock { self.stopped }
                if isStopped { break }
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        _ = Darwin.shutdown(listenerFD, SHUT_RDWR)
        Darwin.close(listenerFD)
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}
