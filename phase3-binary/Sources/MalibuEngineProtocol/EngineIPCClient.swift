import Darwin
import Foundation
import NIOCore
import NIOPosix

public enum EngineIPCClientError: Error, CustomStringConvertible, Sendable {
    case notConnected
    case handshakeRejected(String)
    case controlFailed(code: String?, message: String?)
    case controlTimeout
    case peerAuthFailed(String)
    case streamClosed

    public var description: String {
        switch self {
        case .notConnected: return "Engine IPC client is not connected"
        case .handshakeRejected(let reason): return "Engine handshake rejected: \(reason)"
        case .controlFailed(let code, let message):
            return "Engine control error [\(code ?? "unknown")]: \(message ?? "failed")"
        case .controlTimeout: return "Engine control RPC timed out"
        case .peerAuthFailed(let detail): return "Engine peer verification failed: \(detail)"
        case .streamClosed: return "Engine IPC stream closed unexpectedly"
        }
    }
}

private struct ActiveStreamContinuations {
    let onAdmitted: @Sendable (EngineInferAdmitted) -> Void
    let onChunk: @Sendable (EngineInferChunk) -> Void
    let finish: @Sendable (Result<EngineInferComplete, Error>) -> Void
}

private enum EngineHelloStepOutcome {
    case challenge(EngineHelloChallenge)
    case rejectedAck(EngineHelloAck)
}

/// SwiftNIO Unix-domain socket IPC client used by `macprovider-cli --attach-engine`.
/// Verifies `malibu-engine` via `LOCAL_PEERTOKEN` (off-loop, fail-closed) + 2-round challenge-response,
/// supports multiplexed concurrent inference streams, control RPCs, event push updates, and clean `detach(keepWarm: true)`.
public final class EngineIPCClient: @unchecked Sendable {
    private let socketURL: URL
    private let nonceURL: URL
    private let cliVersion: String
    private let expectedEngineIdentifier: String
    private let localTeamIDOverride: String??

    private let lock = NSLock()
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var controllerEpoch: UInt64 = 0
    private var nextStreamID: UInt64 = 1
    private var cachedSnapshot: EngineRuntimeSnapshot?
    private var pendingHelloChallenge: CheckedContinuation<EngineHelloStepOutcome, Error>?
    private var pendingHello: CheckedContinuation<EngineHelloAck, Error>?
    private var pendingControl: [String: CheckedContinuation<EngineControlResponse, Error>] = [:]
    private var pendingDetach: CheckedContinuation<Void, Never>?
    private var activeStreams: [UInt64: ActiveStreamContinuations] = [:]
    private var eventHandler: (@Sendable (EngineEventPush) -> Void)?
    private var disconnectHandler: (@Sendable () -> Void)?
    private var intentionallyClosed = false

    public init(
        socketURL: URL = EngineProtocolConstants.defaultSocketURL(),
        nonceURL: URL? = nil,
        cliVersion: String,
        expectedEngineIdentifier: String = EnginePeerSigningIdentifiers.engine,
        localTeamIDOverride: String?? = nil
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.nonceURL = (nonceURL ?? EngineProtocolConstants.defaultNonceURL(forSocket: socketURL)).standardizedFileURL
        self.cliVersion = cliVersion
        self.expectedEngineIdentifier = expectedEngineIdentifier
        self.localTeamIDOverride = localTeamIDOverride
    }

    public func setEventHandler(_ handler: (@Sendable (EngineEventPush) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    public func setDisconnectHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        disconnectHandler = handler
        lock.unlock()
    }

    public func latestSnapshot() -> EngineRuntimeSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return cachedSnapshot
    }

