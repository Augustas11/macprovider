import Foundation
import MacProviderCore
import MacProviderImageGen
import MalibuEngineProtocol
import Darwin
@preconcurrency import NIO
@preconcurrency import NIOHTTP1

struct ProviderCatalogStatusContext: Sendable {
    let trust: ServeCommand.CatalogRuntimeTrust?
    let donorMode: Bool
    let catalogKey: String?
    let catalogModelID: String?
    let modelRevision: String?
    let artifactSHA256: String?
    let modelArtifactSHA256: String?
    let configuredReleaseID: String?
    let configuredCatalogDigest: String?
    let build1LaneA: ProviderBuild1LaneAStatusContext?
    let build1LaneAResolver: ProviderBuild1LaneAStatusResolver?

    init(
        trust: ServeCommand.CatalogRuntimeTrust?,
        donorMode: Bool,
        catalogKey: String?,
        catalogModelID: String?,
        modelRevision: String?,
        artifactSHA256: String?,
        modelArtifactSHA256: String? = nil,
        configuredReleaseID: String?,
        configuredCatalogDigest: String?,
        build1LaneA: ProviderBuild1LaneAStatusContext? = nil,
        build1LaneAResolver: ProviderBuild1LaneAStatusResolver? = nil
    ) {
        self.trust = trust
        self.donorMode = donorMode
        self.catalogKey = catalogKey
        self.catalogModelID = catalogModelID
        self.modelRevision = modelRevision
        self.artifactSHA256 = artifactSHA256
        self.modelArtifactSHA256 = modelArtifactSHA256
        self.configuredReleaseID = configuredReleaseID
        self.configuredCatalogDigest = configuredCatalogDigest
        self.build1LaneA = build1LaneA
        self.build1LaneAResolver = build1LaneAResolver
    }
}

/// Wire constants for the `build1_lane_a` block of `GET /v1/status`, shared
/// with the `models staging-input` consumer so both sides name one contract.
enum ProviderBuild1LaneAStatusEvidence {
    static let schema = "build1_lane_a_status_evidence.v1"
    static let correlatedState = "correlated"
}

struct ProviderBuild1LaneAStatusResolver: Sendable {
    let durableRoot: URL
    let catalogKey: String
    let expectedArtifactSHA256: String
    let expectedReleaseID: String

    init(
        durableRoot: URL,
        expectedArtifactSHA256: String,
        expectedReleaseID: String,
        catalogKey: String = Build1LaneAPrepareProfile.catalogKey
    ) {
        self.durableRoot = durableRoot
        self.catalogKey = catalogKey
        self.expectedArtifactSHA256 = expectedArtifactSHA256
        self.expectedReleaseID = expectedReleaseID
    }

    /// Builds the resolver only when the configured catalog tuple is exactly
    /// the Lane A profile tuple (key, artifact model id, revision), the
    /// coordinator is a staging/loopback target, and the config carries both
    /// the verified artifact SHA and the catalog release id. Any partial or
    /// inconsistent tuple yields no resolver, so `GET /v1/status` never
    /// publishes Lane A evidence from an ambiguous configuration.
    static func make(config: AppConfig) -> ProviderBuild1LaneAStatusResolver? {
        guard let catalogKey = ProviderBuild1LaneAStatusContext.supportedCatalogKey(config),
              let expectedArtifactSHA256 = nonEmpty(config.modelArtifactSHA256),
              let expectedReleaseID = nonEmpty(config.modelCatalogVersion)
        else { return nil }
        if catalogKey == Build1LaneAPrepareProfile.catalogKey,
           !Build1LaneAPrepareProfile.coordinatorIsAllowedForStaging(config.coordinatorURL) {
            return nil
        }
        // Public Lane A uses one identity for the catalog row and the prepared
        // artifact. The guarded private profile is different by design: its
        // signed authority covers the complete revision while the staging row
        // pins the single 4-bit runtime member. Status evidence remains bound
        // to the complete authority digest through model_artifact_sha256.
        if catalogKey != Build1PrivatePrepareProfile.modelKey,
           let catalogSHA256 = nonEmpty(config.modelCatalogSHA256),
           catalogSHA256 != expectedArtifactSHA256 {
            return nil
        }
        return ProviderBuild1LaneAStatusResolver(
            durableRoot: durableRoot(config: config),
            expectedArtifactSHA256: expectedArtifactSHA256,
            expectedReleaseID: expectedReleaseID,
            catalogKey: catalogKey
        )
    }

    /// The durable root `serve` preflight binds to: an absolute configured
    /// `model_artifact_root`, else the provider-owned default store.
    static func durableRoot(config: AppConfig) -> URL {
        if let root = config.modelArtifactRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
           root.hasPrefix("/") {
            return URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        }
        return DurableModelArtifactStore.defaultRoot
    }

