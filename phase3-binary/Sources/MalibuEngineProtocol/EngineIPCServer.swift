import Darwin
import Foundation
import NIOCore
import NIOPosix

public protocol EngineIPCServerDelegate: AnyObject, Sendable {
    var engineBinaryVersion: String { get }
    var engineDecodePathDigest: String? { get }
    var isEnginePrivacyEligible: Bool { get }
    func currentEngineSnapshot() async -> EngineRuntimeSnapshot
    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse
    func handleControlRequest(_ request: EngineControlRequest, shouldCancel: @escaping @Sendable () -> Bool) async -> EngineControlResponse
    func runInferenceStream(
        _ request: EngineInferRequest,
        streamID: UInt64,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) async -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) async -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete
    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async
}

public extension EngineIPCServerDelegate {
    var engineBinaryVersion: String { "dev" }
    var engineDecodePathDigest: String? { nil }
    var isEnginePrivacyEligible: Bool { false }

    func handleControlRequest(
        _ request: EngineControlRequest,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async -> EngineControlResponse {
        _ = shouldCancel
        return await handleControlRequest(request)
    }
}

private final class EngineCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

private final class EngineControlEntry: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: Task<Void, Never>?

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func attach(task: Task<Void, Never>) {
        let shouldCancelImmediately: Bool = lock.withLock {
            self.task = task
            return cancelled
        }
        if shouldCancelImmediately {
            task.cancel()
        }
    }

    func cancel() {
        let attachedTask: Task<Void, Never>? = lock.withLock {
            cancelled = true
            return task
        }
        attachedTask?.cancel()
    }
}

private final class EngineStreamEntry: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelFlag = EngineCancelFlag()
    private var task: Task<Void, Never>?

    var isCancelled: Bool {
        cancelFlag.isCancelled
    }

    func attach(task: Task<Void, Never>) {
        let cancelled = lock.withLock { () -> Bool in
            self.task = task
            return cancelFlag.isCancelled
        }
        if cancelled {
            task.cancel()
        }
    }

    func cancel() {
        cancelFlag.cancel()
        let attachedTask = lock.withLock { task }
        attachedTask?.cancel()
    }
}

private final class EngineServerConnectionState: @unchecked Sendable {
    let id = UUID()
    let channel: Channel
    var peerIdentity: EnginePeerIdentity?
    var controllerEpoch: UInt64?
    var helloStarted = false
    private var helloCompleted = false
    var pendingHelloRequest: EngineHelloRequest?
    var pendingServerChallengeHex: String?
    var pendingEnginePID: Int = 0
    var pendingExpectedNonceHex: String?
    var pendingPrivacyEligible = false
    weak var frameDecoder: EngineFrameDecoder?
    private var streamEntries: [UInt64: EngineStreamEntry] = [:]
    private var earlyCancelledStreams: [UInt64] = []
    private static let maxEarlyCancelledStreams = 64
    var controlEntries: [String: EngineControlEntry] = [:]
    let lock = NSLock()

    init(channel: Channel) {
        self.channel = channel
    }

    var isHelloCompleted: Bool {
        lock.withLock { helloCompleted }
    }

    func setHelloCompleted(_ value: Bool) {
        lock.withLock { helloCompleted = value }
    }

    func registerStream(_ streamID: UInt64, entry: EngineStreamEntry) -> Bool {
        lock.withLock {
            if let idx = earlyCancelledStreams.firstIndex(of: streamID) {
                earlyCancelledStreams.remove(at: idx)
                entry.cancel()
                return false
            }
            streamEntries[streamID] = entry
            return true
        }
    }

    func removeStream(_ streamID: UInt64) {
        lock.withLock {
            _ = streamEntries.removeValue(forKey: streamID)
        }
    }

    func cancelStream(_ streamID: UInt64) {
        let entry: EngineStreamEntry? = lock.withLock {
            if let existing = streamEntries.removeValue(forKey: streamID) {
                return existing
            }
            if !earlyCancelledStreams.contains(streamID) {
                if earlyCancelledStreams.count >= Self.maxEarlyCancelledStreams {
                    earlyCancelledStreams.removeFirst()
                }
                earlyCancelledStreams.append(streamID)
            }
            return nil
        }
        entry?.cancel()
    }

