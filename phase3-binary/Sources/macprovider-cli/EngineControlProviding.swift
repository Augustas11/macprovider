import Foundation
import MacProviderCore
import MalibuEngineProtocol

/// Control and lifecycle capabilities exposed by a native MLX runtime (`ModelRuntime`)
/// or a remote `malibu-engine` proxy (`RemoteEngineRuntime`). Replaces concrete
/// `as? ModelRuntime` downcasts in `CoordinatorClient`, `IdlePrewarmer`, and `ControlSocket`.
protocol EngineControlProviding: ModelRuntimeServing {
    func runComputeScore(_ request: ComputeScoreProtocol.Request, now: Date) async -> ComputeScoreProtocol.Result
    func runNativeMTPCanary(_ request: CoordinatorClient.NativeMTPCanaryRequestPayload) async -> CoordinatorClient.NativeMTPCanaryResultPayload
    @discardableResult
    func parkNativeMTPTupleForReoffer(
        admissionTupleSHA256: String,
        servedSnapshotID: String,
        targetGeneration: UInt64
    ) async -> Bool
    func disableNativeMTPTuple(
        admissionTupleSHA256: String,
        servedSnapshotID: String,
        targetGeneration: UInt64,
        reason: NativeMTPStatusReason
    ) async
    func restoreParkedNativeMTPTuple(_ offer: NativeMTPPublishedTupleOffer) async -> NativeMTPTupleRestoreOutcome
    func swapSignals() async -> AsyncStream<SwapSignal>
    func purgeFleetConversation(conversationKey: String) async -> Bool
    func currentNativeMTPPublishedTupleOffer() async -> NativeMTPPublishedTupleOffer?
    func setNativeMTPParkedTupleDiscardHandler(
        _ handler: (@Sendable (NativeMTPPublishedTupleOffer) async -> Void)?
    ) async
    func isFleetCachePurgeReady() async -> Bool
    func runInternalWarmup(
        maxTokens: Int,
        prompt: String,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> InternalWarmupResult
    func authorizedSwitchModelIDList() async -> [String]
    func switchKnobs(for targetModelID: String) async -> ModelRuntimeAdoptionServeKnobs?
    func beginSwap(
        targetModelID: String,
        adoptionKnobs: ModelRuntimeAdoptionServeKnobs?,
        adoptionTransactionID: String?,
        now: Date,
        creativeRestore: Bool
    ) async throws -> Task<Void, Error>
    func servedContext() async -> (tokens: Int, source: MaxContextSource)?
    func prepareModelAdoption(_ request: ModelAdoptionAuthorityWire, now: Date) async -> ModelAdoptionPrepareResultWire
    func preparedModelAdoption(transactionID: String, now: Date) async -> ModelRuntimePreparedAdoption?
    func beginPreparedModelAdoption(
        transactionID: String,
        now: Date
    ) async throws -> (ModelRuntimePreparedAdoption, Task<Void, Error>)
    func cancelPreparedModelAdoption(transactionID: String, now: Date) async -> Bool
    func finalizePreparedModelAdoption(transactionID: String, now: Date) async -> Bool
    func claimModelAdoptionRecovery(
        transactionID: String,
        fromModelID: String,
        targetModelID: String,
        now: Date
    ) async -> Bool
    func purgeHotConversation(conversationKey: String) async -> Bool
    func purgeAllHotConversations() async

    // Remote-only overrides (nil when running in-process on local ModelRuntime).
    func remoteKVDiskPurge(mode: String, key: String?) async -> (status: String, entriesRemoved: Int, bytesFreed: Int, detail: String?)?
    func remoteKVDiskStatusJSON() async -> String?
    func remoteWarmSetAction(
        action: String,
        modelID: String?,
        contextTokens: Int?,
        slots: Int?
    ) async -> WarmSetControlReply?
    func currentEngineRuntimeSnapshot() async -> EngineRuntimeSnapshot?
}

extension EngineControlProviding {
    func runComputeScore(_ request: ComputeScoreProtocol.Request) async -> ComputeScoreProtocol.Result {
        await runComputeScore(request, now: Date())
    }

    func beginSwap(
        targetModelID: String,
        adoptionKnobs: ModelRuntimeAdoptionServeKnobs? = nil,
        adoptionTransactionID: String? = nil,
        now: Date = Date(),
        creativeRestore: Bool = false
    ) async throws -> Task<Void, Error> {
        try await beginSwap(
            targetModelID: targetModelID,
            adoptionKnobs: adoptionKnobs,
            adoptionTransactionID: adoptionTransactionID,
            now: now,
            creativeRestore: creativeRestore
        )
    }

    func prepareModelAdoption(_ request: ModelAdoptionAuthorityWire) async -> ModelAdoptionPrepareResultWire {
        await prepareModelAdoption(request, now: Date())
    }

    func preparedModelAdoption(transactionID: String) async -> ModelRuntimePreparedAdoption? {
        await preparedModelAdoption(transactionID: transactionID, now: Date())
    }

    func beginPreparedModelAdoption(transactionID: String) async throws -> (ModelRuntimePreparedAdoption, Task<Void, Error>) {
        try await beginPreparedModelAdoption(transactionID: transactionID, now: Date())
    }

    func cancelPreparedModelAdoption(transactionID: String) async -> Bool {
        await cancelPreparedModelAdoption(transactionID: transactionID, now: Date())
    }

    func finalizePreparedModelAdoption(transactionID: String) async -> Bool {
        await finalizePreparedModelAdoption(transactionID: transactionID, now: Date())
    }

    func claimModelAdoptionRecovery(
        transactionID: String,
        fromModelID: String,
        targetModelID: String
    ) async -> Bool {
        await claimModelAdoptionRecovery(
            transactionID: transactionID,
            fromModelID: fromModelID,
            targetModelID: targetModelID,
            now: Date()
        )
    }
}

extension ModelRuntime: EngineControlProviding {
    func currentNativeMTPPublishedTupleOffer() async -> NativeMTPPublishedTupleOffer? {
        nativeMTPPublishedTupleOffer.current().offer
    }

    func remoteKVDiskPurge(mode: String, key: String?) async -> (status: String, entriesRemoved: Int, bytesFreed: Int, detail: String?)? {
        nil
    }

    func remoteKVDiskStatusJSON() async -> String? {
        nil
    }

    func remoteWarmSetAction(
        action: String,
        modelID: String?,
        contextTokens: Int?,
        slots: Int?
    ) async -> WarmSetControlReply? {
        nil
    }

    func currentEngineRuntimeSnapshot() async -> EngineRuntimeSnapshot? {
        nil
    }
}