    func resolve() -> ProviderBuild1LaneAStatusContext {
        do {
            let binding = try Build1LaneAPreparationRecorder(durableRoot: durableRoot)
                .readStatusArtifactBinding(
                    catalogKey: catalogKey,
                    expectedArtifactSHA256: expectedArtifactSHA256,
                    expectedReleaseID: expectedReleaseID
                )
            guard let binding else {
                return ProviderBuild1LaneAStatusContext(
                    recordState: .missing,
                    reason: "private_record_missing",
                    binding: nil
                )
            }
            return ProviderBuild1LaneAStatusContext(
                recordState: .recorded,
                reason: "private_record_verified",
                binding: binding
            )
        } catch let error as Build1LaneAPreparationRecordError {
            switch error {
            case .inventoryInvalid, .adoptedArtifactMismatch, .writeFailed:
                return ProviderBuild1LaneAStatusContext(recordState: .invalid, reason: "private_record_invalid", binding: nil)
            case .stateLocked, .stateUnavailable:
                return ProviderBuild1LaneAStatusContext(recordState: .unavailable, reason: "private_record_unavailable", binding: nil)
            }
        } catch {
            return ProviderBuild1LaneAStatusContext(
                recordState: .unavailable,
                reason: "private_record_unavailable",
                binding: nil
            )
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct ProviderBuild1LaneAStatusContext: Sendable {
    enum RecordState: String, Sendable {
        case recorded
        case missing
        case unavailable
        case invalid
    }

    let recordState: RecordState
    let reason: String
    let binding: Build1LaneAStatusArtifactBinding?

    static func resolve(config: AppConfig) -> ProviderBuild1LaneAStatusContext? {
        ProviderBuild1LaneAStatusResolver.make(config: config)?.resolve()
    }

    /// `true` only when the configured `model_catalog_*` tuple names the exact
    /// Lane A profile tuple. A matching catalog key or model alias alone is not
    /// enough: revision and artifact model id must agree as well.
    static func isLaneAConfig(_ config: AppConfig) -> Bool {
        supportedCatalogKey(config) == Build1LaneAPrepareProfile.catalogKey
    }

    static func supportedCatalogKey(_ config: AppConfig) -> String? {
        guard let key = trimmedNonEmpty(config.modelCatalogKey),
              let expected = Build1PrepareProfileSupport.expectedTuple(for: key),
              trimmedNonEmpty(config.modelCatalogModelID) == expected.modelID,
              trimmedNonEmpty(config.modelCatalogRevision) == expected.revision
        else {
            return nil
        }
        return expected.catalogKey
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct ProviderAdmissionIdentityStatusContext: Sendable {
    var source: String
    var state: String
    var publicKeySHA256: String?
    var pendingPublicKeySHA256: String?
    var previousPublicKeySHA256: String?
    var previousValidUntil: String?
    var coordinatorGeneration: Int?
    var coordinatorPublicKeySHA256: String?
    var coordinatorKeyRole: String?
    var transitionError: String?
    var recoveryAction: String

    init(
        source: String,
        state: String,
        publicKeySHA256: String?,
        pendingPublicKeySHA256: String? = nil,
        previousPublicKeySHA256: String? = nil,
        previousValidUntil: String? = nil,
        coordinatorGeneration: Int? = nil,
        coordinatorPublicKeySHA256: String? = nil,
        coordinatorKeyRole: String? = nil,
        transitionError: String? = nil,
        recoveryAction: String = "none"
    ) {
        self.source = source
        self.state = state
        self.publicKeySHA256 = publicKeySHA256
        self.pendingPublicKeySHA256 = pendingPublicKeySHA256
        self.previousPublicKeySHA256 = previousPublicKeySHA256
        self.previousValidUntil = previousValidUntil
        self.coordinatorGeneration = coordinatorGeneration
        self.coordinatorPublicKeySHA256 = coordinatorPublicKeySHA256
        self.coordinatorKeyRole = coordinatorKeyRole
        self.transitionError = transitionError
        self.recoveryAction = recoveryAction
    }
}

actor ProviderAdmissionIdentityStatusRuntime {
    private var value: ProviderAdmissionIdentityStatusContext

    init(_ value: ProviderAdmissionIdentityStatusContext = ProviderAdmissionIdentityStatusContext(
        source: "none", state: "unconfigured", publicKeySHA256: nil
    )) {
        self.value = value
    }

    func snapshot() -> ProviderAdmissionIdentityStatusContext { value }

    func recordAccepted(
        coordinatorPublicKeySHA256: String,
        generation: Int?,
        keyRole: String?,
        localState: String? = nil,
        localSource: String? = nil,
        localPublicKeySHA256: String? = nil,
        pendingPublicKeySHA256: String? = nil,
        previousPublicKeySHA256: String? = nil,
        previousValidUntil: String? = nil,
        recoveryAction: String? = nil,
        replaceLocalKeyState: Bool = false
    ) {
        value.coordinatorPublicKeySHA256 = coordinatorPublicKeySHA256
        value.coordinatorGeneration = generation
        value.coordinatorKeyRole = keyRole
        value.transitionError = nil
        if let localState { value.state = localState }
        if let localSource { value.source = localSource }
        if replaceLocalKeyState {
            value.publicKeySHA256 = localPublicKeySHA256
            value.pendingPublicKeySHA256 = pendingPublicKeySHA256
            value.previousPublicKeySHA256 = previousPublicKeySHA256
            value.previousValidUntil = previousValidUntil
        } else if let previousValidUntil {
            value.previousValidUntil = previousValidUntil
        }
        if let recoveryAction { value.recoveryAction = recoveryAction }
    }

    func recordFailure(_ reason: String, recoveryAction: String) {
        value.state = "recovery_required"
        value.transitionError = reason
        value.recoveryAction = recoveryAction
    }
}

struct HTTPServer: Sendable {
    let config: AppConfig
    let modelRuntime: any ModelRuntimeServing
    /// SPEC-001-R016 warm set. Nil serves every request on `modelRuntime`.
    let warmModels: (any WarmModelRouting)?
    let providerStatus: ProviderStatus
    let receiptBuilder: ReceiptBuilder?
    let idlePrewarmer: IdlePrewarmer?
    let catalogModelIDAlias: String?
    let catalogStatus: ProviderCatalogStatusContext
    let credentialStatusRuntime: ProviderCredentialStatusRuntime
    let admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime
    let compatibilitySetManifest: CompatibilitySetManifest?
    let lifecycleStateStore: ProviderLifecycleStateStore
    let lifecycleLeaseStore: ProviderLifecycleLeaseStore
    let localAPIKey: String?
    let localUsageStore: LocalUsageStore?
    let externalTenantStore: EngineExternalTenantStore?
    let admissionArbiter: EngineAdmissionArbiter?
    let onExternalSlotsChanged: (@Sendable (Int) async -> Void)?
    let engineRuntimeStatusProvider: (@Sendable () async -> EngineRuntimeSnapshot?)?
    let images: LocalImageGeneration?
    let onListening: @Sendable () throws -> Void
    let ehbpIdentity: EHBPServerIdentity

    init(
        config: AppConfig,
        modelRuntime: any ModelRuntimeServing,
        warmModels: (any WarmModelRouting)? = nil,
        providerStatus: ProviderStatus,
        receiptBuilder: ReceiptBuilder?,
        idlePrewarmer: IdlePrewarmer? = nil,
        catalogModelIDAlias: String? = nil,
        catalogTrust: ServeCommand.CatalogRuntimeTrust? = nil,
        credentialStatusRuntime: ProviderCredentialStatusRuntime = ProviderCredentialStatusRuntime(.unconfigured),
        admissionIdentityStatus: ProviderAdmissionIdentityStatusContext? = nil,
        admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime? = nil,
        compatibilitySetManifest: CompatibilitySetManifest? = nil,
        lifecycleStateStore: ProviderLifecycleStateStore = ProviderLifecycleStateStore(),
        lifecycleLeaseStore: ProviderLifecycleLeaseStore = ProviderLifecycleLeaseStore(),
        localAPIKey: String? = nil,
        localUsageStore: LocalUsageStore? = nil,
        externalTenantStore: EngineExternalTenantStore? = nil,
        admissionArbiter: EngineAdmissionArbiter? = nil,
        onExternalSlotsChanged: (@Sendable (Int) async -> Void)? = nil,
        engineRuntimeStatusProvider: (@Sendable () async -> EngineRuntimeSnapshot?)? = nil,
        ehbpIdentity: EHBPServerIdentity = EHBPServerIdentity(),
        onListening: @escaping @Sendable () throws -> Void = {}
    ) {
        self.ehbpIdentity = ehbpIdentity
        if let mlx = modelRuntime as? ModelRuntime {
            let backend = LocalSDXLBackend(backend: SDXLTurboBackend(modelDirectory:
                ProviderBuild1LaneAStatusResolver.durableRoot(config: config).appendingPathComponent("local-images/sdxl-turbo")))
            self.images = LocalImageGeneration(backend: backend, lifecycle: LocalCreativeLifecycle(
                pause: { await providerStatus.setLocalCreativeHold(true) },
                drain: {
                    let drained = await providerStatus.waitUntilDrained(timeoutSeconds: 30, preemptingLocal: true, cancellationAware: true)
                    try Task.checkCancellation()
                    guard drained else {
                        throw APIError(status: 503, message: "Customer work did not finish within the creative hold drain bound.", code: "image_drain_timeout")
                    }
                },
                unloadLanguage: { try await mlx.unloadForLocalCreativeHold() },
                restoreLanguage: { try await mlx.restoreAfterLocalCreativeHold() },
                resume: { await providerStatus.setLocalCreativeHold(false) },
                languageRestoredAfterRelease: { await providerStatus.localCreativeLanguageRestoredAfterRelease() }
            ))
        } else { self.images = nil }
        self.config = config
        self.modelRuntime = modelRuntime
        self.warmModels = warmModels
        self.providerStatus = providerStatus
        self.receiptBuilder = receiptBuilder
        self.idlePrewarmer = idlePrewarmer
        self.catalogModelIDAlias = catalogModelIDAlias
        self.credentialStatusRuntime = credentialStatusRuntime
        self.admissionIdentityStatusRuntime = admissionIdentityStatusRuntime
            ?? ProviderAdmissionIdentityStatusRuntime(admissionIdentityStatus ?? ProviderAdmissionIdentityStatusContext(
                source: "none", state: "unconfigured", publicKeySHA256: nil
            ))
        self.compatibilitySetManifest = compatibilitySetManifest
        self.lifecycleStateStore = lifecycleStateStore
        self.lifecycleLeaseStore = lifecycleLeaseStore
        self.localAPIKey = localAPIKey
        self.localUsageStore = localUsageStore
        self.externalTenantStore = externalTenantStore
        self.admissionArbiter = admissionArbiter
        self.onExternalSlotsChanged = onExternalSlotsChanged
        self.engineRuntimeStatusProvider = engineRuntimeStatusProvider
        self.onListening = onListening
        self.catalogStatus = ProviderCatalogStatusContext(
            trust: catalogTrust,
            donorMode: config.donorMode,
            catalogKey: config.modelCatalogKey,
            catalogModelID: config.modelCatalogModelID,
            modelRevision: config.modelCatalogRevision,
            artifactSHA256: config.modelCatalogSHA256,
            modelArtifactSHA256: config.modelArtifactSHA256,
            configuredReleaseID: config.modelCatalogVersion,
            configuredCatalogDigest: config.modelCatalogHash,
            build1LaneAResolver: ProviderBuild1LaneAStatusResolver.make(config: config)
        )
    }

    func run() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        defer {
            try? group.syncShutdownGracefully()
        }

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        RouterHandler(
                            modelID: config.model,
                            providerID: config.providerID,
                            coordinatorURL: config.coordinatorURL,
                            modelRuntime: modelRuntime,
                            warmModels: warmModels,
                            providerStatus: providerStatus,
                            warmSwapEnabled: config.enableWarmSwap,
                            maxBodyBytes: config.maxRequestBodyBytes,
                            receiptBuilder: receiptBuilder,
                            idlePrewarmer: idlePrewarmer,
                            catalogModelIDAlias: catalogModelIDAlias,
                            catalogStatus: catalogStatus,
                            credentialStatusRuntime: credentialStatusRuntime,
                            admissionIdentityStatusRuntime: admissionIdentityStatusRuntime,
                            compatibilitySetManifest: compatibilitySetManifest,
                            lifecycleStateStore: lifecycleStateStore,
                            lifecycleLeaseStore: lifecycleLeaseStore,
                            continuousBatchQueueWaitTimeoutMS: config.continuousBatchQueueWaitTimeoutMS,
                            images: images,
                            localOnlyMode: config.localOnly,
                            localAPIKey: localAPIKey,
                            localUsageStore: localUsageStore,
                            externalTenantStore: externalTenantStore,
                            admissionArbiter: admissionArbiter,
                            onExternalSlotsChanged: onExternalSlotsChanged,
                            engineRuntimeStatusProvider: engineRuntimeStatusProvider,
                            ehbpIdentity: ehbpIdentity
                        )
                    )
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        let channel = try bootstrap.bind(host: "127.0.0.1", port: config.port).wait()
        do {
            try onListening()
        } catch {
            try? channel.close().wait()
            throw error
        }
        print("Listening on http://127.0.0.1:\(config.port)")
        try channel.closeFuture.wait()
    }
}

/// SPEC-038 AC-25 (`:620-621`): direct-HTTP client-disconnect signal.
///
/// Mirrors `InferenceRelay`'s `RelayRequestState` cancellation shape — an
/// `NSLock`-guarded flag a detached inference task can poll through
/// `shouldCancel` — rather than introducing a second mechanism. The state
/// holds no reference to the channel or the handler, so wiring it in cannot
/// create a retain cycle; the handler holds it, not the other way round.
final class ClientDisconnectState: @unchecked Sendable {
    private let lock = NSLock()
    private var disconnected = false
    private var cancellation: (@Sendable () -> Void)?

    var isDisconnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return disconnected
    }

    func onDisconnect(_ cancellation: @escaping @Sendable () -> Void) {
        lock.lock()
        let alreadyDisconnected = disconnected
        if !alreadyDisconnected { self.cancellation = cancellation }
        lock.unlock()
        if alreadyDisconnected { cancellation() }
    }

    func markDisconnected() {
        lock.lock()
        disconnected = true
        let cancel = cancellation
        cancellation = nil
        lock.unlock()
        cancel?()
    }
}

final class RouterHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    static let localStatusContractVersion = 1
    static let localStatusMinimumReaderVersion = 1
    // SPEC-001 §local-status states this list is illustrative and
    // non-exhaustive, and names this constant as the authoritative runtime
    // capability set — so a new capability token is added here, not in the
    // SPEC. `buyer_serving_hold_v1` (#1616) gates `buyer_serving_hold`, which
    // MUST be null unless `network_state` is `not_buyer_serving` and MUST NOT
    // be synthesised locally; it is advisory diagnostics with no buyer-serving
    // authority (SPEC-001 v1.9.21 "Buyer-serving holds").
    static let localStatusCapabilities = [
        "buyer_serving_authority_v1",
        "buyer_serving_hold_v1",
        "capacity_provenance_v1",
        "catalog_status_v1",
        "coordinator_origin_v1",
        "compatibility_set_v1",
        "credential_status_v1",
        "admission_identity_v1",
        "lifecycle_transition_v1",
        "persisted_lifecycle_state_v1",
        "lifecycle_significant_events_v1",
        "lifecycle_lease_v1",
        "legacy_reader_fallback_v1",
        "service_instance_v1",
        "model_liveness_token_v1",
        "conversation_cache_counters_v1",
        NativeMTPStatusSnapshot.capability,
        ProviderBuild1LaneAStatusEvidence.schema,
        "status_observation_v1",
        "provider_safety_telemetry_v1",
        "referral_bootstrap_v1",
        "referral_status_v1",
        "referral_advocacy_v1",
        // Metrics carry true requests/minute and GPU utilisation (#2029).
        "metrics_request_rate_v1",
        // SPEC-001-R011: local use is counted apart and yields to buyers.
        "local_chat_priority_v1",
        LocalImageGeneration.capability,
        "local_anthropic_messages_v1",
        "referral_repeatable_advocacy_v1",
        "referral_fragment_links_v1",
        "provider_safety_telemetry_v2",
        "model_status_v1",
        "model_catalog_json_v1",
        "model_catalog_economics_v1",
        "model_catalog_economics.v1",
        // SPEC-044-R015: `models catalog-economics --model-facts`.
        "model_catalog_model_facts_v1",
        "model_ready_switch_v1",
        "model_recommendation_check_v1",
        "model_recommendation_apply_switch_v1",
        "models status",
        "models list.v1",
        "models browse.v1",
        "models catalog-economics.v1",
        "model_catalog_error.v1",
        "models switch.v1",
        "autotune recommend installed-only check.v1",
        "autotune_recommend.v1",
        "model_recommendation_check_event.v1",
        "models adopt-recommendation.v1",
        "model_adoption_event.v1",
        "model_recommendation_apply_switch.v1",
        "recommendation_apply_switch_prepare_request",
        "recommendation_apply_switch_prepare_result",
        "recommendation_apply_switch_apply_request",
        "recommendation_apply_switch_cancel_request",
        "recommendation_apply_switch_cancel_result",
        "recommendation_apply_switch_finalize_request",
        "recommendation_apply_switch_finalize_result",
        "recommendation_apply_switch_recovery_claim_request",
        "recommendation_apply_switch_recovery_claim_result",
        "recommendation_apply_switch_progress",
        "status_request",
        "status_response",
        "models_request",
        "models_response",
        "switch_request",
        "switch_ack",
        "switch_progress",
    ]
    static let serviceInstanceID = UUID().uuidString.lowercased()
    static let serviceStartedAt = Date()
    static let serviceBootSession = bootSessionUUID()
    static let statusObservationValidityMS = 5_000

    private let modelID: String?
    private let providerID: String?
    private let coordinatorURL: String?
    private let images: LocalImageGeneration?
    private let modelRuntime: any ModelRuntimeServing
    private let warmModels: (any WarmModelRouting)?
    private let providerStatus: ProviderStatus
    private let warmSwapEnabled: Bool
    private let maxBodyBytes: Int
    private let receiptBuilder: ReceiptBuilder?
    private let idlePrewarmer: IdlePrewarmer?
    private let catalogModelIDAlias: String?
    private let catalogStatus: ProviderCatalogStatusContext?
    private let credentialStatusRuntime: ProviderCredentialStatusRuntime
    private let admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime
    private let compatibilitySetManifest: CompatibilitySetManifest?
    private let lifecycleStateStore: ProviderLifecycleStateStore
    private let lifecycleLeaseStore: ProviderLifecycleLeaseStore
    private let localOnlyMode: Bool
    private let localAPIKey: String?
    private let localUsageStore: LocalUsageStore?
    private let externalTenantStore: EngineExternalTenantStore?
    private let admissionArbiter: EngineAdmissionArbiter?
    private let onExternalSlotsChanged: (@Sendable (Int) async -> Void)?
    private let engineRuntimeStatusProvider: (@Sendable () async -> EngineRuntimeSnapshot?)?
    private let ehbpIdentity: EHBPServerIdentity
    private var requestHead: HTTPRequestHead?
    private var bodyBuffer: ByteBuffer?
    private var bodyTooLarge = false
    // SPEC-038 AC-25: disconnect flags for the inferences running on this
    // channel. Written and read only on the channel's event loop
    // (`channelRead` / `channelInactive`); each inference task reads the flag
    // it captured, not this property.
    //
    // Every request handed to inference on this channel, not just the latest:
    // HTTP/1.1 lets a client pipeline a second request, and a single pointer
    // reset per `.head` would drop the first request's state on the floor, so
    // `channelInactive` would cancel only the newest and the older inference
    // would run on — through success and receipt handling — against a buyer
    // socket that is already gone. `channelInactive` marks all of them.
    // Entries are appended once per request handed to inference and dropped
    // with the channel; every response path writes `connection: close`, so in
    // practice this holds a single state.
    private var inflightDisconnects: [ClientDisconnectState] = []
    // SPEC-038 `:614`: bounded retry guidance for the queue-pressure codes,
    // in seconds. Derived from the configured admission wait so the hint the
    // buyer is handed is the bound this provider actually enforces.
    private let queueWaitRetryAfterSeconds: Int
    // Makes the peer's EOF observable so `channelInactive` can mark
    // `inflightDisconnects`; see `PeerCloseMonitor`.
    private let peerCloseMonitor = PeerCloseMonitor()

    init(
        modelID: String?,
        providerID: String?,
        coordinatorURL: String?,
        modelRuntime: any ModelRuntimeServing,
        warmModels: (any WarmModelRouting)? = nil,
        providerStatus: ProviderStatus,
        warmSwapEnabled: Bool,
        maxBodyBytes: Int,
        receiptBuilder: ReceiptBuilder? = nil,
        idlePrewarmer: IdlePrewarmer? = nil,
        catalogModelIDAlias: String? = nil,
        catalogStatus: ProviderCatalogStatusContext? = nil,
        credentialStatusRuntime: ProviderCredentialStatusRuntime = ProviderCredentialStatusRuntime(.unconfigured),
        admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime = ProviderAdmissionIdentityStatusRuntime(),
        compatibilitySetManifest: CompatibilitySetManifest? = nil,
        lifecycleStateStore: ProviderLifecycleStateStore = ProviderLifecycleStateStore(),
        lifecycleLeaseStore: ProviderLifecycleLeaseStore = ProviderLifecycleLeaseStore(),
        continuousBatchQueueWaitTimeoutMS: Int? = nil,
        images: LocalImageGeneration? = nil,
        localOnlyMode: Bool = false,
        localAPIKey: String? = nil,
        localUsageStore: LocalUsageStore? = nil,
        externalTenantStore: EngineExternalTenantStore? = nil,
        admissionArbiter: EngineAdmissionArbiter? = nil,
        onExternalSlotsChanged: (@Sendable (Int) async -> Void)? = nil,
        engineRuntimeStatusProvider: (@Sendable () async -> EngineRuntimeSnapshot?)? = nil,
        ehbpIdentity: EHBPServerIdentity = EHBPServerIdentity()
    ) {
        self.images = images
        self.queueWaitRetryAfterSeconds = Self.queueWaitRetryAfterSeconds(continuousBatchQueueWaitTimeoutMS)
        self.modelID = modelID
        self.providerID = providerID
        self.coordinatorURL = coordinatorURL
        self.modelRuntime = modelRuntime
        self.warmModels = warmModels
        self.providerStatus = providerStatus
        self.warmSwapEnabled = warmSwapEnabled
        self.maxBodyBytes = maxBodyBytes
        self.receiptBuilder = receiptBuilder
        self.idlePrewarmer = idlePrewarmer
        self.catalogModelIDAlias = catalogModelIDAlias
        self.catalogStatus = catalogStatus
        self.credentialStatusRuntime = credentialStatusRuntime
        self.admissionIdentityStatusRuntime = admissionIdentityStatusRuntime
        self.compatibilitySetManifest = compatibilitySetManifest
        self.lifecycleStateStore = lifecycleStateStore
        self.lifecycleLeaseStore = lifecycleLeaseStore
        self.localOnlyMode = localOnlyMode
        self.localAPIKey = localAPIKey
        self.localUsageStore = localUsageStore
        self.externalTenantStore = externalTenantStore
        self.admissionArbiter = admissionArbiter
        self.onExternalSlotsChanged = onExternalSlotsChanged
        self.engineRuntimeStatusProvider = engineRuntimeStatusProvider
        self.ehbpIdentity = ehbpIdentity
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // Installed here rather than by the bootstrap so every pipeline that
        // carries this router detects a buyer disconnect. Only a pipeline with
        // `HTTPServerPipelineHandler` withholds reads while a response is in
        // flight; without it reads continue, the peer's EOF already reaches
        // `channelInactive`, and pipelined requests must still reach this
        // router, so the monitor is not installed.
        guard (try? context.pipeline.syncOperations.handler(type: HTTPServerPipelineHandler.self)) != nil else {
            return
        }
        do {
            try context.pipeline.syncOperations.addHandler(peerCloseMonitor, position: .first)
        } catch {
            context.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)

        switch part {
        case .head(let head):
            // Deliberately does not reset `inflightDisconnects`: a request
            // already handed to inference keeps its cancellation state until
            // the channel goes away, whatever arrives after it.
            requestHead = head
            bodyBuffer = context.channel.allocator.buffer(capacity: 0)
            bodyTooLarge = false
        case .body(var chunk):
            guard !bodyTooLarge else { return }
            let currentBytes = bodyBuffer?.readableBytes ?? 0
            if currentBytes + chunk.readableBytes > maxBodyBytes {
                bodyTooLarge = true
                bodyBuffer = nil
                return
            }
            bodyBuffer?.writeBuffer(&chunk)
        case .end:
            peerCloseMonitor.watchForPeerClose()
            handleRequest(context: context)
            requestHead = nil
            bodyBuffer = nil
            bodyTooLarge = false
        }
    }

    // SPEC-038 AC-25 (`:620-621`): the only disconnect signal this pipeline
    // has. Every response path writes `connection: close` and closes the
    // channel itself, so channel inactivity means "this buyer can no longer
    // be answered" — for every request still running on it, which is why all
    // of the armed states are marked and not just the newest. The bootstrap
    // does not set `allowRemoteHalfClosure`, so a client FIN closes the
    // channel too — a half-closing client could not receive the response
    // either way, so treating it as a disconnect is not a false positive.
    // Inactivity after the response has been written is harmless: the
    // inference task has already stopped reading the flag.
    func channelInactive(context: ChannelHandlerContext) {
        CBTrace.log(nil, "http_channel_inactive armed=\(inflightDisconnects.count)")
        for disconnect in inflightDisconnects {
            disconnect.markDisconnected()
        }
        inflightDisconnects.removeAll()
        context.fireChannelInactive()
    }

    private func handleRequest(context: ChannelHandlerContext) {
        guard let requestHead else {
            writeError(context: context, status: .badRequest, message: "missing request head", code: "invalid_request")
            return
        }

        if bodyTooLarge {
            writeAPIError(
                context: context,
                APIError(
                    status: 413,
                    message: "Request body too large",
                    type: "context_length_exceeded",
                    code: "context_length_exceeded"
                )
            )
            return
        }

        let requestPath = path(from: requestHead.uri)
        let peerLoopback = Self.isLoopbackPeer(context.remoteAddress)
        let hasValidLocalKey = Self.hasValidLocalAPIKey(headers: requestHead.headers, expectedKey: localAPIKey)
        let externalTenant = hasValidLocalKey
            ? nil
            : authenticatedExternalTenant(headers: requestHead.headers, peerIsLoopback: peerLoopback)
        if localOnlyMode {
            do {
                guard peerLoopback else {
                    throw APIError(status: 403, message: "Local-only mode accepts only loopback connections.", code: "local_only_loopback_required")
                }
                try Self.validateLoopbackHostHeader(requestHead.headers, requireHostHeader: true)
                try Self.validateBrowserRequestHeaders(requestHead.headers)
                let isUnauthenticatedProbe = requestHead.method == .GET
                    && (requestPath == "/v1/health"
                        || requestPath == "/v1/status"
                        || requestPath == "/v1/capabilities"
                        || requestPath == EHBPProtocol.keysPath
                        || requestPath == "/v1" + EHBPProtocol.keysPath
                        || requestPath == "/v1/ehbp/keys")
                if !isUnauthenticatedProbe,
                   !hasValidLocalKey,
                   externalTenant == nil {
                    throw APIError(
                        status: 401,
                        message: "Local-only mode requires a valid local API bearer key.",
                        code: "local_api_auth_required"
                    )
                }
            } catch let apiErr as APIError {
                writeAPIError(context: context, apiErr)
                return
            } catch {
                writeAPIError(context: context, APIError(status: 403, message: "Forbidden local request.", code: "local_request_forbidden"))
                return
            }
        }
        if !hasValidLocalKey, externalTenant != nil {
            let allowedExternalRoute: Bool
            switch (requestHead.method, requestPath) {
            case (.POST, "/v1/chat/completions"),
                 (.POST, "/v1/responses"),
                 (.POST, "/v1/messages"),
                 (.GET, "/v1/models"),
                 (.GET, EHBPProtocol.keysPath),
                 (.GET, "/v1" + EHBPProtocol.keysPath),
                 (.GET, "/v1/ehbp/keys"):
                allowedExternalRoute = true
            default:
                allowedExternalRoute = false
            }
            guard allowedExternalRoute else {
                writeAPIError(
                    context: context,
                    APIError(
                        status: 403,
                        message: "External tenant tokens are restricted to inference and model-list endpoints.",
                        code: "external_tenant_route_forbidden"
                    )
                )
                return
            }
        }

        switch (requestHead.method, requestPath) {
        case (.POST, "/v1/images/generations"):
            handleImageGeneration(context: context, cancel: false)
        case (.POST, "/v1/images/generations/cancel"):
            handleImageGeneration(context: context, cancel: true)
        case (_, "/v1/images/generations"), (_, "/v1/images/generations/cancel"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "POST")])
        case (.GET, "/v1/capabilities"):
            handleLocalCapabilities(context: context)
        case (_, "/v1/capabilities"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.GET, "/v1/local/usage"):
            handleLocalUsage(context: context, uri: requestHead.uri)
        case (_, "/v1/local/usage"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "GET")])
        case (.POST, "/v1/local/usage/clear-session"):
            handleLocalUsageClearSession(context: context)
        case (_, "/v1/local/usage/clear-session"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "POST")])
        case (.POST, "/v1/tokenize"):
            handleTokenUtility(context: context, operation: .tokenize)
        case (.POST, "/v1/detokenize"):
            handleTokenUtility(context: context, operation: .detokenize)
        case (.POST, "/v1/apply-template"):
            handleTokenUtility(context: context, operation: .applyTemplate)
        case (_, "/v1/tokenize"), (_, "/v1/detokenize"), (_, "/v1/apply-template"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.GET, "/v1/models"):
            handleModelList(context: context)
        case (_, "/v1/models"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.GET, EHBPProtocol.keysPath), (.GET, "/v1" + EHBPProtocol.keysPath):
            handleEHBPKeysConfig(context: context)
        case (_, EHBPProtocol.keysPath), (_, "/v1" + EHBPProtocol.keysPath):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "GET")])
        case (.GET, "/v1/ehbp/keys"):
            handleEHBPKeysJSON(context: context)
        case (_, "/v1/ehbp/keys"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "GET")])
        case (.GET, "/v1/health"):
            handleHealth(context: context)
        case (_, "/v1/health"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.GET, "/v1/status"):
            handleStatus(context: context)
        case (_, "/v1/status"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.POST, "/v1/messages"):
            handleChatCompletions(context: context, messages: true)
        case (_, "/v1/messages"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "POST")])
        case (.POST, "/v1/responses"):
            handleChatCompletions(context: context, responses: true)
        case (_, "/v1/responses"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.POST, "/v1/chat/completions"):
            handleChatCompletions(context: context)
        case (_, "/v1/chat/completions"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request")
        case (.POST, "/v1/embeddings"):
            handleEmbeddings(context: context)
        case (_, "/v1/embeddings"):
            writeError(context: context, status: .methodNotAllowed, message: "method not allowed", code: "invalid_request", extraHeaders: [("Allow", "POST")])
        default:
            writeError(context: context, status: .notFound, message: "not found", code: "invalid_request")
        }
    }

    /// Loopback local-app or bearer-authenticated local tool only. A missing origin marker is a network request.
    /// The privacy-class header used by image generation is not required.
    static func validateEmbeddingsAccess(headers: HTTPHeaders, peerIsLoopback: Bool, localAPIKey: String? = nil) throws {
        guard requestOrigin(headers: headers, settlementMetadata: nil, peerIsLoopback: peerIsLoopback, localAPIKey: localAPIKey) == .local else {
            throw APIError(status: 403, message: "Embeddings are only available on this Mac.", code: "embeddings_local_only")
        }
        try validateLoopbackHostHeader(headers)
        try validateBrowserRequestHeaders(headers)
    }

    private func handleEmbeddings(context: ChannelHandlerContext) {
        do {
            guard let head = requestHead else { return }
            try Self.validateEmbeddingsAccess(headers: head.headers, peerIsLoopback: Self.isLoopbackPeer(context.remoteAddress), localAPIKey: localAPIKey)
            try Self.validateJSONContentType(head.headers.first(name: "Content-Type"))
            try Self.validateContentEncoding(head.headers["Content-Encoding"])
            let bytes = bodyBuffer?.getBytes(at: bodyBuffer?.readerIndex ?? 0, length: bodyBuffer?.readableBytes ?? 0) ?? []
            let request: FeatureHashEmbedder.Request
            do {
                request = try FeatureHashEmbedder.parse(Data(bytes))
            } catch let failure as FeatureHashFailure {
                switch failure {
                case .invalid:
                    throw APIError(status: 400, message: "Invalid embeddings request.", code: "invalid_embeddings_request")
                case .limit:
                    throw APIError(status: 413, message: "Embeddings request is too large.", code: "embeddings_too_large")
                }
            }
            writeJSON(context: context, status: .ok, body: FeatureHashEmbedder.response(for: request))
        } catch let error as APIError {
            writeAPIError(context: context, error)
        } catch {
            writeAPIError(context: context, APIError(status: 400, message: "Invalid embeddings request.", code: "invalid_embeddings_request"))
        }
    }

    static func validateImageAccess(headers: HTTPHeaders, peerIsLoopback: Bool, localAPIKey: String? = nil) throws {
        guard requestOrigin(headers: headers, settlementMetadata: nil, peerIsLoopback: peerIsLoopback, localAPIKey: localAPIKey) == .local,
              headers["X-MacProvider-Privacy-Class"].isEmpty else {
            throw APIError(status: 403, message: "Image generation accepts only local-app requests on loopback.", code: "local_images_only")
        }
        try validateLoopbackHostHeader(headers)
        try validateBrowserRequestHeaders(headers)
    }

    private func handleImageGeneration(context: ChannelHandlerContext, cancel: Bool) {
        do {
            guard let head = requestHead else { return }
            try Self.validateImageAccess(headers: head.headers, peerIsLoopback: Self.isLoopbackPeer(context.remoteAddress), localAPIKey: localAPIKey)
            guard let images else {
                throw APIError(status: 503, message: "Image generation requires the native MLX provider runtime.", code: "image_generation_unavailable")
            }
            let writer = ResponseWriter(context: context)
            let operationHeaders = head.headers["X-MacProvider-Image-Operation-ID"]
            let suppliedOperationID = operationHeaders.count == 1 ? UUID(uuidString: operationHeaders[0]) : nil
            guard operationHeaders.isEmpty || suppliedOperationID != nil else {
                throw APIError(status: 400, message: "Use a single image operation UUID.", code: "invalid_image_operation")
            }
            if cancel {
                guard let operationID = suppliedOperationID else {
                    throw APIError(status: 400, message: "Cancellation requires the image operation UUID.", code: "invalid_image_operation")
                }
                Task { await images.cancel(operationID: operationID); writer.writeJSON(status: .ok, body: ["cancelled": true]) }
                return
            }
            try Self.validateJSONContentType(head.headers.first(name: "Content-Type"))
            try Self.validateContentEncoding(head.headers["Content-Encoding"])
            let bytes = bodyBuffer?.getBytes(at: bodyBuffer?.readerIndex ?? 0, length: bodyBuffer?.readableBytes ?? 0) ?? []
            let request: LocalImageRequest
            do { request = try JSONDecoder().decode(LocalImageRequest.self, from: Data(bytes)) }
            catch let error as APIError { throw error }
            catch { throw APIError(status: 400, message: "Invalid image generation request.", code: "invalid_image_request") }
            let disconnect = ClientDisconnectState()
            inflightDisconnects.append(disconnect)
            let operationID = suppliedOperationID ?? UUID()
            let task = Task {
                do {
                    let png = try await images.generate(request, operationID: operationID)
                    guard !disconnect.isDisconnected else { return }
                    writer.writeJSON(status: .ok, body: ["created": Int(Date().timeIntervalSince1970), "data": [["b64_json": png.base64EncodedString()]]])
                } catch let error as APIError { writer.writeAPIError(error) }
                catch is CancellationError { writer.writeAPIError(APIError(status: 499, message: "Image generation cancelled.", code: "image_generation_cancelled")) }
                catch { writer.writeAPIError(APIError(status: 500, message: "Image generation failed. The provider is restoring customer serving.", code: "image_generation_failed")) }
            }
            disconnect.onDisconnect { task.cancel() }
        } catch let error as APIError { writeAPIError(context: context, error) }
        catch { writeAPIError(context: context, APIError(status: 400, message: "Invalid image request.", code: "invalid_image_request")) }
    }

    static func recordLocalUsage(
        into store: LocalUsageStore?,
        model: String,
        origin: RequestOrigin,
        completion: CompletionResult
    ) {
        guard let store else { return }
        let timeline = completion.timeline?.snapshot()
        let prefillMS: Int? = timeline?.firstTokenMs.map { first in
            Int(max(Int64(1), first - (timeline?.queueMs ?? 0)))
        }
        let timelineDecode = timeline?.decodeMs.flatMap { $0 > 0 ? Int($0) : nil }
        let fallbackDecode = completion.generationMilliseconds.flatMap { $0 > 0 ? Int($0) : nil }
        let decodeMS = timelineDecode ?? fallbackDecode
        let outputTokens = completion.generatedCompletionTokens > 0
            ? completion.generatedCompletionTokens
            : completion.completionTokens
        store.record(
            model: model,
            scope: origin == .local ? .local : .networkServed,
            promptTokens: completion.promptTokens,
            cachedTokens: completion.cachedPromptTokens,
            outputTokens: outputTokens,
            prefillMS: prefillMS,
            decodeMS: decodeMS
        )
    }

    private func handleLocalUsage(context: ChannelHandlerContext, uri: String) {
        do {
            guard Self.isLoopbackPeer(context.remoteAddress) else {
                throw APIError(status: 403, message: "Local usage is only available on loopback.", code: "local_usage_forbidden")
            }
            let headers = requestHead?.headers ?? HTTPHeaders()
            try Self.validateLoopbackHostHeader(headers)
            try Self.validateBrowserRequestHeaders(headers)
            guard let store = localUsageStore else {
                throw APIError(status: 503, message: "Local usage store is unavailable.", code: "local_usage_unavailable")
            }
            var days = 7
            var modelFilter: String? = nil
            var scopeFilter: LocalUsageScope? = nil
            if let comps = URLComponents(string: "http://127.0.0.1" + uri), let items = comps.queryItems {
                for item in items {
                    switch item.name {
                    case "days":
                        if let raw = item.value, let parsed = Int(raw) {
                            days = parsed
                        }
                    case "model":
                        if let raw = item.value, !raw.isEmpty {
                            modelFilter = raw
                        }
                    case "scope":
                        if let raw = item.value, let parsed = LocalUsageScope(rawValue: raw) {
                            scopeFilter = parsed
                        }
                    default:
                        break
                    }
                }
            }
            let snapshot = store.snapshot(days: days, model: modelFilter, scope: scopeFilter)
            let data = try JSONEncoder().encode(snapshot)
            writeRawJSON(context: context, status: .ok, data: data)
        } catch let apiErr as APIError {
            writeAPIError(context: context, apiErr)
        } catch {
            writeAPIError(context: context, APIError(status: 500, message: "Failed to read local usage.", code: "local_usage_error"))
        }
    }

    private func handleLocalUsageClearSession(context: ChannelHandlerContext) {
        do {
            guard Self.isLoopbackPeer(context.remoteAddress) else {
                throw APIError(status: 403, message: "Local usage is only available on loopback.", code: "local_usage_forbidden")
            }
            let headers = requestHead?.headers ?? HTTPHeaders()
            try Self.validateLoopbackHostHeader(headers)
            try Self.validateBrowserRequestHeaders(headers)
            localUsageStore?.clearSession()
            writeJSON(context: context, status: .ok, body: ["cleared": true])
        } catch let apiErr as APIError {
            writeAPIError(context: context, apiErr)
        } catch {
            writeAPIError(context: context, APIError(status: 500, message: "Failed to clear session usage.", code: "local_usage_error"))
        }
    }

    private func handleLocalCapabilities(context: ChannelHandlerContext) {
        let writer = ResponseWriter(context: context)
        let runtime = modelRuntime
        let providerStatus = providerStatus
        Task {
            let responses = await runtime.localResponsesCapabilities()
            let utilities = await runtime.localTokenUtilityCapabilities()
            let localUsage = await providerStatus.currentLocalUsage()
            let localOnlyMode = self.localOnlyMode
            let bearerAuthEnabled = self.localAPIKey != nil
            writer.writeJSON(status: .ok, body: [
                "object": "local_capabilities",
                "model": responses.model as Any? ?? NSNull(),
                "local_only": localOnlyMode,
                "authorization": [
                    "policy": bearerAuthEnabled ? "loopback_bearer_or_local_app" : "loopback_local_process",
                    "bearer_auth": bearerAuthEnabled,
                ],
                // SPEC-001-R011: local use is not billable, not counted, and
                // yields to network buyers.
                "local_priority": [
                    "capability": "local_chat_priority_v1",
                    "priority": "customers_first",
                    "billable": false,
                    "heartbeat_counted": false,
                    "reserved_buyer_slots": localUsage.reservedBuyerSlots,
                    "preemption_window_ms": localUsage.preemptionWindowMS,
                    "queue_wait_ms": localUsage.queueWaitMS,
                    "preempted_error_code": "local_preempted",
                ],
                "messages": [
                    "endpoint": "/v1/messages", "stream": true, "stateless": true,
                    "available": responses.available,
                    "model": responses.model as Any? ?? NSNull(),
                    "tool_choice_modes": responses.toolChoiceModes.map { mode in
                        mode == "required" ? "any" : mode == "named" ? "tool" : mode
                    },
                    "origin_header": "X-MacProvider-Origin",
                    "origin_value": "local-app",
                ],
                "responses": [
                    "endpoint": "/v1/responses", "stateless": true, "store": false,
                    "stream": true, "retained_responses": false,
                    "available": responses.available,
                    "model": responses.model as Any? ?? NSNull(),
                    "model_hash": responses.modelHash as Any? ?? NSNull(),
                    "generation": responses.generation as Any? ?? NSNull(),
                    "tool_choice_modes": responses.toolChoiceModes,
                    "text_formats": responses.textFormats,
                    "upstream_text_formats": responses.upstreamTextFormats,
                    "structured_output_enforcement": responses.structuredOutputEnforcement,
                ],
                "token_utilities": [
                    "supported": !utilities.operations.isEmpty,
                    "model": utilities.model as Any? ?? NSNull(),
                    "model_hash": utilities.modelHash as Any? ?? NSNull(),
                    "generation": utilities.generation as Any? ?? NSNull(),
                    "endpoints": utilities.operations.map { "/v1/" + $0 },
                    "max_input_bytes": LocalTokenUtilityRequest.bodyByteLimit,
                    "max_tokens": LocalTokenUtilityRequest.tokenLimit,
                    "max_output_bytes": LocalTokenUtilityRequest.outputByteLimit, "max_messages": 128,
                ],
            ])
        }
    }

    private func handleTokenUtility(context: ChannelHandlerContext, operation: LocalTokenUtilityOperation) {
        do {
            try Self.validateBrowserRequestHeaders(requestHead?.headers ?? HTTPHeaders())
            try Self.validateJSONContentType(requestHead?.headers.first(name: "Content-Type"))
            try Self.validateContentEncoding(requestHead?.headers["Content-Encoding"] ?? [])
            if requestHead?.headers.first(name: "X-MacProvider-Privacy-Class") != nil {
                throw APIError(status: 400, message: PrivacyClassConstants.downgradeRejected, code: PrivacyClassConstants.downgradeRejected)
            }
            var body = bodyBuffer ?? context.channel.allocator.buffer(capacity: 0)
            let request = try LocalTokenUtilityRequest.parse(data: Data(body.readBytes(length: body.readableBytes) ?? []), operation: operation)
            let writer = ResponseWriter(context: context, retryAfterSeconds: queueWaitRetryAfterSeconds)
            let runtime = modelRuntime
            let status = providerStatus
            let prewarmer = idlePrewarmer
            let disconnect = ClientDisconnectState()
            inflightDisconnects.append(disconnect)
            // SPEC-001-R011: token utilities are local use only.
            let lease = LocalPreemptionLease()
            let task = Task {
                switch await status.beginLocalRequest(lease, isCancelled: { disconnect.isDisconnected }) {
                case .admitted:
                    break
                case .cancelled:
                    writer.close()
                    return
                case .preempted:
                    writer.writeAPIError(.localPreempted(running: false))
                    return
                case .selfCheckAdmissionHold:
                    Self.writeLocalAdmissionRefusal(
                        .selfCheckAdmissionHold, writer: writer,
                        retryAfterSeconds: await status.selfCheckAdmissionHoldRetryAfterSeconds()
                    )
                    return
                case .unavailable:
                    writer.writeAPIError(APIError(status: 503, message: "Provider is paused or draining", type: "server_error", code: "provider_paused"))
                    return
                }
                do {
                    await prewarmer?.cancelInflightPrewarm()
                    let result = try await runtime.localTokenUtility(request, shouldCancel: { disconnect.isDisconnected || lease.isPreempted })
                    let encoded = try JSONEncoder().encode(result)
                    let object = try JSONSerialization.jsonObject(with: encoded)
                    await status.finishLocalRequest(lease, completion: nil, failed: false, succeeded: true)
                    if disconnect.isDisconnected { writer.close() } else { writer.writeJSON(status: .ok, body: object) }
                } catch {
                    await status.finishLocalRequest(lease, completion: nil, failed: !(error is CancellationError))
                    if disconnect.isDisconnected {
                        writer.close()
                    } else if lease.isPreempted {
                        writer.writeAPIError(.localPreempted(running: true))
                    } else {
                        writer.writeAPIError(error as? APIError ?? APIError(status: 500, message: "Token utility failed", type: "server_error", code: "internal_error"))
                    }
                }
            }
            disconnect.onDisconnect { task.cancel() }
            lease.onPreempt { task.cancel() }
        } catch let error as APIError {
            writeAPIError(context: context, error)
        } catch {
            writeError(context: context, status: .badRequest, message: "Invalid token utility request", code: "invalid_request")
        }
    }

    private func handleModelList(context: ChannelHandlerContext) {
        guard let modelID else {
            writeAPIError(
                context: context,
                APIError(status: 503, message: "Model not loaded", type: "server_error", code: "model_not_loaded")
            )
            return
        }

        writeJSON(
            context: context,
            status: .ok,
            body: [
                "object": "list",
                "data": [
                    [
                        "id": modelID,
                        "object": "model",
                        "created": 0,
                        "owned_by": "macprovider",
                    ]
                ],
            ]
        )
    }

    private func handleHealth(context: ChannelHandlerContext) {
        let writer = ResponseWriter(context: context)
        let providerStatus = providerStatus
        Task.detached { @Sendable [providerStatus, writer] in
            let snapshot = await providerStatus.snapshot()
            let status: HTTPResponseStatus
            switch snapshot.status {
            case .ready, .busy:
                status = .ok
            case .degraded, .draining, .unavailable:
                status = .serviceUnavailable
            }
            writer.writeJSON(status: status, body: Self.healthResponse(snapshot))
        }
    }

    private func handleStatus(context: ChannelHandlerContext) {
        let writer = ResponseWriter(context: context)
        let images = images
        let providerStatus = providerStatus
        // SPEC-011 R-3.10.3: the top-level fields describe the current
        // primary, which a promotion moves off the boot runtime.
        let tablePrimaryRuntime = warmModels?.primaryServingRuntime() ?? self.modelRuntime
        // The KV disk tier stays attached to the boot runtime.
        let bootRuntime = self.modelRuntime
        let warmSwapEnabled = warmSwapEnabled
        let providerID = providerID
        let coordinatorURL = coordinatorURL
        let catalogStatus = catalogStatus
        let credentialStatusRuntime = credentialStatusRuntime
        let admissionIdentityStatusRuntime = admissionIdentityStatusRuntime
        let lifecycleStateStore = lifecycleStateStore
        let lifecycleLeaseStore = lifecycleLeaseStore
        let compatibilitySetManifest = compatibilitySetManifest
        let warmModels = warmModels
        let engineRuntimeStatusProvider = engineRuntimeStatusProvider
        Task.detached { @Sendable [images, providerStatus, tablePrimaryRuntime, bootRuntime, warmModels, warmSwapEnabled, writer, providerID, coordinatorURL, catalogStatus, credentialStatusRuntime, admissionIdentityStatusRuntime, lifecycleStateStore, lifecycleLeaseStore, compatibilitySetManifest, engineRuntimeStatusProvider] in
            let engineRuntimeSnapshot = await engineRuntimeStatusProvider?()
            let snapshot = await providerStatus.snapshot()
            // The member the snapshot names primary, as the heartbeat reads it.
            let modelRuntime = snapshot.primaryWarmMemberKey.flatMap { warmModels?.servingRuntime(memberKey: $0) } ?? tablePrimaryRuntime
            let credentialStatus = await credentialStatusRuntime.snapshot()
            let admissionIdentityStatus = await admissionIdentityStatusRuntime.snapshot()
            let checkedAssignedID = snapshot.coordinatorAssignedID
            // #1616: fetchReadiness keeps the coordinator's machine-readable
            // reason for buyer_serving:false. `fetch` projects it away to a
            // bare Bool?, which is why local status could only ever say
            // "not_buyer_serving" and never why — forcing operators to SSH the
            // coordinator for a reason the CLI had already been told.
            async let latestReadiness = CoordinatorReadinessClient.fetchReadiness(
                coordinatorURL: coordinatorURL,
                providerID: providerID,
                assignedID: checkedAssignedID
            )
            let runtimeSnapshot = await modelRuntime.currentSnapshot()
            let kvDiskTierSnapshot = await bootRuntime.kvDiskTierSnapshot()
            let telemetryMatchesRuntime = !warmSwapEnabled
                || runtimeSnapshot.specDecodeGeneration == snapshot.specDecodeGeneration
            let telemetryRuntimeEligible = !warmSwapEnabled
                || (runtimeSnapshot.state == .ready && runtimeSnapshot.hasTargetCompatibleDraft)
            let readiness = await latestReadiness
            // The hold-through state machine is unchanged: it still consumes
            // the same three-valued verdict it always did.
            let coordinatorBuyerServing = await providerStatus.applyCoordinatorBuyerServing(
                readiness.buyerServing,
                forAssignedID: checkedAssignedID
            )
            let buyerServingHold = Self.reportableBuyerServingHold(
                readiness: readiness,
                resolvedBuyerServing: coordinatorBuyerServing
            )
            writer.writeJSON(
                status: .ok,
                body: Self.statusResponse(
                    snapshot,
                    providerID: providerID,
                    coordinatorURL: coordinatorURL,
                    runtimeSnapshot: runtimeSnapshot,
                    kvDiskTierSnapshot: kvDiskTierSnapshot,
                    conversationCacheCounters: await modelRuntime.conversationCacheCounters(),
                    specDecodeTelemetryMatchesRuntime: telemetryMatchesRuntime,
                    specDecodeTelemetryRuntimeEligible: telemetryRuntimeEligible,
                    catalogStatus: catalogStatus,
                    coordinatorBuyerServing: coordinatorBuyerServing,
                    coordinatorBuyerServingHold: buyerServingHold,
                    credentialStatus: credentialStatus,
                    admissionIdentityStatus: admissionIdentityStatus,
                    lifecycleStateInspection: lifecycleStateStore.inspect(),
                    lifecycleLeaseInspection: lifecycleLeaseStore.inspect(),
                    compatibilitySetManifest: compatibilitySetManifest,
                    localImageStatus: await images?.status(),
                    warmModels: warmModels?.views.value,
                    engineRuntimeSnapshot: engineRuntimeSnapshot
                )
            )
        }
    }

    private func handleChatCompletions(context: ChannelHandlerContext, responses: Bool = false, messages: Bool = false) {
        // SPEC-049-R009. Privacy-class work arrives only on the coordinator
        // WebSocket. Reject the header before the body is parsed, and do not
        // echo the header value.
        if requestHead?.headers.first(name: "X-MacProvider-Privacy-Class") != nil {
            writeAPIError(
                context: context,
                APIError(
                    status: 400,
                    message: PrivacyClassConstants.downgradeRejected,
                    code: PrivacyClassConstants.downgradeRejected
                )
            )
            return
        }
        let ehbpEncHeaderVals = requestHead?.headers[EHBPProtocol.encapsulatedKeyHeader] ?? []
        let hasEHBPHeader = !ehbpEncHeaderVals.isEmpty
        do {
            try Self.validateBrowserRequestHeaders(requestHead?.headers ?? HTTPHeaders())
            if hasEHBPHeader {
                try Self.validateEHBPRequestContentType(requestHead?.headers.first(name: "Content-Type"))
            } else {
                try Self.validateJSONContentType(requestHead?.headers.first(name: "Content-Type"))
            }
        } catch let apiErr as APIError {
            writeAPIError(context: context, apiErr)
            return
        } catch {
            writeAPIError(
                context: context,
                APIError(status: 400, message: "Invalid request", code: "invalid_request")
            )
            return
        }

        var body = bodyBuffer ?? context.channel.allocator.buffer(capacity: 0)
        var data = Data(body.readBytes(length: body.readableBytes) ?? [])
        var ehbpResponseContext: EHBPServerResponseContext?
        if hasEHBPHeader {
            do {
                try Self.validateContentEncoding(requestHead?.headers["Content-Encoding"] ?? [])
                let decrypted = try ehbpIdentity.decryptFullRequest(
                    encapsulatedKeyHeaderValues: ehbpEncHeaderVals,
                    encryptedBody: data,
                    maxPlaintextBytes: maxBodyBytes
                )
                try Self.validateEHBPExpectedModelHeader(
                    requestHead?.headers.first(name: "X-Malibu-Expected-Model")
                        ?? requestHead?.headers.first(name: "X-Malibu-Model"),
                    plaintextJSON: decrypted.plaintext
                )
                data = decrypted.plaintext
                ehbpResponseContext = decrypted.responseContext
            } catch let error as EHBPError {
                if error.code == .keyConfigMismatch || error.code == .hpkeSetupFailed {
                    writeEHBPKeyConfigProblem(context: context)
                } else {
                    writeAPIError(
                        context: context,
                        APIError(status: 400, message: "Invalid encrypted EHBP request", code: "invalid_request")
                    )
                }
                return
            } catch let apiErr as APIError {
                writeAPIError(context: context, apiErr)
                return
            } catch {
                writeAPIError(
                    context: context,
                    APIError(status: 400, message: "Invalid encrypted EHBP request", code: "invalid_request")
                )
                return
            }
        }
        // Build the EHBP response encryptor immediately after decrypt so every
        // post-decrypt validation error (Messages, Responses, Chat) is sealed
        // and never echoes decrypted request text in cleartext (SPEC-054).
        let ehbpBox: EHBPEncryptorBox?
        if let ehbpResponseContext {
            do {
                ehbpBox = try EHBPEncryptorBox(context: ehbpResponseContext, keyID: ehbpIdentity.keyFingerprint)
            } catch {
                writeError(context: context, status: .internalServerError, message: "Failed to initialize EHBP response encryption", code: "ehbp_encryptor_failed")
                return
            }
        } else {
            ehbpBox = nil
        }
        let writePostDecryptRawJSON: (HTTPResponseStatus, Data) -> Void = { status, payload in
            if let ehbpBox, let sealed = try? ehbpBox.sealFull(payload) {
                writeRawJSON(context: context, status: status, data: sealed, extraHeaders: ehbpBox.responseHeaders)
            } else if ehbpBox != nil {
                self.writeError(context: context, status: .internalServerError, message: "Failed to encrypt EHBP error response", code: "ehbp_encryptor_failed")
            } else {
                writeRawJSON(context: context, status: status, data: payload)
            }
        }
        let writePostDecryptAPIError: (APIError) -> Void = { apiErr in
            if let ehbpBox {
                ResponseWriter(context: context, retryAfterSeconds: self.queueWaitRetryAfterSeconds, ehbpBox: ehbpBox)
                    .writeAPIError(apiErr)
            } else {
                self.writeAPIError(context: context, apiErr)
            }
        }
        var messagesAdapter: LocalAnthropicMessagesAdapter?
        if messages {
            do {
                try Self.validateContentEncoding(requestHead?.headers["Content-Encoding"] ?? [])
                let adapter = try LocalAnthropicMessagesAdapter(body: data)
                data = adapter.chatRequestBody
                messagesAdapter = adapter
            } catch let error as LocalAnthropicMessagesError {
                writePostDecryptRawJSON(.badRequest, error.errorBody)
                return
            } catch let error as APIError {
                writePostDecryptAPIError(error)
                return
            } catch {
                writePostDecryptAPIError(APIError(status: 400, message: "Invalid Messages request", code: "invalid_request"))
                return
            }
        }
        var responsesAdapter: LocalResponsesAdapter?
        if responses {
            do {
                try Self.validateContentEncoding(requestHead?.headers["Content-Encoding"] ?? [])
                let adapter = try LocalResponsesAdapter(body: data)
                data = adapter.chatRequestBody
                responsesAdapter = adapter
            } catch let error as LocalResponsesError {
                writePostDecryptRawJSON(.badRequest, error.errorBody)
                return
            } catch let error as APIError {
                writePostDecryptAPIError(error)
                return
            } catch {
                writePostDecryptAPIError(APIError(status: 400, message: "Invalid Responses request", code: "invalid_request"))
                return
            }
        }
        let writer = ResponseWriter(
            context: context,
            retryAfterSeconds: queueWaitRetryAfterSeconds,
            responsesAdapter: responsesAdapter,
            messagesAdapter: messagesAdapter,
            ehbpBox: ehbpBox
        )
        let modelRuntime = modelRuntime
        let warmSwapEnabled = warmSwapEnabled
        let receiptBuilder = receiptBuilder
        let providerID = providerID
        let requestAcceptedAt = Date()
        let rawInboundRequestID = requestHead?.headers.first(name: "X-Request-ID")
        let inboundRequestID = rawInboundRequestID.flatMap(ChatCompletionRequest.normalizedRequestID)
        let auditRequestID = inboundRequestID ?? UUID().uuidString
        let headers = requestHead?.headers ?? HTTPHeaders()
        let peerIsLoopback = Self.isLoopbackPeer(context.remoteAddress)
        let hasValidLocalKey = Self.hasValidLocalAPIKey(headers: headers, expectedKey: localAPIKey)
        let externalTenant = hasValidLocalKey
            ? nil
            : authenticatedExternalTenant(headers: headers, peerIsLoopback: peerIsLoopback)
        let hasBuyerOrCoordinatorMarkers = !headers[Self.settlementMetadataHeaderName].isEmpty
            || headers[Self.requestOriginHeaderName].contains(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Self.coordinatorOriginValue
            })
        if externalTenant != nil && hasBuyerOrCoordinatorMarkers {
            writeAPIError(
                context: context,
                APIError(
                    status: 403,
                    message: "External tenant requests must not supply internal settlement or coordinator origin headers.",
                    code: "external_tenant_header_forbidden"
                )
            )
            return
        }
        // L8: Inside malibu-engine (admissionArbiter != nil), loopback HTTP is strictly Tier 1 (external)
        // or Tier 2 (local). Tier 0 paid Malibu traffic arrives exclusively over authenticated engine.sock IPC.
        if admissionArbiter != nil && hasBuyerOrCoordinatorMarkers {
            writeAPIError(
                context: context,
                APIError(
                    status: 403,
                    message: "Direct engine HTTP does not accept buyer settlement or coordinator origin headers.",
                    code: "engine_http_buyer_headers_forbidden"
                )
            )
            return
        }
        let settlementMetadata = (externalTenant == nil && admissionArbiter == nil)
            ? Self.settlementMetadata(from: headers.first(name: Self.settlementMetadataHeaderName))
            : nil
        // SPEC-001-R011: local is classified positively (see `requestOrigin`).
        // Anything else, including coordinator probes that carry no
        // settlement metadata, is network work with buyer priority.
        let origin: RequestOrigin = (externalTenant != nil || admissionArbiter != nil)
            ? .local
            : Self.requestOrigin(
                headers: headers,
                settlementMetadata: settlementMetadata,
                peerIsLoopback: peerIsLoopback,
                localAPIKey: localAPIKey
            )
        if origin == .local {
            do {
                try Self.validateLoopbackHostHeader(requestHead?.headers ?? HTTPHeaders())
            } catch let apiErr as APIError {
                writeAPIError(context: context, apiErr)
                return
            } catch {
                writeAPIError(context: context, APIError(status: 403, message: "Forbidden Host header", code: "host_header_forbidden"))
                return
            }
        }
        let localLease: LocalPreemptionLease? = (origin == .local && externalTenant == nil) ? LocalPreemptionLease() : nil
        // Receipt-audit and KV-cache log lines tag local work so it never
        // reads as buyer traffic; receipts keep the inbound request id.
        let logRequestID = externalTenant.map { "ext:\($0.tenantID):\(auditRequestID)" }
            ?? Self.logRequestID(auditRequestID, localLease: localLease)
        var parsedRequest: ChatCompletionRequest?

        do {
            if rawInboundRequestID != nil, inboundRequestID == nil {
                throw APIError(
                    status: 400,
                    message: "X-Request-ID must be non-empty, at most 512 bytes, and contain no control characters",
                    code: "invalid_request_id"
                )
            }
            try Self.validateContentEncoding(requestHead?.headers["Content-Encoding"] ?? [])
            let rawConvKey = ehbpResponseContext != nil
                ? nil
                : requestHead?.headers.first(name: "X-MacProvider-Provider-Conversation")
            let scopedConvKey = externalTenant.flatMap {
                EngineExternalTenantStore.namespacedConversationKey(rawConvKey, tenantID: $0.tenantID)
            } ?? rawConvKey
            var request = try ChatCompletionRequest.parse(data: data)
                .withConversationKey(
                    scopedConvKey,
                    cacheOnly: ehbpResponseContext != nil
                        ? false
                        : Self.directHTTPConversationCacheOnly(requestHead?.headers ?? HTTPHeaders())
                )
                .withRequestID(Self.effectiveRequestID(inbound: inboundRequestID, audit: auditRequestID, origin: origin))
                .withIngestProvenance(ehbpResponseContext != nil ? .privacy : .directHTTP)  // SPEC-037 FR-KVP11: EHBP requests never touch persistent KV disk caches
            if request.topLevelKeys.contains("privacy_class") {
                throw APIError(
                    status: 400,
                    message: PrivacyClassConstants.downgradeRejected,
                    code: PrivacyClassConstants.downgradeRejected
                )
            }
            if let maxOutputTokens = try Self.maxOutputTokensLimit(
                from: requestHead?.headers.first(name: Self.maxOutputTokensHeaderName)
            ) {
                request = request.withMaxTokensLimit(maxOutputTokens)
            }
            parsedRequest = request
            // SPEC-001-R016: the warm member this request runs on is leased
            // before its runtime handle and released when its task ends.
            let servingLease = try warmModels.map {
                try Self.warmServingLease(
                    $0,
                    servedModelHeader: requestHead?.headers.first(name: WarmModelRoute.servedModelHeaderName),
                    local: localLease != nil,
                    bodyModel: request.model,
                    primaryNames: [modelID, catalogModelIDAlias]
                )
            }
            // A lease on the boot runtime serves on `modelRuntime` exactly as
            // without a warm set; any other member (a secondary, or one
            // promoted to primary) serves under its own id.
            let member = servingLease.flatMap { $0.runsOn(modelRuntime) ? nil : $0 }
            let servingRuntime = member?.runtime ?? modelRuntime
            do {
                if let member {
                    try request.validateModelMatches(member.modelID, aliases: modelIDAliasList(member.modelID))
                } else if !warmSwapEnabled {
                    try request.validateModelMatches(modelID, aliases: modelIDAliasList(catalogModelIDAlias))
                }
            } catch {
                servingLease?.release()
                throw error
            }

            // SPEC-038 AC-25: arm the disconnect flag before either inference
            // path starts, so a close that races the handoff is still seen.
            let disconnect = ClientDisconnectState()
            inflightDisconnects.append(disconnect)

            if request.stream {
                if settlementMetadata == nil && externalTenant == nil {
                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .streamingRequest)
                }
                handleStreamingChatCompletions(
                    request: request,
                    writer: writer,
                    disconnect: disconnect,
                    modelRuntime: servingRuntime,
                    servingLease: servingLease,
                    warmSwapEnabled: warmSwapEnabled,
                    receiptBuilder: receiptBuilder,
                    providerID: providerID,
                    requestID: auditRequestID,
                    settlementMetadata: settlementMetadata,
                    localLease: localLease,
                    externalTenant: externalTenant,
                    origin: origin,
                    idlePrewarmer: idlePrewarmer
                )
                return
            }

            let providerStatus = providerStatus
            let idlePrewarmer = idlePrewarmer
            let localUsageStore = localUsageStore
            let admissionArbiter = admissionArbiter
            let onExternalSlotsChanged = onExternalSlotsChanged
            let task = Task.detached { @Sendable [modelRuntime = servingRuntime, servingLease, providerStatus, admissionArbiter, onExternalSlotsChanged, externalTenant, request, writer, warmSwapEnabled, receiptBuilder, providerID, auditRequestID, logRequestID, settlementMetadata, idlePrewarmer, requestAcceptedAt, disconnect, localLease] in
                defer { servingLease?.release() }
                let warmMember = servingLease?.memberKey
                var startedAt = requestAcceptedAt
                var timeline = RequestTimeline(admittedAt: requestAcceptedAt)
                var providerRequestStarted = false
                var externalProviderRequestStarted = false
                var arbiterLease: EngineAdmissionLease?
                var externalCompleted = false
                let externalTokenTracker = ExternalTokenChargeTracker()
                func releaseArbiterIfNeeded() async {
                    if let lease = arbiterLease, let arbiter = admissionArbiter {
                        arbiterLease = nil
                        let usage = externalTokenTracker.snapshot()
                        await arbiter.release(
                            lease,
                            completed: externalCompleted,
                            promptTokens: usage.promptTokens,
                            completionTokens: usage.completionTokens
                        )
                        let extState = await arbiter.externalSlotsState
                        await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                        await onExternalSlotsChanged?(extState.occupied)
                    }
                    if externalProviderRequestStarted {
                        externalProviderRequestStarted = false
                        await providerStatus.finishExternalRequest()
                    }
                }
                defer {
                    let leaseToRelease = arbiterLease
                    let arbiterToRelease = admissionArbiter
                    let extStartedToFinish = externalProviderRequestStarted
                    if leaseToRelease != nil || extStartedToFinish {
                        let done = externalCompleted
                        let usage = externalTokenTracker.snapshot()
                        Task {
                            if let leaseToRelease, let arbiterToRelease {
                                await arbiterToRelease.release(leaseToRelease, completed: done, promptTokens: usage.promptTokens, completionTokens: usage.completionTokens)
                                let extState = await arbiterToRelease.externalSlotsState
                                await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                                await onExternalSlotsChanged?(extState.occupied)
                            }
                            if extStartedToFinish {
                                await providerStatus.finishExternalRequest()
                            }
                        }
                    }
                }
                CBTrace.log(auditRequestID, "http_task_start")
                let preSnapshot = await modelRuntime.currentSnapshot()
                let fallbackHashSource = Self.resolveModelHashSource(
                    warmSwapEnabled: warmSwapEnabled,
                    snapshot: preSnapshot
                )
                do {
                    let handle: RequestHandle
                    if let externalTenant {
                        let extAdmission = await providerStatus.admitExternalRequest()
                        switch extAdmission {
                        case .admitted(let admittedAt):
                            startedAt = admittedAt
                            timeline = RequestTimeline(admittedAt: admittedAt)
                            externalProviderRequestStarted = true
                        case .pausedOrDraining:
                            writer.writeAPIError(APIError(status: 503, message: "Provider is draining or unavailable", type: "server_error", code: "provider_draining", retryable: true))
                            return
                        case .selfCheckHold:
                            writer.writeAPIError(APIError(status: 503, message: "Provider is temporarily running a self-check", type: "server_error", code: "self_check_hold", retryable: true))
                            return
                        }
                        if let admissionArbiter {
                            switch await admissionArbiter.admitExternal(
                                tenant: externalTenant,
                                preemptLocal: { Task { await providerStatus.preemptAdmittedLocalWork() } }
                            ) {
                            case .admitted(let lease):
                                arbiterLease = lease
                                let extState = await admissionArbiter.externalSlotsState
                                await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                                await onExternalSlotsChanged?(extState.occupied)
                            case .rejected(let reason):
                                await releaseArbiterIfNeeded()
                                writer.writeAPIError(Self.externalRejectAPIError(reason))
                                return
                            }
                        }
                        handle = try await modelRuntime.acquireRequestHandle(request)
                        CBTrace.log(auditRequestID, "http_handle")
                    } else if let localLease {
                        if let admissionArbiter {
                            guard let lease = await admissionArbiter.admitLocal() else {
                                writer.writeAPIError(
                                    APIError(status: 503, message: "Engine slots full", type: "server_error", code: "capacity_busy")
                                )
                                return
                            }
                            arbiterLease = lease
                        }
                        // SPEC-001-R011: local admission and buyer preemption
                        // precede runtime registration, so queued local work
                        // holds nothing, and a new local request sees the
                        // actual swap state.
                        let admission = await providerStatus.beginLocalRequest(localLease, isCancelled: { disconnect.isDisconnected })
                        guard case .admitted(let admittedAt) = admission else {
                            await releaseArbiterIfNeeded()
                            Self.writeLocalAdmissionRefusal(admission, writer: writer, retryAfterSeconds: await providerStatus.selfCheckAdmissionHoldRetryAfterSeconds())
                            return
                        }
                        startedAt = admittedAt
                        timeline = RequestTimeline(admittedAt: admittedAt)
                        providerRequestStarted = true
                        try Task.checkCancellation()
                        handle = try await modelRuntime.acquireLocalRequestHandle(request)
                        CBTrace.log(auditRequestID, "http_handle")
                    } else {
                        if let admissionArbiter {
                            guard let lease = await admissionArbiter.admitMalibu(
                                preemptLocal: { Task { await providerStatus.preemptAdmittedLocalWork() } }
                            ) else {
                                writer.writeAPIError(
                                    APIError(status: 503, message: "Engine slots full", type: "server_error", code: "capacity_busy")
                                )
                                return
                            }
                            arbiterLease = lease
                        }
                        // Network buyers keep the pre-R011 order: the
                        // swap-snapshot handle first (a warm swap's old model
                        // still serves), then provider admission, so
                        // validation and swap refusals never reach buyer stats.
                        handle = try await modelRuntime.acquireRequestHandle(request)
                        CBTrace.log(auditRequestID, "http_handle")
                        let admission = await providerStatus.admitRequest(warmMember: warmMember)
                        guard case .admitted(let admittedAt) = admission else {
                            Task { await modelRuntime.unregisterInFlight(handle.registrationID) }
                            await releaseArbiterIfNeeded()
                            writer.writeAPIError(
                                Self.admissionRefusalError(admission),
                                retryAfterSecondsOverride: await providerStatus.selfCheckAdmissionHoldRetryAfterSeconds()
                            )
                            return
                        }
                        startedAt = admittedAt
                        timeline = RequestTimeline(admittedAt: admittedAt)
                        providerRequestStarted = true
                    }
                    defer {
                        Task { await modelRuntime.unregisterInFlight(handle.registrationID) }
                    }
                    CBTrace.log(auditRequestID, "http_provider_admitted")
                    await idlePrewarmer?.cancelInflightPrewarm()
                    CBTrace.log(auditRequestID, "http_runtime_call")
                    if externalTenant != nil {
                        externalTokenTracker.recordPromptFloor(Self.conservativeExternalPromptTokenFloor(request))
                    }
                    let requestTimeline = timeline
                    var (completion, servedSnapshot) = try await RequestTimeline.$current.withValue(requestTimeline) {
                        try await LocalPreemptionLease.$current.withValue(localLease) {
                            try await modelRuntime.completeWithServedSnapshot(request, with: handle, shouldCancel: { disconnect.isDisconnected || localLease?.isPreempted == true })
                        }
                    }
                    CBTrace.log(auditRequestID, "http_runtime_returned")
                    requestTimeline.noteResponseComplete(completion)
                    completion.timeline = requestTimeline
                    externalTokenTracker.recordExact(
                        promptTokens: completion.promptTokens,
                        completionTokens: completion.completionTokens
                    )
                    guard !disconnect.isDisconnected else {
                        // The buyer left while generation ran: a buyer
                        // disconnect, not a completion. No usage, receipt,
                        // or completion telemetry, and nothing is written.
                        if providerRequestStarted {
                            await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: false, localLease: localLease, warmMember: warmMember)
                        }
                        if settlementMetadata != nil {
                            ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                        }
                        await releaseArbiterIfNeeded()
                        writer.close()
                        return
                    }
                    externalCompleted = true
                    let modelHashSource = Self.resolveModelHashSource(
                        warmSwapEnabled: warmSwapEnabled,
                        snapshot: servedSnapshot,
                        settlementMetadata: settlementMetadata
                    )
                    let unixTsSeconds = Int64(Date().timeIntervalSince1970)
                    if providerRequestStarted {
                        await providerStatus.finishRequest(startedAt: startedAt, completion: completion, failed: false, localLease: localLease, warmMember: warmMember)
                    }
                    if externalTenant == nil {
                        Self.recordLocalUsage(into: localUsageStore, model: request.model, origin: origin, completion: completion)
                    }
                    KVCacheTelemetry.emitRequestCompleted(
                        providerID: providerID,
                        requestID: logRequestID,
                        modelID: request.model,
                        stream: false,
                        completion: completion
                    )
                    let response = Self.chatCompletionResponse(request: request, completion: completion, includeStopSequence: messages)
                    let ttftMs = requestTimeline.receiptTTFTMilliseconds(.nonStreamed)
                    let terminalStateTSUnixMS = Int64(Date().timeIntervalSince1970 * 1000)
                    // SPEC-015 §M.2.2 — bind the receipt's
                    // `model_hash` to the runtime-served snapshot
                    // returned above by
                    // `completeWithServedSnapshot`. That snapshot
                    // was captured atomically inside the actor turn
                    // that drove generation (validation, in-flight
                    // registration, container.perform), closing the
                    // interleaving gap a separately-sampled
                    // `currentSnapshot()` would leave open.
                    if externalTenant != nil {
                        await releaseArbiterIfNeeded()
                        writer.writeJSON(status: .ok, body: response)
                        return
                    }
                    let receipt = try Self.receiptHeaderResult(
                        providerID: providerID,
                        receiptBuilder: receiptBuilder,
                        request: request,
                        outputContent: completion.content,
                        outputToolCalls: completion.toolCalls,
                        finishReason: completion.finishReason,
                        promptTokens: Int64(completion.promptTokens),
                        ttftMs: ttftMs,
                        tokensOut: Int64(completion.generatedCompletionTokens),
                        unixTsSeconds: unixTsSeconds,
                        modelHashSource: modelHashSource,
                        requestID: auditRequestID,
                        settlementMetadata: settlementMetadata,
                        runtimeSettlementEligible: modelRuntime.isSettlementReceiptEligible,
                        settlementRuntimeSource: modelRuntime.settlementRuntimeSource,
                        settlementDisposition: completion.settlementDisposition,
                        terminalStateTSUnixMS: terminalStateTSUnixMS
                    )
                    await releaseArbiterIfNeeded()
                    switch receipt {
                    case .issued(let header):
                        let tokensOut = Int64(completion.generatedCompletionTokens)
                        writer.writeJSON(status: .ok, body: response, extraHeaders: Self.receiptExtraHeaders(header: header, settlementMetadata: settlementMetadata, terminalStateTSUnixMS: terminalStateTSUnixMS)) { delivered in
                            if delivered {
                                ReceiptAudit.emitIssued(providerID: providerID, requestID: logRequestID, modelID: request.model, tokensOut: tokensOut, ttftMs: ttftMs, unixTs: unixTsSeconds)
                            } else {
                                ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                            }
                        }
                    case .omitted(let reason):
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: reason)
                        writer.writeJSON(status: .ok, body: response)
                    }
	                } catch where localLease?.isPreempted == true {
	                    // SPEC-001-R011: a network buyer needed the slot.
	                    if providerRequestStarted {
	                        await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: false, localLease: localLease, warmMember: warmMember)
	                    }
	                    await releaseArbiterIfNeeded()
	                    if disconnect.isDisconnected {
	                        writer.close()
	                    } else {
	                        writer.writeAPIError(.localPreempted(running: providerRequestStarted))
	                    }
	                } catch is CancellationError {
	                    CBTrace.log(auditRequestID, "http_catch_cancellation")
	                    // SPEC-038 AC-25 (`:620`) and #1690: the buyer closed
	                    // the connection, a buyer cancel and never a provider
	                    // failure. A non-streaming request has emitted nothing
	                    // buyer-visible yet, so this is always the
	                    // before-first-token case: one terminal outcome,
	                    // non-settling, no receipt. The scheduler slot and any
	                    // block-table reservation are already released —
	                    // `shouldCancel` unwinds `submit()` through its
	                    // `withTaskCancellationHandler`, which runs
	                    // `cancelWaiter`.
	                    if providerRequestStarted {
	                        await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: false, localLease: localLease, warmMember: warmMember)
	                    }
	                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .preTokenCancel)
	                    await releaseArbiterIfNeeded()
	                    if disconnect.isDisconnected {
	                        // Nothing is written to the closed socket.
	                        writer.close()
	                    } else {
	                        writer.writeAPIError(Self.buyerCancelledError())
	                    }
	                } catch is DrainCancelledError {
	                    CBTrace.log(auditRequestID, "http_catch_drain")
	                    if providerRequestStarted {
	                        await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
	                    }
	                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .modelSwapViolation)
	                    await releaseArbiterIfNeeded()
	                    writer.writeJSON(status: .serviceUnavailable, body: Self.swapDrainTimeoutEnvelope())
	                } catch let apiErr as APIError {
	                    CBTrace.log(auditRequestID, "http_catch_api_error")
	                    if providerRequestStarted {
	                        await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
	                    }
	                    do {
                        let receipt = try Self.errorReceiptHeaderResult(
                            providerID: providerID,
                            receiptBuilder: receiptBuilder,
                            request: request,
                            error: apiErr,
                            timeline: timeline,
                            modelHashSource: fallbackHashSource,
                            runtimeSettlementEligible: modelRuntime.isSettlementReceiptEligible
                        )
                        await releaseArbiterIfNeeded()
                        switch receipt {
                        case .issued(let header, let ttftMs, let unixTs):
                            writer.writeAPIError(apiErr, extraHeaders: [(Self.receiptHeaderName, header)]) { delivered in
                                if delivered {
                                    ReceiptAudit.emitIssued(providerID: providerID, requestID: logRequestID, modelID: request.model, tokensOut: 0, ttftMs: ttftMs, unixTs: unixTs)
                                } else {
                                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                                }
                            }
                        case .omitted(let reason):
                            ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: reason)
                            writer.writeAPIError(apiErr)
                        case .notReceiptEligible:
                            writer.writeAPIError(apiErr)
                        }
                    } catch {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .constructionFailed)
                        await releaseArbiterIfNeeded()
                        writer.writeAPIError(apiErr)
                    }
	                } catch {
	                    CBTrace.log(auditRequestID, "http_catch_other")
	                    if providerRequestStarted {
	                        await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
	                    }
	                    // Do not stamp every unexpected error as model_not_loaded.
	                    // Once the request was admitted the model was loaded; a
	                    // template/tools failure (e.g. historical NSNull→Jinja)
	                    // is an inference/request problem, not a missing model.
	                    Self.logUnexpectedInferenceError(error, path: "nonstream")
	                    let apiError = Self.unexpectedInferenceAPIError(error: error)
                    do {
                        let receipt = try Self.errorReceiptHeaderResult(
                            providerID: providerID,
                            receiptBuilder: receiptBuilder,
                            request: request,
                            error: apiError,
                            timeline: timeline,
                            modelHashSource: fallbackHashSource,
                            runtimeSettlementEligible: modelRuntime.isSettlementReceiptEligible
                        )
                        await releaseArbiterIfNeeded()
                        switch receipt {
                        case .issued(let header, let ttftMs, let unixTs):
                            writer.writeAPIError(apiError, extraHeaders: [(Self.receiptHeaderName, header)]) { delivered in
                                if delivered {
                                    ReceiptAudit.emitIssued(providerID: providerID, requestID: logRequestID, modelID: request.model, tokensOut: 0, ttftMs: ttftMs, unixTs: unixTs)
                                } else {
                                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                                }
                            }
                        case .omitted(let reason):
                            ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: reason)
                            writer.writeAPIError(apiError)
                        case .notReceiptEligible:
                            writer.writeAPIError(apiError)
                        }
                    } catch {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .constructionFailed)
                        await releaseArbiterIfNeeded()
                        writer.writeAPIError(apiError)
                    }
                }
                await releaseArbiterIfNeeded()
            }
            if let localLease {
                // Buyers keep the pre-R011 disconnect contract (`shouldCancel`).
                disconnect.onDisconnect { task.cancel() }
                localLease.onPreempt { task.cancel() }
            }
        } catch let refusal as WarmRoutingRefusal {
            // SPEC-001-R016: no `warm` member serves the named model. Nothing
            // ran, so no receipt and no buyer error count.
            writePostDecryptAPIError(refusal.error)
        } catch let parseError as APIError {
            if localLease == nil {
                Task { [providerStatus] in
                    await providerStatus.recordError()
                }
            }
            if let request = parsedRequest, !request.stream {
                let writer = ResponseWriter(context: context, retryAfterSeconds: queueWaitRetryAfterSeconds, ehbpBox: ehbpBox)
                do {
                    // Parse-error path: the request failed to validate
                    // before any runtime snapshot was taken, so no
                    // request-start container was selected.
                    // §M.2.2 construction proof: every receipt commits
                    // to the hash that started generation — no
                    // generation started here, so emit JSON null
                    // (§M.2.3 semantics) for the receipt's
                    // `model_hash` field.
                    // Parse-error path: the request failed validation
                    // before any model selection. The receipt commits
                    // to `model_hash: null` semantically — no
                    // generation ran, no container served. §M.2.3
                    // null encoding is the right wire shape (NOT
                    // .ambiguous, which is reserved for SPEC-011
                    // R-3.4.1 regressions on requests that DID reach
                    // inference).
                    let receipt = try Self.errorReceiptHeaderResult(
                        providerID: providerID,
                        receiptBuilder: receiptBuilder,
                        request: request,
                        error: parseError,
                        timeline: RequestTimeline(admittedAt: requestAcceptedAt),
                        modelHashSource: .warmSwapDisabled,
                        runtimeSettlementEligible: modelRuntime.isSettlementReceiptEligible
                    )
                    switch receipt {
                    case .issued(let header, let ttftMs, let unixTs):
                        writer.writeAPIError(parseError, extraHeaders: [(Self.receiptHeaderName, header)]) { delivered in
                            if delivered {
                                ReceiptAudit.emitIssued(providerID: providerID, requestID: logRequestID, modelID: request.model, tokensOut: 0, ttftMs: ttftMs, unixTs: unixTs)
                            } else {
                                ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                            }
                        }
                    case .omitted(let reason):
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: reason)
                        writer.writeAPIError(parseError)
                    case .notReceiptEligible:
                        writer.writeAPIError(parseError)
                    }
                } catch {
                    ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .constructionFailed)
                    writer.writeAPIError(parseError)
                }
            } else {
                writePostDecryptAPIError(parseError)
            }
        } catch {
            if localLease == nil {
                Task { [providerStatus] in
                    await providerStatus.recordError()
                }
            }
            writePostDecryptAPIError(
                APIError(status: 400, message: "Invalid request", code: "invalid_request")
            )
        }
    }

    static func validateContentEncoding(_ values: [String]) throws {
        guard !values.isEmpty else { return }
        let normalized = values.joined(separator: ",")
            .filter { !Self.isASCIIContentEncodingWhitespace($0) }
            .lowercased()
        guard normalized == "identity" else {
            throw APIError(
                status: 415,
                message: "v0.1.0 accepts `Content-Encoding: identity` or no `Content-Encoding` header; compressed request bodies are deferred to v0.2 per §10.",
                code: "request_content_encoding_unsupported",
                param: "Content-Encoding"
            )
        }
    }

    static func validateJSONContentType(_ value: String?) throws {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError(
                status: 415,
                message: "v0.1.0 accepts only `Content-Type: application/json` request bodies.",
                code: "request_content_type_unsupported",
                param: "Content-Type"
            )
        }
        let mediaType = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard mediaType == "application/json" else {
            throw APIError(
                status: 415,
                message: "v0.1.0 accepts only `Content-Type: application/json` request bodies.",
                code: "request_content_type_unsupported",
                param: "Content-Type"
            )
        }
    }

    static func validateEHBPRequestContentType(_ value: String?) throws {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let mediaType = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard mediaType == "application/json" || mediaType == "application/octet-stream" else {
            throw APIError(
                status: 415,
                message: "Encrypted EHBP requests accept `application/json` or `application/octet-stream` content types.",
                code: "request_content_type_unsupported",
                param: "Content-Type"
            )
        }
    }

    static func validateEHBPExpectedModelHeader(_ expectedHeader: String?, plaintextJSON: Data) throws {
        guard let rawExpected = expectedHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawExpected.isEmpty else {
            return
        }
        guard let jsonObject = try? JSONSerialization.jsonObject(with: plaintextJSON) as? [String: Any],
              let bodyModel = (jsonObject["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bodyModel.isEmpty else {
            throw APIError(status: 400, message: "Missing model in decrypted EHBP payload", code: "ehbp_model_mismatch")
        }
        guard bodyModel.caseInsensitiveCompare(rawExpected) == .orderedSame else {
            throw APIError(status: 400, message: "Decrypted EHBP model does not match expected route model", code: "ehbp_model_mismatch")
        }
    }

    static func validateBrowserRequestHeaders(_ headers: HTTPHeaders) throws {
        for rawFetchSite in headers["Sec-Fetch-Site"] {
            let fetchSite = rawFetchSite.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if fetchSite == "cross-site" {
                throw APIError(
                    status: 403,
                    message: "Browser-originated cross-site requests are not accepted by the local inference endpoint.",
                    code: "browser_request_forbidden",
                    param: "Sec-Fetch-Site"
                )
            }
        }
        for rawOrigin in headers["Origin"] {
            let origin = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            if origin.isEmpty {
                throw APIError(
                    status: 403,
                    message: "Browser-originated requests must use a trusted local origin.",
                    code: "browser_request_forbidden",
                    param: "Origin"
                )
            }
            guard let url = URL(string: origin),
                  let host = url.host?.lowercased(),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  host == "127.0.0.1" || host == "localhost" || host == "::1" else {
                throw APIError(
                    status: 403,
                    message: "Browser-originated requests must use a trusted local origin.",
                    code: "browser_request_forbidden",
                    param: "Origin"
                )
            }
        }
    }

    private static func isASCIIContentEncodingWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r"
    }

    private func handleStreamingChatCompletions(
        request: ChatCompletionRequest,
        writer: ResponseWriter,
        disconnect: ClientDisconnectState,
        modelRuntime: any ModelRuntimeServing,
        servingLease: WarmServingLease?,
        warmSwapEnabled: Bool,
        receiptBuilder: ReceiptBuilder?,
        providerID: String?,
        requestID: String,
        settlementMetadata: SettlementReceiptMetadata?,
        localLease: LocalPreemptionLease?,
        externalTenant: EngineTenantSpec? = nil,
        origin: RequestOrigin,
        idlePrewarmer: IdlePrewarmer?
    ) {
        let created = Int(Date().timeIntervalSince1970)
        let id = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"

        let providerStatus = providerStatus
        let localUsageStore = localUsageStore
        let admissionArbiter = admissionArbiter
        let onExternalSlotsChanged = onExternalSlotsChanged
        let logRequestID = externalTenant.map { "ext:\($0.tenantID):\(requestID)" }
            ?? Self.logRequestID(requestID, localLease: localLease)
        let task = Task.detached { @Sendable [modelRuntime, servingLease, providerStatus, localUsageStore, admissionArbiter, onExternalSlotsChanged, externalTenant, request, writer, warmSwapEnabled, receiptBuilder, providerID, requestID, logRequestID, settlementMetadata, idlePrewarmer, disconnect, localLease, origin] in
            defer { servingLease?.release() }
            let warmMember = servingLease?.memberKey
            var startedAt = Date()
            var timeline = RequestTimeline(admittedAt: startedAt)
            var providerRequestStarted = false
            var externalProviderRequestStarted = false
            var sseStarted = false
            var arbiterLease: EngineAdmissionLease?
            var externalCompleted = false
            let externalTokenTracker = ExternalTokenChargeTracker()
            func releaseArbiterIfNeeded() async {
                if let lease = arbiterLease, let arbiter = admissionArbiter {
                    arbiterLease = nil
                    let usage = externalTokenTracker.snapshot()
                    await arbiter.release(
                        lease,
                        completed: externalCompleted,
                        promptTokens: usage.promptTokens,
                        completionTokens: usage.completionTokens
                    )
                    let extState = await arbiter.externalSlotsState
                    await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                    await onExternalSlotsChanged?(extState.occupied)
                }
                if externalProviderRequestStarted {
                    externalProviderRequestStarted = false
                    await providerStatus.finishExternalRequest()
                }
            }
            defer {
                let leaseToRelease = arbiterLease
                let arbiterToRelease = admissionArbiter
                let extStartedToFinish = externalProviderRequestStarted
                if leaseToRelease != nil || extStartedToFinish {
                    let done = externalCompleted
                    let usage = externalTokenTracker.snapshot()
                    Task {
                        if let leaseToRelease, let arbiterToRelease {
                            await arbiterToRelease.release(leaseToRelease, completed: done, promptTokens: usage.promptTokens, completionTokens: usage.completionTokens)
                            let extState = await arbiterToRelease.externalSlotsState
                            await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                            await onExternalSlotsChanged?(extState.occupied)
                        }
                        if extStartedToFinish {
                            await providerStatus.finishExternalRequest()
                        }
                    }
                }
            }
            // SPEC-038 AC-25 (`:621`): the before/after boundary is the first
            // buyer-visible token, not the SSE head.
            let emittedBuyerToken = StreamedFlag()
            do {
                let handle: RequestHandle
                if let externalTenant {
                    let extAdmission = await providerStatus.admitExternalRequest()
                    switch extAdmission {
                    case .admitted(let admittedAt):
                        startedAt = admittedAt
                        timeline = RequestTimeline(admittedAt: admittedAt)
                        externalProviderRequestStarted = true
                    case .pausedOrDraining:
                        writer.writeAPIError(APIError(status: 503, message: "Provider is draining or unavailable", type: "server_error", code: "provider_draining", retryable: true))
                        return
                    case .selfCheckHold:
                        writer.writeAPIError(APIError(status: 503, message: "Provider is temporarily running a self-check", type: "server_error", code: "self_check_hold", retryable: true))
                        return
                    }
                    if let admissionArbiter {
                        switch await admissionArbiter.admitExternal(
                            tenant: externalTenant,
                            preemptLocal: { Task { await providerStatus.preemptAdmittedLocalWork() } }
                        ) {
                        case .admitted(let lease):
                            arbiterLease = lease
                            let extState = await admissionArbiter.externalSlotsState
                            await providerStatus.setExternalSlotsOccupied(extState.occupied, generation: extState.generation)
                            await onExternalSlotsChanged?(extState.occupied)
                        case .rejected(let reason):
                            await releaseArbiterIfNeeded()
                            writer.writeAPIError(Self.externalRejectAPIError(reason))
                            return
                        }
                    }
                    handle = try await modelRuntime.acquireRequestHandle(request)
                } else if let localLease {
                    if let admissionArbiter {
                        guard let lease = await admissionArbiter.admitLocal() else {
                            writer.writeAPIError(
                                APIError(status: 503, message: "Engine slots full", type: "server_error", code: "capacity_busy")
                            )
                            return
                        }
                        arbiterLease = lease
                    }
                    // SPEC-001-R011: local admission and buyer preemption
                    // precede runtime registration, so queued local work holds
                    // nothing, and a new local request sees the actual swap state.
                    let admission = await providerStatus.beginLocalRequest(localLease, isCancelled: { disconnect.isDisconnected })
                    guard case .admitted(let admittedAt) = admission else {
                        await releaseArbiterIfNeeded()
                        Self.writeLocalAdmissionRefusal(admission, writer: writer, retryAfterSeconds: await providerStatus.selfCheckAdmissionHoldRetryAfterSeconds())
                        return
                    }
                    startedAt = admittedAt
                    timeline = RequestTimeline(admittedAt: admittedAt)
                    providerRequestStarted = true
                    try Task.checkCancellation()
                    handle = try await modelRuntime.acquireLocalRequestHandle(request)
                } else {
                    if let admissionArbiter {
                        guard let lease = await admissionArbiter.admitMalibu(
                            preemptLocal: { Task { await providerStatus.preemptAdmittedLocalWork() } }
                        ) else {
                            writer.writeAPIError(
                                APIError(status: 503, message: "Engine slots full", type: "server_error", code: "capacity_busy")
                            )
                            return
                        }
                        arbiterLease = lease
                    }
                    // Network buyers keep the pre-R011 order: the swap-snapshot
                    // handle first, then provider admission.
                    handle = try await modelRuntime.acquireRequestHandle(request)
                    let admission = await providerStatus.admitRequest(warmMember: warmMember)
                    guard case .admitted(let admittedAt) = admission else {
                        Task { await modelRuntime.unregisterInFlight(handle.registrationID) }
                        await releaseArbiterIfNeeded()
                        writer.writeAPIError(
                            Self.admissionRefusalError(admission),
                            retryAfterSecondsOverride: await providerStatus.selfCheckAdmissionHoldRetryAfterSeconds()
                        )
                        return
                    }
                    startedAt = admittedAt
                    timeline = RequestTimeline(admittedAt: admittedAt)
                    providerRequestStarted = true
                }
                defer {
                    Task { await modelRuntime.unregisterInFlight(handle.registrationID) }
                }
                await idlePrewarmer?.cancelInflightPrewarm()
                externalTokenTracker.recordPromptFloor(Self.conservativeExternalPromptTokenFloor(request))
                try await modelRuntime.preflight(request, with: handle)

                writer.startSSE(extraHeaders: Self.streamingTrailerHeadHeaders(settlementMetadata: settlementMetadata) + [
                    ("X-MacProvider-Provider-Unix-Ms", "\(Int64(Date().timeIntervalSince1970 * 1000))"),
                    ("X-Provider-Id", providerID ?? ""),
                ])
                sseStarted = true
                writer.writeSSEJSON(
                    Self.chatCompletionChunk(
                        id: id,
                        created: created,
                        model: request.model,
                        delta: ["role": "assistant", "content": ""],
                        finishReason: NSNull()
                    )
                )

                let toolCallOpenEmitted = StreamedFlag()
                let streamedToolArgs = StreamedToolCallArgs()
                // A buyer that disconnects mid-stream cancels generation
                // (the runtime stops; a loopback runtime cancels upstream).
                let requestTimeline = timeline
                // A quiet stream (a tool call being buffered, a long prefill)
                // still sends a comment every 10 s so clients do not time out.
                // SPEC-001-R011: a local reply waiting for a buyer also sends
                // an empty content delta, because clients end a stream that
                // carries no data events for minutes. The Messages and
                // Responses adapters drop that delta, not the comment.
                let keepalive = SSEKeepalive(emit: {
                    writer.writeRawSSE(SSEKeepalive.comment)
                    guard localLease?.isWaitingForBuyer == true else { return }
                    writer.writeSSEJSON(
                        Self.chatCompletionChunk(
                            id: id,
                            created: created,
                            model: request.model,
                            delta: ["content": ""],
                            finishReason: NSNull()
                        )
                    )
                }, isWaiting: { localLease?.isWaitingForBuyer == true })
                var completion = try await keepalive.during {
                  try await LocalPreemptionLease.$current.withValue(localLease) {
                  try await RequestTimeline.$current.withValue(requestTimeline) {
                    try await modelRuntime.stream(request, with: handle, shouldCancel: { disconnect.isDisconnected || localLease?.isPreempted == true }) { chunk in
                        // SPEC-001-R015: progress is a relay-only signal; the
                        // direct HTTP stream's bytes are unchanged.
                        if chunk.isProgress { return }
                        keepalive.noteOutput()
                        requestTimeline.noteEmitted(chunk)
                        emittedBuyerToken.set()
                        switch chunk {
                        case .content(let text):
                            externalTokenTracker.noteStreamedCharacters(text.count)
                            writer.writeSSEJSON(
                                Self.chatCompletionChunk(
                                    id: id,
                                    created: created,
                                    model: request.model,
                                    delta: ["content": text],
                                    finishReason: NSNull()
                                )
                            )
                        case .reasoning(let text):
                            externalTokenTracker.noteStreamedCharacters(text.count)
                            writer.writeSSEJSON(
                                Self.chatCompletionChunk(
                                    id: id,
                                    created: created,
                                    model: request.model,
                                    delta: ["reasoning_content": text],
                                    finishReason: NSNull()
                                )
                            )
                        case .toolCallDelta(let toolDelta):
                            externalTokenTracker.noteStreamedCharacters(
                                (toolDelta.functionName?.count ?? 0) + (toolDelta.arguments?.count ?? 0)
                            )
                            if toolCallOpenEmitted.setIfUnset() {
                                let unixMs = Int64(Date().timeIntervalSince1970 * 1000)
                                writer.writeRawSSE(": macprovider_tool_call_open unix_ms=\(unixMs)\n\n")
                            }
                            streamedToolArgs.note(toolDelta)
                            writer.writeSSEJSON(
                                Self.chatCompletionChunk(
                                    id: id,
                                    created: created,
                                    model: request.model,
                                    delta: ["tool_calls": [toolDelta.openAIDeltaDict()]],
                                    finishReason: NSNull()
                                )
                            )
                        case .progress:
                            break
                        }
                    }
                  }
                  }
                }
                completion.timeline = requestTimeline
                externalCompleted = true
                externalTokenTracker.recordExact(
                    promptTokens: completion.promptTokens,
                    completionTokens: completion.completionTokens
                )
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: completion, failed: false, localLease: localLease, warmMember: warmMember)
                }
                if externalTenant == nil {
                    Self.recordLocalUsage(into: localUsageStore, model: request.model, origin: origin, completion: completion)
                }
                // The buyer left after generation finished: the relay's
                // cancelled-after-completion case. The tokens were generated,
                // but nothing (usage, [DONE], receipt) can reach the buyer, so
                // no completion telemetry and no receipt.
                guard !disconnect.isDisconnected else {
                    if settlementMetadata != nil {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                    }
                    await releaseArbiterIfNeeded()
                    writer.close()
                    return
                }
                KVCacheTelemetry.emitRequestCompleted(
                    providerID: providerID,
                    requestID: logRequestID,
                    modelID: request.model,
                    stream: true,
                    completion: completion
                )

                // If tool calls landed in the final CompletionResult, emit any
                // concat-safe argument remainder (or the full call if nothing streamed).
                for delta in try streamedToolArgs.finalDeltas(for: completion.toolCalls) {
                    writer.writeSSEJSON(
                        Self.chatCompletionChunk(
                            id: id,
                            created: created,
                            model: request.model,
                            delta: ["tool_calls": delta],
                            finishReason: NSNull()
                        )
                    )
                }

                let terminalFinishReason = completion.finishReason.isEmpty
                    ? (completion.toolCalls?.isEmpty == false ? "tool_calls" : "stop")
                    : completion.finishReason
                writer.writeSSEJSON(
                    Self.chatCompletionChunk(
                        id: id,
                        created: created,
                        model: request.model,
                        delta: [:],
                        finishReason: terminalFinishReason,
                        stopSequence: writer.messagesAdapter != nil ? completion.stopSequence : nil
                    )
                )
                writer.writeSSEJSON(
                    [
                        "id": id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": request.model,
                        "choices": [],
                        "usage": Self.usage(completion),
                    ]
                )
                let terminalStateTSUnixMS = Int64(Date().timeIntervalSince1970 * 1000)
                let unixTsSeconds = Int64(Date().timeIntervalSince1970)
                var trailers: [(String, String)] = []
                var receiptDelivery: (@Sendable (Bool) -> Void)?
                if settlementMetadata != nil {
                    let modelHashSource = Self.resolveModelHashSource(
                        warmSwapEnabled: warmSwapEnabled,
                        snapshot: handle.snapshot,
                        settlementMetadata: settlementMetadata
                    )
                    let ttftMs = requestTimeline.receiptTTFTMilliseconds(.streamed)
                    let receipt = try Self.receiptHeaderResult(
                        providerID: providerID,
                        receiptBuilder: receiptBuilder,
                        request: request,
                        outputContent: completion.content,
                        outputToolCalls: completion.toolCalls,
                        finishReason: terminalFinishReason,
                        promptTokens: Int64(completion.promptTokens),
                        ttftMs: ttftMs,
                        tokensOut: Int64(completion.generatedCompletionTokens),
                        unixTsSeconds: unixTsSeconds,
                        modelHashSource: modelHashSource,
                        requestID: requestID,
                        settlementMetadata: settlementMetadata,
                        runtimeSettlementEligible: modelRuntime.isSettlementReceiptEligible,
                        settlementRuntimeSource: modelRuntime.settlementRuntimeSource,
                        settlementDisposition: completion.settlementDisposition,
                        terminalStateTSUnixMS: terminalStateTSUnixMS
                    )
                    await releaseArbiterIfNeeded()
                    switch receipt {
                    case .issued(let header):
                        trailers = Self.receiptExtraHeaders(header: header, settlementMetadata: settlementMetadata, terminalStateTSUnixMS: terminalStateTSUnixMS)
                        // Issued only once the terminal write (usage, [DONE],
                        // trailers) is confirmed, as the non-streaming path does.
                        let modelID = request.model
                        let tokensOut = Int64(completion.generatedCompletionTokens)
                        receiptDelivery = { delivered in
                            if delivered {
                                ReceiptAudit.emitIssued(providerID: providerID, requestID: logRequestID, modelID: modelID, tokensOut: tokensOut, ttftMs: ttftMs, unixTs: unixTsSeconds)
                            } else {
                                ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                            }
                        }
                    case .omitted(let reason):
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: reason)
                    }
                }
                await releaseArbiterIfNeeded()
                writer.writeSSEDone(trailers: trailers, completion: receiptDelivery)
            } catch where localLease?.isPreempted == true {
                // SPEC-001-R011: a network buyer needed the slot.
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: false, localLease: localLease, warmMember: warmMember)
                }
                let preempted = APIError.localPreempted(running: providerRequestStarted)
                await releaseArbiterIfNeeded()
                if disconnect.isDisconnected {
                    writer.close()
                } else if sseStarted {
                    Self.emitDirectSSEErrorTerminal(
                        writer: writer,
                        id: id,
                        created: created,
                        model: request.model,
                        finishReason: "error",
                        errorEnvelope: preempted.envelope,
                        usage: Self.streamErrorUsage(tracked: externalTokenTracker.snapshot(), billedUsage: nil)
                    )
                } else {
                    writer.writeAPIError(preempted)
                }
            } catch let error as APIError {
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
                }
                await releaseArbiterIfNeeded()
                if sseStarted {
                    // SPEC-038 `:614` "or equivalent": the SSE head is long
                    // committed when the scheduler rejects, so the bound
                    // cannot be a response header. It goes in the terminal
                    // error payload itself — see `sseErrorEnvelope` — and
                    // also rides the trailer channel for raw readers.
                    let errorFinishReason = ["response_byte_cap_exceeded", "stream_output_exceeded"].contains(error.code)
                        ? "length"
                        : "error"
                    Self.emitDirectSSEErrorTerminal(
                        writer: writer,
                        id: id,
                        created: created,
                        model: request.model,
                        finishReason: errorFinishReason,
                        skipOpenAITerminalChunks: error.code == "buyer_cancelled",
                        errorEnvelope: RouterHandler.sseErrorEnvelope(
                            error,
                            retryAfterSeconds: writer.retryAfterSeconds
                        ),
                        usage: Self.streamErrorUsage(tracked: externalTokenTracker.snapshot(), billedUsage: error.billedUsage),
                        trailers: RouterHandler.retryGuidanceHeaders(
                            code: error.code,
                            seconds: writer.retryAfterSeconds
                        )
                    )
                } else {
                    writer.writeAPIError(error)
                }
            } catch is CancellationError {
                // SPEC-038 AC-25 (`:620-621`) and #1690: a buyer cancel, as
                // on the relay's `cancelled` status, never a provider failure.
                // `stream` has already returned, so no further token can be
                // emitted. Non-settling either side of the first-token
                // boundary: no receipt is built and no trailer is written.
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: false, localLease: localLease, warmMember: warmMember)
                }
                await releaseArbiterIfNeeded()
                if disconnect.isDisconnected {
                    // Nothing can reach a closed connection. A receipt that
                    // was due is recorded as undeliverable.
                    if sseStarted, settlementMetadata != nil {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                    } else if !sseStarted {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .preTokenCancel)
                    }
                    writer.close()
                } else {
                    // Still connected: exactly one terminal outcome and
                    // nothing after it.
                    let cancelError = Self.buyerCancelledError(inferenceRan: emittedBuyerToken.get())
                    if sseStarted {
                        if settlementMetadata != nil {
                            ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .writeFailed)
                        }
                        writer.writeSSEJSON(cancelError.envelope)
                        writer.writeSSEDone()
                    } else {
                        ReceiptAudit.emitOmitted(providerID: providerID, requestID: logRequestID, reason: .preTokenCancel)
                        writer.writeAPIError(cancelError)
                    }
                }
            } catch is DrainCancelledError {
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
                }
                await releaseArbiterIfNeeded()
                if sseStarted {
                    Self.emitDirectSSEErrorTerminal(
                        writer: writer,
                        id: id,
                        created: created,
                        model: request.model,
                        finishReason: "error",
                        errorEnvelope: Self.swapDrainTimeoutEnvelope(),
                        usage: Self.streamErrorUsage(tracked: externalTokenTracker.snapshot(), billedUsage: nil)
                    )
                } else {
                    writer.writeJSON(status: .serviceUnavailable, body: Self.swapDrainTimeoutEnvelope())
                }
            } catch {
                if providerRequestStarted {
                    await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true, localLease: localLease, warmMember: warmMember)
                }
                Self.logUnexpectedInferenceError(error, path: "stream")
                let apiError = Self.unexpectedInferenceAPIError(
                    error: error,
                    sseStarted: sseStarted
                )
                await releaseArbiterIfNeeded()
                if sseStarted {
                    Self.emitDirectSSEErrorTerminal(
                        writer: writer,
                        id: id,
                        created: created,
                        model: request.model,
                        finishReason: "error",
                        errorEnvelope: apiError.envelope,
                        usage: Self.streamErrorUsage(tracked: externalTokenTracker.snapshot(), billedUsage: apiError.billedUsage)
                    )
                } else {
                    writer.writeAPIError(apiError)
                }
            }
            await releaseArbiterIfNeeded()
        }
        if let localLease {
            // Buyers keep the pre-R011 disconnect contract (`shouldCancel`).
            disconnect.onDisconnect { task.cancel() }
            localLease.onPreempt { task.cancel() }
        }
    }

    /// The terminal answer for a request that was not admitted.
    fileprivate static func writeLocalAdmissionRefusal(_ admission: LocalAdmission, writer: ResponseWriter, retryAfterSeconds: Int? = nil) {
        switch admission {
        case .cancelled:
            writer.close()
        case .preempted:
            writer.writeAPIError(.localPreempted(running: false))
        case .selfCheckAdmissionHold:
            writer.writeAPIError(
                admissionRefusalError(.selfCheckAdmissionHold),
                retryAfterSecondsOverride: retryAfterSeconds
            )
        case .admitted, .unavailable:
            writer.writeAPIError(APIError(
                status: 503,
                message: "Provider is paused or draining",
                type: "server_error",
                code: "provider_paused"
            ))
        }
    }

    /// R016: a coordinator dispatch names its member in
    /// `X-MacProvider-Served-Model` (absent: the primary); a loopback local
    /// request without it runs on the member named by the body `model`.
    static func warmServingLease(
        _ warmModels: any WarmModelRouting,
        servedModelHeader: String?,
        local: Bool,
        bodyModel: String,
        primaryNames: [String?]
    ) throws -> WarmServingLease {
        do {
            if local, servedModelHeader == nil {
                return try WarmModelRoute.leaseLocal(warmModels, bodyModel: bodyModel)
            }
            return try WarmModelRoute.lease(warmModels, servedModelID: servedModelHeader, primaryNames: primaryNames)
        } catch let error as APIError {
            throw WarmRoutingRefusal(error: error)
        }
    }

    static func modelIDForValidation(warmSwapEnabled: Bool, bootModelID: String?, runtimeSnapshot: RuntimeSnapshot) -> String? {
        warmSwapEnabled ? runtimeSnapshot.modelID : bootModelID
    }

    /// SPEC-038 `:614`: the queue-pressure codes that MUST carry bounded
    /// retry guidance. Exactly the two `APIError` marks `retryable: true`
    /// for; a retryable code with no bound is an invitation to hot-loop on a
    /// provider that is already saturated.
    static let queueWaitRetryGuidanceCodes: Set<String> = [
        "continuous_batching_stream_backpressure",
        "continuous_batching_queue_wait_timeout",
    ]

    /// The bound itself: the configured admission wait, rounded up to whole
    /// seconds. A request rejected under queue pressure cannot be served
    /// before the batch in front of it drains, and that wait is capped by the
    /// same timeout, so it is the honest hint. Clamped to at least one second
    /// (`Retry-After: 0` is guidance a client can ignore for free).
    static func queueWaitRetryAfterSeconds(_ milliseconds: Int?) -> Int {
        let defaultMS = Int(ContinuousBatchSchedulerConfiguration.defaultQueueWaitTimeoutNanoseconds / 1_000_000)
        // Mirrors `ModelRuntime.queueWaitTimeoutNanoseconds`: absent or
        // non-positive means the scheduler default, not "unbounded".
        let resolved = milliseconds.flatMap { $0 > 0 ? $0 : nil } ?? defaultMS
        return max(1, resolved / 1_000 + (resolved % 1_000 == 0 ? 0 : 1))
    }

    /// SPEC-038 `:614`: the bound as a *streaming* buyer can actually read
    /// it.
    ///
    /// On a stream the only header channel left after the head is a trailer,
    /// and a trailer does not reach the buyer: many SSE/EventSource clients
    /// never expose trailers at all, the coordinator reads provider trailers
    /// only for receipt and timestamp metadata, and the gateway strips
    /// upstream `Trailer` / `Retry-After` on the way out. A `retryable: true`
    /// with no readable bound is what makes a saturated provider hot-loop,
    /// so the bound is written into the terminal error payload every client
    /// already has to parse. Additive, and only on the two queue-pressure
    /// codes — every other error envelope is byte-identical to before.
    ///
    /// Provider side only. Relaying this through the coordinator and gateway
    /// needs Go changes in their forwarding gates and is out of scope here.
    static func sseErrorEnvelope(_ error: APIError, retryAfterSeconds: Int) -> [String: Any] {
        var envelope = error.envelope
        guard queueWaitRetryGuidanceCodes.contains(error.code),
              var body = envelope["error"] as? [String: Any] else {
            return envelope
        }
        body["retry_after"] = retryAfterSeconds
        envelope["error"] = body
        return envelope
    }

    private static func streamErrorUsage(
        tracked: (promptTokens: Int, completionTokens: Int),
        billedUsage: APIError.BilledUsage?
    ) -> [String: Any] {
        if let billedUsage {
            var usage: [String: Any] = [
                "prompt_tokens": billedUsage.promptTokens,
                "cached_prompt_tokens": billedUsage.cachedPromptTokens,
                "completion_tokens": billedUsage.completionTokens,
                "total_tokens": billedUsage.promptTokens + billedUsage.completionTokens,
            ]
            if billedUsage.reasoningTokens > 0 {
                usage["completion_tokens_details"] = ["reasoning_tokens": billedUsage.reasoningTokens]
            }
            return usage
        }
        let promptTokens = max(0, tracked.promptTokens)
        let completionTokens = max(0, tracked.completionTokens)
        return [
            "prompt_tokens": promptTokens,
            "cached_prompt_tokens": 0,
            "completion_tokens": completionTokens,
            "total_tokens": promptTokens + completionTokens,
        ]
    }

    private static func emitDirectSSEErrorTerminal(
        writer: ResponseWriter,
        id: String,
        created: Int,
        model: String,
        finishReason: String,
        skipOpenAITerminalChunks: Bool = false,
        errorEnvelope: Any,
        usage: [String: Any],
        trailers: [(String, String)] = []
    ) {
        if !skipOpenAITerminalChunks && writer.messagesAdapter == nil && writer.responsesAdapter == nil {
            writer.writeSSEJSON(
                chatCompletionChunk(
                    id: id,
                    created: created,
                    model: model,
                    delta: [:],
                    finishReason: finishReason
                )
            )
            writer.writeSSEJSON([
                "id": id,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model,
                "choices": [],
                "usage": usage,
            ])
        }
        writer.writeSSEJSON(errorEnvelope)
        writer.writeSSEDone(trailers: trailers)
    }

    /// `Retry-After` for a queue-pressure rejection, empty for anything else.
    static func retryGuidanceHeaders(code: String, seconds: Int) -> [(String, String)] {
        guard queueWaitRetryGuidanceCodes.contains(code) else { return [] }
        return [("Retry-After", "\(seconds)")]
    }

    /// SPEC-038 AC-25 (`:620-621`) terminal outcome for a direct-HTTP client
    /// disconnect. Reuses the `buyer_cancelled` / 499 code already understood
    /// by `errorReceiptHeaderResult`, which omits the receipt as
    /// `pre_token_cancel` rather than issuing one — the request never settles.
    static func buyerCancelledError(inferenceRan: Bool = false) -> APIError {
        APIError(
            status: 499,
            message: "Buyer closed the connection before the response completed",
            type: "server_error",
            code: "buyer_cancelled",
            inferenceRan: inferenceRan,
            settlementRan: false
        )
    }

    /// A refused admission. The SPEC-038 FR-CB10 self-check admission hold is
    /// queue pressure: the retryable pre-admission code with its `Retry-After`
    /// bound (no inference ran). A pause or drain keeps `provider_paused`.
    static func admissionRefusalError(_ admission: ProviderRequestAdmission) -> APIError {
        if admission == .selfCheckAdmissionHold, let error = ContinuousBatchSchedulerError.backpressure.asAPIError() {
            return error
        }
        return APIError(status: 503, message: "Provider is paused or draining", type: "server_error", code: "provider_paused")
    }

    static func swapDrainTimeoutEnvelope() -> [String: Any] {
        [
            "error": [
                "type": "service_unavailable",
                "code": "swap_drain_timeout",
            ]
        ]
    }

    /// The catch-all maps an unexpected error to a generic API error; this one
    /// stderr line keeps the cause. The error only, never request content.
    static func logUnexpectedInferenceError(_ error: Error, path: String) {
        let detail = String(describing: error).replacingOccurrences(of: "\n", with: " ")
        try? FileHandle.standardError.write(contentsOf: Data("event=inference_error path=\(path) error=\(detail)\n".utf8))
    }

    /// Maps unexpected non-APIError throws into a buyer-visible envelope.
    ///
    /// The specific #718 mislabel (tool-schema `NSNull` → swift-jinja throw) is
    /// fixed at the source: tool nulls now render as native Jinja nulls in
    /// `ModelRuntime.jsonAnyForTemplate`, so that failure no longer reaches this
    /// residual catch. Pre-existing behavior is preserved here deliberately: a
    /// pre-SSE failure keeps the long-standing `model_not_loaded` (503) envelope
    /// so the buyer still receives the SPEC-015 §M.5 (AC-31) null-usage error
    /// receipt — 0 tokens out, proof of no charge — while a post-SSE failure,
    /// where headers are already committed, surfaces as `internal_error` (500).
    ///
    /// NOTE: whether an unexpected internal defect *should* keep sharing the
    /// `model_not_loaded` code (an availability signal) with genuine
    /// unavailability is a live taxonomy question raised in audit; changing it
    /// alters AC-31 receipt economics and is intentionally left to a governed
    /// SPEC decision rather than folded into the #718 null-handling fix.
    static func unexpectedInferenceAPIError(
        error: Error,
        sseStarted: Bool = false
    ) -> APIError {
        if sseStarted {
            return APIError(
                status: 500,
                message: "Inference engine error",
                type: "server_error",
                code: "internal_error"
            )
        }
        return APIError(
            status: 503,
            message: "Model inference failed",
            type: "server_error",
            code: "model_not_loaded"
        )
    }

    static let receiptHeaderName = "X-MacProvider-Receipt"
    static let settlementMetadataHeaderName = "X-MacProvider-Settlement-Metadata"
    static let maxOutputTokensHeaderName = "X-MacProvider-Max-Output-Tokens"
    static let conversationCacheOnlyHeaderName = "X-MacProvider-Provider-Conversation-Cache-Only"

    /// Lab builds only: `X-MacProvider-Provider-Conversation-Cache-Only: 1`
    /// marks the direct-HTTP conversation key cache-only, as the relay does
    /// for the coordinator's SPEC-006-R012 auto-prefix key, so a lab probe
    /// reproduces the live cached-turn path. Release builds ignore the header.
    static func directHTTPConversationCacheOnly(_ headers: HTTPHeaders) -> Bool {
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        return headers.first(name: conversationCacheOnlyHeaderName)?
            .trimmingCharacters(in: .whitespaces) == "1"
        #else
        return false
        #endif
    }
    static let receiptTerminalStateTSHeaderName = "X-MacProvider-Receipt-Terminal-State-TS-Unix-MS"
    static let receiptPendingDeadlineHeaderName = "X-MacProvider-Receipt-Pending-Deadline-Seconds"
    static let lateReceiptSettlementHeaderName = "X-MacProvider-Late-Receipt-Settlement"
    static let maxReceiptHeaderBytes = 4096
    /// SPEC-001-R011 request origin. The coordinator sends `coordinator` on
    /// every HTTP-direct dispatch (probes included); Malibu.app's Chat
    /// transport sends `local-app`.
    static let requestOriginHeaderName = "X-MacProvider-Origin"
    static let coordinatorOriginValue = "coordinator"
    static let localAppOriginValue = "local-app"

    /// SPEC-001-R011: local is a positive classification. A request is local
    /// only from a loopback peer that carries exactly one `local-app` origin
    /// marker and nothing a coordinator dispatch carries (the coordinator
    /// marker or a settlement-metadata header, parsable or not). Every other
    /// request, including an unknown loopback client with no marker, is
    /// network: misclassifying a buyer as local would let local policy
    /// preempt or deprioritise paid work, while treating an unmarked local
    /// tool as a buyer only costs that tool its local accounting.
    /// DNS-rebinding protection (adapted from sybil-solutions/local-ai-app
    /// server/meter.js, MIT License): require exactly one loopback `Host`
    /// header (with optional strict numeric port) on local inference requests
    /// so a remote website rebinding its domain to 127.0.0.1 cannot reach the
    /// local API.
    static func validateLoopbackHostHeader(_ headers: HTTPHeaders, requireHostHeader: Bool = false) throws {
        let hostHeaders = headers["Host"]
        if hostHeaders.isEmpty {
            if requireHostHeader {
                throw APIError(
                    status: 403,
                    message: "DNS rebinding protection: local inference endpoint requires a single loopback Host header.",
                    code: "host_header_forbidden",
                    param: "Host"
                )
            }
            return
        }
        guard hostHeaders.count == 1 else {
            throw APIError(
                status: 403,
                message: "DNS rebinding protection: local inference endpoint requires a single loopback Host header.",
                code: "host_header_forbidden",
                param: "Host"
            )
        }
        let rawHost = hostHeaders[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawHost.isEmpty else {
            throw APIError(
                status: 403,
                message: "DNS rebinding protection: local inference endpoint requires a single loopback Host header.",
                code: "host_header_forbidden",
                param: "Host"
            )
        }
        let hostOnly: String
        let portPart: Substring?
        if rawHost.hasPrefix("[") {
            guard let closingBracket = rawHost.firstIndex(of: "]") else {
                throw APIError(
                    status: 403,
                    message: "DNS rebinding protection: local inference endpoint accepts only loopback Host headers.",
                    code: "host_header_forbidden",
                    param: "Host"
                )
            }
            hostOnly = String(rawHost[rawHost.index(after: rawHost.startIndex)..<closingBracket]).lowercased()
            let suffix = rawHost[rawHost.index(after: closingBracket)...]
            if suffix.isEmpty {
                portPart = nil
            } else if suffix.first == ":" {
                portPart = suffix.dropFirst()
            } else {
                throw APIError(
                    status: 403,
                    message: "DNS rebinding protection: local inference endpoint accepts only loopback Host headers.",
                    code: "host_header_forbidden",
                    param: "Host"
                )
            }
        } else if let colon = rawHost.firstIndex(of: ":") {
            hostOnly = String(rawHost[..<colon]).lowercased()
            portPart = rawHost[rawHost.index(after: colon)...]
        } else {
            hostOnly = rawHost.lowercased()
            portPart = nil
        }
        if let portPart {
            guard !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let portNum = Int(portPart),
                  (1...65535).contains(portNum) else {
                throw APIError(
                    status: 403,
                    message: "DNS rebinding protection: local inference endpoint accepts only loopback Host headers.",
                    code: "host_header_forbidden",
                    param: "Host"
                )
            }
        }
        if hostOnly == "localhost" || hostOnly == "::1" || isLoopbackIPv4Host(hostOnly) {
            return
        }
        throw APIError(
            status: 403,
            message: "DNS rebinding protection: local inference endpoint accepts only loopback Host headers.",
            code: "host_header_forbidden",
            param: "Host"
        )
    }

    private static func isLoopbackIPv4Host(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { part in
            guard let octet = Int(part), (0...255).contains(octet), String(octet) == String(part) else {
                return false
            }
            return true
        }
    }

    static func extractBearerOrAPIKey(headers: HTTPHeaders) -> String? {
        for rawAuth in headers["Authorization"] {
            let trimmed = rawAuth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for rawKey in headers["x-api-key"] {
            let token = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                return token
            }
        }
        return nil
    }

    private func authenticatedExternalTenant(headers: HTTPHeaders, peerIsLoopback: Bool) -> EngineTenantSpec? {
        guard peerIsLoopback, let externalTenantStore else {
            return nil
        }
        var candidates: [String] = []
        for rawAuth in headers["Authorization"] {
            let trimmed = rawAuth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " {
                let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty {
                    candidates.append(token)
                }
            }
        }
        for rawKey in headers["x-api-key"] {
            let token = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                candidates.append(token)
            }
        }
        for candidate in candidates {
            if let tenant = externalTenantStore.authenticate(bearerToken: candidate) {
                return tenant
            }
        }
        return nil
    }

    private static func conservativeExternalPromptTokenFloor(_ request: ChatCompletionRequest) -> Int {
        var chars = 0
        for message in request.messages {
            chars += message.role.rawValue.count + (message.content?.count ?? 0)
        }
        return max(1, (chars + 3) / 4)
    }

    private static func externalRejectAPIError(_ reason: EngineExternalRejectReason) -> APIError {
        switch reason {
        case .unauthorized:
            return APIError(status: 401, message: "Invalid external tenant token.", code: "unauthorized")
        case .tenantDisabled:
            return APIError(status: 403, message: "External tenant is disabled.", code: reason.rawValue)
        case .slotLimitReached, .rateLimitRPM, .rateLimitTPM, .capacityBusy:
            return APIError(status: 429, message: "External tenant capacity or rate limit reached.", code: reason.rawValue, retryable: true)
        }
    }

    static func hasValidLocalAPIKey(headers: HTTPHeaders, expectedKey: String?) -> Bool {
        guard let expectedKey, !expectedKey.isEmpty else { return false }
        for rawAuth in headers["Authorization"] {
            let trimmed = rawAuth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " {
                let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                if LocalAPIKeyStore.constantTimeEqual(token, expectedKey) {
                    return true
                }
            }
        }
        for rawKey in headers["x-api-key"] {
            let token = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if LocalAPIKeyStore.constantTimeEqual(token, expectedKey) {
                return true
            }
        }
        return false
    }

    static func requestOrigin(
        headers: HTTPHeaders,
        settlementMetadata: SettlementReceiptMetadata?,
        peerIsLoopback: Bool,
        localAPIKey: String? = nil
    ) -> RequestOrigin {
        let markers = headers[requestOriginHeaderName].map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard peerIsLoopback,
              settlementMetadata == nil,
              headers[settlementMetadataHeaderName].isEmpty,
              !markers.contains(coordinatorOriginValue),
              markers == [localAppOriginValue] || hasValidLocalAPIKey(headers: headers, expectedKey: localAPIKey)
        else { return .network }
        return .local
    }

    /// SPEC-001-R011: a local request without `X-Request-ID` runs under the
    /// provider-generated audit id, so continuous batching (which refuses a
    /// request with no id) serves local callers. Network requests keep only
    /// the inbound id; their missing-id refusal is intentional.
    static func effectiveRequestID(inbound: String?, audit: String, origin: RequestOrigin) -> String? {
        inbound ?? (origin == .local ? audit : nil)
    }

    static func logRequestID(_ requestID: String, localLease: LocalPreemptionLease?) -> String {
        localLease == nil ? requestID : "local:" + requestID
    }

    static func isLoopbackPeer(_ address: SocketAddress?) -> Bool {
        guard let ip = address?.ipAddress else { return false }
        return ip == "127.0.0.1" || ip == "::1" || ip == "::ffff:127.0.0.1"
    }

    private static func settlementMetadata(from encoded: String?) -> SettlementReceiptMetadata? {
        guard let encoded, !encoded.isEmpty,
              let data = try? Data(base64URLUnpadded: encoded),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return SettlementReceiptMetadata(wire: object)
    }

    private static func maxOutputTokensLimit(from raw: String?) throws -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let limit = Int(trimmed), limit >= 0 else {
            throw APIError(
                status: 400,
                message: "X-MacProvider-Max-Output-Tokens must be a non-negative integer",
                code: "invalid_max_output_tokens"
            )
        }
        return limit
    }

    private static func receiptExtraHeaders(
        header: String,
        settlementMetadata: SettlementReceiptMetadata?,
        terminalStateTSUnixMS: Int64
    ) -> [(String, String)] {
        var headers = [(Self.receiptHeaderName, header)]
        if let settlementMetadata {
            headers.append((Self.receiptTerminalStateTSHeaderName, String(terminalStateTSUnixMS)))
            headers.append((Self.receiptPendingDeadlineHeaderName, String(settlementMetadata.pendingDeadlineSeconds)))
            headers.append((Self.lateReceiptSettlementHeaderName, "not_settled"))
        }
        return headers
    }

    /// SPEC-038 `:614`: trailer names declared on the SSE head.
    ///
    /// `Retry-After` is declared on *every* stream, settlement metadata or
    /// not: any stream can end in a queue-pressure error, the head is long
    /// committed by then, and a trailer that was never declared is one a
    /// conforming reader is free to drop. Declaring it does not oblige the
    /// response to send it.
    private static func streamingTrailerHeadHeaders(settlementMetadata: SettlementReceiptMetadata?) -> [(String, String)] {
        var names: [String] = []
        if settlementMetadata != nil {
            names.append(contentsOf: [
                Self.receiptHeaderName,
                Self.receiptTerminalStateTSHeaderName,
                Self.receiptPendingDeadlineHeaderName,
                Self.lateReceiptSettlementHeaderName,
            ])
        }
        names.append("Retry-After")
        return [("Trailer", names.joined(separator: ", "))]
    }

    enum ReceiptHeaderResult: Equatable {
        case issued(String)
        case omitted(ReceiptOmissionReason)
    }

    enum ErrorReceiptHeaderResult: Equatable {
        case issued(String, ttftMs: Int64, unixTs: Int64)
        case omitted(ReceiptOmissionReason)
        case notReceiptEligible
    }

    static func receiptHeader(
        providerID: String?,
        receiptBuilder: ReceiptBuilder?,
        request: ChatCompletionRequest,
        outputContent: String,
        outputToolCalls: [ToolCall]?,
        finishReason: String,
        promptTokens: Int64? = nil,
        ttftMs: Int64,
        tokensOut: Int64,
        unixTsSeconds: Int64,
        modelHashSource: ReceiptModelHashSource,
        runtimeSettlementEligible: Bool,
        settlementDisposition: ContinuousBatchSettlementDisposition
    ) throws -> String? {
        switch try receiptHeaderResult(
            providerID: providerID,
            receiptBuilder: receiptBuilder,
            request: request,
            outputContent: outputContent,
            outputToolCalls: outputToolCalls,
            finishReason: finishReason,
            promptTokens: promptTokens,
            ttftMs: ttftMs,
            tokensOut: tokensOut,
            unixTsSeconds: unixTsSeconds,
            modelHashSource: modelHashSource,
            requestID: nil,
            settlementMetadata: nil,
            runtimeSettlementEligible: runtimeSettlementEligible,
            settlementDisposition: settlementDisposition,
            terminalStateTSUnixMS: nil
        ) {
        case .issued(let header):
            return header
        case .omitted:
            return nil
        }
    }

    /// SPEC-015 §M.2 — map runtime provenance to the receipt's
    /// `model_hash` source. Legacy v0.3 receipts retain the
    /// warm-swap-disabled null-hash contract when no settlement
    /// metadata is present. v0.4 settlement receipts are stricter:
    /// when settlement metadata exists, the atomically served
    /// RuntimeSnapshot hash is mandatory even if warm swap is disabled.
    /// §M.2.2 defence-in-depth: if warm-swap is ON but the snapshot
    /// didn't carry a hash (SPEC-011 R-3.4.1 in-flight tracking
    /// regression), the runtime cannot disambiguate which container
    /// served and the receipt-emission MUST refuse.
    static func resolveModelHashSource(
        warmSwapEnabled: Bool,
        snapshot: RuntimeSnapshot,
        settlementMetadata: SettlementReceiptMetadata? = nil
    ) -> ReceiptModelHashSource {
        resolveModelHashSource(
            warmSwapEnabled: warmSwapEnabled,
            modelHash: snapshot.modelHash,
            settlementMetadata: settlementMetadata
        )
    }

    /// The same resolution from the served snapshot's model hash alone, for
    /// a turn that ended in an error carrying it (SPEC-018 §3.1.1).
    static func resolveModelHashSource(
        warmSwapEnabled: Bool,
        modelHash: String?,
        settlementMetadata: SettlementReceiptMetadata? = nil
    ) -> ReceiptModelHashSource {
        if settlementMetadata != nil {
            guard let hash = modelHash else {
                // The v0.4 settlement branch requires `.captured`;
                // returning non-captured provenance makes receipt
                // construction fail closed as `construction_failed`.
                return .warmSwapDisabled
            }
            return .captured(hash)
        }
        if warmSwapEnabled {
            if let hash = modelHash {
                return .captured(hash)
            }
            // Warm-swap is on; SPEC-011 R-3.4.1 should have produced
            // a hash at request-start capture time. Absence is a
            // regression — §M.2.2 defence-in-depth refusal.
            return .ambiguous
        }
        // Warm-swap is off; SPEC-011 R-3.3.0 suppresses hash
        // reporting. §M.2.3 null-hash semantics apply.
        return .warmSwapDisabled
    }

    static func receiptHeaderResult(
        providerID: String?,
        receiptBuilder: ReceiptBuilder?,
        request: ChatCompletionRequest,
        outputContent: String,
        outputToolCalls: [ToolCall]?,
        finishReason: String,
        promptTokens: Int64? = nil,
        ttftMs: Int64,
        tokensOut: Int64,
        unixTsSeconds: Int64,
        modelHashSource: ReceiptModelHashSource,
        requestID: String? = nil,
        settlementMetadata: SettlementReceiptMetadata? = nil,
        runtimeSettlementEligible: Bool,
        settlementRuntimeSource: String? = nil,
        settlementDisposition: ContinuousBatchSettlementDisposition,
        terminalState: String = "normal_done",
        terminalStateTSUnixMS: Int64? = nil
    ) throws -> ReceiptHeaderResult {
        guard let providerID, !providerID.isEmpty else {
            return .omitted(.noKeypair)
        }
        guard let receiptBuilder else {
            return .omitted(.preV16Binary)
        }
        // #1695: eligibility is explicit. A runtime that is not settlement
        // eligible (loopback, fixture) never signs, whatever its completions
        // say, unless this request's v0.4 settlement metadata carries a
        // matching SPEC-015 §N.12 pool_runtime_authorization (#1690 M5).
        // Error receipts pass no runtime source, so they never qualify.
        let poolAuthorized = !runtimeSettlementEligible && SettlementReceiptEligibility.poolAuthorizes(
            runtimeSource: settlementRuntimeSource,
            settlementMetadata: settlementMetadata,
            providerID: providerID
        )
        guard runtimeSettlementEligible || poolAuthorized else {
            return .omitted(.runtimeNotSettlementEligible)
        }
        guard settlementDisposition != .usageUnattested else {
            return .omitted(.runtimeNotSettlementEligible)
        }
        // A pool-authorized loopback completion carries the runtime-level
        // `.notEligible` marker (#1695); only a replay waiter stays excluded.
        let dispositionSettles = poolAuthorized
            ? settlementDisposition != .nonSettlingReplay
            : settlementDisposition == .eligibleOwner
        guard dispositionSettles else {
            return .omitted(.nonSettlingReplay)
        }
        // SPEC-015 §M.2.2 — fail-closed refusal BEFORE construction.
        // The .ambiguous provenance can only arise from a SPEC-011
        // R-3.4.1 in-flight-tracking regression; v0.3 normatively
        // refuses to sign a receipt that cannot identify which
        // container served. Audit row + no header. The HTTP 200
        // response itself still goes out (the buyer got their
        // tokens; the §M.2.2 normal construction proof allows the
        // un-receipted 200 case).
        let resolvedModelHash: String?
        switch modelHashSource {
        case .captured(let hash):
            resolvedModelHash = hash
        case .warmSwapDisabled:
            resolvedModelHash = nil
        case .ambiguous:
            return .omitted(.modelSwapViolation)
        }
        do {
            if let settlementMetadata {
                guard let requestID, settlementMetadata.requestID == requestID,
                      settlementMetadata.providerID == providerID,
                      settlementMetadata.servedModelID == request.model,
                      case .captured(let modelHash) = modelHashSource else {
                    return .omitted(.constructionFailed)
                }
                if poolAuthorized {
                    PoolLoopbackUsageGuard.schedule(
                        settlementMetadata: settlementMetadata,
                        providerID: providerID,
                        completionText: outputContent,
                        reportedCompletionTokens: tokensOut
                    )
                }
                let issuedAt = Int64(Date().timeIntervalSince1970 * 1000)
                let header = try receiptBuilder.buildSettlement(
                    providerId: providerID,
                    input: SettlementReceiptInput(
                        metadata: settlementMetadata,
                        modelHash: modelHash,
                        content: outputContent,
                        toolCalls: outputToolCalls,
                        finishReason: finishReason,
                        promptTokens: promptTokens ?? 0,
                        completionTokens: tokensOut,
                        terminalState: terminalState,
                        terminalStateUnixMS: terminalStateTSUnixMS ?? issuedAt,
                        issuedAtUnixMS: issuedAt
                    )
                )
                guard header.utf8.count <= maxReceiptHeaderBytes else {
                    throw ReceiptEmissionError.headerTooLarge(byteCount: header.utf8.count)
                }
                return .issued(header)
            }
            let header = try receiptBuilder.build(
                providerId: providerID,
                input: ReceiptInput(
                    modelId: request.model,
                    request: request,
                    outputContent: outputContent,
                    outputToolCalls: outputToolCalls,
                    finishReason: finishReason,
                    ttftMs: ttftMs,
                    tokensOut: tokensOut,
                    unixTsSeconds: unixTsSeconds,
                    modelHash: resolvedModelHash
                )
            )
            guard header.utf8.count <= maxReceiptHeaderBytes else {
                throw ReceiptEmissionError.headerTooLarge(byteCount: header.utf8.count)
            }
            return .issued(header)
        } catch ReceiptBuilder.Error.missingCurrentReceiptKey {
            return .omitted(.noKeypair)
        }
    }

    static func errorReceiptHeader(
        providerID: String?,
        receiptBuilder: ReceiptBuilder?,
        request: ChatCompletionRequest,
        error: APIError,
        timeline: RequestTimeline,
        modelHashSource: ReceiptModelHashSource,
        runtimeSettlementEligible: Bool
    ) throws -> String? {
        switch try errorReceiptHeaderResult(providerID: providerID, receiptBuilder: receiptBuilder, request: request, error: error, timeline: timeline, modelHashSource: modelHashSource, runtimeSettlementEligible: runtimeSettlementEligible) {
        case .issued(let header, _, _):
            return header
        case .omitted, .notReceiptEligible:
            return nil
        }
    }

    static func errorReceiptHeaderResult(
        providerID: String?,
        receiptBuilder: ReceiptBuilder?,
        request: ChatCompletionRequest,
        error: APIError,
        timeline: RequestTimeline,
        modelHashSource: ReceiptModelHashSource,
        runtimeSettlementEligible: Bool
    ) throws -> ErrorReceiptHeaderResult {
        // SPEC-015 §7.6: the null-usage errors a reached provider signs a
        // zero-token receipt for (`error_model_not_loaded`,
        // `error_context_exceeded`).
        guard error.code == "model_not_loaded" || error.code == "context_length_exceeded" else {
            if error.code == "swap_drain_timeout" {
                return .omitted(.modelSwapViolation)
            }
            if error.code == "buyer_cancelled" {
                return .omitted(.preTokenCancel)
            }
            return .notReceiptEligible
        }
        // SPEC-015 §7.6: request accepted to the error emitted.
        let ttftMs = timeline.receiptTTFTMilliseconds(.nullUsageError)
        let unixTs = Int64(Date().timeIntervalSince1970)
        // SPEC-015 §M.2 / §7.6 — error receipts inherit the same
        // request-start `modelHashSource` a successful receipt would
        // carry. The error did not change the loaded weights; the
        // buyer is still entitled to know which weights the provider
        // had warm at the moment the error fired. An `.ambiguous`
        // source still refuses here (§M.2.2 defence-in-depth).
        switch try receiptHeaderResult(
            providerID: providerID,
            receiptBuilder: receiptBuilder,
            request: request,
            outputContent: "",
            outputToolCalls: nil,
            finishReason: "error",
            ttftMs: ttftMs,
            tokensOut: 0,
            unixTsSeconds: unixTs,
            modelHashSource: modelHashSource,
            runtimeSettlementEligible: runtimeSettlementEligible,
            // Error receipts carry no completion; the owner request is the
            // only candidate, so the runtime flag above is the whole gate.
            settlementDisposition: .eligibleOwner
        ) {
        case .issued(let header):
            return .issued(header, ttftMs: ttftMs, unixTs: unixTs)
        case .omitted(let reason):
            return .omitted(reason)
        }
    }

    static func receiptConstructionError() -> APIError {
        APIError(
            status: 500,
            message: "Receipt construction failed",
            type: "server_error",
            code: "internal_error"
        )
    }

    private static func chatCompletionResponse(request: ChatCompletionRequest, completion: CompletionResult, includeStopSequence: Bool = false) -> [String: Any] {
        let created = Int(Date().timeIntervalSince1970)
        var choice: [String: Any] = [
            "index": 0, "message": Self.chatCompletionMessage(completion),
            "finish_reason": completion.finishReason,
        ]
        if includeStopSequence, let stopSequence = completion.stopSequence { choice["stop_sequence"] = stopSequence }
        return [
            "id": "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())",
            "object": "chat.completion",
            "created": created,
            "model": request.model,
            "choices": [choice],
            "usage": Self.usage(completion),
        ]
    }

    private static func healthResponse(_ snapshot: ProviderSnapshot) -> [String: Any] {
        [
            "status": snapshot.status.rawValue,
            "model": snapshot.modelID ?? NSNull(),
            "model_loaded": snapshot.modelLoaded,
            "uptime_s": snapshot.uptimeSeconds,
            "requests_total": snapshot.requestsTotal,
            "requests_today": snapshot.requestsToday,
            "input_tokens_today": snapshot.inputTokensToday,
            "output_tokens_today": snapshot.outputTokensToday,
            "input_tokens_all_time": snapshot.inputTokensAllTime,
            "output_tokens_all_time": snapshot.outputTokensAllTime,
            "requests_in_flight": snapshot.requestsInFlight,
            "requests_queued": snapshot.requestsQueued,
            "errors_total": snapshot.errorsTotal,
            "restart_count": snapshot.restartCount,
            "restart_count_7d": snapshot.restartCount7d ?? NSNull(),
            "memory_rss_mb": snapshot.memoryRSSMB,
            "capacity": [
                "ram_gb": snapshot.capacity.ramGB,
                "ram_tier": snapshot.capacity.ramTier,
                "max_context_tokens": snapshot.capacity.maxContextTokens,
                "max_concurrency": snapshot.capacity.maxConcurrency,
                "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
            ],
        ]
    }

    /// OpenAI assistant message. With tool calls, `content` carries any prose
    /// the model wrote before its first call, else null (SPEC-018 §3.1);
    /// `reasoning_content` is present when the reasoning split applied.
    static func chatCompletionMessage(_ completion: CompletionResult) -> [String: Any] {
        let toolCalls = completion.toolCalls?.isEmpty == false ? completion.toolCalls : nil
        var message: [String: Any] = [
            "role": "assistant",
            "content": toolCalls == nil || !completion.content.isEmpty ? completion.content : NSNull(),
        ]
        if let toolCalls {
            message["tool_calls"] = toolCalls.map(\.openAIObject)
        }
        if let reasoning = completion.reasoningContent {
            message["reasoning_content"] = reasoning
        }
        return message
    }

    private static func toolCallDeltaChunks(_ toolCalls: [ToolCall]) -> [[[String: Any]]] {
        var chunks: [[[String: Any]]] = []
        for (index, call) in toolCalls.enumerated() {
            chunks.append([call.openAIInitialDelta(index: index)])
            for fragment in splitArguments(call.arguments) {
                chunks.append([call.openAIArgumentsDelta(index: index, fragment: fragment)])
            }
        }
        return chunks
    }

    private static func splitArguments(_ arguments: String, chunkBytes: Int = 2048) -> [String] {
        guard !arguments.isEmpty else { return [] }
        var result: [String] = []
        var current = ""
        var currentBytes = 0
        for scalar in arguments.unicodeScalars {
            let scalarString = String(scalar)
            let scalarBytes = scalarString.utf8.count
            if currentBytes > 0, currentBytes + scalarBytes > chunkBytes {
                result.append(current)
                current = ""
                currentBytes = 0
            }
            current += scalarString
            currentBytes += scalarBytes
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    static func usage(_ completion: CompletionResult) -> [String: Any] {
        var usage: [String: Any] = [
            "prompt_tokens": completion.promptTokens,
            "cached_prompt_tokens": completion.cachedPromptTokens,
            "completion_tokens": completion.completionTokens,
            "total_tokens": completion.promptTokens + completion.completionTokens,
            "macprovider_model_hash_observed": completion.modelHashObserved ?? NSNull(),
            // Total tokens decoded across ALL channels (reasoning/analysis +
            // final), NOT just the visible final channel that `completion_tokens`
            // reports. For Harmony/reasoning models (gpt-oss-20b) the analysis
            // channel is suppressed from `completion_tokens`, so a gibberish
            // autotune probe can show `completion_tokens` ≈ 0 while real decode
            // work happened. This namespaced vendor extension (additive; does not
            // change `completion_tokens`/billing/OpenAI-compat) lets the autotune
            // throughput probe measure honest decode rate. Origin:
            // CompletionResult.generatedCompletionTokens (= generationTokenCount).
            "macprovider_generated_completion_tokens": completion.generatedCompletionTokens,
            // Provider-measured wall-time (ms) the autotune throughput probe
            // divides total decoded tokens by. Its window differs by serving
            // path (SPEC-001): serial streaming measures from the first decoded
            // token of ANY channel to the generate result; continuous batching,
            // native MTP and a shard group measure the whole runtime call,
            // prefill and queue included; serial non-streaming and the
            // speculative (draft model) stream record none (NSNull). Additive
            // vendor extension; does not affect billing or OpenAI-compat.
            "macprovider_generation_ms": completion.generationMilliseconds ?? NSNull(),
        ]
        // Request timing from the one request timeline, the same meaning on
        // every serving path (SPEC-001): admitted to left the queue, to the
        // first sampled token, to the first answer byte, and first sampled
        // token to last. NSNull when the instant was not reached.
        let timeline = completion.timeline?.snapshot()
        usage["macprovider_queue_ms"] = timeline?.queueMs ?? NSNull()
        usage["macprovider_first_token_ms"] = timeline?.firstTokenMs ?? NSNull()
        usage["macprovider_first_answer_ms"] = timeline?.firstAnswerMs ?? NSNull()
        usage["macprovider_decode_ms"] = timeline?.decodeMs ?? NSNull()
        // SPEC-018 §3.12 (v0.3.30): present only when the reasoning loop
        // guard closed the think block; the output position of its `</think>`.
        if let cut = completion.timeline?.reasoningLoopCutPosition {
            usage["macprovider_reasoning_loop_cut"] = cut
        }
        if completion.reasoningContent != nil {
            usage["completion_tokens_details"] = ["reasoning_tokens": completion.reasoningTokens]
        }
        // Usage the upstream did not report is never sent as billing token
        // counts; the display-only vendor extensions stay.
        if completion.settlementDisposition == .usageUnattested {
            for key in ["prompt_tokens", "cached_prompt_tokens", "completion_tokens", "total_tokens"] {
                usage.removeValue(forKey: key)
            }
        }
        return usage
    }

    /// Which coordinator hold, if any, local status may report (#1616).
    ///
    /// Taking `Readiness` rather than a `Bool?` is deliberate: it is what makes
    /// `handleStatus` unable to compile against `CoordinatorReadinessClient.fetch`,
    /// whose `Bool?` projection is exactly what used to discard the hold.
    ///
    /// Only an authoritative not-serving verdict has a live hold. A verdict
    /// held true through an indeterminate probe, and an indeterminate verdict,
    /// both report nothing rather than a stale reason.
    static func reportableBuyerServingHold(
        readiness: CoordinatorReadinessClient.Readiness,
        resolvedBuyerServing: Bool?
    ) -> CoordinatorReadinessClient.BuyerServingHold? {
        guard resolvedBuyerServing == false, case .notServing(let hold) = readiness else {
            return nil
        }
        return hold
    }

    static func statusResponse(
        _ snapshot: ProviderSnapshot,
        providerID: String?,
        coordinatorURL: String?,
        runtimeSnapshot: RuntimeSnapshot? = nil,
        kvDiskTierSnapshot: RuntimeKVDiskTierSnapshot? = nil,
        conversationCacheCounters: ConversationCacheCountersSnapshot = .init(),
        specDecodeTelemetryMatchesRuntime: Bool = true,
        specDecodeTelemetryRuntimeEligible: Bool = true,
        catalogStatus: ProviderCatalogStatusContext? = nil,
        coordinatorBuyerServing: Bool? = nil,
        coordinatorBuyerServingHold: CoordinatorReadinessClient.BuyerServingHold? = nil,
        credentialStatus: ProviderCredentialStatus = .unconfigured,
        admissionIdentityStatus: ProviderAdmissionIdentityStatusContext? = nil,
        lifecycleStateInspection: ProviderLifecycleStateInspection = .missing,
        lifecycleLeaseInspection: ProviderLifecycleLeaseInspection = .missing,
        compatibilitySetManifest: CompatibilitySetManifest? = nil,
        localImageStatus: [String: Any]? = nil,
        warmModels: [WarmModelMemberView]? = nil,
        engineRuntimeSnapshot: EngineRuntimeSnapshot? = nil
    ) -> [String: Any] {
        let observedAt = Date()
        let observationID = UUID().uuidString.lowercased()
        // SPEC-025 §5.2 (capability model_liveness_token_v1): read the last-published
        // model-thread progress values without blocking on the model thread.
        let modelLiveness = ModelLivenessTracker.shared.snapshot()
        let effectiveModelID = runtimeSnapshot?.modelID ?? snapshot.modelID
        let effectiveModelLoaded = runtimeSnapshot.map { $0.container != nil || ($0.state == .ready && $0.modelID != nil) } ?? snapshot.modelLoaded
        let capabilitiesList = engineRuntimeSnapshot == nil
            ? localStatusCapabilities
            : localStatusCapabilities + ["split_engine_v1"]
        var body: [String: Any] = [
            "local_image_generation": localImageStatus ?? [
                "state": "idle", "available": false, "progress": 0,
                "downloaded_bytes": 0, "total_bytes": 0,
                "physical_memory_bytes": ProcessInfo.processInfo.physicalMemory,
                "unavailable_reason": "Image generation requires the native MLX provider runtime.",
                "model_installed": false,
                "model_name": "stabilityai/sdxl-turbo",
                "model_size_bytes": 6_941_184_574
            ],
            "conversation_cache": conversationCacheCounters.jsonObject,
            "binary_version": CoordinatorClient.binaryVersion,
            "compatibility_set_id": jsonNullable(compatibilitySetManifest?.compatibilitySetID),
            "compatibility_set_sha256": jsonNullable(compatibilitySetManifest?.envelopeSHA256),
            // SPEC-048-R013 (0.1.51): what a decode-path admission entry binds.
            "build_identity": [
                "decode_path_digest": DecodePathIdentity.digest,
                "mlx_swift_lm_revision": KVBuildIdentity.mlxSwiftLMRevision,
                "mlx_swift_revision": KVBuildIdentity.mlxSwiftRevision,
            ],
            "local_status_contract": [
                "version": localStatusContractVersion,
                "minimum_reader_version": localStatusMinimumReaderVersion,
                "lifecycle_owner": "macprovider_cli",
                "capabilities": capabilitiesList,
            ],
            "observation": [
                "id": observationID,
                "observed_at": iso8601(observedAt),
                "valid_for_ms": statusObservationValidityMS,
            ],
            "service_instance": [
                "instance_id": serviceInstanceID,
                "pid": Int(getpid()),
                "boot_session": jsonNullable(serviceBootSession),
                "started_at": iso8601(serviceStartedAt),
                "role": "serve",
            ],
            // SPEC-025 §5.2: model-thread liveness (observability only; no
            // buyer-serving authority). token advances on model forward progress;
            // ages use a monotonic clock; token resets per service_instance.
            "model_liveness": [
                "token": NSNumber(value: modelLiveness.token),
                "token_age_ms": nullableNumber(modelLiveness.tokenAgeMs.map(Double.init)),
                "active_inference": modelLiveness.activeInference,
                "active_inference_age_ms": nullableNumber(modelLiveness.activeInferenceAgeMs.map(Double.init)),
                "last_advanced_at": jsonNullable(modelLiveness.lastAdvancedAt.map { iso8601($0) }),
            ],
            "lifecycle": lifecycleStateStatus(lifecycleStateInspection),
            "lifecycle_lease": lifecycleLeaseStatus(lifecycleLeaseInspection),
            "provider_id": jsonNullable(providerID),
            // coordinator_origin_v1 (#1689): the coordinator this serve joined,
            // as scheme://host[:port], so `provider verify` checks the public
            // feed of that coordinator rather than the invoking shell's.
            "coordinator_origin": jsonNullable(ProviderVerifier.coordinatorOrigin(coordinatorURL)),
            "status": snapshot.status.rawValue,
            "model": effectiveModelID ?? NSNull(),
            "model_loaded": effectiveModelLoaded,
            "verification_tier": CoordinatorClient.verificationTier(runtimeSource: snapshot.coordinatorRuntimeSource),
            "probed_capabilities": effectiveModelLoaded
                ? (CapabilityProbeEvaluator.evaluateLoadedRuntime(
                    wireModelID: effectiveModelID,
                    runtimeSource: snapshot.coordinatorRuntimeSource,
                    templateSupportsThinkingToggle: runtimeSnapshot?.templateSupportsThinkingToggle ?? false,
                    supportsTools: !CoordinatorClient.toolSelectionCapabilities(
                        wireModelID: effectiveModelID ?? "",
                        runtimeWireModelID: effectiveModelID,
                        runtimeSource: snapshot.coordinatorRuntimeSource
                    ).isEmpty
                ).map { [$0.wireDictionary()] } ?? [])
                : [],
            "model_hash": jsonNullable(runtimeSnapshot?.modelHash ?? snapshot.modelHash),
            "model_hash_algorithm": jsonNullable(
                runtimeSnapshot?.modelHashAlgorithm ?? snapshot.modelHashAlgorithm
            ),
            "weights_manifest_sha256": jsonNullable(
                runtimeSnapshot?.weightsManifestSHA256 ?? snapshot.weightsManifestSHA256
            ),
            "weights_manifest_algorithm": (runtimeSnapshot?.weightsManifestSHA256
                ?? snapshot.weightsManifestSHA256) == nil
                ? NSNull()
                : ModelArtifactIdentity.safetensorsManifestV1,
            "uptime_s": snapshot.uptimeSeconds,
            "requests_total": snapshot.requestsTotal,
            "requests_today": snapshot.requestsToday,
            "input_tokens_today": snapshot.inputTokensToday,
            "output_tokens_today": snapshot.outputTokensToday,
            "input_tokens_all_time": snapshot.inputTokensAllTime,
            "output_tokens_all_time": snapshot.outputTokensAllTime,
            "requests_in_flight": snapshot.requestsInFlight,
            "requests_queued": snapshot.requestsQueued,
            "active_request_id_count": snapshot.activeRequestIDCount,
            "local_usage": snapshot.localUsage.statusJSON,
            "errors_total": snapshot.errorsTotal,
            "restart_count": snapshot.restartCount,
            "restart_count_7d": snapshot.restartCount7d ?? NSNull(),
            "memory_rss_mb": snapshot.memoryRSSMB,
            "memory_pressure": snapshot.memoryPressure.rawValue,
            "thermal_state": snapshot.thermalState,
            "thermally_throttled": snapshot.thermallyThrottled,
            "capacity": [
                "ram_gb": snapshot.capacity.ramGB,
                "ram_tier": snapshot.capacity.ramTier,
                "max_context_tokens": snapshot.capacity.maxContextTokens,
                "max_concurrency": snapshot.capacity.maxConcurrency,
                "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
                // capacity_provenance_v1 (#1689): local diagnostics only; the
                // coordinator wire still carries just the estimate above.
                "max_context_source": snapshot.capacity.maxContextSource.rawValue,
                "throughput_source": snapshot.capacity.throughputProbe == nil ? "none" : "startup_probe",
                "throughput_probe_max_tokens": snapshot.capacity.throughputProbe.map { $0.maxTokens as Any } ?? NSNull(),
                "throughput_probe_model": jsonNullable(snapshot.capacity.throughputProbe?.modelID),
            ],
            "continuous_batching": continuousBatchingStatusFields(
                runtimeSnapshot?.continuousBatching,
                admissionHold: snapshot.cbSelfCheckAdmissionHold,
                smallMRoute: engineRuntimeSnapshot?.smallMRoute.flatMap(SmallMRoute.init(rawValue:)) ?? SmallMRoute.processRoute,
                smallMRouteReason: engineRuntimeSnapshot?.smallMRouteReason ?? SmallMRoute.processReason,
                smallMRouteMixed: engineRuntimeSnapshot?.smallMRouteMixed ?? SmallMRoute.processMixed,
                smallMRouteRequests: engineRuntimeSnapshot?.smallMRouteRequests ?? SmallMRouteRequestCounter.shared.snapshot(),
                smallMRouteAdmissions: engineRuntimeSnapshot?.smallMRouteAdmissions ?? SmallMRouteRequestCounter.shared.admissionSnapshot()
            ),
            "native_mtp": (runtimeSnapshot?.nativeMTPStatus ?? NativeMTPStatusSink.disabled().snapshot()).statusObject(),
            // SPEC-048-R013: an admission waiting for this process to restart.
            "native_mtp_admission_pending": snapshot.nativeMTPAdmissionPending.map { $0.statusObject() as Any } ?? NSNull(),
            "kv_disk_tier": kvDiskTierStatus(kvDiskTierSnapshot),
            "recent_restarts": recentRestarts(lifecycleStateInspection),
            "coordinator": [
                "connected": snapshot.coordinatorConnected,
                "session": jsonNullable(snapshot.coordinatorAssignedID),
                "tier": jsonNullable(snapshot.coordinatorTier),
                "identity_admission_mode": jsonNullable(snapshot.coordinatorIdentityAdmissionMode),
                "token_scope": jsonNullable(snapshot.coordinatorTokenScope),
                "recommended_binary_version": jsonNullable(snapshot.recommendedBinaryVersion),
            ],
            "safety_telemetry": snapshot.safetyTelemetry(
                providerID: providerID,
                modelID: effectiveModelID,
                modelLoaded: effectiveModelLoaded,
                binaryVersion: CoordinatorClient.binaryVersion,
                compatibilitySetID: compatibilitySetManifest?.compatibilitySetID,
                modelHash: runtimeSnapshot?.modelHash ?? snapshot.modelHash,
                modelHashAlgorithm: runtimeSnapshot?.modelHashAlgorithm ?? snapshot.modelHashAlgorithm,
                weightsManifestSHA256: runtimeSnapshot?.weightsManifestSHA256 ?? snapshot.weightsManifestSHA256,
                observationID: observationID,
                observedAt: iso8601(observedAt),
                validForMS: statusObservationValidityMS
            ),
            "credential": [
                "source": credentialStatus.source.rawValue,
                "state": credentialStatus.state.rawValue,
                "token_configured": credentialStatus.source != .none,
                "bootstrap_mode": false,
                "restart_safe": credentialStatus.restartSafe,
                "migration_pending": credentialStatus.migrationPending,
                "recovery_action": credentialStatus.recoveryAction.rawValue,
            ],
            "admission_identity": [
                "owner": "macprovider_cli",
                "source": admissionIdentityStatus?.source ?? "none",
                "state": admissionIdentityStatus?.state ?? "unconfigured",
                "public_key_sha256": jsonNullable(admissionIdentityStatus?.publicKeySHA256),
                "pending_public_key_sha256": jsonNullable(admissionIdentityStatus?.pendingPublicKeySHA256),
                "previous_public_key_sha256": jsonNullable(admissionIdentityStatus?.previousPublicKeySHA256),
                "previous_valid_until": jsonNullable(admissionIdentityStatus?.previousValidUntil),
                "coordinator_generation": admissionIdentityStatus?.coordinatorGeneration.map { $0 as Any } ?? NSNull(),
                "coordinator_public_key_sha256": jsonNullable(admissionIdentityStatus?.coordinatorPublicKeySHA256),
                "coordinator_key_role": jsonNullable(admissionIdentityStatus?.coordinatorKeyRole),
                "transition_error": jsonNullable(admissionIdentityStatus?.transitionError),
                "recovery_action": admissionIdentityStatus?.recoveryAction ?? "none",
            ],
        ]
        body.merge(specDecodeTelemetryFields(
            snapshot,
            matchesRuntime: specDecodeTelemetryMatchesRuntime,
            runtimeEligible: specDecodeTelemetryRuntimeEligible
        )) { _, new in new }
        if let catalogStatus {
            let trustState = catalogStatus.trust?.state ?? (catalogStatus.donorMode ? "local_donor" : "catalog_update_required")
            let localReady = effectiveModelLoaded && (snapshot.status == .ready || snapshot.status == .busy)
            let networkState: String
            if catalogStatus.donorMode {
                networkState = "local_donor"
            } else if (trustState == "live_verified"
                || (trustState == "safe_offline_fallback" && snapshot.catalogCompatibilityConfirmed))
                && localReady {
                // Pool /v1/pool/check is the routing verdict. A WebSocket blip
                // (NSPOSIX 54/57/60) must not rewrite that into catalog
                // `live_verified`, which Malibu presents as "waiting for
                // network approval" — a first-join phrase, not reconnect.
                switch coordinatorBuyerServing {
                case .some(true):
                    networkState = "buyer_serving"
                case .some(false):
                    networkState = "not_buyer_serving"
                case .none:
                    networkState = "buyer_serving_unknown"
                }
            } else {
                networkState = trustState
            }
            body["network_state"] = networkState
            // #1616 finding: the coordinator's own reason for withholding buyer
            // routing, so `doctor`/`status` can answer "why am I not serving"
            // without an operator reading coordinator logs.
            //
            // Clamped to `networkState` rather than to the caller's verdict.
            // The coordinator's hold is only the reason once local state has
            // actually resolved to `not_buyer_serving`; donor mode, an
            // unverified catalog, or a not-yet-ready model each produce a
            // different `network_state` whose reason is local, not the
            // coordinator's. SPEC-001 requires null in those cases.
            body["buyer_serving_hold"] = jsonNullable(
                networkState == "not_buyer_serving" ? coordinatorBuyerServingHold?.rawValue : nil
            )
            body["buyer_serving_authority"] = coordinatorBuyerServing == nil ? "unknown" : "coordinator"
            body["catalog"] = [
                "state": trustState,
                "release_id": jsonNullable(catalogStatus.trust?.releaseID ?? catalogStatus.configuredReleaseID),
                "digest": jsonNullable(catalogStatus.trust?.digest ?? catalogStatus.configuredCatalogDigest),
                "signer_key_id": jsonNullable(catalogStatus.trust?.signerKeyID),
                "policy_version": jsonNullable(catalogStatus.trust?.policyVersion),
                "row_identity": jsonNullable(catalogStatus.trust?.rowIdentity),
                "source": jsonNullable(catalogStatus.trust?.source),
                "catalog_key": jsonNullable(catalogStatus.catalogKey),
                "model_id": jsonNullable(catalogStatus.catalogModelID),
                "model_revision": jsonNullable(catalogStatus.modelRevision),
                "artifact_sha256": jsonNullable(catalogStatus.artifactSHA256),
            ]
            let build1LaneA = catalogStatus.build1LaneAResolver?.resolve() ?? catalogStatus.build1LaneA
            if let build1LaneA {
                body["build1_lane_a"] = build1LaneAStatusEvidence(
                    build1LaneA,
                    effectiveModelID: effectiveModelID,
                    modelHash: runtimeSnapshot?.modelHash ?? snapshot.modelHash,
                    modelHashAlgorithm: runtimeSnapshot?.modelHashAlgorithm ?? snapshot.modelHashAlgorithm,
                    weightsManifestSHA256: runtimeSnapshot?.weightsManifestSHA256 ?? snapshot.weightsManifestSHA256,
                    weightsManifestAlgorithm: runtimeSnapshot?.weightsManifestAlgorithm ?? snapshot.weightsManifestAlgorithm,
                    configuredModelArtifactSHA256: catalogStatus.modelArtifactSHA256
                )
            }
        }
        // SPEC-001-R016: the warm set, primary first; the fields above keep
        // describing the primary.
        if let warmModels {
            var primaryFields: [String: Any] = [
                "max_context_tokens": snapshot.capacity.maxContextTokens,
                "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
                "model_hash": body["model_hash"] ?? NSNull(),
                "model_hash_algorithm": body["model_hash_algorithm"] ?? NSNull(),
                "weights_manifest_sha256": body["weights_manifest_sha256"] ?? NSNull(),
                "weights_manifest_algorithm": body["weights_manifest_algorithm"] ?? NSNull(),
            ]
            if let effectiveModelID { primaryFields["model_id"] = effectiveModelID }
            if runtimeSnapshot?.state == .loading || runtimeSnapshot?.state == .draining { primaryFields["loading"] = true }
            body["warm_models"] = WarmModelsWire.entries(
                primaryFields: primaryFields,
                primarySlotsTotal: snapshot.slotsTotal,
                primarySlotsFree: snapshot.slotsFree,
                primaryMemberKey: snapshot.primaryWarmMemberKey,
                views: warmModels
            )
        }
        if let engineRuntimeSnapshot {
            body["architecture_mode"] = "split_engine_v1"
            body["engine_runtime"] = engineRuntimeSnapshot.statusJSONObject()
        }
        return body
    }

    private static func kvDiskTierStatus(_ snapshot: RuntimeKVDiskTierSnapshot?) -> Any {
        guard let snapshot else { return NSNull() }
        return [
            "enabled": snapshot.enabled,
            "activated": snapshot.activated,
            "unsupported_reason": jsonNullable(snapshot.unsupportedReason),
            "bytes_used": snapshot.bytesUsed.map { $0 as Any } ?? NSNull(),
            "max_bytes": snapshot.maxBytes,
        ] as [String: Any]
    }

    private static func recentRestarts(_ inspection: ProviderLifecycleStateInspection) -> [[String: Any]] {
        guard case .valid(let record) = inspection,
              let restart = record.lastRestart else { return [] }
        return [[
            "at": restart.transitionAt,
            "reason": restart.reasonCode,
            "version": jsonNullable(restart.binaryVersion),
        ]]
    }

    static func continuousBatchingStatusFields(
        _ snapshot: RuntimeContinuousBatchingSnapshot?,
        admissionHold: ContinuousBatchingAdmissionHoldStatus? = nil,
        smallMRoute: SmallMRoute = SmallMRoute.processRoute,
        smallMRouteReason: String = SmallMRoute.processReason,
        smallMRouteMixed: Bool = SmallMRoute.processMixed,
        smallMRouteRequests: @autoclosure () -> [String: Int] = SmallMRouteRequestCounter.shared.snapshot(),
        smallMRouteAdmissions: @autoclosure () -> [String: Int] = SmallMRouteRequestCounter.shared.admissionSnapshot()
    ) -> [String: Any] {
        let scheduler = snapshot?.scheduler
        let policy = snapshot?.policy
        var fields: [String: Any] = [
            "mode": snapshot?.mode.rawValue ?? ContinuousBatchingMode.off.rawValue,
            // SPEC-038 FR-CB9: the MLX small-row route this process runs,
            // or `mixed` (v0.3.61).
            "small_m_route": smallMRouteMixed ? SmallMRoute.mixedMode : smallMRoute.rawValue,
            "small_m_route_reason": smallMRouteReason,
            "active": snapshot?.active ?? false,
            "unsupported_reason": jsonNullable(snapshot?.unsupportedReason),
            "paged_kv_decision": jsonNullable(snapshot?.pagedKVDecision),
            "cache_class": jsonNullable(snapshot?.cacheClass),
            "policy": [
                "authorization_source": policy?.authorizationSource ?? "none",
                "load_status": policy?.loadStatus ?? ContinuousBatchingPolicyLoadStatus.absentFallback.rawValue,
                "release_id": jsonNullable(policy?.releaseID),
                "policy_version": jsonNullable(policy?.policyVersion),
                "signer_key_id": jsonNullable(policy?.signerKeyID),
                "policy_sha256": jsonNullable(policy?.policySHA256),
                "expires_at": jsonNullable(policy?.expiresAt),
                "rollout_mode": policy?.rolloutMode ?? ContinuousBatchingMode.off.rawValue,
                "tuple_sha256": jsonNullable(policy?.tupleSHA256),
                "authorized": policy?.authorized ?? false,
                "cached_turns_authorized": policy?.cachedTurnsAuthorized ?? false,
                "emergency_off_override": policy?.emergencyOffOverride ?? false,
                "local_proof_result": policy?.localProofResult ?? "not_run",
                "decision_reason": policy?.decisionReason ?? "policy_absent",
            ],
            "self_check": snapshot?.selfCheck.map { $0.jsonObject as Any } ?? NSNull(),
            "self_check_admission_hold": (admissionHold ?? ContinuousBatchingAdmissionHoldStatus()).jsonObject,
            "scheduler": [
                "active_decode_rows": scheduler?.activeDecodeRows ?? 0,
                "waiting_count": scheduler?.waitingCount ?? 0,
                "max_observed_batch_depth": scheduler?.maxObservedBatchDepth ?? 0,
                "slots_total": scheduler?.slotsTotal ?? 0,
                "slots_free": scheduler?.slotsFree ?? 0,
                "shared_forward_calls": scheduler?.sharedForwardCalls ?? 0,
            ],
        ]
        // SPEC-038 FR-CB9 (v0.3.61): in-flight requests per route, `mixed`
        // only; v0.3.63: admissions per route reason since start.
        if smallMRouteMixed {
            fields["small_m_route_requests"] = smallMRouteRequests()
            fields["small_m_route_admissions"] = smallMRouteAdmissions()
        }
        return fields
    }

    private static func build1LaneAStatusEvidence(
        _ context: ProviderBuild1LaneAStatusContext,
        effectiveModelID: String?,
        modelHash: String?,
        modelHashAlgorithm: String?,
        weightsManifestSHA256: String?,
        weightsManifestAlgorithm: String?,
        configuredModelArtifactSHA256: String?
    ) -> [String: Any] {
        let binding = context.binding
        // The runtime model identity is part of the correlation decision: the
        // served model must be the approved Lane A catalog key or its artifact
        // alias, otherwise a matching hash on some other model id is not
        // evidence that the Lane A artifact is what status observed.
        let effectiveModelMatchesLaneA = effectiveModelID.map {
            $0.caseInsensitiveCompare(binding?.catalogKey ?? "") == .orderedSame
                || $0.caseInsensitiveCompare(binding?.displayModelID ?? "") == .orderedSame
        } ?? false
        let hashMatchesRecord = binding.map { $0.artifactSHA256 == modelHash }
        let hashMatchesConfig = configuredModelArtifactSHA256.map { $0 == modelHash }
        let weightsPresent = weightsManifestSHA256?.isEmpty == false
        let modelHashAlgorithmMatches = modelHashAlgorithm == ModelArtifactIdentity.snapshotManifestV1
        let weightsManifestAlgorithmMatches = weightsManifestAlgorithm == ModelArtifactIdentity.safetensorsManifestV1
        let state: String
        let reason: String
        if context.recordState != .recorded {
            state = context.recordState.rawValue
            reason = context.reason
        } else if !effectiveModelMatchesLaneA {
            state = "unbound"
            reason = "effective_model_mismatch"
        } else if hashMatchesRecord != true {
            state = "unbound"
            reason = "model_hash_mismatch"
        } else if !modelHashAlgorithmMatches {
            state = "unbound"
            reason = "model_hash_algorithm_mismatch"
        } else if !weightsPresent {
            state = "unbound"
            reason = "weights_manifest_unavailable"
        } else if !weightsManifestAlgorithmMatches {
            state = "unbound"
            reason = "weights_manifest_algorithm_mismatch"
        } else {
            state = ProviderBuild1LaneAStatusEvidence.correlatedState
            reason = "status_matches_private_record_path_observed"
        }
        return [
            "schema": ProviderBuild1LaneAStatusEvidence.schema,
            "state": state,
            "reason": reason,
            "record_state": context.recordState.rawValue,
            "catalog_key": jsonNullable(binding?.catalogKey),
            "effective_model": jsonNullable(effectiveModelID),
            "effective_model_matches_lane_a": effectiveModelMatchesLaneA,
            "model_hash": jsonNullable(modelHash),
            "model_hash_algorithm": jsonNullable(modelHashAlgorithm),
            "model_hash_matches_private_record": hashMatchesRecord.map { $0 as Any } ?? NSNull(),
            "model_hash_matches_config": hashMatchesConfig.map { $0 as Any } ?? NSNull(),
            "model_hash_algorithm_matches_private_record": modelHashAlgorithmMatches,
            "weights_manifest_sha256": jsonNullable(weightsManifestSHA256),
            "weights_manifest_algorithm": jsonNullable(weightsManifestAlgorithm),
            "weights_manifest_present": weightsPresent,
            "weights_manifest_algorithm_matches_expected": weightsManifestAlgorithmMatches,
            "runtime_custody": [
                "descriptor_pinned_runtime_custody": false,
                "observation_scope": "path_observed",
            ],
            "private_record": [
                "artifact_identity_digest": jsonNullable(binding?.artifactIdentityDigest),
                "receipt_sha256": jsonNullable(binding?.receiptSHA256),
                "root_identity_digest": jsonNullable(binding?.rootIdentityDigest),
                "inventory_generation": binding.map { $0.inventoryGeneration as Any } ?? NSNull(),
                "published_at": jsonNullable(binding?.publishedAt),
            ],
            "artifact": [
                "model_id": jsonNullable(binding?.displayModelID),
                "model_revision": jsonNullable(binding?.modelRevision),
                "artifact_id": jsonNullable(binding?.artifactID),
                "release_id": jsonNullable(binding?.releaseID),
                "artifact_sha256": jsonNullable(binding?.artifactSHA256),
                "estimated_bytes": binding.map { $0.estimatedBytes as Any } ?? NSNull(),
            ],
            "proof_boundary": [
                "local_preparation_only": true,
                "grants_admission": false,
                "grants_settlement": false,
                "production_activation": false,
                "rewards_or_payouts": false,
            ],
        ]
    }

    private static func lifecycleStateStatus(_ inspection: ProviderLifecycleStateInspection) -> [String: Any] {
        switch inspection {
        case .missing:
            return [
                "record_state": "missing",
                "transition_id": NSNull(),
                "previous_transition_id": NSNull(),
                "transition_at": NSNull(),
                "sequence": NSNull(),
                "state": ProviderLifecycleState.failed.rawValue,
                "reason_code": "lifecycle_state_missing",
                "authority": ProviderLifecycleStateRecord.authority,
                "writer": NSNull(),
                "provider_id": NSNull(),
                "model_id": NSNull(),
                "compatibility_set_id": NSNull(),
                "operation_id": NSNull(),
                "operator_paused": false,
                "last_restart": NSNull(),
                "last_rejection": NSNull(),
                "last_update": NSNull(),
                "last_watchdog": NSNull(),
            ]
        case .invalid(let reason):
            return [
                "record_state": "invalid",
                "transition_id": NSNull(),
                "previous_transition_id": NSNull(),
                "transition_at": NSNull(),
                "sequence": NSNull(),
                "state": ProviderLifecycleState.failed.rawValue,
                "reason_code": "lifecycle_state_invalid",
                "authority": ProviderLifecycleStateRecord.authority,
                "writer": NSNull(),
                "provider_id": NSNull(),
                "model_id": NSNull(),
                "compatibility_set_id": NSNull(),
                "operation_id": NSNull(),
                "operator_paused": false,
                "last_restart": NSNull(),
                "last_rejection": NSNull(),
                "last_update": NSNull(),
                "last_watchdog": NSNull(),
                "invalid_reason": reason,
            ]
        case .valid(let record):
            return [
                "record_state": "valid",
                "version": record.version,
                "sequence": record.sequence,
                "transition_id": record.transitionID,
                "previous_transition_id": jsonNullable(record.previousTransitionID),
                "transition_at": record.transitionAt,
                "state": record.state.rawValue,
                "reason_code": record.reasonCode,
                "authority": record.authority,
                "writer": record.writer.rawValue,
                "provider_id": jsonNullable(record.providerID),
                "model_id": jsonNullable(record.modelID),
                "compatibility_set_id": jsonNullable(record.compatibilitySetID),
                "operation_id": jsonNullable(record.operationID),
                "operator_paused": record.operatorPauseRequested,
                "last_restart": lifecycleSignificantEvent(record.lastRestart),
                "last_rejection": lifecycleSignificantEvent(record.lastRejection),
                "last_update": lifecycleSignificantEvent(record.lastUpdate),
                "last_watchdog": lifecycleSignificantEvent(record.lastWatchdog),
            ]
        }
    }

    private static func lifecycleSignificantEvent(
        _ event: ProviderLifecycleStateRecord.SignificantEvent?
    ) -> Any {
        guard let event else { return NSNull() }
        return [
            "sequence": event.sequence,
            "transition_id": event.transitionID,
            "transition_at": event.transitionAt,
            "state": event.state.rawValue,
            "reason_code": event.reasonCode,
            "writer": event.writer.rawValue,
            "binary_version": jsonNullable(event.binaryVersion),
            "compatibility_set_id": jsonNullable(event.compatibilitySetID),
            "operation_id": jsonNullable(event.operationID),
        ] as [String: Any]
    }

    private static func lifecycleLeaseStatus(_ inspection: ProviderLifecycleLeaseInspection) -> [String: Any] {
        switch inspection {
        case .missing:
            return [
                "state": "inactive",
                "kind": NSNull(),
                "operation_id": NSNull(),
                "owner_pid": NSNull(),
                "expires_wall_ms": NSNull(),
                "invalid_reason": NSNull(),
            ]
        case .valid(let record):
            return [
                "state": "active",
                "kind": record.kind.rawValue,
                "operation_id": record.operationID,
                "owner_pid": Int(record.owner.pid),
                "expires_wall_ms": record.expiresWallMilliseconds,
                "invalid_reason": NSNull(),
            ]
        case .invalidOrExpired(_, let reason):
            return [
                "state": "invalid",
                "kind": NSNull(),
                "operation_id": NSNull(),
                "owner_pid": NSNull(),
                "expires_wall_ms": NSNull(),
                "invalid_reason": lifecycleLeaseReasonCode(reason),
            ]
        }
    }

    private static func lifecycleLeaseReasonCode(_ reason: ProviderLifecycleLeaseInvalidReason) -> String {
        switch reason {
        case .malformedRecord: return "malformed_record"
        case .unsupportedVersion: return "unsupported_version"
        case .invalidField: return "invalid_field"
        case .durationOutOfRange: return "duration_out_of_range"
        case .wallClockBeforeIssue: return "wall_clock_before_issue"
        case .monotonicClockBeforeIssue: return "monotonic_clock_before_issue"
        case .wallExpired: return "wall_expired"
        case .monotonicExpired: return "monotonic_expired"
        case .bootSessionChanged: return "boot_session_changed"
        case .ownerProcessMissingOrReused: return "owner_process_missing_or_reused"
        case .unsafeStorage: return "unsafe_storage"
        case .storageFailure: return "storage_failure"
        }
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func bootSessionUUID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
              size > 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value.lowercased()
    }

    static func specDecodeTelemetryFields(
        _ snapshot: ProviderSnapshot,
        matchesRuntime: Bool = true,
        runtimeEligible: Bool = true
    ) -> [String: Any] {
        guard matchesRuntime, runtimeEligible else {
            return [
                "spec_decode_enabled": false,
                "spec_decode_draft_model_id": NSNull(),
                "spec_decode_num_draft_tokens": NSNull(),
                "spec_decode_drafted_tokens_since_last": 0,
                "spec_decode_accepted_tokens_since_last": 0,
                "spec_decode_acceptance_rate": NSNull(),
            ]
        }
        return [
            "spec_decode_enabled": snapshot.specDecodeEnabled,
            "spec_decode_draft_model_id": snapshot.specDecodeDraftModelID ?? NSNull(),
            "spec_decode_num_draft_tokens": snapshot.specDecodeNumDraftTokens ?? NSNull(),
            "spec_decode_drafted_tokens_since_last": snapshot.specDecodeDraftedTokensSinceLast,
            "spec_decode_accepted_tokens_since_last": snapshot.specDecodeAcceptedTokensSinceLast,
            "spec_decode_acceptance_rate": nullableNumber(snapshot.specDecodeAcceptanceRate),
        ]
    }

    private static func jsonNullable(_ value: String?) -> Any {
        value ?? NSNull()
    }

    private static func nullableNumber(_ value: Double?) -> Any {
        guard let value, value.isFinite else {
            return NSNull()
        }
        return value
    }

    private static func chatCompletionChunk(
        id: String,
        created: Int,
        model: String,
        delta: [String: Any],
        finishReason: Any,
        stopSequence: String? = nil
    ) -> [String: Any] {
        var choice: [String: Any] = ["index": 0, "delta": delta, "finish_reason": finishReason]
        if let stopSequence { choice["stop_sequence"] = stopSequence }
        return [
            "id": id,
            "object": "chat.completion.chunk",
            "created": created,
            "model": model,
            "choices": [choice],
        ]
    }

    private func writeError(context: ChannelHandlerContext, status: HTTPResponseStatus, message: String, code: String, extraHeaders: [(String, String)] = []) {
        writeAPIError(
            context: context,
            APIError(status: Int(status.code), message: message, code: code),
            extraHeaders: extraHeaders
        )
    }

    private func writeAPIError(context: ChannelHandlerContext, _ error: APIError, extraHeaders: [(String, String)] = []) {
        writeJSON(
            context: context,
            status: HTTPResponseStatus(statusCode: error.status),
            body: error.envelope,
            extraHeaders: extraHeaders
        )
    }

    private func writeJSON(context: ChannelHandlerContext, status: HTTPResponseStatus, body: Any, extraHeaders: [(String, String)] = []) {
        do {
            let encoded = try encodeJSONObject(body)
            let data = path(from: requestHead?.uri ?? "") == "/v1/messages" && status != .ok
                ? LocalAnthropicMessagesAdapter.translateError(encoded) : encoded
            var headers = HTTPHeaders()
            headers.add(name: "content-type", value: "application/json")
            headers.add(name: "content-length", value: "\(data.count)")
            headers.add(name: "connection", value: "close")
            for (name, value) in extraHeaders { headers.add(name: name, value: value) }

            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)

            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            context.close(promise: nil)
        } catch {
            context.close(promise: nil)
        }
    }

    private func writeEHBPKeyConfigProblem(context: ChannelHandlerContext) {
        let payload: [String: String] = [
            "type": EHBPProtocol.keyConfigProblemType,
            "title": "stale EHBP key configuration",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
            context.close(promise: nil)
            return
        }
        writeRawBytes(
            context: context,
            status: .unprocessableEntity,
            contentType: EHBPProtocol.problemJSONMediaType,
            data: data,
            extraHeaders: [("X-Content-Type-Options", "nosniff")]
        )
    }

    private func handleEHBPKeysConfig(context: ChannelHandlerContext) {
        let configBytes = ehbpIdentity.configBytes
        writeRawBytes(
            context: context,
            status: .ok,
            contentType: EHBPProtocol.keysMediaType,
            data: configBytes,
            extraHeaders: [
                ("X-Content-Type-Options", "nosniff"),
                ("Cache-Control", "public, max-age=60"),
                ("X-Malibu-EHBP-Key-ID", ehbpIdentity.keyFingerprint),
                ("X-Malibu-EHBP-Boundary", "provider"),
            ]
        )
    }

    private func handleEHBPKeysJSON(context: ChannelHandlerContext) {
        let configBytes = ehbpIdentity.configBytes
        writeJSON(
            context: context,
            status: .ok,
            body: [
                "key_id": ehbpIdentity.keyFingerprint,
                "config_hex": configBytes.ehbpHexString,
                "config_base64": configBytes.base64EncodedString(),
                "kem": "DHKEM(X25519, HKDF-SHA256)",
                "kdf": "HKDF-SHA256",
                "aead": "AES-256-GCM",
                "boundary": "provider",
            ],
            extraHeaders: [
                ("Cache-Control", "public, max-age=60"),
                ("X-Malibu-EHBP-Key-ID", ehbpIdentity.keyFingerprint),
                ("X-Malibu-EHBP-Boundary", "provider"),
            ]
        )
    }

    private func writeRawBytes(
        context: ChannelHandlerContext,
        status: HTTPResponseStatus,
        contentType: String,
        data: Data,
        extraHeaders: [(String, String)] = []
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: contentType)
        headers.add(name: "content-length", value: "\(data.count)")
        headers.add(name: "connection", value: "close")
        for (name, value) in extraHeaders {
            headers.add(name: name, value: value)
        }
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)

        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.close(promise: nil)
    }

    private func path(from uri: String) -> String {
        String(uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
    }
}