    func cancelAllStreams() {
        let pending: [EngineStreamEntry] = lock.withLock {
            let values = Array(streamEntries.values)
            streamEntries.removeAll()
            earlyCancelledStreams.removeAll()
            return values
        }
        pending.forEach { $0.cancel() }
    }

    func registerControl(requestID: String, entry: EngineControlEntry) {
        lock.lock()
        controlEntries[requestID] = entry
        lock.unlock()
    }

    func removeControl(_ requestID: String) {
        lock.lock()
        controlEntries.removeValue(forKey: requestID)
        lock.unlock()
    }

    func cancelControl(_ requestID: String) {
        lock.lock()
        let entry = controlEntries[requestID]
        lock.unlock()
        entry?.cancel()
    }

    func cancelAllControls() {
        lock.lock()
        let pending = Array(controlEntries.values)
        controlEntries.removeAll()
        lock.unlock()
        pending.forEach { $0.cancel() }
    }
}

/// SwiftNIO Unix-domain socket IPC server running inside `malibu-engine`.
/// Enforces `0700` parent dir, `0600` socket, `LOCAL_PEERTOKEN` kernel peer verification,
/// dev-mode ephemeral nonce (when unsigned), and monotonic `controllerEpoch` fencing.
public final class EngineIPCServer: @unchecked Sendable {
    private let socketURL: URL
    private let nonceURL: URL
    private let expectedClientIdentifier: String
    private let localTeamIDOverride: String??
    private weak var delegate: EngineIPCServerDelegate?

    private let lock = NSLock()
    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: Channel?
    private var activeNonceHex: String?
    private var nextEpoch: UInt64 = 1
    private var activeController: EngineServerConnectionState?
    private var snapshotBroadcastGeneration: UInt64 = 0
    private var unauthenticatedConnections: Set<UUID> = []
    private var boundSocketIdentity: (dev: dev_t, ino: ino_t)?
    private var boundNonceIdentity: (dev: dev_t, ino: ino_t)?
    private static let maxUnauthenticatedConnections = 16
    fileprivate static let maxPreAuthPayloadBytes = 64 * 1024
    private static let preAuthHandshakeTimeoutSeconds: Int64 = 10

    public var activeControllerPeerIdentity: EnginePeerIdentity? {
        lock.withLock { activeController?.peerIdentity }
    }

    public init(
        socketURL: URL = EngineProtocolConstants.defaultSocketURL(),
        nonceURL: URL? = nil,
        expectedClientIdentifier: String = EnginePeerSigningIdentifiers.cli,
        localTeamIDOverride: String?? = nil,
        delegate: EngineIPCServerDelegate
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.nonceURL = (nonceURL ?? EngineProtocolConstants.defaultNonceURL(forSocket: socketURL)).standardizedFileURL
        self.expectedClientIdentifier = expectedClientIdentifier
        self.localTeamIDOverride = localTeamIDOverride
        self.delegate = delegate
    }

    private func withSocketBindLock<T>(_ body: () throws -> T) throws -> T {
        let lockPath = socketURL.deletingLastPathComponent()
            .appendingPathComponent(".\(socketURL.lastPathComponent).lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw EnginePeerAuthError.unsafeDirectory("bind_lock_open_failed:\(errno)")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX) == 0 else {
            throw EnginePeerAuthError.unsafeDirectory("bind_lock_flock_failed:\(errno)")
        }
        return try body()
    }