    public var currentEpoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return controllerEpoch
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return channel?.isActive == true
    }

    @discardableResult
    public func connect(forceTakeover: Bool = false) async throws -> EngineHelloAck {
        try EnginePeerAuthenticator.verifyPrivateDirectory(socketURL.deletingLastPathComponent())

        let selfMode = EnginePeerAuthenticator.currentSelfSigningMode(localTeamIDOverride: localTeamIDOverride)
        let devNonce: String?
        switch selfMode {
        case .signedSelfVerificationFailed(let reason):
            throw EngineIPCClientError.peerAuthFailed("self verification failed (\(reason))")
        case .developerID:
            devNonce = nil
        case .unsignedDev:
            devNonce = try EnginePeerAuthenticator.readEphemeralNonce(at: nonceURL)
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { [weak self] channel in
                guard let self else { return channel.close() }
                return channel.pipeline.addHandlers([
                    ByteToMessageHandler(EngineFrameDecoder()),
                    MessageToByteHandler(EngineFrameEncoder()),
                    EngineIPCClientChannelHandler(client: self)
                ])
            }

        let connectedChannel: Channel
        do {
            connectedChannel = try await bootstrap.connect(unixDomainSocketPath: socketURL.path).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        // Verify engine server identity via LOCAL_PEERTOKEN off any NIO event loop with bounded timeout (F-7).
        let serverPeer: EnginePeerIdentity
        do {
            guard let socketProvider = connectedChannel as? SocketOptionProvider else {
                throw EnginePeerAuthError.auditTokenUnavailable
            }
            let level = NIOBSDSocket.OptionLevel(rawValue: 0)
            let name = NIOBSDSocket.Option(rawValue: 0x006)
            let token: audit_token_t = try await socketProvider.unsafeGetSocketOption(level: level, name: name).get()
            serverPeer = try await EnginePeerAuthenticator.verifyAuditTokenAsync(
                token,
                expectedSignedIdentifier: expectedEngineIdentifier,
                localTeamIDOverride: localTeamIDOverride,
                timeoutSeconds: 10
            )
            if selfMode.isDeveloperIDSigned, !serverPeer.isDeveloperIDSigned {
                throw EnginePeerAuthError.codeSignatureInvalid("signed client requires Developer ID signed engine")
            }
            if !serverPeer.isDeveloperIDSigned, devNonce == nil {
                throw EnginePeerAuthError.nonceMismatch
            }
        } catch {
            try? await connectedChannel.close().get()
            try? await group.shutdownGracefully()
            throw EngineIPCClientError.peerAuthFailed(String(describing: error))
        }

        lock.lock()
        self.intentionallyClosed = false
        self.group = group
        self.channel = connectedChannel
        lock.unlock()

        let ack: EngineHelloAck
        do {
            let cliPID = Int(getpid())
            let clientNonceHex = EnginePeerAuthenticator.generateRandomHex(byteCount: 32)
            let hello = EngineHelloRequest(
                cliVersion: cliVersion,
                cliPID: cliPID,
                authNonceHex: devNonce,
                clientNonceHex: clientNonceHex,
                forceTakeover: forceTakeover
            )
            let helloPayload = try EngineJSONCodec.encode(hello)
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                self?.resumeHelloChallenge(with: .failure(EngineIPCClientError.controlTimeout))
                self?.resumeHello(with: .failure(EngineIPCClientError.controlTimeout))
            }
            defer { timeoutTask.cancel() }

            let step1: EngineHelloStepOutcome = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    if Task.isCancelled {
                        lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let isActive = connectedChannel.isActive
                    if isActive {
                        self.pendingHelloChallenge = continuation
                    }
                    lock.unlock()
                    guard isActive else {
                        continuation.resume(throwing: EngineIPCClientError.streamClosed)
                        return
                    }
                    let promise = connectedChannel.eventLoop.makePromise(of: Void.self)
                    promise.futureResult.whenFailure { [weak self] error in
                        self?.resumeHelloChallenge(with: .failure(error))
                    }
                    connectedChannel.writeAndFlush(
                        EngineWireFrame(streamID: 0, opcode: .hello, payload: helloPayload),
                        promise: promise
                    )
                }
            } onCancel: { [weak self] in
                self?.resumeHelloChallenge(with: .failure(CancellationError()))
            }

            switch step1 {
            case .rejectedAck(let earlyReject):
                ack = earlyReject
            case .challenge(let challenge):
                guard challenge.protocolVersion == EngineProtocolConstants.protocolVersion,
                      challenge.enginePID == Int(serverPeer.pid),
                      !challenge.serverChallengeHex.isEmpty else {
                    throw EngineIPCClientError.handshakeRejected("engine_challenge_pid_or_protocol_mismatch")
                }

                let keyMaterial: Data
                switch selfMode {
                case .developerID(let teamID, let ownCDHash):
                    keyMaterial = EnginePeerAuthenticator.signedHandshakeKeyMaterial(
                        teamID: teamID,
                        clientCDHashHex: ownCDHash,
                        engineCDHashHex: serverPeer.cdhash,
                        serverChallengeHex: challenge.serverChallengeHex
                    )
                case .unsignedDev:
                    guard let devNonce else {
                        throw EnginePeerAuthError.nonceMismatch
                    }
                    keyMaterial = Data(devNonce.utf8)
                case .signedSelfVerificationFailed(let reason):
                    throw EngineIPCClientError.peerAuthFailed(reason)
                }
                let responseMAC = EnginePeerAuthenticator.computeHandshakeMAC(
                    keyMaterial: keyMaterial,
                    serverChallengeHex: challenge.serverChallengeHex,
                    clientNonceHex: clientNonceHex,
                    cliPID: cliPID,
                    enginePID: challenge.enginePID,
                    protocolVersion: EngineProtocolConstants.protocolVersion
                )
                let responsePayload = try EngineJSONCodec.encode(
                    EngineHelloResponse(responseMACHex: responseMAC, cliPID: cliPID)
                )

                ack = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        lock.lock()
                        if Task.isCancelled {
                            lock.unlock()
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        let isActive = connectedChannel.isActive
                        if isActive {
                            self.pendingHello = continuation
                        }
                        lock.unlock()
                        guard isActive else {
                            continuation.resume(throwing: EngineIPCClientError.streamClosed)
                            return
                        }
                        let promise = connectedChannel.eventLoop.makePromise(of: Void.self)
                        promise.futureResult.whenFailure { [weak self] error in
                            self?.resumeHello(with: .failure(error))
                        }
                        connectedChannel.writeAndFlush(
                            EngineWireFrame(streamID: 0, opcode: .helloResponse, payload: responsePayload),
                            promise: promise
                        )
                    }
                } onCancel: { [weak self] in
                    self?.resumeHello(with: .failure(CancellationError()))
                }
            }
        } catch {
            await close()
            throw error
        }

        guard ack.accepted else {
            await close()
            throw EngineIPCClientError.handshakeRejected(ack.rejectionReason ?? "rejected")
        }

        if case .unsignedDev = selfMode, let devNonce {
            guard let serverNonce = ack.serverNonceHex,
                  EnginePeerAuthenticator.constantTimeEqual(devNonce, serverNonce) else {
                await close()
                throw EnginePeerAuthError.nonceMismatch
            }
        }

        lock.lock()
        self.controllerEpoch = ack.controllerEpoch
        if let snap = ack.snapshot {
            updateCachedSnapshotIfNewer(snap)
        }
        lock.unlock()
        return ack
    }

    @discardableResult
    public func reconnect(forceTakeover: Bool = false) async throws -> EngineHelloAck {
        await close()
        return try await connect(forceTakeover: forceTakeover)
    }

    public func detach(keepWarm: Bool = true) async {
        lock.lock()
        intentionallyClosed = true
        let activeChannel = channel
        let epoch = controllerEpoch
        lock.unlock()
        if let activeChannel, activeChannel.isActive,
           let data = try? EngineJSONCodec.encode(EngineDetachRequest(controllerEpoch: epoch, keepWarm: keepWarm)) {
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.resumePendingDetach()
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if activeChannel.isActive, pendingDetach == nil {
                    pendingDetach = continuation
                    lock.unlock()
                    let promise = activeChannel.eventLoop.makePromise(of: Void.self)
                    promise.futureResult.whenFailure { [weak self] _ in
                        self?.resumePendingDetach()
                    }
                    activeChannel.writeAndFlush(
                        EngineWireFrame(streamID: 0, opcode: .detach, payload: data),
                        promise: promise
                    )
                } else {
                    lock.unlock()
                    continuation.resume()
                }
            }
            timeoutTask.cancel()
        }
        await close()
    }

    public func close() async {
        lock.lock()
        intentionallyClosed = true
        let activeChannel = channel
        let activeGroup = group
        channel = nil
        group = nil
        let helloChallengeCont = pendingHelloChallenge
        pendingHelloChallenge = nil
        let helloCont = pendingHello
        pendingHello = nil
        let detachCont = pendingDetach
        pendingDetach = nil
        let controlConts = pendingControl
        pendingControl.removeAll()
        let streamConts = activeStreams
        activeStreams.removeAll()
        lock.unlock()

        detachCont?.resume()
        helloChallengeCont?.resume(throwing: EngineIPCClientError.streamClosed)
        helloCont?.resume(throwing: EngineIPCClientError.streamClosed)
        for (_, cont) in controlConts {
            cont.resume(throwing: EngineIPCClientError.streamClosed)
        }
        for (_, stream) in streamConts {
            stream.finish(.failure(EngineIPCClientError.streamClosed))
        }
        if let activeChannel {
            try? await activeChannel.close().get()
        }
        if let activeGroup {
            try? await activeGroup.shutdownGracefully()
        }
    }

    private func resumePendingDetach() {
        lock.lock()
        let detachCont = pendingDetach
        pendingDetach = nil
        lock.unlock()
        detachCont?.resume()
    }

    public func control(
        action: String,
        argumentsData: Data? = nil,
        timeoutSeconds: TimeInterval = 15,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) async throws -> EngineControlResponse {
        if shouldCancel?() == true || Task.isCancelled {
            throw CancellationError()
        }
        let reqID = UUID().uuidString.lowercased()
        let epoch: UInt64 = lock.withLock { controllerEpoch }
        let request = EngineControlRequest(
            requestID: reqID,
            controllerEpoch: epoch,
            action: action,
            argumentsJSON: argumentsData
        )
        let payload = try EngineJSONCodec.encode(request)

        let timeoutNS = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNS)
            if self?.resumeControl(reqID, with: .failure(EngineIPCClientError.controlTimeout)) == true {
                self?.sendControlCancel(requestID: reqID, epoch: epoch, reason: "timeout")
            }
        }
        defer { timeoutTask.cancel() }

        let cancelPollTask: Task<Void, Never>? = shouldCancel.map { shouldCancelFn in
            Task { [weak self] in
                while !Task.isCancelled {
                    if shouldCancelFn() {
                        if self?.resumeControl(reqID, with: .failure(CancellationError())) == true {
                            self?.sendControlCancel(requestID: reqID, epoch: epoch, reason: "caller_cancelled")
                        }
                        break
                    }
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
        }
        defer { cancelPollTask?.cancel() }

        let response: EngineControlResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled || shouldCancel?() == true {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let activeChannel = channel, activeChannel.isActive else {
                    lock.unlock()
                    continuation.resume(throwing: EngineIPCClientError.notConnected)
                    return
                }
                pendingControl[reqID] = continuation
                lock.unlock()
                let promise = activeChannel.eventLoop.makePromise(of: Void.self)
                promise.futureResult.whenFailure { [weak self] error in
                    _ = self?.resumeControl(reqID, with: .failure(error))
                }
                activeChannel.writeAndFlush(
                    EngineWireFrame(streamID: 0, opcode: .controlRequest, payload: payload),
                    promise: promise
                )
            }
        } onCancel: { [weak self] in
            if self?.resumeControl(reqID, with: .failure(CancellationError())) == true {
                self?.sendControlCancel(requestID: reqID, epoch: epoch, reason: "task_cancelled")
            }
        }
        if !response.ok {
            throw EngineIPCClientError.controlFailed(code: response.errorCode, message: response.errorMessage)
        }
        return response
    }

    private func sendControlCancel(requestID: String, epoch: UInt64, reason: String) {
        let activeChannel: Channel? = lock.withLock { channel }
        guard let activeChannel, activeChannel.isActive,
              let data = try? EngineJSONCodec.encode(EngineControlCancel(requestID: requestID, controllerEpoch: epoch, reason: reason)) else {
            return
        }
        activeChannel.writeAndFlush(
            EngineWireFrame(streamID: 0, opcode: .controlCancel, payload: data),
            promise: nil
        )
    }

    private func resumeHelloChallenge(with result: Result<EngineHelloStepOutcome, Error>) {
        lock.lock()
        let cont = pendingHelloChallenge
        pendingHelloChallenge = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    private func resumeHello(with result: Result<EngineHelloAck, Error>) {
        lock.lock()
        let cont = pendingHello
        pendingHello = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    @discardableResult
    private func resumeControl(_ reqID: String, with result: Result<EngineControlResponse, Error>) -> Bool {
        lock.lock()
        let cont = pendingControl.removeValue(forKey: reqID)
        lock.unlock()
        cont?.resume(with: result)
        return cont != nil
    }

    private func finishStream(_ streamID: UInt64, with result: Result<EngineInferComplete, Error>) {
        lock.lock()
        let callbacks = activeStreams.removeValue(forKey: streamID)
        lock.unlock()
        callbacks?.finish(result)
    }

    public func runInferenceStream(
        tier: EngineAdmissionTier,
        tenantID: String? = nil,
        isLocal: Bool,
        stream: Bool,
        requestID: String?,
        model: String,
        rawRequestJSON: Data,
        conversationKey: String?,
        conversationCacheOnly: Bool,
        ingestProvenance: String,
        isRelayBlind: Bool,
        isPrivacyClass: Bool = false,
        expectedModelHash: String? = nil,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete {
        let (streamID, epoch): (UInt64, UInt64) = try lock.withLock {
            guard channel?.isActive == true else {
                throw EngineIPCClientError.notConnected
            }
            let id = nextStreamID
            nextStreamID += 1
            return (id, controllerEpoch)
        }

        let wireReq = EngineInferRequest(
            controllerEpoch: epoch,
            tier: tier,
            tenantID: tenantID,
            isLocal: isLocal,
            stream: stream,
            requestID: requestID,
            model: model,
            rawRequestJSON: rawRequestJSON,
            conversationKey: conversationKey,
            conversationCacheOnly: conversationCacheOnly,
            ingestProvenance: ingestProvenance,
            isRelayBlind: isRelayBlind,
            isPrivacyClass: isPrivacyClass,
            expectedModelHash: expectedModelHash
        )
        let payload = try EngineJSONCodec.encode(wireReq)

        let cancelGate = StreamCancelOrderGate()
        let cancelTask = Task { [weak self] in
            while !Task.isCancelled {
                if shouldCancel() {
                    if let active = cancelGate.channelIfStartQueued(clientLock: self?.lock, clientChannel: { self?.channel }),
                       active.isActive,
                       let data = try? EngineJSONCodec.encode(EngineInferCancel(reason: "caller_cancelled")) {
                        active.writeAndFlush(
                            EngineWireFrame(streamID: streamID, opcode: .inferCancel, payload: data),
                            promise: nil
                        )
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        defer { cancelTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let callbacks = ActiveStreamContinuations(
                    onAdmitted: onAdmitted,
                    onChunk: onChunk,
                    finish: { result in
                        continuation.resume(with: result)
                    }
                )
                lock.lock()
                if Task.isCancelled || shouldCancel() {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let activeChannel = channel, activeChannel.isActive else {
                    lock.unlock()
                    continuation.resume(throwing: EngineIPCClientError.notConnected)
                    return
                }
                activeStreams[streamID] = callbacks
                lock.unlock()
                let promise = activeChannel.eventLoop.makePromise(of: Void.self)
                promise.futureResult.whenFailure { [weak self] error in
                    self?.finishStream(streamID, with: .failure(error))
                }
                activeChannel.eventLoop.execute {
                    activeChannel.writeAndFlush(
                        EngineWireFrame(streamID: streamID, opcode: .inferStart, payload: payload),
                        promise: promise
                    )
                    let sendDeferredCancel = cancelGate.markStartQueued()
                    if sendDeferredCancel, activeChannel.isActive,
                       let data = try? EngineJSONCodec.encode(EngineInferCancel(reason: "caller_cancelled")) {
                        activeChannel.writeAndFlush(
                            EngineWireFrame(streamID: streamID, opcode: .inferCancel, payload: data),
                            promise: nil
                        )
                    }
                }
            }
        } onCancel: { [weak self] in
            if cancelGate.requestCancel(),
               let active = self?.lock.withLock({ self?.channel }),
               active.isActive,
               let data = try? EngineJSONCodec.encode(EngineInferCancel(reason: "caller_cancelled")) {
                active.eventLoop.execute {
                    active.writeAndFlush(
                        EngineWireFrame(streamID: streamID, opcode: .inferCancel, payload: data),
                        promise: nil
                    )
                }
            }
        }
    }

    fileprivate func handleInboundFrame(_ frame: EngineWireFrame) {
        switch frame.opcode {
        case .helloChallenge:
            lock.lock()
            let challengeCont = pendingHelloChallenge
            pendingHelloChallenge = nil
            lock.unlock()
            do {
                let challenge = try EngineJSONCodec.decode(EngineHelloChallenge.self, from: frame.payload)
                challengeCont?.resume(returning: .challenge(challenge))
            } catch {
                challengeCont?.resume(throwing: error)
            }

        case .helloAck:
            lock.lock()
            let challengeCont = pendingHelloChallenge
            pendingHelloChallenge = nil
            let cont = pendingHello
            pendingHello = nil
            lock.unlock()
            do {
                let ack = try EngineJSONCodec.decode(EngineHelloAck.self, from: frame.payload)
                if let challengeCont {
                    challengeCont.resume(returning: .rejectedAck(ack))
                } else {
                    cont?.resume(returning: ack)
                }
            } catch {
                challengeCont?.resume(throwing: error)
                cont?.resume(throwing: error)
            }

        case .detachAck:
            resumePendingDetach()

        case .controlResponse:
            guard let resp = try? EngineJSONCodec.decode(EngineControlResponse.self, from: frame.payload) else {
                return
            }
            lock.lock()
            let cont = pendingControl.removeValue(forKey: resp.requestID)
            lock.unlock()
            cont?.resume(returning: resp)

        case .eventPush:
            guard let event = try? EngineJSONCodec.decode(EngineEventPush.self, from: frame.payload) else {
                return
            }
            lock.lock()
            if let snap = event.snapshot {
                updateCachedSnapshotIfNewer(snap)
            }
            let handler = eventHandler
            lock.unlock()
            handler?(event)

        case .inferAdmitted:
            guard let admitted = try? EngineJSONCodec.decode(EngineInferAdmitted.self, from: frame.payload) else {
                return
            }
            lock.lock()
            let callbacks = activeStreams[frame.streamID]
            lock.unlock()
            callbacks?.onAdmitted(admitted)

        case .inferChunk:
            guard let chunk = try? EngineJSONCodec.decode(EngineInferChunk.self, from: frame.payload) else {
                return
            }
            lock.lock()
            let callbacks = activeStreams[frame.streamID]
            lock.unlock()
            callbacks?.onChunk(chunk)

        case .inferComplete:
            lock.lock()
            let callbacks = activeStreams.removeValue(forKey: frame.streamID)
            lock.unlock()
            guard let callbacks else { return }
            do {
                let complete = try EngineJSONCodec.decode(EngineInferComplete.self, from: frame.payload)
                if let snap = complete.snapshot {
                    lock.lock()
                    updateCachedSnapshotIfNewer(snap)
                    lock.unlock()
                }
                callbacks.finish(.success(complete))
            } catch {
                callbacks.finish(.failure(error))
            }

        case .inferError:
            lock.lock()
            let callbacks = activeStreams.removeValue(forKey: frame.streamID)
            lock.unlock()
            guard let callbacks else { return }
            if let inferErr = try? EngineJSONCodec.decode(EngineInferError.self, from: frame.payload) {
                if inferErr.cancelled {
                    callbacks.finish(.failure(CancellationError()))
                } else {
                    callbacks.finish(.failure(inferErr))
                }
            } else {
                callbacks.finish(.failure(EngineIPCClientError.streamClosed))
            }

        default:
            break
        }
    }

    /// Caller must hold `lock`.
    private func updateCachedSnapshotIfNewer(_ snapshot: EngineRuntimeSnapshot) {
        if let existing = cachedSnapshot,
           existing.instanceID == snapshot.instanceID,
           snapshot.snapshotSequence < existing.snapshotSequence {
            return
        }
        cachedSnapshot = snapshot
    }

    fileprivate func handleChannelInactive() {
        lock.lock()
        let shouldNotifyDisconnect = !intentionallyClosed
        let onDisconnect = disconnectHandler
        let helloChallengeCont = pendingHelloChallenge
        pendingHelloChallenge = nil
        let helloCont = pendingHello
        pendingHello = nil
        let detachCont = pendingDetach
        pendingDetach = nil
        let controlConts = pendingControl
        pendingControl.removeAll()
        let streamConts = activeStreams
        activeStreams.removeAll()
        if var snap = cachedSnapshot {
            snap.modelLoaded = false
            snap.state = "disconnected"
            cachedSnapshot = snap
        }
        lock.unlock()

        detachCont?.resume()
        helloChallengeCont?.resume(throwing: EngineIPCClientError.streamClosed)
        helloCont?.resume(throwing: EngineIPCClientError.streamClosed)
        for (_, cont) in controlConts {
            cont.resume(throwing: EngineIPCClientError.streamClosed)
        }
        for (_, stream) in streamConts {
            stream.finish(.failure(EngineIPCClientError.streamClosed))
        }
        if shouldNotifyDisconnect {
            onDisconnect?()
        }
    }
}

private final class EngineIPCClientChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = EngineWireFrame

    private weak var client: EngineIPCClient?

    init(client: EngineIPCClient) {
        self.client = client
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        client?.handleInboundFrame(frame)
    }

    func channelInactive(context: ChannelHandlerContext) {
        client?.handleChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

private final class StreamCancelOrderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var startQueued = false
    private var cancelPending = false
    private var cancelSent = false

    func markStartQueued() -> Bool {
        lock.withLock {
            startQueued = true
            guard cancelPending, !cancelSent else { return false }
            cancelSent = true
            return true
        }
    }

    func requestCancel() -> Bool {
        lock.withLock {
            cancelPending = true
            guard startQueued, !cancelSent else { return false }
            cancelSent = true
            return true
        }
    }

    func channelIfStartQueued(
        clientLock: NSLock?,
        clientChannel: () -> Channel?
    ) -> Channel? {
        guard requestCancel() else { return nil }
        return clientLock?.withLock { clientChannel() }
    }
}