/// `HTTPServerPipelineHandler` withholds socket reads while a response is in
/// flight, so a buyer that closes its connection during generation is never
/// observed until a write fails, and a stream that writes nothing for a while
/// cannot see the disconnect at all. Every response here is `connection:
/// close`, so bytes arriving after a request's end can never be served. Placed
/// ahead of the HTTP decoder, this handler keeps reading the socket once the
/// request has ended and discards what arrives; the peer's EOF or reset then
/// closes the channel, and `RouterHandler.channelInactive` marks every
/// in-flight `ClientDisconnectState` (SPEC-038 AC-25): a buyer cancel, the
/// relay's `cancelled`, never a provider failure. It is a read pump only; the
/// disconnect signal itself is `ClientDisconnectState`. NIO on Darwin does not
/// deliver an early EOF without a read (`isEarlyEOFDeliveryWorkingOnThisOS`),
/// so without this pump a buyer that closes after the request's read burst is
/// not seen until a write fails, and never by a stream that writes nothing.
private final class PeerCloseMonitor: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private var context: ChannelHandlerContext?
    private var requestEnded = false

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    /// Event-loop only: called once the request's end has been decoded.
    func watchForPeerClose() {
        guard let context, !requestEnded else { return }
        requestEnded = true
        context.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !requestEnded else { return }
        context.fireChannelRead(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        if requestEnded {
            context.read()
        }
    }
}