    private static func fileIdentity(at url: URL) -> (dev: dev_t, ino: ino_t)? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return (st.st_dev, st.st_ino)
    }

    private static func unlinkIfIdentityMatches(url: URL, expected: (dev: dev_t, ino: ino_t)?) {
        guard let expected, let actual = fileIdentity(at: url),
              actual.dev == expected.dev, actual.ino == expected.ino else {
            return
        }
        _ = unlink(url.path)
    }

    public func start() throws {
        try EnginePeerAuthenticator.preparePrivateSocketDirectory(socketURL.deletingLastPathComponent())

        let mode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: localTeamIDOverride)
        if case .signedSelfVerificationFailed(let reason) = mode {
            throw EnginePeerAuthError.codeSignatureInvalid(reason)
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(4, System.coreCount)))
        var devNonce: String?
        var sockID: (dev: dev_t, ino: ino_t)?
        var nonceID: (dev: dev_t, ino: ino_t)?
        let boundChannel: Channel
        do {
            boundChannel = try withSocketBindLock {
                try EnginePeerAuthenticator.reclaimStaleSocketIfSafe(at: socketURL)
                switch mode {
                case .signedSelfVerificationFailed(let reason):
                    throw EnginePeerAuthError.codeSignatureInvalid(reason)
                case .developerID:
                    _ = unlink(nonceURL.path)
                    devNonce = nil
                case .unsignedDev:
                    devNonce = try EnginePeerAuthenticator.generateAndWriteEphemeralNonce(to: nonceURL)
                    nonceID = Self.fileIdentity(at: nonceURL)
                }

                let bootstrap = ServerBootstrap(group: group)
                    .serverChannelOption(ChannelOptions.backlog, value: 64)
                    .childChannelInitializer { [weak self] channel in
                        guard let self else {
                            return channel.close()
                        }
                        let decoder = EngineFrameDecoder(initialMaxPayloadBytes: Self.maxPreAuthPayloadBytes)
                        return channel.pipeline.addHandlers([
                            ByteToMessageHandler(decoder),
                            MessageToByteHandler(EngineFrameEncoder()),
                            EngineIPCServerChannelHandler(server: self, decoder: decoder)
                        ])
                    }

                let ch = try bootstrap.bind(unixDomainSocketPath: socketURL.path).wait()
                try EnginePeerAuthenticator.tightenSocketPermissions(at: socketURL)
                sockID = Self.fileIdentity(at: socketURL)
                return ch
            }
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }

        lock.lock()
        self.group = group
        self.serverChannel = boundChannel
        self.activeNonceHex = devNonce
        self.boundSocketIdentity = sockID
        self.boundNonceIdentity = nonceID
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let channel = serverChannel
        let group = group
        let controller = activeController
        let sockID = boundSocketIdentity
        let nonceID = boundNonceIdentity
        serverChannel = nil
        self.group = nil
        activeController = nil
        boundSocketIdentity = nil
        boundNonceIdentity = nil
        lock.unlock()

        controller?.cancelAllStreams()
        controller?.cancelAllControls()
        try? channel?.close().wait()
        try? group?.syncShutdownGracefully()
        try? withSocketBindLock {
            Self.unlinkIfIdentityMatches(url: socketURL, expected: sockID)
            Self.unlinkIfIdentityMatches(url: nonceURL, expected: nonceID)
        }
    }

    private func consumePostAttachRefreshController(
        stateID: UUID,
        expectedGeneration: UInt64
    ) -> EngineServerConnectionState? {
        lock.withLock {
            guard let controller = activeController,
                  controller.id == stateID,
                  controller.isHelloCompleted,
                  snapshotBroadcastGeneration == expectedGeneration else {
                return nil
            }
            snapshotBroadcastGeneration &+= 1
            return controller
        }
    }

    public func broadcastEvent(_ event: EngineEventPush) {
        lock.lock()
        let controller = activeController
        if let controller, controller.isHelloCompleted, event.snapshot != nil {
            snapshotBroadcastGeneration &+= 1
        }
        lock.unlock()
        guard let controller, controller.isHelloCompleted,
              let payload = try? EngineJSONCodec.encode(event) else {
            return
        }
        let frame = EngineWireFrame(
            streamID: EngineProtocolConstants.controlStreamID,
            opcode: .eventPush,
            payload: payload
        )
        controller.channel.writeAndFlush(frame, promise: nil)
    }

    fileprivate func tryRegisterUnauthenticatedConnection(_ id: UUID) -> Bool {
        lock.withLock {
            if unauthenticatedConnections.count >= Self.maxUnauthenticatedConnections {
                return false
            }
            unauthenticatedConnections.insert(id)
            return true
        }
    }

    fileprivate func verifyPeer(on channel: Channel) -> EventLoopFuture<EnginePeerIdentity> {
        guard let socketProvider = channel as? SocketOptionProvider else {
            return channel.eventLoop.makeFailedFuture(EnginePeerAuthError.auditTokenUnavailable)
        }
        let level = NIOBSDSocket.OptionLevel(rawValue: 0) // SOL_LOCAL
        let name = NIOBSDSocket.Option(rawValue: 0x006) // LOCAL_PEERTOKEN
        let expectedID = expectedClientIdentifier
        let teamOverride = localTeamIDOverride
        let future: EventLoopFuture<audit_token_t> = socketProvider.unsafeGetSocketOption(level: level, name: name)
        return future.flatMap { token in
            let promise = channel.eventLoop.makePromise(of: EnginePeerIdentity.self)
            EnginePeerAuthenticator.verifyAuditTokenOffLoop(
                token,
                expectedSignedIdentifier: expectedID,
                localTeamIDOverride: teamOverride,
                timeoutSeconds: 10
            ) { result in
                promise.completeWith(result)
            }
            return promise.futureResult
        }
    }

    fileprivate func handleFrame(_ frame: EngineWireFrame, state: EngineServerConnectionState) {
        if frame.opcode == .ping {
            let pong = EngineWireFrame(streamID: frame.streamID, opcode: .pong, payload: frame.payload)
            state.channel.writeAndFlush(pong, promise: nil)
            return
        }

        if frame.opcode == .hello {
            handleHello(frame, state: state)
            return
        }

        if frame.opcode == .helloResponse {
            handleHelloResponse(frame, state: state)
            return
        }

        guard state.isHelloCompleted else {
            state.channel.close(promise: nil)
            return
        }

        let isCurrentActiveController: Bool = lock.withLock {
            activeController?.id == state.id
        }

        switch frame.opcode {
        case .detach:
            let req = try? EngineJSONCodec.decode(EngineDetachRequest.self, from: frame.payload)
            let ack = EngineWireFrame(streamID: 0, opcode: .detachAck)
            if let delegate,
               isCurrentActiveController,
               let epoch = state.controllerEpoch,
               req == nil || req?.controllerEpoch == epoch {
                let channel = state.channel
                let keepWarm = req?.keepWarm ?? true
                Task {
                    await delegate.handleControllerDetach(controllerEpoch: epoch, keepWarm: keepWarm)
                    channel.eventLoop.execute {
                        channel.writeAndFlush(ack).whenComplete { _ in
                            channel.close(promise: nil)
                        }
                    }
                }
            } else {
                state.channel.writeAndFlush(ack).whenComplete { _ in
                    state.channel.close(promise: nil)
                }
            }

        case .controlRequest:
            guard let delegate else { return }
            guard let req = try? EngineJSONCodec.decode(EngineControlRequest.self, from: frame.payload) else {
                let err = EngineControlResponse(requestID: "", ok: false, errorCode: "invalid_request", errorMessage: "Malformed control request payload")
                if let payload = try? EngineJSONCodec.encode(err) {
                    state.channel.writeAndFlush(EngineWireFrame(streamID: 0, opcode: .controlResponse, payload: payload), promise: nil)
                }
                return
            }
            guard isCurrentActiveController,
                  let epoch = state.controllerEpoch,
                  req.controllerEpoch == epoch else {
                let err = EngineControlResponse(requestID: req.requestID, ok: false, errorCode: "stale_controller_epoch", errorMessage: "Controller epoch superseded or inactive")
                if let payload = try? EngineJSONCodec.encode(err) {
                    state.channel.writeAndFlush(EngineWireFrame(streamID: 0, opcode: .controlResponse, payload: payload), promise: nil)
                }
                return
            }
            let entry = EngineControlEntry()
            state.registerControl(requestID: req.requestID, entry: entry)
            let controlTask = Task {
                defer { state.removeControl(req.requestID) }
                let response = await delegate.handleControlRequest(req) {
                    entry.isCancelled || Task.isCancelled
                }
                guard !entry.isCancelled, !Task.isCancelled else { return }
                guard let payload = try? EngineJSONCodec.encode(response) else { return }
                let out = EngineWireFrame(streamID: 0, opcode: .controlResponse, payload: payload)
                state.channel.writeAndFlush(out, promise: nil)
            }
            entry.attach(task: controlTask)

        case .controlCancel:
            guard let cancelReq = try? EngineJSONCodec.decode(EngineControlCancel.self, from: frame.payload) else {
                return
            }
            guard isCurrentActiveController,
                  let epoch = state.controllerEpoch,
                  cancelReq.controllerEpoch == epoch else {
                return
            }
            state.cancelControl(cancelReq.requestID)

        case .inferStart:
            guard frame.streamID > 0, let delegate else { return }
            guard let req = try? EngineJSONCodec.decode(EngineInferRequest.self, from: frame.payload) else {
                let err = EngineInferError(status: 400, message: "Malformed infer request payload", code: "invalid_request", inferenceRan: false)
                if let data = try? EngineJSONCodec.encode(err) {
                    state.channel.writeAndFlush(
                        EngineWireFrame(streamID: frame.streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                        promise: nil
                    )
                }
                return
            }
            guard isCurrentActiveController,
                  let epoch = state.controllerEpoch,
                  req.controllerEpoch == epoch else {
                let err = EngineInferError(status: 409, message: "Controller epoch superseded or inactive", code: "stale_controller_epoch", retryable: true, inferenceRan: false)
                if let data = try? EngineJSONCodec.encode(err) {
                    state.channel.writeAndFlush(
                        EngineWireFrame(streamID: frame.streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                        promise: nil
                    )
                }
                return
            }
            let streamID = frame.streamID
            let entry = EngineStreamEntry()
            guard state.registerStream(streamID, entry: entry) else {
                let err = EngineInferError(status: 499, message: "Request cancelled", code: "request_cancelled", cancelled: true)
                if let data = try? EngineJSONCodec.encode(err) {
                    state.channel.writeAndFlush(
                        EngineWireFrame(streamID: streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                        promise: nil
                    )
                }
                return
            }
            let shouldCancel: @Sendable () -> Bool = { entry.isCancelled || Task.isCancelled }

            let task = Task {
                defer { state.removeStream(streamID) }
                do {
                    let complete = try await delegate.runInferenceStream(
                        req,
                        streamID: streamID,
                        onAdmitted: { admitted in
                            guard let data = try? EngineJSONCodec.encode(admitted) else { return }
                            state.channel.writeAndFlush(
                                EngineWireFrame(streamID: streamID, opcode: .inferAdmitted, payload: data),
                                promise: nil
                            )
                        },
                        onChunk: { chunk in
                            guard let data = try? EngineJSONCodec.encode(chunk) else { return }
                            state.channel.writeAndFlush(
                                EngineWireFrame(streamID: streamID, opcode: .inferChunk, payload: data),
                                promise: nil
                            )
                        },
                        shouldCancel: shouldCancel
                    )
                    guard let data = try? EngineJSONCodec.encode(complete) else { return }
                    state.channel.writeAndFlush(
                        EngineWireFrame(streamID: streamID, opcode: .inferComplete, flags: [.endOfStream], payload: data),
                        promise: nil
                    )
                } catch let inferErr as EngineInferError {
                    if let data = try? EngineJSONCodec.encode(inferErr) {
                        state.channel.writeAndFlush(
                            EngineWireFrame(streamID: streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                            promise: nil
                        )
                    }
                } catch is CancellationError {
                    let err = EngineInferError(status: 499, message: "Request cancelled", code: "request_cancelled", cancelled: true)
                    if let data = try? EngineJSONCodec.encode(err) {
                        state.channel.writeAndFlush(
                            EngineWireFrame(streamID: streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                            promise: nil
                        )
                    }
                } catch {
                    let err = EngineInferError(status: 500, message: error.localizedDescription, code: "engine_inference_failed")
                    if let data = try? EngineJSONCodec.encode(err) {
                        state.channel.writeAndFlush(
                            EngineWireFrame(streamID: streamID, opcode: .inferError, flags: [.endOfStream], payload: data),
                            promise: nil
                        )
                    }
                }
            }
            entry.attach(task: task)

        case .inferCancel:
            state.cancelStream(frame.streamID)

        case .inferCredit:
            break

        default:
            break
        }
    }

    private func sendHelloRejection(_ reason: String, on state: EngineServerConnectionState) {
        let ack = EngineHelloAck(accepted: false, rejectionReason: reason)
        if let data = try? EngineJSONCodec.encode(ack) {
            state.channel.writeAndFlush(EngineWireFrame(streamID: 0, opcode: .helloAck, payload: data)).whenComplete { _ in
                state.channel.close(promise: nil)
            }
        } else {
            state.channel.close(promise: nil)
        }
    }

    private func handleHello(_ frame: EngineWireFrame, state: EngineServerConnectionState) {
        if state.isHelloCompleted || state.helloStarted || state.pendingHelloRequest != nil {
            sendHelloRejection("duplicate_hello", on: state)
            return
        }
        state.helloStarted = true
        guard frame.payload.count <= Self.maxPreAuthPayloadBytes,
              let req = try? EngineJSONCodec.decode(EngineHelloRequest.self, from: frame.payload),
              req.protocolVersion == EngineProtocolConstants.protocolVersion,
              !req.clientNonceHex.isEmpty,
              req.clientNonceHex.count <= 128,
              let peer1 = state.peerIdentity,
              req.cliPID == Int(peer1.pid) else {
            sendHelloRejection("invalid_hello_or_peer", on: state)
            return
        }

        let mode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: localTeamIDOverride)
        if case .signedSelfVerificationFailed = mode {
            sendHelloRejection("server_code_signature_invalid", on: state)
            return
        }

        lock.lock()
        let expectedNonce = activeNonceHex
        lock.unlock()

        if !peer1.isDeveloperIDSigned {
            guard case .unsignedDev = mode,
                  let expectedNonce,
                  let provided = req.authNonceHex,
                  EnginePeerAuthenticator.constantTimeEqual(expectedNonce, provided) else {
                sendHelloRejection("invalid_dev_nonce", on: state)
                return
            }
        }

        lock.lock()
        let blockedByActive = (activeController != nil
            && activeController?.id != state.id
            && activeController?.channel.isActive == true
            && !req.forceTakeover)
        lock.unlock()
        if blockedByActive {
            sendHelloRejection("controller_already_attached", on: state)
            return
        }

        let challengeHex = EnginePeerAuthenticator.generateRandomHex(byteCount: 32)
        let enginePID = Int(getpid())
        let privacyEligible = peer1.isDeveloperIDSigned
            && mode.isDeveloperIDSigned
            && (delegate?.isEnginePrivacyEligible ?? false)

        state.pendingHelloRequest = req
        state.pendingServerChallengeHex = challengeHex
        state.pendingEnginePID = enginePID
        state.pendingExpectedNonceHex = expectedNonce
        state.pendingPrivacyEligible = privacyEligible

        let challenge = EngineHelloChallenge(
            protocolVersion: EngineProtocolConstants.protocolVersion,
            serverChallengeHex: challengeHex,
            enginePID: enginePID,
            engineBinaryVersion: delegate?.engineBinaryVersion ?? "dev",
            engineDecodePathDigest: delegate?.engineDecodePathDigest,
            privacyEligible: privacyEligible
        )
        guard let challengeData = try? EngineJSONCodec.encode(challenge) else {
            state.channel.close(promise: nil)
            return
        }
        state.channel.writeAndFlush(
            EngineWireFrame(streamID: 0, opcode: .helloChallenge, payload: challengeData),
            promise: nil
        )
    }

    private func handleHelloResponse(_ frame: EngineWireFrame, state: EngineServerConnectionState) {
        guard !state.isHelloCompleted,
              frame.payload.count <= Self.maxPreAuthPayloadBytes,
              let req = state.pendingHelloRequest,
              let serverChallengeHex = state.pendingServerChallengeHex,
              let peer1 = state.peerIdentity,
              let resp = try? EngineJSONCodec.decode(EngineHelloResponse.self, from: frame.payload),
              resp.cliPID == req.cliPID else {
            sendHelloRejection("invalid_hello_response", on: state)
            return
        }
        let enginePID = state.pendingEnginePID
        let expectedNonce = state.pendingExpectedNonceHex
        let privacyEligible = state.pendingPrivacyEligible
        state.pendingHelloRequest = nil
        state.pendingServerChallengeHex = nil
        state.pendingExpectedNonceHex = nil

        let loop = state.channel.eventLoop
        verifyPeer(on: state.channel).whenComplete { [weak self] result in
            loop.execute {
                guard let self else {
                    state.channel.close(promise: nil)
                    return
                }
                guard case .success(let peer2) = result else {
                    self.sendHelloRejection("peer_reverify_failed", on: state)
                    return
                }
                guard peer2.pid == peer1.pid,
                      peer2.uid == peer1.uid,
                      peer2.isDeveloperIDSigned == peer1.isDeveloperIDSigned,
                      peer2.cdhash == peer1.cdhash,
                      peer2.auditTokenBytes == peer1.auditTokenBytes,
                      resp.cliPID == Int(peer2.pid) else {
                    self.sendHelloRejection("peer_audit_token_mismatch", on: state)
                    return
                }

                let mode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: self.localTeamIDOverride)
                let keyMaterial: Data
                if peer2.isDeveloperIDSigned {
                    guard case .developerID(let teamID, let ownCDHash) = mode else {
                        self.sendHelloRejection("server_code_signature_invalid", on: state)
                        return
                    }
                    keyMaterial = EnginePeerAuthenticator.signedHandshakeKeyMaterial(
                        teamID: teamID,
                        clientCDHashHex: peer2.cdhash,
                        engineCDHashHex: ownCDHash,
                        serverChallengeHex: serverChallengeHex
                    )
                } else {
                    guard case .unsignedDev = mode, let expectedNonce else {
                        self.sendHelloRejection("invalid_dev_nonce", on: state)
                        return
                    }
                    keyMaterial = Data(expectedNonce.utf8)
                }
                let expectedMAC = EnginePeerAuthenticator.computeHandshakeMAC(
                    keyMaterial: keyMaterial,
                    serverChallengeHex: serverChallengeHex,
                    clientNonceHex: req.clientNonceHex,
                    cliPID: req.cliPID,
                    enginePID: enginePID,
                    protocolVersion: req.protocolVersion
                )
                guard EnginePeerAuthenticator.constantTimeEqual(expectedMAC, resp.responseMACHex) else {
                    self.sendHelloRejection("invalid_handshake_mac", on: state)
                    return
                }

                self.lock.lock()
                if let existing = self.activeController,
                   existing.id != state.id,
                   existing.channel.isActive,
                   !req.forceTakeover {
                    self.lock.unlock()
                    self.sendHelloRejection("controller_already_attached", on: state)
                    return
                }
                self.lock.unlock()

                Task { [weak self] in
                    guard let self else { return }
                    let snapshot = await self.delegate?.currentEngineSnapshot()
                    loop.execute { [weak self] in
                        guard let self, state.channel.isActive, !state.isHelloCompleted else {
                            return
                        }
                        self.lock.lock()
                        if let existing = self.activeController,
                           existing.id != state.id,
                           existing.channel.isActive,
                           !req.forceTakeover {
                            self.lock.unlock()
                            self.sendHelloRejection("controller_already_attached", on: state)
                            return
                        }
                        let previousController = self.activeController
                        let epoch = self.nextEpoch
                        self.nextEpoch += 1
                        state.controllerEpoch = epoch
                        let ack = EngineHelloAck(
                            accepted: true,
                            controllerEpoch: epoch,
                            privacyEligible: privacyEligible,
                            snapshot: snapshot,
                            serverNonceHex: expectedNonce
                        )
                        guard let data = try? EngineJSONCodec.encode(ack) else {
                            self.lock.unlock()
                            state.channel.close(promise: nil)
                            return
                        }
                        state.setHelloCompleted(true)
                        self.unauthenticatedConnections.remove(state.id)
                        self.activeController = state
                        self.snapshotBroadcastGeneration &+= 1
                        let registeredSnapshotGen = self.snapshotBroadcastGeneration
                        self.lock.unlock()

                        state.frameDecoder?.raiseMaxPayloadBytes(EngineWireFrame.maxPayloadBytes)
                        if let previousController, previousController.id != state.id {
                            previousController.cancelAllStreams()
                            previousController.cancelAllControls()
                            previousController.channel.close(promise: nil)
                        }
                        state.channel.writeAndFlush(
                            EngineWireFrame(streamID: 0, opcode: .helloAck, payload: data),
                            promise: nil
                        )
                        Task { [weak self] in
                            guard let self,
                                  let refreshed = await self.delegate?.currentEngineSnapshot() else {
                                return
                            }
                            if let initial = snapshot {
                                var normalizedInitial = initial
                                normalizedInitial.startedAt = .distantPast
                                normalizedInitial.uptimeSeconds = 0
                                var normalizedRefreshed = refreshed
                                normalizedRefreshed.startedAt = .distantPast
                                normalizedRefreshed.uptimeSeconds = 0
                                if normalizedInitial == normalizedRefreshed {
                                    return
                                }
                            }
                            guard let controller = self.consumePostAttachRefreshController(
                                      stateID: state.id,
                                      expectedGeneration: registeredSnapshotGen
                                  ),
                                  let eventPayload = try? EngineJSONCodec.encode(
                                      EngineEventPush(kind: "snapshot", snapshot: refreshed)
                                  ) else {
                                return
                            }
                            let frame = EngineWireFrame(
                                streamID: EngineProtocolConstants.controlStreamID,
                                opcode: .eventPush,
                                payload: eventPayload
                            )
                            controller.channel.writeAndFlush(frame, promise: nil)
                        }
                    }
                }
            }
        }
    }

    fileprivate func handleDisconnect(state: EngineServerConnectionState) {
        state.cancelAllStreams()
        state.cancelAllControls()
        lock.lock()
        unauthenticatedConnections.remove(state.id)
        if activeController?.id == state.id {
            activeController = nil
        }
        lock.unlock()
    }
}

private final class EngineIPCServerChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = EngineWireFrame

    private weak var server: EngineIPCServer?
    private weak var decoder: EngineFrameDecoder?
    private var state: EngineServerConnectionState?
    private var pendingFrames: [EngineWireFrame] = []
    private var preAuthTimeoutTask: Scheduled<Void>?
    private static let maxPendingFramesBeforeAuth = 4

    init(server: EngineIPCServer, decoder: EngineFrameDecoder) {
        self.server = server
        self.decoder = decoder
    }

    func channelActive(context: ChannelHandlerContext) {
        let connState = EngineServerConnectionState(channel: context.channel)
        connState.frameDecoder = decoder
        self.state = connState
        guard let server else {
            context.close(promise: nil)
            return
        }
        guard server.tryRegisterUnauthenticatedConnection(connState.id) else {
            context.close(promise: nil)
            return
        }
        let loop = context.eventLoop
        let channel = context.channel
        preAuthTimeoutTask = loop.scheduleTask(in: .seconds(10)) { [weak server] in
            guard !connState.isHelloCompleted else { return }
            server?.handleDisconnect(state: connState)
            channel.close(promise: nil)
        }
        server.verifyPeer(on: channel).whenComplete { [weak self] result in
            loop.execute {
                switch result {
                case .success(let identity):
                    connState.peerIdentity = identity
                    guard let self else { return }
                    let queued = self.pendingFrames
                    self.pendingFrames.removeAll()
                    for frame in queued {
                        server.handleFrame(frame, state: connState)
                    }
                case .failure:
                    self?.pendingFrames.removeAll()
                    self?.preAuthTimeoutTask?.cancel()
                    self?.preAuthTimeoutTask = nil
                    server.handleDisconnect(state: connState)
                    channel.close(promise: nil)
                }
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard let state else { return }
        if state.isHelloCompleted {
            preAuthTimeoutTask?.cancel()
            preAuthTimeoutTask = nil
        } else if frame.payload.count > EngineIPCServer.maxPreAuthPayloadBytes {
            pendingFrames.removeAll()
            preAuthTimeoutTask?.cancel()
            preAuthTimeoutTask = nil
            context.close(promise: nil)
            return
        }
        guard state.peerIdentity != nil else {
            // Buffer up to 4 bounded frames (e.g. ENGINE_HELLO) while off-loop LOCAL_PEERTOKEN completes.
            if pendingFrames.count < Self.maxPendingFramesBeforeAuth {
                pendingFrames.append(frame)
            } else {
                pendingFrames.removeAll()
                context.close(promise: nil)
            }
            return
        }
        server?.handleFrame(frame, state: state)
    }

    func channelInactive(context: ChannelHandlerContext) {
        preAuthTimeoutTask?.cancel()
        preAuthTimeoutTask = nil
        if let state {
            server?.handleDisconnect(state: state)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
