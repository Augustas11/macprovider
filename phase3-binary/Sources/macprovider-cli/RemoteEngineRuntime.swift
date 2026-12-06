import Foundation
import MacProviderCore
import MalibuEngineProtocol

/// Control-plane proxy implementing `ModelRuntimeServing` & `EngineControlProviding`
/// over the authenticated `engine.sock` IPC channel to a long-lived `malibu-engine`.
/// Allocates zero MLX weights or Metal memory inside `macprovider-cli`.
actor RemoteEngineRuntime: ModelRuntimeServing, EngineControlProviding {
    private let client: EngineIPCClient
    private let socketURL: URL
    private let cliVersion: String
    private var latestEngineSnapshot: EngineRuntimeSnapshot?
    private var providerStatus: ProviderStatus?
    private var nextHandleID: Int = 1
    private var signalContinuations: [UUID: AsyncStream<SwapSignal>.Continuation] = [:]
    private var activeSwapTargetID: String?
    private var connectionLostHandler: (@Sendable () -> Void)?
    private var expectedModelValidator: (@Sendable (EngineRuntimeSnapshot?) throws -> Void)?
    private var isHandlingDisconnect = false

    init(
        socketURL: URL,
        cliVersion: String,
        initialSnapshot: EngineRuntimeSnapshot?,
        client: EngineIPCClient
    ) {
        self.socketURL = socketURL
        self.cliVersion = cliVersion
        self.latestEngineSnapshot = initialSnapshot
        self.client = client
    }

    func setConnectionLostHandler(_ handler: (@Sendable () -> Void)?) {
        connectionLostHandler = handler
    }

    func setExpectedModelValidator(_ validator: (@Sendable (EngineRuntimeSnapshot?) throws -> Void)?) {
        expectedModelValidator = validator
    }

    func attachEventObserver() {
        client.setEventHandler { [weak self] event in
            Task { [weak self] in
                await self?.handleEventPush(event)
            }
        }
        client.setDisconnectHandler { [weak self] in
            Task { [weak self] in
                await self?.handleChannelDisconnected()
            }
        }
        if !client.isConnected {
            Task { [weak self] in
                await self?.handleChannelDisconnected()
            }
        }
    }

    private func handleChannelDisconnected() async {
        guard !isHandlingDisconnect else { return }
        isHandlingDisconnect = true
        defer { isHandlingDisconnect = false }

        if var snap = latestEngineSnapshot {
            snap.modelLoaded = false
            snap.state = "disconnected"
            latestEngineSnapshot = snap
        }
        if let activeTarget = activeSwapTargetID {
            activeSwapTargetID = nil
            let signal = SwapSignal(targetModelID: activeTarget, outcome: .failed(reason: "engine_ipc_disconnected"))
            for cont in signalContinuations.values {
                cont.yield(signal)
            }
        }

        for attempt in 1...2 {
            try? await Task.sleep(nanoseconds: attempt == 1 ? 250_000_000 : 500_000_000)
            do {
                let ack = try await client.reconnect(forceTakeover: false)
                try expectedModelValidator?(ack.snapshot)
                guard client.isConnected else {
                    continue
                }
                latestEngineSnapshot = ack.snapshot
                if let occupied = ack.snapshot?.externalSlotsOccupied {
                    await providerStatus?.setExternalSlotsOccupied(occupied)
                }
                return
            } catch {
                // If validator rejected the reattached engine's loaded model, detach cleanly and surface lost connection.
                if !client.isConnected {
                    continue
                }
                await client.detach(keepWarm: true)
                break
            }
        }

        await providerStatus?.setState(.unavailable, reason: "engine_ipc_disconnected")
        connectionLostHandler?()
    }

    private func handleEventPush(_ event: EngineEventPush) async {
        if let snap = event.snapshot {
            latestEngineSnapshot = snap
            await providerStatus?.setExternalSlotsOccupied(snap.externalSlotsOccupied)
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
        let wireData = try JSONEncoder().encode(ChatCompletionRequestWire(request))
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
                conversationKey: request.conversationKey,
                conversationCacheOnly: request.conversationCacheOnly,
                ingestProvenance: request.ingestProvenance.rawValue,
                isRelayBlind: request.isRelayBlind,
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
            latestEngineSnapshot = updated
            await providerStatus?.setExternalSlotsOccupied(updated.externalSlotsOccupied)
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
        // Phase 1 hard-refuses privacy_class when attached to remote engine (Phase 2 moves RelayBlindProvider to engine).
        throw APIError(
            status: 503,
            message: "Relay-blind / privacy-class serving is disabled in Phase 1 --attach-engine mode.",
            code: "privacy_class_unavailable_in_split_phase1"
        )
    }

    nonisolated func acquireRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        let snap = client.latestSnapshot()
        let runtimeSnap = Self.toRuntimeSnapshot(snap)
        let id = Int.random(in: 1...Int.max)
        return RequestHandle(snapshot: runtimeSnap, registrationID: id, drainCancelled: DrainCancelToken())
    }

    nonisolated func acquireLocalRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        try acquireRequestHandle(request)
    }

    func unregisterInFlight(_ id: Int) {
        _ = id
    }

    func currentSnapshot() async -> RuntimeSnapshot {
        do {
            let res = try await client.control(action: "snapshot")
            if let data = res.payloadJSON,
               let snap = try? EngineJSONCodec.decode(EngineRuntimeSnapshot.self, from: data) {
                latestEngineSnapshot = snap
                await providerStatus?.setExternalSlotsOccupied(snap.externalSlotsOccupied)
            }
        } catch {
            markLatestSnapshotDisconnected()
        }
        return Self.toRuntimeSnapshot(currentEngineSnapshotSync())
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
        return ComputeScoreProtocol.Result(
            request: request,
            status: .unavailable
        )
    }

    func runNativeMTPCanary(_ request: CoordinatorClient.NativeMTPCanaryRequestPayload) async -> CoordinatorClient.NativeMTPCanaryResultPayload {
        CoordinatorClient.inconclusiveNativeMTPCanaryResult(
            request: request,
            diagnostic: "native MTP canary remote execution deferred to Phase 2"
        )
    }

    func parkNativeMTPTupleForReoffer(admissionTupleSHA256: String, servedSnapshotID: String, targetGeneration: UInt64) async -> Bool {
        false
    }

    func disableNativeMTPTuple(admissionTupleSHA256: String, servedSnapshotID: String, targetGeneration: UInt64, reason: NativeMTPStatusReason) async {}

    func restoreParkedNativeMTPTuple(_ offer: NativeMTPPublishedTupleOffer) async -> NativeMTPTupleRestoreOutcome {
        .gone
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

    func currentNativeMTPPublishedTupleOffer() async -> NativeMTPPublishedTupleOffer? {
        nil
    }

    func setNativeMTPParkedTupleDiscardHandler(_ handler: (@Sendable (NativeMTPPublishedTupleOffer) async -> Void)?) async {
        _ = handler
    }

    func isFleetCachePurgeReady() async -> Bool {
        false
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
        nil
    }

    func beginSwap(
        targetModelID: String,
        adoptionKnobs: ModelRuntimeAdoptionServeKnobs?,
        adoptionTransactionID: String?,
        now: Date,
        creativeRestore: Bool
    ) async throws -> Task<Void, Error> {
        let args = try JSONSerialization.data(withJSONObject: ["target_model_id": targetModelID])
        do {
            _ = try await client.control(action: "switch_model", argumentsData: args, timeoutSeconds: 15)
            activeSwapTargetID = targetModelID
            return Task {}
        } catch let EngineIPCClientError.controlFailed(code, message) {
            switch code {
            case "runtime_not_ready":
                let currentState = SwapState(rawValue: currentEngineSnapshotSync()?.state ?? "loading") ?? .loading
                throw RuntimeStateMachineError.notReady(current: currentState)
            case "warm_swap_disabled":
                throw WarmSwapDisabledError()
            default:
                throw EngineIPCClientError.controlFailed(code: code, message: message)
            }
        }
    }

    func servedContext() async -> (tokens: Int, source: MaxContextSource)? {
        guard let tokens = currentEngineSnapshotSync()?.maxContextTokens else { return nil }
        return (tokens, .operatorConfig)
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
                latestEngineSnapshot = snap
                await providerStatus?.setExternalSlotsOccupied(snap.externalSlotsOccupied)
            }
        } catch {
            markLatestSnapshotDisconnected()
        }
        return currentEngineSnapshotSync()
    }

    // MARK: - Helpers

    private func markLatestSnapshotDisconnected() {
        if var existing = latestEngineSnapshot ?? client.latestSnapshot() {
            existing.modelLoaded = false
            existing.state = "disconnected"
            latestEngineSnapshot = existing
        }
    }

    private func currentEngineSnapshotSync() -> EngineRuntimeSnapshot? {
        latestEngineSnapshot ?? client.latestSnapshot()
    }

    private static func toRuntimeSnapshot(_ snap: EngineRuntimeSnapshot?) -> RuntimeSnapshot {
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
            pagedKVDecision: "remote",
            cacheClass: "remote",
            policy: RuntimeContinuousBatchingPolicySnapshot(
                authorizationSource: "malibu_engine",
                loadStatus: "remote",
                releaseID: nil,
                policyVersion: nil,
                signerKeyID: nil,
                policySHA256: nil,
                expiresAt: nil,
                rolloutMode: cbMode.rawValue,
                tupleSHA256: nil,
                authorized: snap?.continuousBatchingActive ?? false,
                cachedTurnsAuthorized: true,
                emergencyOffOverride: false,
                localProofResult: "remote",
                decisionReason: "remote_engine"
            ),
            scheduler: RuntimeContinuousBatchingSchedulerSnapshot(
                activeDecodeRows: max(0, totalSlots - freeSlots),
                waitingCount: 0,
                maxObservedBatchDepth: totalSlots,
                slotsTotal: totalSlots,
                slotsFree: freeSlots,
                sharedForwardCalls: 0
            )
        )
        return RuntimeSnapshot(
            state: swapState,
            container: nil,
            modelID: snap?.modelID,
            modelHash: snap?.modelHash,
            modelHashAlgorithm: snap?.modelHashAlgorithm,
            weightsManifestSHA256: snap?.weightsManifestSHA256,
            weightsManifestAlgorithm: snap?.weightsManifestAlgorithm,
            templateSupportsThinkingToggle: snap?.templateSupportsThinkingToggle ?? false,
            templateSupportsPreserveThinking: snap?.templateSupportsPreserveThinking ?? false,
            specDecodeGeneration: snap?.specDecodeGeneration ?? 0,
            continuousBatching: cbSnapshot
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