private final class EHBPEncryptorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var encryptor: EHBPResponseEncryptor
    let responseNonceHex: String
    let keyID: String?

    init(context: EHBPServerResponseContext, keyID: String?) throws {
        let (nonceHex, enc) = try context.makeResponseEncryptor()
        self.responseNonceHex = nonceHex
        self.encryptor = enc
        self.keyID = keyID
    }

    var responseHeaders: [(String, String)] {
        var headers: [(String, String)] = [
            (EHBPProtocol.responseNonceHeader, responseNonceHex),
            ("X-Malibu-EHBP-Boundary", "provider"),
        ]
        if let keyID, !keyID.isEmpty {
            headers.append(("X-Malibu-EHBP-Key-ID", keyID))
        }
        return headers
    }

    func sealFull(_ data: Data) throws -> Data {
        try lock.withLock {
            var out = try encryptor.sealFrame(data)
            if let finalFrame = try encryptor.finish() {
                out.append(finalFrame)
            }
            return out
        }
    }

    func sealChunk(_ data: Data) throws -> Data {
        try lock.withLock {
            try encryptor.sealFrame(data)
        }
    }

    func finish() throws -> Data? {
        try lock.withLock {
            try encryptor.finish()
        }
    }
}

private struct ResponseWriter: @unchecked Sendable {
    let context: ChannelHandlerContext
    /// SPEC-038 `:614` bounded retry guidance, in seconds. Applied by
    /// `writeAPIError` to the queue-pressure codes only, so every direct-HTTP
    /// JSON error path carries the bound without each call site remembering.
    let retryAfterSeconds: Int
    // Mutable adapter state is confined to the channel event loop.
    let responsesAdapter: LocalResponsesAdapter?
    let messagesAdapter: LocalAnthropicMessagesAdapter?
    let ehbpBox: EHBPEncryptorBox?

