import Foundation
import MacProviderCore
import MalibuEngineProtocol

enum RemoteFleetCacheScope {
    @TaskLocal static var currentGrant: ChatCompletionRequestWire.FleetCacheGrantWire?
}

/// Control-plane proxy implementing `ModelRuntimeServing` & `EngineControlProviding`
/// over the authenticated `engine.sock` IPC channel to a long-lived `malibu-engine`.
/// Allocates zero MLX weights or Metal memory inside `macprovider-cli`.
actor RemoteEngineRuntime: ModelRuntimeServing, EngineControlProviding {
    private let client: EngineIPCClient
    private let socketURL: URL
    private let cliVersion: String
    private let attachTimeoutSeconds: Double
    private var latestEngineSnapshot: EngineRuntimeSnapshot?
    private var lastAppliedInstanceID: String?
    private var lastAppliedSnapshotSequence: UInt64 = 0
    private var externalSlotsSyncGeneration: UInt64 = 0
    private var connectionEpoch: UInt64 = 0
    private var snapshotSyncTask: Task<Void, Never>?
    private var providerStatus: ProviderStatus?
    private var nextHandleID: Int = 1
    private var signalContinuations: [UUID: AsyncStream<SwapSignal>.Continuation] = [:]
    private var activeSwapTargetID: String?
    private var parkedTupleDiscardHandler: (@Sendable (NativeMTPPublishedTupleOffer) async -> Void)?
    private var cachedTupleOffer: NativeMTPPublishedTupleOffer?
    private var relayBlindContextByRegistrationID: [Int: (modelHash: String?, isPrivacyClass: Bool)] = [:]
    private var eventStreamContinuation: AsyncStream<EngineEventPush>.Continuation?
    private var eventConsumerTask: Task<Void, Never>?
    private var connectionLostHandler: (@Sendable () -> Void)?
    private var expectedModelValidator: (@Sendable (EngineRuntimeSnapshot?) async throws -> Void)?
    private var isHandlingDisconnect = false
    private var isDetached = false
    private let maintenanceLeaseActive: @Sendable () -> Bool
    private var updaterEngineReloadSuppressUntil: Date?
    private final class PrivacyEligibleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool

        init(_ initial: Bool) {
            self.value = initial
        }

        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Bool) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private let privacyEligibleBox: PrivacyEligibleBox

    private nonisolated func updateCachedPrivacyEligible(_ eligible: Bool) {
        privacyEligibleBox.set(eligible)
    }

    nonisolated var isAttachedEnginePrivacyEligible: Bool {
        privacyEligibleBox.get()
    }

    func setUpdaterEngineReloadInProgress(_ inProgress: Bool, maxDurationSeconds: TimeInterval = 1_020) {
        if inProgress {
            updaterEngineReloadSuppressUntil = Date().addingTimeInterval(max(1, maxDurationSeconds))
        } else {
            updaterEngineReloadSuppressUntil = nil
            if !isDetached, !client.isConnected, !isHandlingDisconnect {
                Task { [weak self] in
                    await self?.handleChannelDisconnected()
                }
            }
        }
    }

    private func isDisconnectTerminationSuppressed(now: Date = Date()) -> Bool {
        if let until = updaterEngineReloadSuppressUntil {
            if now < until {
                return true
            }
            updaterEngineReloadSuppressUntil = nil
        }
        return maintenanceLeaseActive()
    }

    init(
        socketURL: URL,
        cliVersion: String,
        initialSnapshot: EngineRuntimeSnapshot?,
        client: EngineIPCClient,
        attachTimeoutSeconds: Double = 120,
        maintenanceLeaseActive: @escaping @Sendable () -> Bool = { false }
    ) {
        self.socketURL = socketURL
        self.cliVersion = cliVersion
        self.attachTimeoutSeconds = max(1, attachTimeoutSeconds)
        self.latestEngineSnapshot = initialSnapshot
        self.privacyEligibleBox = PrivacyEligibleBox(
            (initialSnapshot?.privacyEligible == true) && (initialSnapshot?.state != "disconnected")
        )
        self.lastAppliedInstanceID = initialSnapshot?.instanceID
        self.lastAppliedSnapshotSequence = initialSnapshot?.snapshotSequence ?? 0
        self.client = client
        self.maintenanceLeaseActive = maintenanceLeaseActive
    }

    func setConnectionLostHandler(_ handler: (@Sendable () -> Void)?) {
        connectionLostHandler = handler
    }

    var latestSnapshotForTest: EngineRuntimeSnapshot? {
        latestEngineSnapshot
    }

    func setExpectedModelValidator(_ validator: (@Sendable (EngineRuntimeSnapshot?) async throws -> Void)?) {
        expectedModelValidator = validator
    }

    /// F-5: Consume all incoming engine event pushes strictly in order via one serial AsyncStream consumer.
    func attachEventObserver() async {
        eventConsumerTask?.cancel()
        eventStreamContinuation?.finish()
        let (stream, continuation) = AsyncStream<EngineEventPush>.makeStream()
        eventStreamContinuation = continuation
        eventConsumerTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                await self.handleEventPush(event)
            }
        }
        client.setEventHandler { event in
            continuation.yield(event)
        }
        client.setDisconnectHandler { [weak self] in
            Task { [weak self] in
                await self?.handleChannelDisconnected()
            }
        }
        if client.isConnected, let cached = client.latestSnapshot() {
            _ = await applySnapshotIfNewer(cached)
        }
        if !client.isConnected {
            Task { [weak self] in
                await self?.handleChannelDisconnected()
            }
        }
    }

    @discardableResult
    private func applySnapshotIfNewer(_ snap: EngineRuntimeSnapshot) async -> Bool {
        if let prevInstance = lastAppliedInstanceID,
           prevInstance == snap.instanceID,
           snap.snapshotSequence > 0,
           snap.snapshotSequence < lastAppliedSnapshotSequence {
            return false
        }
        lastAppliedInstanceID = snap.instanceID
        if snap.snapshotSequence > 0 {
            lastAppliedSnapshotSequence = snap.snapshotSequence
        }
        latestEngineSnapshot = snap
        updateCachedPrivacyEligible((snap.privacyEligible == true) && snap.state != "disconnected")
        if let providerStatus {
            await enqueueProviderStatusSync(providerStatus, from: snap)
        }
        return true
    }

    private func enqueueProviderStatusSync(
        _ providerStatus: ProviderStatus,
        from snap: EngineRuntimeSnapshot
    ) async {
        externalSlotsSyncGeneration &+= 1
        let slotsGeneration = externalSlotsSyncGeneration
        let expectedEpoch = connectionEpoch
        let previousSync = snapshotSyncTask
        let nextSync = Task {
            _ = await previousSync?.value
            await self.syncProviderStatus(
                providerStatus,
                from: snap,
                externalSlotsGeneration: slotsGeneration,
                expectedConnectionEpoch: expectedEpoch
            )
        }
        snapshotSyncTask = nextSync
        await nextSync.value
    }

    private func canSyncProviderStatus(expectedEpoch: UInt64) -> Bool {
        !isDetached
            && client.isConnected
            && connectionEpoch == expectedEpoch
            && latestEngineSnapshot?.state != "disconnected"
    }

    private func syncProviderStatus(
        _ providerStatus: ProviderStatus,
        from snap: EngineRuntimeSnapshot,
        externalSlotsGeneration: UInt64,
        expectedConnectionEpoch: UInt64
    ) async {
        guard canSyncProviderStatus(expectedEpoch: expectedConnectionEpoch) else { return }
        let holdExpectedEnd = snap.cbSelfCheckAdmissionHoldExpectedEndAt.map { Date(timeIntervalSince1970: $0) }
        await providerStatus.syncRemoteRuntimeMetadata(
            modelID: snap.modelID,
            modelHash: snap.modelHash,
            modelHashAlgorithm: snap.modelHashAlgorithm,
            weightsManifestSHA256: snap.weightsManifestSHA256,
            maxContextTokens: snap.maxContextTokens,
            maxContextSource: snap.maxContextSourceRaw.flatMap(MaxContextSource.init(rawValue:)),
            slotsTotal: snap.slotsTotal,
            specDecodeDraftModelID: snap.specDecodeDraftModelID,
            specDecodeNumDraftTokens: snap.specDecodeNumDraftTokens,
            specDecodeGeneration: snap.specDecodeGeneration,
            modelLoaded: snap.modelLoaded,
            cbSelfCheckAdmissionHoldActive: snap.cbSelfCheckAdmissionHoldActive,
            cbSelfCheckAdmissionHoldExpectedEndAt: holdExpectedEnd
        )
        guard canSyncProviderStatus(expectedEpoch: expectedConnectionEpoch) else { return }
        await providerStatus.setExternalSlotsOccupied(
            snap.externalSlotsOccupied,
            generation: externalSlotsGeneration
        )
    }

    private func handleChannelDisconnected() async {
        guard !isHandlingDisconnect, !isDetached else { return }
        isHandlingDisconnect = true
        defer { isHandlingDisconnect = false }

        connectionEpoch &+= 1
        updateCachedPrivacyEligible(false)
        if var snap = latestEngineSnapshot {
            snap.modelLoaded = false
            snap.state = "disconnected"
            latestEngineSnapshot = snap
        }
        _ = await snapshotSyncTask?.value
        await providerStatus?.markRemoteEngineDisconnected(reason: "engine_ipc_disconnected")
        if let activeTarget = activeSwapTargetID {
            activeSwapTargetID = nil
            let signal = SwapSignal(targetModelID: activeTarget, outcome: .failed(reason: "engine_ipc_disconnected"))
            for cont in signalContinuations.values {
                cont.yield(signal)
            }
        }

        var reconnectDeadline = Date().addingTimeInterval(min(attachTimeoutSeconds, 60))
        var attempt = 0
        while Date() < reconnectDeadline || isDisconnectTerminationSuppressed() {
            if isDetached { return }
            if isDisconnectTerminationSuppressed() {
                reconnectDeadline = Date().addingTimeInterval(min(attachTimeoutSeconds, 60))
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            attempt += 1
            let sleepSeconds: Double = switch attempt {
            case 1: 0.25
            case 2: 0.5
            case 3: 1.0
            default: 2.0
            }
            try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
            if isDetached { return }
            do {
                let ack = try await client.reconnect(forceTakeover: false)
                if isDetached {
                    await client.detach(keepWarm: true)
                    return
                }
                if ack.snapshot?.modelLoaded != true, Date() < reconnectDeadline {
                    await client.detach(keepWarm: true)
                    continue
                }
                if ack.snapshot?.modelLoaded != true {
                    throw EngineIPCClientError.controlFailed(
                        code: "model_not_loaded",
                        message: "Engine reconnected with model_loaded=false"
                    )
                }
                try await expectedModelValidator?(ack.snapshot)
                guard client.isConnected else {
                    continue
                }
                connectionEpoch &+= 1
                if let snap = ack.snapshot {
                    if snap.instanceID != lastAppliedInstanceID {
                        lastAppliedSnapshotSequence = 0
                    }
                    let applied = await applySnapshotIfNewer(snap)
                    if !applied, let newer = latestEngineSnapshot, let providerStatus {
                        await enqueueProviderStatusSync(providerStatus, from: newer)
                    }
                }
                if latestEngineSnapshot?.modelLoaded == true,
                   client.isConnected,
                   !isDetached {
                    await providerStatus?.markRemoteEngineReconnected(reason: "engine_ipc_reconnected")
                }
                if isDetached { return }
                guard client.isConnected else {
                    connectionEpoch &+= 1
                    updateCachedPrivacyEligible(false)
                    if var snap = latestEngineSnapshot {
                        snap.modelLoaded = false
                        snap.state = "disconnected"
                        latestEngineSnapshot = snap
                    }
                    _ = await snapshotSyncTask?.value
                    await providerStatus?.markRemoteEngineDisconnected(reason: "engine_ipc_disconnected")
                    continue
                }
                return
            } catch {
                // If validator rejected a loaded model (mismatch/policy), detach and fail cleanly;
                // transient loading/disconnect states continue retrying within reconnectDeadline.
                if !client.isConnected {
                    continue
                }
                await client.detach(keepWarm: true)
                break
            }
        }

        if isDetached { return }
        await providerStatus?.markRemoteEngineDisconnected(reason: "engine_ipc_disconnected")
        connectionLostHandler?()
    }

    private func handleEventPush(_ event: EngineEventPush) async {
        if let snap = event.snapshot {
            _ = await applySnapshotIfNewer(snap)
        }
        if event.kind == "native_mtp_parked_discard", let data = event.detailJSON,
           let wire = try? EngineJSONCodec.decode(NativeMTPPublishedTupleOfferWire.self, from: data) {
            cachedTupleOffer = nil
            let offer = wire.offerValue
            if let handler = parkedTupleDiscardHandler {
                await handler(offer)
            }
        }
        if event.kind == "swap_signal", let data = event.detailJSON,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let target = obj["target_model_id"] as? String,
           let outcomeKind = obj["outcome"] as? String {
            let outcome: SwapSignal.Outcome
            switch outcomeKind {
            case "load_finished":
                outcome = .loadFinished
            case "completed":
                if activeSwapTargetID == target {
                    activeSwapTargetID = nil
                }
                outcome = .completed(newModelID: obj["new_model_id"] as? String ?? target, newModelHash: obj["new_model_hash"] as? String)
            default:
                if activeSwapTargetID == target {
                    activeSwapTargetID = nil
                }
                outcome = .failed(reason: obj["reason"] as? String ?? "swap_failed")
            }
            let signal = SwapSignal(targetModelID: target, outcome: outcome)
            for cont in signalContinuations.values {
                cont.yield(signal)
            }
        }
    }

    func detach(keepWarm: Bool = true) async {
        isDetached = true
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        eventStreamContinuation?.finish()
        eventStreamContinuation = nil
        if let activeTarget = activeSwapTargetID {
            activeSwapTargetID = nil
            let signal = SwapSignal(targetModelID: activeTarget, outcome: .failed(reason: "runtime_detached"))
            for cont in signalContinuations.values {
                cont.yield(signal)
            }
        }
        for cont in signalContinuations.values {
            cont.finish()
        }
        signalContinuations.removeAll()
        await client.detach(keepWarm: keepWarm)
    }

    // MARK: - ModelRuntimeServing

    func localResponsesCapabilities() async -> LocalResponsesCapabilities {
        let snap = currentEngineSnapshotSync()
        guard let model = snap?.modelID, snap?.modelLoaded == true else {
            return .unavailable
        }
        return LocalResponsesCapabilities.loaded(
            model: model,
            modelHash: snap?.modelHash,
            generation: snap?.specDecodeGeneration,
            runtime: "mlx_cache"
        )
    }

    func localTokenUtilityCapabilities() async -> LocalTokenUtilityCapabilities {
        let snap = currentEngineSnapshotSync()
        return LocalTokenUtilityCapabilities(
            model: snap?.modelID,
            modelHash: snap?.modelHash,
            generation: snap?.specDecodeGeneration,
            operations: (snap?.modelLoaded == true) ? ["tokenize", "detokenize", "apply-template"] : []
        )
    }

    func localTokenUtility(_ request: LocalTokenUtilityRequest, shouldCancel: @escaping @Sendable () -> Bool) async throws -> LocalTokenUtilityResult {
        var payload: [String: Any] = [
            "operation": request.operation.rawValue,
            "model": request.model,
        ]
        if let text = request.text { payload["text"] = text }
        if let tokens = request.tokens { payload["tokens"] = tokens }
        if let messages = request.messages { payload["messages"] = messages }
        let args = try JSONSerialization.data(withJSONObject: payload)
        let response = try await client.control(action: "local_token_utility", argumentsData: args, shouldCancel: shouldCancel)
        guard let data = response.payloadJSON else {
            throw APIError(status: 502, message: "Empty token utility reply from engine", code: "engine_ipc_error")
        }
        return try JSONDecoder().decode(LocalTokenUtilityResult.self, from: data)
    }

    func complete(_ request: ChatCompletionRequest, shouldCancel: @escaping @Sendable () -> Bool) async throws -> CompletionResult {
        let (result, _) = try await completeWithServedSnapshot(request, shouldCancel: shouldCancel)
        return result
    }

    func completeWithServedSnapshot(_ request: ChatCompletionRequest, shouldCancel: @escaping @Sendable () -> Bool) async throws -> (CompletionResult, RuntimeSnapshot) {
        let handle = try acquireRequestHandle(request)
        return try await completeWithServedSnapshot(request, with: handle, shouldCancel: shouldCancel)
    }

    func completeWithServedSnapshot(
        _ request: ChatCompletionRequest,
        with handle: RequestHandle,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> (CompletionResult, RuntimeSnapshot) {
        let admittedSnapshot = BoxedSnapshot(initial: handle.snapshot)
        let result = try await streamInternal(
            request,
            with: handle,
            shouldCancel: shouldCancel,
            onAdmitted: { admitted in
                let updated = RuntimeSnapshot(
                    state: .ready,
                    container: nil,
                    modelID: admitted.modelID ?? handle.snapshot.modelID,
                    modelHash: admitted.modelHash ?? handle.snapshot.modelHash,
                    modelHashAlgorithm: admitted.modelHashAlgorithm ?? handle.snapshot.modelHashAlgorithm,
                    weightsManifestSHA256: admitted.weightsManifestSHA256 ?? handle.snapshot.weightsManifestSHA256,
                    weightsManifestAlgorithm: admitted.weightsManifestAlgorithm ?? handle.snapshot.weightsManifestAlgorithm,
                    templateSupportsThinkingToggle: handle.snapshot.templateSupportsThinkingToggle,
                    templateSupportsPreserveThinking: handle.snapshot.templateSupportsPreserveThinking,
                    specDecodeGeneration: handle.snapshot.specDecodeGeneration,
                    continuousBatching: handle.snapshot.continuousBatching
                )
                admittedSnapshot.set(updated)
            },
            onChunk: { _ in }
        )
        return (result, admittedSnapshot.get())
    }

    func stream(
        _ request: ChatCompletionRequest,
        with handle: RequestHandle,
        shouldCancel: @escaping @Sendable () -> Bool,
        onChunk: @escaping @Sendable (StreamChunk) -> Void
    ) async throws -> CompletionResult {
        try await streamInternal(request, with: handle, shouldCancel: shouldCancel, onAdmitted: { _ in }, onChunk: onChunk)
    }

    private func streamInternal(
        _ request: ChatCompletionRequest,
        with handle: RequestHandle,
        shouldCancel: @escaping @Sendable () -> Bool,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) -> Void,
        onChunk: @escaping @Sendable (StreamChunk) -> Void
    ) async throws -> CompletionResult {
        try handle.drainCancelled.check()
        let relayContext = relayBlindContextByRegistrationID.removeValue(forKey: handle.registrationID)
        let effectivePrivacyClass = relayContext?.isPrivacyClass ?? false
        let expectedModelHash = relayContext?.modelHash
        let wireData = try JSONEncoder().encode(
            ChatCompletionRequestWire(
                request,
                isPrivacyClass: effectivePrivacyClass,
                remoteFleetCacheGrant: effectivePrivacyClass ? nil : RemoteFleetCacheScope.currentGrant
            )
        )
        let isLocal = LocalPreemptionLease.current != nil
        let tier: EngineAdmissionTier = isLocal ? .localInteractive : .paidMalibu

        let complete: EngineInferComplete
        do {
            complete = try await client.runInferenceStream(
                tier: tier,
                tenantID: nil,
                isLocal: isLocal,
                stream: request.stream,
                requestID: request.requestID,
                model: request.model,
                rawRequestJSON: wireData,
                conversationKey: effectivePrivacyClass ? nil : request.conversationKey,
                conversationCacheOnly: effectivePrivacyClass ? false : request.conversationCacheOnly,
                ingestProvenance: request.ingestProvenance.rawValue,
                isRelayBlind: request.isRelayBlind,
                isPrivacyClass: effectivePrivacyClass,
                expectedModelHash: expectedModelHash,
                onAdmitted: onAdmitted,
                onChunk: { chunk in
                    switch chunk.kind {
                    case .content:
                        if let text = chunk.text { onChunk(.content(text)) }
                    case .reasoning:
                        if let text = chunk.text { onChunk(.reasoning(text)) }
                    case .toolCallDelta:
                        onChunk(.toolCallDelta(StreamToolCallDelta(
                            index: chunk.toolCallIndex ?? 0,
                            id: chunk.toolCallID,
                            type: chunk.toolCallID != nil ? "function" : nil,
                            functionName: chunk.toolCallName,
                            arguments: chunk.toolCallArgumentsDelta
                        )))
                    case .progress:
                        onChunk(.progress)
                    }
                },
                shouldCancel: { shouldCancel() || handle.drainCancelled.isFired }
            )
        } catch let inferErr as EngineInferError {
            throw APIError(
                status: inferErr.status,
                message: inferErr.message,
                type: inferErr.type,
                code: inferErr.code,
                retryable: inferErr.retryableOverride ?? inferErr.retryable,
                inferenceRan: inferErr.inferenceRan ?? false,
                settlementRan: inferErr.settlementRan ?? false
            )
        }

        if let updated = complete.snapshot {
            _ = await applySnapshotIfNewer(updated)
        }

        let toolCalls = complete.toolCalls?.map {
            ToolCall(id: $0.id, functionName: $0.functionName, arguments: $0.arguments)
        }
        let disposition = ContinuousBatchSettlementDisposition(rawValue: complete.settlementDisposition) ?? .eligibleOwner
        return CompletionResult(
            content: complete.content,
            finishReason: complete.finishReason,
            promptTokens: complete.promptTokens,
            cachedPromptTokens: complete.cachedPromptTokens,
            kvCacheBytesReused: complete.kvCacheBytesReused,
            completionTokens: complete.completionTokens,
            generatedCompletionTokens: complete.generatedCompletionTokens,
            ttftMilliseconds: complete.ttftMilliseconds,
            generationMilliseconds: complete.generationMilliseconds,
            toolCalls: toolCalls,
            modelHashObserved: complete.modelHashObserved,
            settlementDisposition: disposition,
            specDecodeDraftedTokens: complete.specDecodeDraftedTokens,
            specDecodeAcceptedTokens: complete.specDecodeAcceptedTokens,
            specDecodeGeneration: complete.specDecodeGeneration,
            nativeMTPProposedTokens: complete.nativeMTPProposedTokens,
            nativeMTPAcceptedTokens: complete.nativeMTPAcceptedTokens,
            reasoningContent: complete.reasoningContent,
            reasoningTokens: complete.reasoningTokens,
            stopSequence: complete.stopSequence
        )
    }

    func preflight(_ request: ChatCompletionRequest, with handle: RequestHandle) async throws {
        try handle.drainCancelled.check()
        guard let snap = currentEngineSnapshotSync(), snap.modelLoaded else {
            throw APIError(status: 503, message: "Model not loaded", type: "server_error", code: "model_not_loaded")
        }
    }

    func pagedKVPreflight(_ request: ChatCompletionRequest, with handle: RequestHandle) async throws {
        try await preflight(request, with: handle)
    }

    func relayBlindPrepare(_ request: ChatCompletionRequest) async throws -> RelayBlindPreparedRequest {
        try await relayBlindPrepare(request, privacyClass: false)
    }

    func relayBlindPrepare(_ request: ChatCompletionRequest, privacyClass: Bool) async throws -> RelayBlindPreparedRequest {
        let wireData = try JSONEncoder().encode(ChatCompletionRequestWire(request, isPrivacyClass: privacyClass))
        let resp: EngineControlResponse
        do {
            resp = try await client.control(action: "relay_blind_prepare", argumentsData: wireData)
        } catch let EngineIPCClientError.controlFailed(code, message) {
            throw APIError(status: 503, message: message ?? "Relay-blind prepare failed", code: code ?? "relay_blind_provider_unsupported")
        }
        guard let payload = resp.payloadJSON,
              let meta = try? EngineJSONCodec.decode(RelayBlindPreparedMetadataWire.self, from: payload) else {
            throw APIError(status: 502, message: "Invalid relay_blind_prepare reply from engine", code: "engine_ipc_error")
        }
        let baseSnap = Self.toRuntimeSnapshot(currentEngineSnapshotSync(), tupleOffer: cachedTupleOffer)
        let pinnedSnapshot = RuntimeSnapshot(
            state: .ready,
            container: nil,
            modelID: meta.modelID ?? baseSnap.modelID,
            modelHash: meta.modelHash ?? baseSnap.modelHash,
            modelHashAlgorithm: meta.modelHashAlgorithm ?? baseSnap.modelHashAlgorithm,
            weightsManifestSHA256: meta.weightsManifestSHA256 ?? baseSnap.weightsManifestSHA256,
            weightsManifestAlgorithm: meta.weightsManifestAlgorithm ?? baseSnap.weightsManifestAlgorithm,
            templateSupportsThinkingToggle: meta.templateSupportsThinkingToggle,
            templateSupportsPreserveThinking: meta.templateSupportsPreserveThinking,
            specDecodeGeneration: meta.specDecodeGeneration,
            continuousBatching: baseSnap.continuousBatching,
            nativeMTPStatus: baseSnap.nativeMTPStatus,
            nativeMTPTupleOffer: baseSnap.nativeMTPTupleOffer
        )
        let regID = nextHandleID
        nextHandleID &+= 1
        relayBlindContextByRegistrationID[regID] = (modelHash: meta.modelHash, isPrivacyClass: privacyClass)
        let handle = RequestHandle(snapshot: pinnedSnapshot, registrationID: regID, drainCancelled: DrainCancelToken())
        return RelayBlindPreparedRequest(handle: handle, inputTokens: meta.inputTokens)
    }

    nonisolated func acquireRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        let snap = client.latestSnapshot()
        let runtimeSnap = Self.toRuntimeSnapshot(snap, tupleOffer: nil)
        let id = Int.random(in: 1...Int.max)
        return RequestHandle(snapshot: runtimeSnap, registrationID: id, drainCancelled: DrainCancelToken())
    }

    nonisolated func acquireLocalRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        try acquireRequestHandle(request)
    }

    func unregisterInFlight(_ id: Int) {
        relayBlindContextByRegistrationID.removeValue(forKey: id)
    }

    private static func isIPCDisconnectError(_ error: Error) -> Bool {
        if let clientErr = error as? EngineIPCClientError {
            switch clientErr {
            case .notConnected, .streamClosed:
                return true
            default:
                return false
            }
        }
        return false
    }

    func currentSnapshot() async -> RuntimeSnapshot {
        do {
            let res = try await client.control(action: "snapshot")
            if let data = res.payloadJSON,
               let snap = try? EngineJSONCodec.decode(EngineRuntimeSnapshot.self, from: data) {
                _ = await applySnapshotIfNewer(snap)
            }
        } catch {
            if Self.isIPCDisconnectError(error) {
                markLatestSnapshotDisconnected()
            }
        }
        return Self.toRuntimeSnapshot(currentEngineSnapshotSync(), tupleOffer: cachedTupleOffer)
    }

    func kvDiskTierSnapshot() async -> RuntimeKVDiskTierSnapshot? {
        guard let snap = currentEngineSnapshotSync() else { return nil }
        let enabled = snap.kvDiskEnabled ?? (snap.kvDiskActivated == true)
        return RuntimeKVDiskTierSnapshot(
            enabled: enabled,
            activated: snap.kvDiskActivated ?? false,
            unsupportedReason: nil,
            bytesUsed: snap.kvDiskBytesUsed.map(Int.init),
            maxBytes: Int(snap.kvDiskMaxBytes ?? 0)
        )
    }

    func conversationCacheCounters() async -> ConversationCacheCountersSnapshot {
        guard let res = try? await client.control(action: "conversation_cache_counters"),
              let data = res.payloadJSON,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawModels = json["models"] as? [[String: Any]] else {
            return ConversationCacheCountersSnapshot()
        }
        let parsedModels: [ConversationCacheModelCounters] = rawModels.compactMap { m in
            guard let modelID = m["model_id"] as? String else { return nil }
            func u64Dict(_ raw: Any?) -> [String: UInt64] {
                guard let dict = raw as? [String: Any] else { return [:] }
                var out: [String: UInt64] = [:]
                for (k, v) in dict {
                    if let n = v as? NSNumber { out[k] = n.uint64Value }
                }
                return out
            }
            return ConversationCacheModelCounters(
                modelID: modelID,
                lookups: (m["lookups"] as? NSNumber)?.uint64Value ?? 0,
                hits: (m["hits"] as? NSNumber)?.uint64Value ?? 0,
                cachedPromptTokens: (m["cached_prompt_tokens"] as? NSNumber)?.uint64Value ?? 0,
                misses: u64Dict(m["misses"]),
                evictions: u64Dict(m["evictions"]),
                coldSnapshotSkips: (m["cold_snapshot_skips"] as? NSNumber)?.uint64Value ?? 0,
                diskHits: (m["disk_hits"] as? NSNumber)?.uint64Value ?? 0,
                diskWrites: (m["disk_writes"] as? NSNumber)?.uint64Value ?? 0,
                entries: (m["entries"] as? NSNumber)?.intValue ?? 0,
                tokens: (m["tokens"] as? NSNumber)?.intValue ?? 0,
                bytes: (m["bytes"] as? NSNumber)?.intValue ?? 0,
                hotByteLimit: (m["hot_byte_limit"] as? NSNumber)?.intValue ?? 0
            )
        }
        return ConversationCacheCountersSnapshot(models: parsedModels)
    }

    var loadedModelHash: String? {
        get async { currentEngineSnapshotSync()?.modelHash }
    }

    var loadedModelHashAlgorithm: String? {
        get async { currentEngineSnapshotSync()?.modelHashAlgorithm }
    }

    var loadedWeightsManifestSHA256: String? {
        get async { currentEngineSnapshotSync()?.weightsManifestSHA256 }
    }

    var isLoaded: Bool {
        get async { currentEngineSnapshotSync()?.modelLoaded ?? false }
    }

    func setProviderStatus(_ providerStatus: ProviderStatus) async {
        self.providerStatus = providerStatus
        if let snap = latestEngineSnapshot {
            await enqueueProviderStatusSync(providerStatus, from: snap)
        }
    }

    nonisolated var isSettlementReceiptEligible: Bool {
        client.latestSnapshot()?.isSettlementReceiptEligible ?? true
    }

    nonisolated var settlementRuntimeSource: String? {
        client.latestSnapshot()?.settlementRuntimeSource
    }

    // MARK: - EngineControlProviding

    func runComputeScore(_ request: ComputeScoreProtocol.Request, now: Date) async -> ComputeScoreProtocol.Result {
        _ = now
        guard let args = try? EngineJSONCodec.encode(ComputeScoreRequestWire(request)),
              let resp = try? await client.control(action: "compute_score", argumentsData: args, timeoutSeconds: 30),
              let payload = resp.payloadJSON,
              let wire = try? EngineJSONCodec.decode(ComputeScoreResultWire.self, from: payload) else {
            return ComputeScoreProtocol.Result(request: request, status: .unavailable)
        }
        return wire.resultValue(for: request)
    }

    func runNativeMTPCanary(_ request: CoordinatorClient.NativeMTPCanaryRequestPayload) async -> CoordinatorClient.NativeMTPCanaryResultPayload {
        guard let args = try? EngineJSONCodec.encode(NativeMTPCanaryRequestWire(request)),
              let resp = try? await client.control(action: "native_mtp_canary", argumentsData: args, timeoutSeconds: 30),
              let payload = resp.payloadJSON,
              let wire = try? EngineJSONCodec.decode(NativeMTPCanaryResultWire.self, from: payload) else {
            return CoordinatorClient.inconclusiveNativeMTPCanaryResult(
                request: request,
                diagnostic: "remote_native_mtp_canary_ipc_failed"
            )
        }
        return wire.payloadValue
    }

    func parkNativeMTPTupleForReoffer(admissionTupleSHA256: String, servedSnapshotID: String, targetGeneration: UInt64) async -> Bool {
        let obj: [String: Any] = [
            "admission_tuple_sha256": admissionTupleSHA256,
            "served_snapshot_id": servedSnapshotID,
            "target_generation": NSNumber(value: targetGeneration),
        ]
        guard let args = try? JSONSerialization.data(withJSONObject: obj),
              let resp = try? await client.control(action: "native_mtp_park", argumentsData: args),
              let payload = resp.payloadJSON,
              let dict = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let parked = dict["parked"] as? Bool else {
            return false
        }
        return parked
    }

    func disableNativeMTPTuple(admissionTupleSHA256: String, servedSnapshotID: String, targetGeneration: UInt64, reason: NativeMTPStatusReason) async {
        let obj: [String: Any] = [
            "admission_tuple_sha256": admissionTupleSHA256,
            "served_snapshot_id": servedSnapshotID,
            "target_generation": NSNumber(value: targetGeneration),
            "reason": reason.rawValue,
        ]
        guard let args = try? JSONSerialization.data(withJSONObject: obj) else { return }
        _ = try? await client.control(action: "native_mtp_disable", argumentsData: args)
        cachedTupleOffer = nil
    }

    func restoreParkedNativeMTPTuple(_ offer: NativeMTPPublishedTupleOffer) async -> NativeMTPTupleRestoreOutcome {
        guard let args = try? EngineJSONCodec.encode(NativeMTPPublishedTupleOfferWire(offer)),
              let resp = try? await client.control(action: "native_mtp_restore", argumentsData: args),
              let payload = resp.payloadJSON,
              let dict = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let outcome = dict["outcome"] as? String else {
            return .revocationUnavailable
        }
        switch outcome {
        case "restored":
            cachedTupleOffer = offer
            return .restored
        case "revoked":
            cachedTupleOffer = nil
            return .revoked
        case "revocation_unavailable":
            return .revocationUnavailable
        default:
            cachedTupleOffer = nil
            return .gone
        }
    }

    func swapSignals() async -> AsyncStream<SwapSignal> {
        let pair = AsyncStream<SwapSignal>.makeStream(of: SwapSignal.self)
        let id = UUID()
        signalContinuations[id] = pair.continuation
        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.removeSignalContinuation(id) }
        }
        return pair.stream
    }

    private func removeSignalContinuation(_ id: UUID) {
        signalContinuations.removeValue(forKey: id)
    }

    func purgeFleetConversation(conversationKey: String) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: ["key": conversationKey]),
              let resp = try? await client.control(action: "purge_fleet_conversation", argumentsData: data),
              let payload = resp.payloadJSON,
              let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let ok = obj["purged"] as? Bool else {
            return false
        }
        return ok
    }

    func authorizeFleetCacheGrant(conversationKey: String, generation: UInt64) async throws -> ChatCompletionRequestWire.FleetCacheGrantWire {
        let obj: [String: Any] = [
            "conversation_key": conversationKey,
            "generation": NSNumber(value: generation),
        ]
        let args = try JSONSerialization.data(withJSONObject: obj)
        _ = try await client.control(action: "fleet_cache_authorize", argumentsData: args)
        return ChatCompletionRequestWire.FleetCacheGrantWire(conversationKey: conversationKey, generation: generation)
    }

    func revokeAndPurgeFleetConversation(conversationKey: String, through generation: UInt64) async -> Bool {
        let obj: [String: Any] = [
            "conversation_key": conversationKey,
            "through_generation": NSNumber(value: generation),
        ]
        guard let args = try? JSONSerialization.data(withJSONObject: obj),
              let resp = try? await client.control(action: "fleet_cache_revoke_and_purge", argumentsData: args),
              let payload = resp.payloadJSON,
              let dict = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let purged = dict["purged"] as? Bool else {
            return false
        }
        return purged
    }

    func currentNativeMTPPublishedTupleOffer() async -> NativeMTPPublishedTupleOffer? {
        guard let resp = try? await client.control(action: "native_mtp_tuple_offer"),
              let payload = resp.payloadJSON,
              !payload.isEmpty,
              let wire = try? EngineJSONCodec.decode(NativeMTPPublishedTupleOfferWire.self, from: payload) else {
            return nil
        }
        let offer = wire.offerValue
        cachedTupleOffer = offer
        return offer
    }

    func setNativeMTPParkedTupleDiscardHandler(_ handler: (@Sendable (NativeMTPPublishedTupleOffer) async -> Void)?) async {
        parkedTupleDiscardHandler = handler
    }

    func isFleetCachePurgeReady() async -> Bool {
        if let cached = latestEngineSnapshot?.fleetCachePurgeReady {
            return cached
        }
        guard let resp = try? await client.control(action: "fleet_cache_status"),
              let payload = resp.payloadJSON,
              let dict = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let ready = dict["ready"] as? Bool else {
            return false
        }
        return ready
    }

    func runInternalWarmup(
        maxTokens: Int,
        prompt: String,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> InternalWarmupResult {
        let args = try JSONSerialization.data(withJSONObject: ["max_tokens": maxTokens, "prompt": prompt])
        let resp = try await client.control(action: "internal_warmup", argumentsData: args, shouldCancel: shouldCancel)
        guard let payload = resp.payloadJSON,
              let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw APIError(status: 500, message: "Invalid warmup response from engine", code: "engine_ipc_error")
        }
        return InternalWarmupResult(
            tokensGenerated: obj["tokens_generated"] as? Int ?? 0,
            firstTokenElapsedMS: obj["first_token_ms"] as? Double ?? 0,
            totalElapsedMS: obj["total_elapsed_ms"] as? Double ?? 0
        )
    }

    func authorizedSwitchModelIDList() async -> [String] {
        guard let resp = try? await client.control(action: "authorized_switch_models"),
              let payload = resp.payloadJSON,
              let list = try? JSONDecoder().decode([String].self, from: payload) else {
            return []
        }
        return list
    }

    func switchKnobs(for targetModelID: String) async -> ModelRuntimeAdoptionServeKnobs? {
        guard let args = try? JSONSerialization.data(withJSONObject: ["target_model_id": targetModelID]),
              let resp = try? await client.control(action: "switch_knobs", argumentsData: args, timeoutSeconds: 5),
              let payload = resp.payloadJSON,
              let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              (obj["present"] as? Bool) == true,
              let maxContext = obj["max_context"] as? Int,
              let maxBatch = obj["max_batch"] as? Int else {
            return nil
        }
        let contextSource = (obj["context_source"] as? String).flatMap(MaxContextSource.init(rawValue:)) ?? .recommendationAdoption
        return ModelRuntimeAdoptionServeKnobs(
            kvBits: obj["kv_bits"] as? Int,
            maxContext: maxContext,
            maxBatch: maxBatch,
            contextSource: contextSource
        )
    }

    func beginSwap(
        targetModelID: String,
        adoptionKnobs: ModelRuntimeAdoptionServeKnobs?,
        adoptionTransactionID: String?,
        now: Date,
        creativeRestore: Bool
    ) async throws -> Task<Void, Error> {
        var reqObj: [String: Any] = [
            "target_model_id": targetModelID,
            "creative_restore": creativeRestore,
        ]
        if let adoptionTransactionID {
            reqObj["adoption_transaction_id"] = adoptionTransactionID
        }
        if let adoptionKnobs {
            var knobsObj: [String: Any] = [
                "max_context": adoptionKnobs.maxContext,
                "max_batch": adoptionKnobs.maxBatch,
                "context_source": adoptionKnobs.contextSource.rawValue,
            ]
            if let kvBits = adoptionKnobs.kvBits {
                knobsObj["kv_bits"] = kvBits
            }
            reqObj["adoption_knobs"] = knobsObj
        }
        let args = try JSONSerialization.data(withJSONObject: reqObj)
        let signals = await swapSignals()
        activeSwapTargetID = targetModelID
        do {
            _ = try await client.control(action: "switch_model", argumentsData: args, timeoutSeconds: 15)
        } catch let EngineIPCClientError.controlFailed(code, message) {
            if activeSwapTargetID == targetModelID {
                activeSwapTargetID = nil
            }
            switch code {
            case "runtime_not_ready":
                let currentState = SwapState(rawValue: currentEngineSnapshotSync()?.state ?? "loading") ?? .loading
                throw RuntimeStateMachineError.notReady(current: currentState)
            case "warm_swap_disabled":
                throw WarmSwapDisabledError()
            default:
                throw EngineIPCClientError.controlFailed(code: code, message: message)
            }
        } catch {
            if activeSwapTargetID == targetModelID {
                activeSwapTargetID = nil
            }
            throw error
        }
        return Task {
            for await signal in signals where signal.targetModelID == targetModelID {
                switch signal.outcome {
                case .loadFinished:
                    continue
                case .completed:
                    return
                case .failed(let reason):
                    throw EngineIPCClientError.controlFailed(code: "swap_failed", message: reason)
                }
            }
            throw EngineIPCClientError.controlFailed(
                code: "swap_stream_ended",
                message: "Engine swap signal stream ended before terminal swap result"
            )
        }
    }

    func servedContext() async -> (tokens: Int, source: MaxContextSource)? {
        guard let snap = currentEngineSnapshotSync(), let tokens = snap.maxContextTokens else { return nil }
        let source = snap.maxContextSourceRaw.flatMap(MaxContextSource.init(rawValue:)) ?? .operatorConfig
        return (tokens, source)
    }

    func prepareModelAdoption(_ request: ModelAdoptionAuthorityWire, now: Date) async -> ModelAdoptionPrepareResultWire {
        ModelAdoptionPrepareResultWire(
            transactionID: request.transactionID,
            accepted: false,
            reason: "remote_model_adoption_unsupported_in_phase1",
            targetModelID: nil,
            targetArtifactPath: nil,
            targetArtifactSHA256: nil,
            targetCatalogRevision: nil,
            serveKnobsSHA256: nil,
            catalogIdentitySHA256: nil
        )
    }

    func preparedModelAdoption(transactionID: String, now: Date) async -> ModelRuntimePreparedAdoption? {
        nil
    }

    func beginPreparedModelAdoption(transactionID: String, now: Date) async throws -> (ModelRuntimePreparedAdoption, Task<Void, Error>) {
        throw ModelRuntimeAdoptionError.transactionNotPrepared
    }

    func cancelPreparedModelAdoption(transactionID: String, now: Date) async -> Bool {
        false
    }

    func finalizePreparedModelAdoption(transactionID: String, now: Date) async -> Bool {
        false
    }

    func claimModelAdoptionRecovery(transactionID: String, fromModelID: String, targetModelID: String, now: Date) async -> Bool {
        false
    }

    func purgeHotConversation(conversationKey: String) async -> Bool {
        await purgeFleetConversation(conversationKey: conversationKey)
    }

    func purgeAllHotConversations() async {
        _ = try? await client.control(action: "purge_all_hot_conversations")
    }

    func remoteKVDiskPurge(mode: String, key: String?) async -> (status: String, entriesRemoved: Int, bytesFreed: Int, detail: String?)? {
        var obj: [String: Any] = ["mode": mode]
        if let key { obj["key"] = key }
        guard let args = try? JSONSerialization.data(withJSONObject: obj),
              let resp = try? await client.control(action: "kv_cache_purge", argumentsData: args),
              let payload = resp.payloadJSON,
              let dict = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return ("unavailable", 0, 0, "engine_ipc_unavailable")
        }
        return (
            dict["status"] as? String ?? "unavailable",
            dict["entries_removed"] as? Int ?? 0,
            dict["bytes_freed"] as? Int ?? 0,
            dict["detail"] as? String
        )
    }

    func remoteKVDiskStatusJSON() async -> String? {
        guard let resp = try? await client.control(action: "kv_cache_status"),
              let payload = resp.payloadJSON else {
            return nil
        }
        return String(decoding: payload, as: UTF8.self)
    }

    func remoteWarmSetAction(action: String, modelID: String?, contextTokens: Int?, slots: Int?) async -> WarmSetControlReply? {
        var obj: [String: Any] = ["action": action]
        if let modelID { obj["model_id"] = modelID }
        if let contextTokens { obj["context_tokens"] = contextTokens }
        if let slots { obj["slots"] = slots }
        guard let args = try? JSONSerialization.data(withJSONObject: obj),
              let resp = try? await client.control(action: "warm_set", argumentsData: args),
              let payload = resp.payloadJSON else {
            return nil
        }
        return try? JSONDecoder().decode(WarmSetControlReply.self, from: payload)
    }

    func cachedEngineSnapshot() -> EngineRuntimeSnapshot? {
        currentEngineSnapshotSync()
    }

    func currentEngineRuntimeSnapshot() async -> EngineRuntimeSnapshot? {
        do {
            let res = try await client.control(action: "snapshot")
            if let data = res.payloadJSON,
               let snap = try? EngineJSONCodec.decode(EngineRuntimeSnapshot.self, from: data) {
                _ = await applySnapshotIfNewer(snap)
            }
        } catch {
            if Self.isIPCDisconnectError(error) {
                markLatestSnapshotDisconnected()
            }
        }
        return currentEngineSnapshotSync()
    }

    // MARK: - Helpers

    private func markLatestSnapshotDisconnected() {
        updateCachedPrivacyEligible(false)
        if var existing = latestEngineSnapshot ?? client.latestSnapshot() {
            existing.modelLoaded = false
            existing.state = "disconnected"
            latestEngineSnapshot = existing
        }
    }

    private func currentEngineSnapshotSync() -> EngineRuntimeSnapshot? {
        latestEngineSnapshot ?? client.latestSnapshot()
    }

    private static func toRuntimeSnapshot(
        _ snap: EngineRuntimeSnapshot?,
        tupleOffer: NativeMTPPublishedTupleOffer?
    ) -> RuntimeSnapshot {
        let swapState: SwapState
        switch snap?.state {
        case "loading": swapState = .loading
        case "draining": swapState = .draining
        case "disconnected": swapState = .failed
        default: swapState = (snap?.modelLoaded == true) ? .ready : .failed
        }
        let cbMode = snap?.continuousBatchingMode.flatMap(ContinuousBatchingMode.init(rawValue:)) ?? .off
        let totalSlots = snap?.slotsTotal ?? 1
        let freeSlots = snap?.slotsFree ?? totalSlots
        let cbSnapshot: RuntimeContinuousBatchingSnapshot? = snap?.continuousBatchingMode == nil ? nil : RuntimeContinuousBatchingSnapshot(
            mode: cbMode,
            active: snap?.continuousBatchingActive ?? false,
            unsupportedReason: nil,
            pagedKVDecision: snap?.cbPagedKVDecision ?? "remote",
            cacheClass: snap?.cbCacheClass ?? "remote",
            policy: RuntimeContinuousBatchingPolicySnapshot(
                authorizationSource: "malibu_engine",
                loadStatus: snap?.cbPolicyLoadStatus ?? "remote",
                releaseID: snap?.cbPolicyReleaseID,
                policyVersion: snap?.cbPolicyVersion,
                signerKeyID: snap?.cbPolicySignerKeyID,
                policySHA256: snap?.cbPolicySHA256,
                expiresAt: snap?.cbPolicyExpiresAt,
                rolloutMode: cbMode.rawValue,
                tupleSHA256: snap?.cbPolicyTupleSHA256,
                authorized: snap?.cbPolicyAuthorized ?? (snap?.continuousBatchingActive ?? false),
                cachedTurnsAuthorized: snap?.cbPolicyCachedTurnsAuthorized ?? false,
                emergencyOffOverride: snap?.cbPolicyEmergencyOffOverride ?? false,
                localProofResult: snap?.cbLocalProofResult ?? "remote",
                decisionReason: snap?.cbDecisionReason ?? "remote_engine"
            ),
            scheduler: RuntimeContinuousBatchingSchedulerSnapshot(
                activeDecodeRows: max(0, totalSlots - freeSlots),
                waitingCount: snap?.cbSchedulerWaitingCount ?? 0,
                maxObservedBatchDepth: snap?.cbSchedulerMaxObservedBatchDepth ?? totalSlots,
                slotsTotal: totalSlots,
                slotsFree: freeSlots,
                sharedForwardCalls: snap?.cbSchedulerSharedForwardCalls ?? 0
            ),
            selfCheck: snap?.cbSelfCheckReport.map {
                ContinuousBatchingSelfCheckReport(
                    decision: $0.decision,
                    servedSlots: $0.servedSlots,
                    verifiedSlots: $0.verifiedSlots,
                    deferrals: $0.deferrals,
                    modelSHA256: $0.modelSHA256,
                    metallibSHA256: $0.metallibSHA256,
                    kernelIdentifier: $0.kernelIdentifier,
                    hardwareClass: $0.hardwareClass,
                    osBuild: $0.osBuild,
                    runtimeBuild: $0.runtimeBuild,
                    decodeWindow: $0.decodeWindow
                )
            }
        )
        let nativeSupported = snap?.nativeMTPSupported ?? false
        let nativeMode = snap?.nativeMTPMode.flatMap(NativeMTPStatusMode.init(rawValue:)) ?? .off
        let nativeStatus: NativeMTPStatusSnapshot
        if let wireStatus = snap?.nativeMTPStatus {
            nativeStatus = NativeMTPStatusSnapshot(
                supported: wireStatus.supported,
                enabled: wireStatus.enabled,
                mode: NativeMTPStatusMode(rawValue: wireStatus.mode) ?? nativeMode,
                family: wireStatus.family,
                proposalDepth: wireStatus.proposalDepth,
                requestsSinceReset: wireStatus.requestsSinceReset,
                proposedTokens: wireStatus.proposedTokens,
                acceptedTokens: wireStatus.acceptedTokens,
                rejectedTokens: wireStatus.rejectedTokens,
                bonusTokens: wireStatus.bonusTokens,
                committedTokens: wireStatus.committedTokens,
                targetForwards: wireStatus.targetForwards,
                mtpForwards: wireStatus.mtpForwards,
                preoutputFallbacks: wireStatus.preoutputFallbacks,
                postoutputFailures: wireStatus.postoutputFailures,
                capacityRejections: wireStatus.capacityRejections,
                acceptedByPosition: wireStatus.acceptedByPosition,
                verificationOverheadMS: wireStatus.verificationOverheadMS,
                throughputDeltaPPM: wireStatus.throughputDeltaPPM,
                resetGeneration: wireStatus.resetGeneration,
                lastReason: NativeMTPStatusReason(rawValue: wireStatus.lastReason)
                    ?? (nativeMode == .active ? .active : (nativeSupported ? .tupleNotAdmitted : .disabledByDefault))
            )
        } else {
            nativeStatus = NativeMTPStatusSnapshot(
                supported: nativeSupported,
                enabled: nativeSupported && nativeMode != .off,
                mode: nativeMode,
                family: "",
                proposalDepth: 0,
                requestsSinceReset: 0,
                proposedTokens: 0,
                acceptedTokens: 0,
                rejectedTokens: 0,
                bonusTokens: 0,
                committedTokens: 0,
                targetForwards: 0,
                mtpForwards: 0,
                preoutputFallbacks: 0,
                postoutputFailures: 0,
                capacityRejections: 0,
                acceptedByPosition: [],
                verificationOverheadMS: 0,
                throughputDeltaPPM: 0,
                resetGeneration: UInt64(max(0, snap?.specDecodeGeneration ?? 0)),
                lastReason: nativeMode == .active ? .active : (nativeSupported ? .tupleNotAdmitted : .disabledByDefault)
            )
        }
        let compatDraft = snap?.hasTargetCompatibleDraft ?? false
        return RuntimeSnapshot(
            state: swapState,
            container: nil,
            modelID: snap?.modelID,
            modelHash: snap?.modelHash,
            modelHashAlgorithm: snap?.modelHashAlgorithm,
            weightsManifestSHA256: snap?.weightsManifestSHA256,
            weightsManifestAlgorithm: snap?.weightsManifestAlgorithm,
            draftModelID: snap?.specDecodeDraftModelID,
            draftTargetModelID: compatDraft ? snap?.modelID : nil,
            numDraftTokens: snap?.specDecodeNumDraftTokens,
            templateSupportsThinkingToggle: snap?.templateSupportsThinkingToggle ?? false,
            templateSupportsPreserveThinking: snap?.templateSupportsPreserveThinking ?? false,
            specDecodeGeneration: snap?.specDecodeGeneration ?? 0,
            continuousBatching: cbSnapshot,
            nativeMTPStatus: nativeStatus,
            nativeMTPTupleOffer: tupleOffer
        )
    }
}

private final class BoxedSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: RuntimeSnapshot
    init(initial: RuntimeSnapshot) { self.snapshot = initial }
    func set(_ updated: RuntimeSnapshot) { lock.withLock { snapshot = updated } }
    func get() -> RuntimeSnapshot { lock.withLock { snapshot } }
}