    init(
        context: ChannelHandlerContext,
        retryAfterSeconds: Int = RouterHandler.queueWaitRetryAfterSeconds(nil),
        responsesAdapter: LocalResponsesAdapter? = nil,
        messagesAdapter: LocalAnthropicMessagesAdapter? = nil,
        ehbpBox: EHBPEncryptorBox? = nil
    ) {
        self.context = context
        self.retryAfterSeconds = retryAfterSeconds
        self.responsesAdapter = responsesAdapter
        self.messagesAdapter = messagesAdapter
        self.ehbpBox = ehbpBox
    }

    func writeJSON(
        status: HTTPResponseStatus,
        body: Any,
        extraHeaders: [(String, String)] = [],
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        do {
            let data = try encodeJSONObject(body)
            let ehbpBox = self.ehbpBox
            context.eventLoop.execute {
                do {
                    let output: Data
                    if let messagesAdapter {
                        output = try status == .ok ? messagesAdapter.translateResponse(data) : LocalAnthropicMessagesAdapter.translateError(data)
                    } else {
                        output = try status == .ok ? (responsesAdapter?.translateResponse(data) ?? data) : data
                    }
                    if let ehbpBox {
                        let sealed = try ehbpBox.sealFull(output)
                        writeRawJSON(
                            context: context,
                            status: status,
                            data: sealed,
                            extraHeaders: ehbpBox.responseHeaders + extraHeaders,
                            completion: completion
                        )
                    } else {
                        writeRawJSON(context: context, status: status, data: output, extraHeaders: extraHeaders, completion: completion)
                    }
                } catch {
                    let failure = APIError(status: 500, message: "Invalid inference response", type: "server_error", code: "internal_error")
                    if let encoded = try? encodeJSONObject(failure.envelope) {
                        let fallback = messagesAdapter == nil ? encoded : LocalAnthropicMessagesAdapter.translateError(encoded)
                        if let ehbpBox, let sealedFallback = try? ehbpBox.sealFull(fallback) {
                            writeRawJSON(context: context, status: .internalServerError, data: sealedFallback, extraHeaders: ehbpBox.responseHeaders)
                        } else {
                            writeRawJSON(context: context, status: .internalServerError, data: fallback)
                        }
                    } else {
                        context.close(promise: nil)
                    }
                    completion?(false)
                }
            }
        } catch {
            context.eventLoop.execute {
                context.close(promise: nil)
            }
            completion?(false)
        }
    }

    func writeAPIError(
        _ error: APIError,
        extraHeaders: [(String, String)] = [],
        retryAfterSecondsOverride: Int? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        writeJSON(
            status: HTTPResponseStatus(statusCode: error.status),
            body: error.envelope,
            extraHeaders: RouterHandler.retryGuidanceHeaders(
                code: error.code,
                seconds: retryAfterSecondsOverride ?? retryAfterSeconds
            ) + extraHeaders,
            completion: completion
        )
    }

    func startSSE(extraHeaders: [(String, String)] = []) {
        let ehbpBox = self.ehbpBox
        context.eventLoop.execute {
            let headHeaders = (ehbpBox?.responseHeaders ?? []) + extraHeaders
            writeRawSSEHead(context: context, extraHeaders: headHeaders)
            for frame in messagesAdapter?.startStream() ?? responsesAdapter?.startStream() ?? [] {
                writeRawSSEPayload(context: context, payload: frame, ehbpBox: ehbpBox)
            }
        }
    }

    func writeSSEJSON(_ body: Any) {
        do {
            let data = try encodeJSONObject(body)
            let payload = String(decoding: data, as: UTF8.self)
            writeSSEData(payload)
        } catch {
            writeSSEData(#"{"error":{"message":"Inference engine error","type":"server_error","code":"internal_error"}}"#)
        }
    }

    /// `completion` reports whether the terminal part (and so every earlier
    /// write on this ordered channel) reached the socket.
    func writeSSEDone(trailers: [(String, String)] = [], completion: (@Sendable (Bool) -> Void)? = nil) {
        writeSSEData("[DONE]")
        let ehbpBox = self.ehbpBox
        context.eventLoop.execute {
            for frame in messagesAdapter?.finishStream() ?? responsesAdapter?.finishStream() ?? [] {
                writeRawSSEPayload(context: context, payload: frame, ehbpBox: ehbpBox)
            }
            if let ehbpBox, let emptyFrame = try? ehbpBox.finish(), !emptyFrame.isEmpty {
                writeRawSSEBytes(context: context, data: emptyFrame)
            }
            var headers: HTTPHeaders?
            if !trailers.isEmpty {
                var trailerHeaders = HTTPHeaders()
                for (name, value) in trailers {
                    trailerHeaders.add(name: name, value: value)
                }
                headers = trailerHeaders
            }
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(headers))).whenComplete { result in
                if case .success = result {
                    completion?(true)
                } else {
                    completion?(false)
                }
                context.close(promise: nil)
            }
        }
    }

    func close() {
        context.eventLoop.execute {
            context.close(promise: nil)
        }
    }

    private func writeSSEData(_ payload: String) {
        let ehbpBox = self.ehbpBox
        context.eventLoop.execute {
            if let messagesAdapter {
                for frame in messagesAdapter.consumeStream("data: \(payload)\n\n") {
                    writeRawSSEPayload(context: context, payload: frame, ehbpBox: ehbpBox)
                }
            } else if let responsesAdapter {
                for frame in responsesAdapter.consumeStream("data: \(payload)\n\n") {
                    writeRawSSEPayload(context: context, payload: frame, ehbpBox: ehbpBox)
                }
            } else {
                writeRawSSEData(context: context, payload: payload, ehbpBox: ehbpBox)
            }
        }
    }

    func writeRawSSE(_ payload: String) {
        let ehbpBox = self.ehbpBox
        context.eventLoop.execute {
            writeRawSSEPayload(context: context, payload: payload, ehbpBox: ehbpBox)
        }
    }
}

private func writeRawJSON(
    context: ChannelHandlerContext,
    status: HTTPResponseStatus,
    data: Data,
    extraHeaders: [(String, String)] = [],
    completion: (@Sendable (Bool) -> Void)? = nil
) {
    let headers = makeJSONResponseHeaders(dataLength: data.count, extraHeaders: extraHeaders)
    let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
    context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)

    var buffer = context.channel.allocator.buffer(capacity: data.count)
    buffer.writeBytes(data)
    context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
    let endPromise = context.eventLoop.makePromise(of: Void.self)
    context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: endPromise)
    endPromise.futureResult.whenComplete { result in
        switch result {
        case .success:
            completion?(true)
        case .failure:
            completion?(false)
        }
        context.close(promise: nil)
    }
}

private func writeRawSSEHead(context: ChannelHandlerContext, extraHeaders: [(String, String)] = []) {
    let headers = makeSSEResponseHeaders(extraHeaders: extraHeaders)
    let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
    context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
}

private func writeRawSSEData(context: ChannelHandlerContext, payload: String, ehbpBox: EHBPEncryptorBox? = nil) {
    let line = "data: \(payload)\n\n"
    writeRawSSEPayload(context: context, payload: line, ehbpBox: ehbpBox)
}

private func writeRawSSEPayload(context: ChannelHandlerContext, payload: String, ehbpBox: EHBPEncryptorBox? = nil) {
    let raw = Data(payload.utf8)
    guard let ehbpBox else {
        writeRawSSEBytes(context: context, data: raw)
        return
    }
    // SPEC-054 §2: pad every encrypted SSE event to the 256-byte bucket, same as the WS relay path.
    guard let sealed = try? ehbpBox.sealChunk(EHBPWSResponseBox.padSSEBucket(raw)) else {
        context.close(promise: nil)
        return
    }
    if !sealed.isEmpty {
        writeRawSSEBytes(context: context, data: sealed)
    }
}

private func writeRawSSEBytes(context: ChannelHandlerContext, data: Data) {
    var buffer = context.channel.allocator.buffer(capacity: data.count)
    buffer.writeBytes(data)
    context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
}

private func encodeJSONObject(_ body: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
}

func makeJSONResponseHeaders(
    dataLength: Int,
    extraHeaders: [(String, String)] = []
) -> HTTPHeaders {
    var headers = HTTPHeaders()
    headers.add(name: "content-type", value: "application/json")
    headers.add(name: "content-length", value: "\(dataLength)")
    headers.add(name: "connection", value: "close")
    for (name, value) in extraHeaders {
        headers.add(name: name, value: value)
    }
    return headers
}

func makeSSEResponseHeaders(extraHeaders: [(String, String)] = []) -> HTTPHeaders {
    var headers = HTTPHeaders()
    headers.add(name: "content-type", value: "text/event-stream; charset=utf-8")
    headers.add(name: "cache-control", value: "no-cache")
    headers.add(name: "connection", value: "close")
    headers.add(name: "transfer-encoding", value: "chunked")
    for (name, value) in extraHeaders {
        headers.add(name: name, value: value)
    }
    return headers
}

private extension Optional where Wrapped == String {
    var httpHeaders: [(String, String)] {
        guard let self else { return [] }
        return [(RouterHandler.receiptHeaderName, self)]
    }
}

/// A request refused by warm-set routing before any runtime call.
struct WarmRoutingRefusal: Error {
    let error: APIError
}

enum ReceiptEmissionError: Error, Equatable {
    case headerTooLarge(byteCount: Int)
}

private final class ExternalTokenChargeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var promptTokens: Int = 0
    private var completionTokens: Int = 0
    private var exactRecorded = false

    func recordPromptFloor(_ count: Int) {
        lock.withLock {
            if !exactRecorded {
                promptTokens = max(promptTokens, max(0, count))
            }
        }
    }

    func noteStreamedCharacters(_ charCount: Int) {
        let delta = max(1, (max(0, charCount) + 3) / 4)
        lock.withLock {
            if !exactRecorded {
                completionTokens += delta
            }
        }
    }

    func recordExact(promptTokens: Int, completionTokens: Int) {
        lock.withLock {
            exactRecorded = true
            self.promptTokens = max(0, promptTokens)
            self.completionTokens = max(0, completionTokens)
        }
    }

    func snapshot() -> (promptTokens: Int, completionTokens: Int) {
        lock.withLock { (promptTokens, completionTokens) }
    }
}
