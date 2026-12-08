import ArgumentParser
import CryptoKit
import Darwin
import Dispatch
import Foundation
import MacProviderCore
import MalibuEngineProtocol

public struct MalibuEngineCLI: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "malibu-engine",
        abstract: "Long-lived MLX inference & KV residency engine for Malibu.",
        version: CoordinatorClient.binaryVersion,
        subcommands: [MalibuEngineServeCommand.self],
        defaultSubcommand: MalibuEngineServeCommand.self
    )

    public init() {}

    public static func runEngine() async {
        await main()
    }
}

struct MalibuEngineServeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Start the long-lived MLX engine server over authenticated local IPC and loopback HTTP."
    )

    @Option(help: "YAML config path. Overrides MACPROVIDER_CONFIG. Defaults to ~/.config/macprovider/config.yaml.")
    var config: String?

    @Option(help: "HuggingFace model identifier or local model path.")
    var model: String?

    @Option(name: .customLong("model-load-path"), help: "Local model snapshot path to load offline without rewriting the advertised model ID.")
    var modelLoadPath: String?

    @Option(name: .customLong("catalog-model-alias"), help: "Optional catalog model alias to expose alongside the resolved HuggingFace model ID.")
    var catalogModelAlias: String?

    @Option(name: .customLong("engine-socket"), help: "Unix domain socket path for controller IPC. Defaults to ~/Library/Application Support/macprovider/engine/engine.sock.")
    var engineSocket: String?

    @Option(name: .customLong("engine-port"), help: "Loopback HTTP port for direct local & Tier-1 tenant inference. Default 18080.")
    var enginePort: Int = EngineProtocolConstants.defaultEnginePort

    @Option(name: .customLong("external-tenants"), help: "Path to 0600 JSON file listing paid Tier-1 external marketplace tenants.")
    var externalTenants: String?

    @Option(name: .customLong("local-api-key-file"), help: "Path to the 0600 bearer key file for local direct HTTP inference.")
    var localAPIKeyFile: String?

    @Option(help: "Maximum concurrent batch slots (>0).")
    var maxBatch: Int?

    @Option(help: "Maximum context length override.")
    var maxContext: Int?

    @Option(help: "Optional KV quantization bits override.")
    var kvBits: Int?

    @Flag(name: .customLong("kv-disk-cache-enabled"), inversion: .prefixedNo, help: "Enable encrypted KV disk tier owned by malibu-engine.")
    var kvDiskCacheEnabled: Bool?

    @Option(name: .customLong("kv-disk-cache-dir"), help: "Engine-owned KV disk-tier directory.")
    var kvDiskCacheDir: String?

    @Option(help: "Continuous batching mode: off, auto, or on.")
    var continuousBatching: String?

    @Option(help: "Log level: trace, debug, info, notice, warning, error, critical.")
    var logLevel: String?

    @Flag(name: .customLong("decode-path-digest"), help: "Print the compiled decode-path digest and exit.")
    var decodePathDigest: Bool = false

    @Flag(name: .customLong("sandbox-profile-digest"), help: "Print the SHA-256 digest of the Tier 1 Confined ZDR macOS Seatbelt profile and exit.")
    var sandboxProfileDigest: Bool = false

    mutating func run() async throws {
        if decodePathDigest {
            print(DecodePathIdentity.digest)
            return
        }
        if sandboxProfileDigest {
            let policy = SandboxConfinementPolicy(
                modelDirectory: URL(fileURLWithPath: "/tmp/malibu-models"),
                socketDirectory: URL(fileURLWithPath: "/tmp/malibu-socket")
            )
            let profile = try SandboxConfinement.renderSeatbeltProfile(policy: policy)
            try SandboxConfinement.validateSeatbeltProfile(profile)
            print(SandboxConfinement.profileSHA256(profile))
            return
        }
        guard (1...65535).contains(enginePort) else {
            throw ValidationError("--engine-port must be between 1 and 65535")
        }

        let cliOverrides = CLIOverrides(
            port: enginePort,
            model: model,
            configPath: config,
            logLevel: logLevel,
            kvBits: kvBits,
            maxContext: maxContext,
            maxBatch: maxBatch,
            kvDiskCache: KVDiskCacheCLIOverrides(
                enabled: kvDiskCacheEnabled,
                directory: kvDiskCacheDir
            ),
            continuousBatching: continuousBatching,
            localOnly: true,
            localAPIKeyPath: localAPIKeyFile
        )

        var resolved = try ConfigLoader.load(cli: cliOverrides, resolveCredentials: false)
        let hadCoordinatorConfig = resolved.coordinatorURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hadPoolModelID = resolved.poolModelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hadReceiptsEnabled = resolved.enableReceipts
        let privacyConfigured = resolved.privacyClassBeta || resolved.relayBlindEnabled

        resolved.port = enginePort
        resolved.localOnly = true
        resolved.coordinatorURL = nil
        resolved.providerID = nil
        resolved.providerToken = nil
        resolved.enableReceipts = false
        resolved.relayBlindEnabled = false
        resolved.privacyClassBeta = false

        let cliLoadPathRaw = modelLoadPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cliLoadPath = (cliLoadPathRaw?.isEmpty == false) ? cliLoadPathRaw : nil
        let hadConfigArtifactPath = resolved.modelArtifactPath != nil
        if let cliLoadPath {
            resolved.modelArtifactPath = cliLoadPath
        }
        let hasCatalogBinding = !(resolved.modelCatalogKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let joiningCoordinator = hasCatalogBinding || resolved.donorMode || hadPoolModelID || hadCoordinatorConfig

        guard let modelID = resolved.model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !modelID.isEmpty else {
            throw ValidationError("No model configured. Pass --model <hf-repo-or-path> or set model in config.yaml.")
        }
        ServeCommand.applySpeculativeSafetyGate(
            &resolved,
            cacheWrapValidated: ModelRuntime.productionSpeculativeCacheWrapValidated
        )
        try ServeCommand.runSupportedModelsPreflight(&resolved)
        try ServeCommand.runDrainTimeoutPreflight(resolved)
        try ServeCommand.runServingKnobsPreflight(resolved)
        try ServeCommand.runSpecDecodeCapacityPreflight(&resolved)
        try ServeCommand.runContinuousBatchingPreflight(resolved)

        let socketURL: URL
        if let rawSocket = engineSocket?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSocket.isEmpty {
            let expanded = (rawSocket as NSString).expandingTildeInPath
            socketURL = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            socketURL = EngineProtocolConstants.defaultSocketURL().standardizedFileURL
        }

        let externalTenantsURL: URL
        if let rawTenants = externalTenants?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTenants.isEmpty {
            let expanded = (rawTenants as NSString).expandingTildeInPath
            externalTenantsURL = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            externalTenantsURL = EngineExternalTenantStore.defaultFileURL().standardizedFileURL
        }

        let externalTenantStore = try EngineExternalTenantStore.loadIfPresent(at: externalTenantsURL)
        let localAPIKey = try LocalAPIKeyStore.loadOrCreate(path: resolved.localAPIKeyPath)
        let fleetCacheAuthority = FleetConversationCacheAuthority()
        let staticInputs = AutotuneStaticInputs().bypassingLocalCache()
        let allowOfflineUnverifiedLoadPath = (cliLoadPath != nil)
            && !hadConfigArtifactPath
            && resolved.modelArtifactSHA256 == nil
            && !joiningCoordinator
            && !resolved.donorMode
        if allowOfflineUnverifiedLoadPath {
            resolved.modelArtifactPath = nil
        } else if let cliLoadPath {
            resolved.modelArtifactPath = cliLoadPath
        }
        let startupPreflight = try await ServeCommand.runModelArtifactPreflightOutcome(
            &resolved,
            joiningCoordinator: joiningCoordinator,
            isolateLifecycle: false,
            staticInputs: staticInputs
        )
        var targetResolver = CachedModelArtifactResolver()
        let launchPlan = try await ServeCommand.prepareLocalMLXLaunchPlan(
            resolved: &resolved,
            startupPreflight: startupPreflight,
            staticInputs: staticInputs,
            targetResolver: &targetResolver,
            noJoin: false
        )

        let effectiveCatalogAlias = catalogModelAlias ?? PoolModelServe.requestAlias(
            catalogModelID: resolved.modelCatalogModelID,
            poolModelID: resolved.poolModelID
        )
        let effectiveModelLoadPath = startupPreflight.runtimeBinding?.loadPath ?? cliLoadPath ?? resolved.modelArtifactPath
        let loadPath = effectiveModelLoadPath ?? modelID
        if let family = ModelRuntime.localModelFamily(loadPath),
           let mb = ModelRuntime.applyMLXCommandBufferBudget(modelFamily: family) {
            FileHandle.standardError.write(Data("malibu-engine mlx_max_mb_per_buffer=\(mb) family=\(family)\n".utf8))
        }
        let selfSigningMode = EnginePeerAuthenticator.currentSelfSigningMode()
        let enginePrivacyEligible: Bool = {
            guard case .developerID = selfSigningMode else {
                return false
            }
            let posture = SystemPrivacyPostureProbe().observe()
            return posture.failureReasons.isEmpty
                && posture.coreDumpsDisabled
                && posture.crashReportsSuppressed
                && posture.ptDenyAttachApplied
                && !posture.pTraced
                && posture.hardenedRuntime
                && posture.libraryValidation
                && !posture.getTaskAllow
                && !posture.csDebugged
                && posture.sipEnabled
                && posture.diagnosticEnvClear
                && posture.kvDiskTierDisabled
                && posture.runtimeSource == PrivacyClassConstants.runtimeSource
                && LoopbackServeSelection.select(resolved.model) == nil
                && PrivacyRuntimeHardening.isCodeCDHash(posture.codeCDHash)
                && PrivacyRuntimeHardening.isTeamID(posture.teamID)
                && posture.signingIdentifier == EnginePeerSigningIdentifiers.engine
                && posture.binaryVersion == CoordinatorClient.binaryVersion
                && PrivacyRuntimeHardening.privacyPathBypassesDiskSinks()
        }()
        ModelRuntime.logsStructuredFailurePreview = !privacyConfigured
            && !resolved.privacyClassBeta
            && !resolved.relayBlindEnabled
            && !enginePrivacyEligible
            && (resolved.logLevel == .debug || resolved.logLevel == .trace)

        let continuousBatchingPolicy = launchPlan.continuousBatchingPolicy
        let emergencyOffOverride = ProcessInfo.processInfo.environment["MACPROVIDER_CB_EMERGENCY_OFF"] == "1"
            || (resolved.continuousBatchingExplicitlyConfigured && resolved.continuousBatching == .off)
        let effectiveAcceptedTuples = continuousBatchingPolicy.selection.entries.map(\.tuple)
            + ((!joiningCoordinator && !hadReceiptsEnabled) ? resolved.continuousBatchingAcceptedTuples : [])

        let swapNativeMTPConfig = resolved
        let swapNativeMTPCatalogTrust = startupPreflight.catalogTrust
        let swapNativeMTPArtifactResolver = targetResolver
        let swapNativeMTPSupportedModels = resolved.supportedModels
        let swapAuthorities = launchPlan.targetAuthorities
        let swapCatalogKeys = launchPlan.memberCatalogKeys
        let swapNativeMTPAdmissionResolver: @Sendable (String) async -> NativeMTPSwapAdmission? = { target in
            await ServeCommand.switchTargetNativeMTPAdmission(
                modelID: target,
                authorities: swapAuthorities,
                catalogKeys: swapCatalogKeys,
                config: swapNativeMTPConfig,
                catalogTrust: swapNativeMTPCatalogTrust,
                late: { late in
                    await ServeCommand.lateSwitchTargetBinding(
                        target: late,
                        supportedModels: swapNativeMTPSupportedModels,
                        artifactResolver: swapNativeMTPArtifactResolver
                    )
                },
                resolve: { trust, key, path, sha256 in
                    let resolution = await ServeCommand.resolveNativeMTPAdmission(
                        config: swapNativeMTPConfig,
                        modelKey: key,
                        releaseID: trust.releaseID,
                        catalogDigest: trust.digest,
                        authorityPath: path,
                        authoritySHA256: sha256,
                        staticInputs: AutotuneStaticInputs().bypassingLocalCache(),
                        artifactResolver: swapNativeMTPArtifactResolver
                    )
                    guard case .admitted(let admission) = resolution else { return nil }
                    return admission
                }
            )
        }

        let verifiedDraftModelLoadPath = try ServeCommand.runDraftModelArtifactPreflight(
            resolved,
            joiningCoordinator: joiningCoordinator
        )

        let modelRuntime = try await ModelRuntime(
            modelID: modelID,
            modelLoadPath: effectiveModelLoadPath,
            draftModelID: resolved.draftModel,
            draftModelLoadPath: verifiedDraftModelLoadPath,
            numDraftTokens: resolved.numDraftTokens,
            speculativeCacheWrapValidated: ModelRuntime.productionSpeculativeCacheWrapValidated,
            mlxCacheLimitMB: resolved.mlxCacheLimitMB,
            maxContextTokensOverride: resolved.maxContextOverride,
            kvBitsOverride: resolved.kvBitsOverride,
            familyKVQuantDefault: true,
            pagedKVConfig: launchPlan.startupPagedKVConfig,
            prefillStepSize: resolved.prefillStepSize,
            prefillStepSizeExplicitlyConfigured: resolved.prefillStepSizeExplicitlyConfigured,
            maxBatch: ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride),
            continuousBatchingMode: resolved.continuousBatching,
            continuousBatchQueueLimit: resolved.continuousBatchQueueLimit,
            continuousBatchQueueWaitTimeoutMS: resolved.continuousBatchQueueWaitTimeoutMS,
            continuousBatchPrefillTokensPerIteration: resolved.continuousBatchPrefillTokensPerIteration,
            continuousBatchingCachedTurns: resolved.continuousBatchingCachedTurns,
            continuousBatchingAcceptanceCoverage: .defaultOn(
                revocations: continuousBatchingPolicy.selection.revocations,
                acceptedTuples: effectiveAcceptedTuples
            ),
            continuousBatchingPolicyLoadResult: continuousBatchingPolicy,
            continuousBatchingEmergencyOffOverride: emergencyOffOverride,
            continuousBatchingModeExplicitlyConfigured: resolved.continuousBatchingExplicitlyConfigured,
            nativeMTPMode: resolved.nativeMTPMode,
            nativeMTPAdmissionSidecarPath: startupPreflight.runtimeBinding?.nativeMTPAdmissionSidecarPath,
            nativeMTPAdmissionArtifactRoot: startupPreflight.runtimeBinding?.nativeMTPAdmissionArtifactRoot,
            nativeMTPResolvedArtifactAuthority: startupPreflight.runtimeBinding?.nativeMTPResolvedArtifactAuthority,
            nativeMTPSwapAdmissionResolver: swapNativeMTPAdmissionResolver,
            warmSwapEnabled: resolved.enableWarmSwap,
            swapDrainTimeoutSeconds: resolved.swapDrainTimeoutSeconds,
            catalogModelIDAlias: effectiveCatalogAlias,
            verifiedModelArtifactSHA256: resolved.modelArtifactSHA256,
            verifiedModelLoadSHA256: startupPreflight.runtimeBinding?.loadSHA256 ?? resolved.modelArtifactSHA256,
            verifiedModelCatalogRevision: resolved.modelCatalogRevision,
            targetAuthorities: launchPlan.targetAuthorities,
            authorizedSwitchModelIDs: launchPlan.authorizedSwitchModelIDs,
            switchMaxContextByTarget: launchPlan.switchMaxContextByTarget,
            switchMaxBatchByTarget: launchPlan.switchMaxBatchByTarget,
            switchContextProvenanceModelIDs: launchPlan.switchContextProvenanceModelIDs
        )
        try await ServeCommand.validatePostLoadContinuousBatchingPreflight(resolved, runtime: modelRuntime)
        let lateAuthorityResolver: @Sendable (String) async -> [String: ModelRuntimeTargetAuthority] = { target in
            await ServeCommand.lateSwitchTargetAuthorities(
                target: target,
                supportedModels: swapNativeMTPSupportedModels,
                artifactResolver: swapNativeMTPArtifactResolver
            )
        }
        await modelRuntime.setLateSwitchTargetResolver(lateAuthorityResolver)

        let cbProvisional = await ServeCommand.configureInitialCBSelfCheck(
            resolved: &resolved,
            modelRuntime: modelRuntime,
            plan: launchPlan
        )
        let servedSlots = ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)
        let reservedMalibuSlots = resolved.localReservedBuyerSlots ?? LocalPriorityPolicy.defaultReservedBuyerSlots
        let admissionArbiter = EngineAdmissionArbiter(
            totalSlots: servedSlots,
            reservedMalibuSlots: reservedMalibuSlots,
            tenantStore: externalTenantStore
        )

        let throughputEstimate = await modelRuntime.measureStartupThroughput(
            maxTokens: ModelRuntime.startupThroughputProbeMaxTokens
        )
        let startupProbe = StartupThroughputProbe(
            maxTokens: ModelRuntime.startupThroughputProbeMaxTokens,
            modelID: await modelRuntime.loadedModelID ?? modelID
        )

        let thermalGate = ThermalGate()
        await thermalGate.startObserving()

        let capacityDefaults = ProviderCapacity(
            maxContextOverride: resolved.maxContextOverride,
            maxConcurrencyOverride: servedSlots,
            maxContextSource: resolved.maxContextSource
        )
        let providerStatus = ProviderStatus(
            modelID: modelID,
            modelLoaded: await modelRuntime.isLoaded,
            capacity: capacityDefaults.withThroughputEstimate(throughputEstimate, probe: startupProbe),
            modelHash: await modelRuntime.loadedModelHash,
            modelHashAlgorithm: await modelRuntime.loadedModelHashAlgorithm,
            weightsManifestSHA256: await modelRuntime.loadedWeightsManifestSHA256,
            thermalGate: thermalGate,
            specDecodeDraftModelID: ModelRuntime.productionSpeculativeCacheWrapValidated ? resolved.draftModel : nil,
            specDecodeNumDraftTokens: ModelRuntime.productionSpeculativeCacheWrapValidated ? resolved.numDraftTokens : nil,
            providerID: "malibu-engine"
        )
        await providerStatus.setLocalPriorityPolicy(LocalPriorityPolicy(
            reservedBuyerSlots: reservedMalibuSlots,
            preemptionWindowMS: resolved.localPreemptionWindowMS ?? LocalPriorityPolicy.defaultPreemptionWindowMS
        ))
        await modelRuntime.setProviderStatus(providerStatus)

        let kvDiskTier = await Self.configureEngineKVDiskTier(
            config: resolved.kvDiskCache,
            modelRuntime: modelRuntime
        )

        let bootRuntimeSnap = await modelRuntime.currentSnapshot()
        let bridge = EngineServerBridge(
            enginePort: enginePort,
            modelRuntime: modelRuntime,
            providerStatus: providerStatus,
            kvDiskTier: kvDiskTier,
            admissionArbiter: admissionArbiter,
            fleetCacheAuthority: fleetCacheAuthority,
            throughputEstimate: throughputEstimate,
            verifiedArtifactSHA256: resolved.modelArtifactSHA256,
            verifiedArtifactPath: effectiveModelLoadPath,
            bootModelID: bootRuntimeSnap.modelID,
            bootModelHash: bootRuntimeSnap.modelHash,
            bootWeightsManifestSHA256: bootRuntimeSnap.weightsManifestSHA256,
            targetAuthorities: launchPlan.targetAuthorities,
            lateAuthorityResolver: lateAuthorityResolver,
            smallMRouteLabel: launchPlan.appliedSmallMRoute.rawValue,
            smallMRouteReason: SmallMRoute.processReason,
            smallMRouteMixed: SmallMRoute.processMixed,
            privacyEligible: enginePrivacyEligible,
            engineTeamID: selfSigningMode.teamID,
            engineCDHash: selfSigningMode.cdhash
        )

        let ipcServer = EngineIPCServer(socketURL: socketURL, delegate: bridge)
        bridge.ipcServer = ipcServer
        await providerStatus.setCBAdmissionHoldObserver {
            await bridge.broadcastSnapshotUpdate()
        }
        await providerStatus.setServedSlotsObserver { newSlots in
            await admissionArbiter.updateCapacity(totalSlots: max(1, newSlots))
            await bridge.broadcastSnapshotUpdate()
        }
        await modelRuntime.setNativeMTPParkedTupleDiscardHandler { offer in
            await bridge.handleParkedTupleDiscarded(offer)
        }
        await bridge.startSwapSignalForwarding()
        try ipcServer.start()
        FileHandle.standardError.write(Data(
            "malibu-engine listening pid=\(getpid()) socket=\(socketURL.path) http=127.0.0.1:\(enginePort) model=\(modelID) slots=\(servedSlots) small_m_route=\(launchPlan.appliedSmallMRoute.rawValue) privacy_eligible=\(enginePrivacyEligible)\n".utf8
        ))

        let cbSelfCheckTurn = ContinuousBatchingSelfCheckTurn()
        let cbSelfCheckTask: Task<Void, Never>? = {
            guard let autoPlan = launchPlan.autoServedSlots, autoPlan.selfChecked,
                  launchPlan.appliedSmallMRoute != .serialOnly else {
                return nil
            }
            let driver = ContinuousBatchingSelfCheckDriver(
                runtime: modelRuntime,
                providerStatus: providerStatus,
                store: launchPlan.cbSelfCheckStore,
                ownerPinnedSlots: autoPlan.ownerPinned,
                provisional: cbProvisional,
                admissionHoldDrainSeconds: resolved.drainTimeoutSeconds,
                lifecycleLease: { nil },
                verdictRecorder: launchPlan.smallMRouteVerdictRecorder,
                turn: cbSelfCheckTurn,
                published: { await bridge.broadcastSnapshotUpdate() },
                memberAdmissionHold: nil,
                log: { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
            )
            return Task { await driver.run() }
        }()
        let nativeMTPRemeasureTask: Task<Void, Never> = {
            let driver = NativeMTPRemeasureDriver(
                turn: cbSelfCheckTurn,
                idle: {
                    guard await !providerStatus.hasInferenceWork() else { return false }
                    return await providerStatus.secondsSinceLastActivityOrPrewarm() >= 10
                },
                due: { now in await modelRuntime.nativeMTPRemeasureDue(now: now) },
                remeasure: { await modelRuntime.remeasureNativeMTP() }
            )
            return Task { await driver.run() }
        }()

        let httpServer = HTTPServer(
            config: resolved,
            modelRuntime: modelRuntime,
            warmModels: nil,
            providerStatus: providerStatus,
            receiptBuilder: nil,
            idlePrewarmer: nil,
            catalogModelIDAlias: effectiveCatalogAlias,
            localAPIKey: localAPIKey,
            localUsageStore: nil,
            externalTenantStore: externalTenantStore,
            admissionArbiter: admissionArbiter,
            onExternalSlotsChanged: { _ in
                await bridge.broadcastSnapshotUpdate()
            },
            engineRuntimeStatusProvider: {
                await bridge.currentEngineSnapshot()
            }
        )

        let signalSources = Self.installSignalHandlers(
            ipcServer: ipcServer,
            bridge: bridge,
            providerStatus: providerStatus,
            kvDiskTier: kvDiskTier,
            drainTimeoutSeconds: resolved.drainTimeoutSeconds
        )
        let shutdownKVDiskTier = kvDiskTier
        defer {
            cbSelfCheckTask?.cancel()
            nativeMTPRemeasureTask.cancel()
            bridge.stopSwapSignalForwarding()
            ipcServer.stop()
            signalSources.forEach { $0.cancel() }
        }

        do {
            try withExtendedLifetime(signalSources) {
                try httpServer.run()
            }
            await shutdownKVDiskTier?.shutdown()
        } catch {
            await shutdownKVDiskTier?.shutdown()
            throw error
        }
    }

    static func configureEngineKVDiskTier(
        config: KVDiskCacheConfig,
        modelRuntime: ModelRuntime,
        keychain: any KVKeychain = KVSecItemKeychain(itemLabel: KVSecItemKeychain.engineItemLabel),
        keychainServiceRoot: String = KVKeychainNaming.engineRoot
    ) async -> KVDiskTier? {
        let kvTTL = Int(ConversationCache.Config.fromEnvironment().ttlSeconds)
        let tier = KVDiskTier(
            config: config,
            namespaceID: "malibu-engine",
            eligibilityTTLSeconds: kvTTL,
            keychain: keychain,
            keychainServiceRoot: keychainServiceRoot
        )
        // SPEC-037 FR-KVP8: register unconditionally so purge commands succeed even when enabled=false.
        await modelRuntime.registerKVDiskTierForPurge(tier)
        switch await tier.activateForServeDetailed() {
        case .activated:
            await modelRuntime.attachKVDiskTier(tier)
            return tier
        case .dormantLock, .dormantKeychain:
            Task { [modelRuntime] in
                await tier.retryActivationUntilAcquired { await modelRuntime.attachKVDiskTier(tier) }
            }
            return tier
        case .quarantined, .disabled:
            return nil
        }
    }

    private final class EngineSignalLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var triggered = false
        func beginIfFirst() -> Bool {
            lock.withLock {
                if triggered { return false }
                triggered = true
                return true
            }
        }
    }

    private static func installSignalHandlers(
        ipcServer: EngineIPCServer,
        bridge: EngineServerBridge,
        providerStatus: ProviderStatus,
        kvDiskTier: KVDiskTier?,
        drainTimeoutSeconds: Int
    ) -> [DispatchSourceSignal] {
        let latch = EngineSignalLatch()
        let drainTimeout = min(30, max(1, drainTimeoutSeconds))
        return [SIGINT, SIGTERM].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                Task {
                    guard latch.beginIfFirst() else { return }
                    let exitCode: Int32 = StopIntentMarker.consumeIfValid(currentPID: getpid())
                        ? 0
                        : (128 + sig)
                    await providerStatus.setState(.draining, reason: "engine_signal_shutdown")
                    _ = await providerStatus.waitUntilDrained(timeoutSeconds: drainTimeout, preemptingLocal: true)
                    bridge.stopSwapSignalForwarding()
                    ipcServer.stop()
                    await kvDiskTier?.shutdown()
                    fflush(nil)
                    Darwin._exit(exitCode)
                }
            }
            source.resume()
            return source
        }
    }
}

private actor EngineSnapshotSerializer {
    private var lastTask: Task<Void, Never>?

    func run(_ op: @escaping @Sendable () async -> Void) async {
        let previous = lastTask
        let task = Task {
            await previous?.value
            await op()
        }
        lastTask = task
        await task.value
    }

    func capture<T: Sendable>(_ op: @escaping @Sendable () async -> T) async -> T {
        let previous = lastTask
        let task = Task<T, Never> {
            await previous?.value
            return await op()
        }
        lastTask = Task { _ = await task.value }
        return await task.value
    }
}

final class EngineServerBridge: EngineIPCServerDelegate, @unchecked Sendable {
    let instanceID = UUID().uuidString.lowercased()
    let startedAt = Date()
    let enginePort: Int
    let modelRuntime: ModelRuntime
    let providerStatus: ProviderStatus
    let kvDiskTier: KVDiskTier?
    let admissionArbiter: EngineAdmissionArbiter
    let fleetCacheAuthority: FleetConversationCacheAuthority
    let throughputEstimate: Double
    var engineBinaryVersion: String { CoordinatorClient.binaryVersion }
    var engineDecodePathDigest: String? { DecodePathIdentity.digest }
    private let bootPrivacyEligible: Bool
    var isEnginePrivacyEligible: Bool {
        bootPrivacyEligible && !PrivacyRuntimeHardening.decryptRecheckFailed
    }
    private let smallMRouteLabel: String?
    private let smallMRouteReason: String?
    private let smallMRouteMixed: Bool
    private let engineTeamID: String?
    private let engineCDHash: String?
    private var targetAuthorities: [String: ModelRuntimeTargetAuthority]
    private let lateAuthorityResolver: (@Sendable (String) async -> [String: ModelRuntimeTargetAuthority])?
    private let allowUnsignedPrivacyForTesting: Bool
    private let bootVerifiedArtifactSHA256: String?
    private let bootVerifiedArtifactPath: String?
    private let bootModelID: String?
    private let bootModelHash: String?
    private let bootWeightsManifestSHA256: String?
    private let artifactLock = NSLock()
    private var verifiedArtifactSHA256: String?
    private var verifiedArtifactPath: String?
    private let snapshotSeqLock = NSLock()
    private var nextSnapshotSeq: UInt64 = 1
    private let snapshotSerializer = EngineSnapshotSerializer()
    private let diskInspectionLock = NSLock()
    private var cachedDiskInspection: (at: Date, inspection: KVInspection?)?
    weak var ipcServer: EngineIPCServer?
    private var swapForwarderTask: Task<Void, Never>?

    init(
        enginePort: Int,
        modelRuntime: ModelRuntime,
        providerStatus: ProviderStatus,
        kvDiskTier: KVDiskTier?,
        admissionArbiter: EngineAdmissionArbiter,
        fleetCacheAuthority: FleetConversationCacheAuthority = FleetConversationCacheAuthority(),
        throughputEstimate: Double,
        verifiedArtifactSHA256: String? = nil,
        verifiedArtifactPath: String? = nil,
        bootModelID: String? = nil,
        bootModelHash: String? = nil,
        bootWeightsManifestSHA256: String? = nil,
        targetAuthorities: [String: ModelRuntimeTargetAuthority] = [:],
        lateAuthorityResolver: (@Sendable (String) async -> [String: ModelRuntimeTargetAuthority])? = nil,
        smallMRouteLabel: String? = nil,
        smallMRouteReason: String? = nil,
        smallMRouteMixed: Bool = false,
        privacyEligible: Bool = false,
        engineTeamID: String? = nil,
        engineCDHash: String? = nil,
        allowUnsignedPrivacyForTesting: Bool = false
    ) {
        self.enginePort = enginePort
        self.modelRuntime = modelRuntime
        self.providerStatus = providerStatus
        self.kvDiskTier = kvDiskTier
        self.admissionArbiter = admissionArbiter
        self.fleetCacheAuthority = fleetCacheAuthority
        self.throughputEstimate = throughputEstimate
        self.bootVerifiedArtifactSHA256 = verifiedArtifactSHA256
        self.bootVerifiedArtifactPath = verifiedArtifactPath
        self.bootModelID = bootModelID
        self.bootModelHash = bootModelHash
        self.bootWeightsManifestSHA256 = bootWeightsManifestSHA256
        self.targetAuthorities = targetAuthorities
        self.lateAuthorityResolver = lateAuthorityResolver
        self.verifiedArtifactSHA256 = verifiedArtifactSHA256
        self.verifiedArtifactPath = verifiedArtifactPath
        self.smallMRouteLabel = smallMRouteLabel
        self.smallMRouteReason = smallMRouteReason
        self.smallMRouteMixed = smallMRouteMixed
        self.bootPrivacyEligible = privacyEligible
        self.engineTeamID = engineTeamID
        self.engineCDHash = engineCDHash
        #if DEBUG
        self.allowUnsignedPrivacyForTesting = allowUnsignedPrivacyForTesting
        #else
        self.allowUnsignedPrivacyForTesting = false
        #endif
    }

    private func allocateSnapshotSequence() -> UInt64 {
        snapshotSeqLock.withLock {
            let seq = nextSnapshotSeq
            nextSnapshotSeq &+= 1
            return seq
        }
    }

    private func invalidateDiskInspectionCache() {
        diskInspectionLock.withLock {
            cachedDiskInspection = nil
        }
    }

    private func cachedOrFreshDiskInspection() async -> KVInspection? {
        guard let tier = kvDiskTier else { return nil }
        let now = Date()
        if let cached = diskInspectionLock.withLock({ cachedDiskInspection }),
           now.timeIntervalSince(cached.at) < 5.0 {
            return cached.inspection
        }
        let fresh = await tier.status()
        diskInspectionLock.withLock {
            cachedDiskInspection = (at: Date(), inspection: fresh)
        }
        return fresh
    }

    private func isControllerPrivacyEligible() -> Bool {
        if allowUnsignedPrivacyForTesting {
            return isEnginePrivacyEligible && !PrivacyRuntimeHardening.decryptRecheckFailed
        }
        guard isEnginePrivacyEligible,
              !PrivacyRuntimeHardening.decryptRecheckFailed,
              ipcServer?.activeControllerPeerIdentity?.isDeveloperIDSigned == true else {
            return false
        }
        let ok = PrivacyRuntimeHardening.recheckBeforeDecrypt(probe: SystemPrivacyPostureProbe(syscalls: .live))
        if !ok {
            PrivacyRuntimeHardening.noteDecryptRecheckFailed()
        }
        return ok
    }

    func handleParkedTupleDiscarded(_ offer: NativeMTPPublishedTupleOffer) async {
        let detail = try? EngineJSONCodec.encode(NativeMTPPublishedTupleOfferWire(offer))
        await broadcastEvent(kind: "native_mtp_parked_discard", detailJSON: detail)
    }

    func startSwapSignalForwarding() async {
        swapForwarderTask?.cancel()
        let stream = await modelRuntime.swapSignals()
        swapForwarderTask = Task { [weak self] in
            for await signal in stream {
                guard !Task.isCancelled, let self else { break }
                var detail: [String: Any] = ["target_model_id": signal.targetModelID]
                switch signal.outcome {
                case .loadFinished:
                    detail["outcome"] = "load_finished"
                case .completed(let newModelID, let newModelHash):
                    await self.restoreBootVerifiedArtifactIfUnchanged()
                    detail["outcome"] = "completed"
                    detail["new_model_id"] = newModelID
                    if let newModelHash {
                        detail["new_model_hash"] = newModelHash
                    }
                case .failed(let reason):
                    await self.restoreBootVerifiedArtifactIfUnchanged()
                    detail["outcome"] = "failed"
                    detail["reason"] = reason
                }
                let detailData = try? JSONSerialization.data(withJSONObject: detail)
                await self.broadcastEvent(kind: "swap_signal", detailJSON: detailData)
            }
        }
    }

    func stopSwapSignalForwarding() {
        swapForwarderTask?.cancel()
        swapForwarderTask = nil
    }

    func broadcastEvent(kind: String, detailJSON: Data? = nil) async {
        guard let ipcServer else { return }
        await snapshotSerializer.run { [self] in
            let snap = await self.buildEngineSnapshotUnlocked()
            ipcServer.broadcastEvent(EngineEventPush(kind: kind, snapshot: snap, detailJSON: detailJSON))
        }
    }

    func broadcastSnapshotUpdate() async {
        await broadcastEvent(kind: "snapshot_update")
    }

    func currentVerifiedArtifact() -> (sha256: String?, path: String?) {
        artifactLock.withLock { (verifiedArtifactSHA256, verifiedArtifactPath) }
    }

    func clearVerifiedArtifact() {
        artifactLock.withLock {
            verifiedArtifactSHA256 = nil
            verifiedArtifactPath = nil
        }
    }

    func restoreBootVerifiedArtifactIfUnchanged() async {
        let runtimeSnap = await modelRuntime.currentSnapshot()
        let loaded = await modelRuntime.isLoaded
        if let modelID = runtimeSnap.modelID,
           artifactLock.withLock({ targetAuthorities[modelID] ?? targetAuthorities[modelID.lowercased()] }) == nil,
           let lateAuthorityResolver {
            let fetched = await lateAuthorityResolver(modelID)
            if !fetched.isEmpty {
                artifactLock.withLock {
                    for (k, v) in fetched {
                        targetAuthorities[k] = v
                    }
                }
            }
        }
        restoreBootVerifiedArtifactIfUnchanged(
            modelID: runtimeSnap.modelID,
            modelHash: runtimeSnap.modelHash,
            weightsManifestSHA256: runtimeSnap.weightsManifestSHA256,
            state: runtimeSnap.state,
            isLoaded: loaded
        )
    }

    func restoreBootVerifiedArtifactIfUnchanged(
        modelID: String?,
        modelHash: String?,
        weightsManifestSHA256: String?,
        state: SwapState,
        isLoaded: Bool
    ) {
        guard isLoaded, state == .ready else {
            return
        }
        if let modelID,
           let targetAuthority = artifactLock.withLock({
               targetAuthorities[modelID] ?? targetAuthorities[modelID.lowercased()]
           }) {
            artifactLock.withLock {
                verifiedArtifactSHA256 = targetAuthority.artifactSHA256
                verifiedArtifactPath = targetAuthority.modelArgument
            }
            return
        }
        guard let sha = bootVerifiedArtifactSHA256,
              let path = bootVerifiedArtifactPath,
              modelID == bootModelID,
              modelHash == bootModelHash,
              weightsManifestSHA256 == bootWeightsManifestSHA256 else {
            return
        }
        artifactLock.withLock {
            verifiedArtifactSHA256 = sha
            verifiedArtifactPath = path
        }
    }

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        await snapshotSerializer.capture { [self] in
            await self.buildEngineSnapshotUnlocked()
        }
    }

    private func buildEngineSnapshotUnlocked() async -> EngineRuntimeSnapshot {
        let runtimeSnap = await modelRuntime.currentSnapshot()
        let isLoaded = await modelRuntime.isLoaded
        let statusSnap = await providerStatus.snapshot()
        let cacheCounters = await modelRuntime.conversationCacheCounters()
        let diskInspection = await cachedOrFreshDiskInspection()
        let extInFlight = await admissionArbiter.externalRequestsInFlight
        let extSlotsOccupied = await admissionArbiter.externalSlotsOccupied
        let freeMalibuSlots = await admissionArbiter.malibuSlotsFree
        let cbHold = await providerStatus.selfCheckAdmissionHoldStatus()
        let seq = allocateSnapshotSequence()

        let kvEntries = cacheCounters.models.reduce(0) { $0 + $1.entries }
        let kvBytes = cacheCounters.models.reduce(0) { $0 + $1.bytes }
        let stateLabel: String
        switch runtimeSnap.state {
        case .loading: stateLabel = "loading"
        case .draining: stateLabel = "draining"
        case .ready: stateLabel = isLoaded ? "warm" : "loading"
        case .failed: stateLabel = "disconnected"
        }

        let artifact = currentVerifiedArtifact()
        let isSwappingOrFailed = !isLoaded
        let cbPolicy = runtimeSnap.continuousBatching?.policy
        let cbScheduler = runtimeSnap.continuousBatching?.scheduler
        let mtp = runtimeSnap.nativeMTPStatus
        let mtpWire = EngineNativeMTPStatusSnapshot(
            supported: mtp.supported,
            enabled: mtp.enabled,
            mode: mtp.mode.rawValue,
            family: mtp.family,
            proposalDepth: mtp.proposalDepth,
            requestsSinceReset: mtp.requestsSinceReset,
            proposedTokens: mtp.proposedTokens,
            acceptedTokens: mtp.acceptedTokens,
            rejectedTokens: mtp.rejectedTokens,
            bonusTokens: mtp.bonusTokens,
            committedTokens: mtp.committedTokens,
            targetForwards: mtp.targetForwards,
            mtpForwards: mtp.mtpForwards,
            preoutputFallbacks: mtp.preoutputFallbacks,
            postoutputFailures: mtp.postoutputFailures,
            capacityRejections: mtp.capacityRejections,
            acceptedByPosition: mtp.acceptedByPosition,
            verificationOverheadMS: mtp.verificationOverheadMS,
            throughputDeltaPPM: mtp.throughputDeltaPPM,
            resetGeneration: mtp.resetGeneration,
            lastReason: mtp.lastReason.rawValue
        )
        let cbSelfCheckWire = runtimeSnap.continuousBatching?.selfCheck.map {
            EngineCBSelfCheckReportSnapshot(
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
        let runtimePurgeReady = fleetCacheAuthority.isAvailable ? (await modelRuntime.isFleetCachePurgeReady()) : false
        return EngineRuntimeSnapshot(
            instanceID: instanceID,
            snapshotSequence: seq,
            pid: Int(getpid()),
            binaryVersion: CoordinatorClient.binaryVersion,
            startedAt: startedAt,
            uptimeSeconds: max(0, Int(Date().timeIntervalSince(startedAt))),
            state: stateLabel,
            modelID: runtimeSnap.modelID ?? statusSnap.modelID,
            modelLoaded: isLoaded,
            modelHash: runtimeSnap.modelHash ?? statusSnap.modelHash,
            modelHashAlgorithm: runtimeSnap.modelHashAlgorithm ?? statusSnap.modelHashAlgorithm,
            weightsManifestSHA256: runtimeSnap.weightsManifestSHA256 ?? statusSnap.weightsManifestSHA256,
            weightsManifestAlgorithm: runtimeSnap.weightsManifestAlgorithm ?? statusSnap.weightsManifestAlgorithm,
            templateSupportsThinkingToggle: runtimeSnap.templateSupportsThinkingToggle,
            templateSupportsPreserveThinking: runtimeSnap.templateSupportsPreserveThinking,
            specDecodeGeneration: runtimeSnap.specDecodeGeneration,
            kvCacheWarm: kvEntries > 0 || (diskInspection?.entryCount ?? 0) > 0,
            kvCacheEntries: kvEntries,
            kvRamBytes: kvBytes,
            externalRequestsInFlight: extInFlight,
            externalSlotsOccupied: extSlotsOccupied,
            enginePort: enginePort,
            decodePathDigest: DecodePathIdentity.digest,
            engineCDHash: engineCDHash,
            engineTeamID: engineTeamID,
            engineSigningIdentifier: EnginePeerSigningIdentifiers.engine,
            privacyEligible: isEnginePrivacyEligible && !PrivacyRuntimeHardening.decryptRecheckFailed,
            fleetCachePurgeReady: runtimePurgeReady,
            maxContextTokens: statusSnap.capacity.maxContextTokens,
            slotsTotal: statusSnap.capacity.maxConcurrency,
            slotsFree: freeMalibuSlots,
            throughputTPSEstimate: throughputEstimate,
            continuousBatchingMode: runtimeSnap.continuousBatching?.mode.rawValue,
            continuousBatchingActive: runtimeSnap.continuousBatching?.active,
            cbPolicyLoadStatus: cbPolicy?.loadStatus,
            cbPolicyAuthorized: cbPolicy?.authorized,
            cbPolicyReleaseID: cbPolicy?.releaseID,
            cbPolicyVersion: cbPolicy?.policyVersion,
            cbPolicySHA256: cbPolicy?.policySHA256,
            cbPolicySignerKeyID: cbPolicy?.signerKeyID,
            cbPolicyExpiresAt: cbPolicy?.expiresAt,
            cbPolicyTupleSHA256: cbPolicy?.tupleSHA256,
            cbPolicyCachedTurnsAuthorized: cbPolicy?.cachedTurnsAuthorized,
            cbPolicyEmergencyOffOverride: cbPolicy?.emergencyOffOverride,
            cbLocalProofResult: cbPolicy?.localProofResult,
            cbDecisionReason: cbPolicy?.decisionReason,
            cbPagedKVDecision: runtimeSnap.continuousBatching?.pagedKVDecision,
            cbCacheClass: runtimeSnap.continuousBatching?.cacheClass,
            cbSchedulerWaitingCount: cbScheduler?.waitingCount,
            cbSchedulerSharedForwardCalls: cbScheduler?.sharedForwardCalls,
            cbSchedulerMaxObservedBatchDepth: cbScheduler?.maxObservedBatchDepth,
            smallMRoute: smallMRouteLabel,
            smallMRouteReason: smallMRouteReason,
            smallMRouteMixed: smallMRouteMixed,
            smallMRouteRequests: smallMRouteMixed ? SmallMRouteRequestCounter.shared.snapshot() : nil,
            smallMRouteAdmissions: smallMRouteMixed ? SmallMRouteRequestCounter.shared.admissionSnapshot() : nil,
            specDecodeDraftModelID: runtimeSnap.draftModelID,
            specDecodeNumDraftTokens: runtimeSnap.numDraftTokens,
            hasTargetCompatibleDraft: runtimeSnap.hasTargetCompatibleDraft,
            nativeMTPSupported: mtp.supported,
            nativeMTPMode: mtp.mode.rawValue,
            nativeMTPStatus: mtpWire,
            kvDiskActivated: diskInspection != nil,
            kvDiskEnabled: kvDiskTier != nil,
            kvDiskBytesUsed: diskInspection.map { Int64($0.totalBytesUsed) },
            kvDiskMaxBytes: diskInspection.map { Int64($0.maxBytes) },
            modelProgressTokens: statusSnap.outputTokensAllTime,
            isSettlementReceiptEligible: true,
            settlementRuntimeSource: "mlx",
            verifiedArtifactSHA256: isSwappingOrFailed ? nil : artifact.sha256,
            verifiedArtifactPath: isSwappingOrFailed ? nil : artifact.path,
            cbSelfCheckAdmissionHoldActive: cbHold.active,
            cbSelfCheckAdmissionHoldExpectedEndAt: cbHold.expectedEndAt?.timeIntervalSince1970,
            cbSelfCheckReport: cbSelfCheckWire,
            maxContextSourceRaw: statusSnap.capacity.maxContextSource.rawValue
        )
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        await handleControlRequest(request, shouldCancel: { false })
    }

    func handleControlRequest(
        _ request: EngineControlRequest,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async -> EngineControlResponse {
        do {
            switch request.action {
            case "snapshot":
                let snap = await currentEngineSnapshot()
                let data = try EngineJSONCodec.encode(snap)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: data)

            case "authorized_switch_models":
                let list = await modelRuntime.authorizedSwitchModelIDList()
                let data = try JSONEncoder().encode(list)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: data)

            case "conversation_cache_counters":
                let counters = await modelRuntime.conversationCacheCounters()
                let data = try JSONSerialization.data(withJSONObject: counters.jsonObject)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: data)

            case "switch_knobs":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let target = obj["target_model_id"] as? String else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "target_model_id required")
                }
                guard let knobs = await modelRuntime.switchKnobs(for: target) else {
                    let empty = Data("{}".utf8)
                    return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: empty)
                }
                var payload: [String: Any] = [
                    "present": true,
                    "max_context": knobs.maxContext,
                    "max_batch": knobs.maxBatch,
                    "context_source": knobs.contextSource.rawValue,
                ]
                if let kvBits = knobs.kvBits {
                    payload["kv_bits"] = kvBits
                }
                let data = try JSONSerialization.data(withJSONObject: payload)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: data)

            case "switch_model":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let target = obj["target_model_id"] as? String else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "target_model_id required")
                }
                let adoptionKnobs: ModelRuntimeAdoptionServeKnobs?
                if let knobsObj = obj["adoption_knobs"] as? [String: Any],
                   let maxContext = knobsObj["max_context"] as? Int,
                   let maxBatch = knobsObj["max_batch"] as? Int {
                    let contextSource = (knobsObj["context_source"] as? String).flatMap(MaxContextSource.init(rawValue:)) ?? .recommendationAdoption
                    adoptionKnobs = ModelRuntimeAdoptionServeKnobs(
                        kvBits: knobsObj["kv_bits"] as? Int,
                        maxContext: maxContext,
                        maxBatch: maxBatch,
                        contextSource: contextSource
                    )
                } else {
                    adoptionKnobs = await modelRuntime.switchKnobs(for: target)
                }
                let adoptionTransactionID = obj["adoption_transaction_id"] as? String
                let creativeRestore = (obj["creative_restore"] as? Bool) ?? false
                let swapTask = try await modelRuntime.beginSwap(
                    targetModelID: target,
                    adoptionKnobs: adoptionKnobs,
                    adoptionTransactionID: adoptionTransactionID,
                    now: Date(),
                    creativeRestore: creativeRestore
                )
                clearVerifiedArtifact()
                Task { [weak self] in
                    _ = try? await swapTask.value
                    await self?.restoreBootVerifiedArtifactIfUnchanged()
                    await self?.broadcastSnapshotUpdate()
                }
                return EngineControlResponse(requestID: request.requestID, ok: true)

            case "local_token_utility":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let opRaw = obj["operation"] as? String,
                      let op = LocalTokenUtilityOperation(rawValue: opRaw),
                      let model = obj["model"] as? String else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid local_token_utility payload")
                }
                let utilReq = LocalTokenUtilityRequest(
                    operation: op,
                    model: model,
                    text: obj["text"] as? String,
                    tokens: obj["tokens"] as? [Int],
                    messages: obj["messages"] as? [[String: String]]
                )
                let result = try await modelRuntime.localTokenUtility(utilReq, shouldCancel: shouldCancel)
                let data = try JSONEncoder().encode(result)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: data)

            case "internal_warmup":
                let obj = (request.argumentsJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                let maxTokens = obj["max_tokens"] as? Int ?? 1
                let prompt = obj["prompt"] as? String ?? "Hi"
                let result = try await modelRuntime.runInternalWarmup(maxTokens: maxTokens, prompt: prompt, shouldCancel: shouldCancel)
                let payload = try JSONSerialization.data(withJSONObject: [
                    "tokens_generated": result.tokensGenerated,
                    "first_token_ms": result.firstTokenElapsedMS,
                    "total_elapsed_ms": result.totalElapsedMS,
                ])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "purge_fleet_conversation":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let key = obj["key"] as? String else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "key required")
                }
                invalidateDiskInspectionCache()
                let purged = await modelRuntime.purgeFleetConversation(conversationKey: key)
                let payload = try JSONSerialization.data(withJSONObject: ["purged": purged])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "fleet_cache_status":
                let ready = fleetCacheAuthority.isAvailable ? (await modelRuntime.isFleetCachePurgeReady()) : false
                let payload = try JSONSerialization.data(withJSONObject: ["ready": ready])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "fleet_cache_authorize":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let key = obj["conversation_key"] as? String,
                      let genNumber = obj["generation"] as? NSNumber else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_fleet_cache_grant", errorMessage: "conversation_key and generation required")
                }
                do {
                    _ = try fleetCacheAuthority.authorize(conversationKey: key, generation: genNumber.uint64Value)
                    return EngineControlResponse(requestID: request.requestID, ok: true)
                } catch {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "fleet_cache_grant_rejected", errorMessage: "fleet_cache grant is revoked or unavailable")
                }

            case "fleet_cache_revoke_and_purge":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let key = obj["conversation_key"] as? String,
                      let genNumber = obj["through_generation"] as? NSNumber else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "conversation_key and through_generation required")
                }
                invalidateDiskInspectionCache()
                let purged: Bool
                do {
                    purged = try await fleetCacheAuthority.revokeAndPurge(
                        conversationKey: key,
                        through: genNumber.uint64Value,
                        purge: { [modelRuntime] convKey in
                            await modelRuntime.purgeFleetConversation(conversationKey: convKey)
                        }
                    )
                } catch {
                    purged = false
                }
                let payload = try JSONSerialization.data(withJSONObject: ["purged": purged])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "purge_all_hot_conversations":
                invalidateDiskInspectionCache()
                await modelRuntime.purgeAllHotConversations()
                return EngineControlResponse(requestID: request.requestID, ok: true)

            case "kv_cache_status":
                guard kvDiskTier != nil else {
                    let payload = try JSONSerialization.data(withJSONObject: ["status": "unavailable", "detail": "disk_tier_disabled"], options: [.sortedKeys])
                    return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)
                }
                guard let inspection = await cachedOrFreshDiskInspection() else {
                    let payload = try JSONSerialization.data(withJSONObject: ["status": "unavailable", "detail": "inspection_failed"], options: [.sortedKeys])
                    return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)
                }
                let dict: [String: Any] = [
                    "status": "ok",
                    "namespace_id": inspection.namespaceID,
                    "bytes_used": inspection.bytesUsed,
                    "total_bytes_used": inspection.totalBytesUsed,
                    "entry_count": inspection.entryCount,
                    "max_bytes": inspection.maxBytes,
                    "max_entries": inspection.maxEntries,
                ]
                let payload = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "kv_cache_purge":
                let obj = (request.argumentsJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                let mode = obj["mode"] as? String ?? "key"
                let key = obj["key"] as? String
                invalidateDiskInspectionCache()
                if mode == "all" || mode == "all_forget" {
                    await modelRuntime.purgeAllHotConversations()
                } else if let key {
                    _ = await modelRuntime.purgeHotConversation(conversationKey: key)
                }
                guard let tier = kvDiskTier else {
                    let payload = try JSONSerialization.data(withJSONObject: ["status": "unavailable", "entries_removed": 0, "bytes_freed": 0, "detail": "disk_tier_disabled"])
                    return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)
                }
                let result: KVPurgeResult
                switch mode {
                case "all": result = await tier.purgeAll()
                case "all_forget": result = await tier.purgeAllAndForget()
                default: result = await tier.purge(rawKey: key ?? "")
                }
                let statusStr: String
                var entriesRemoved = 0
                var bytesFreed = 0
                var detail: String?
                switch result {
                case .ok(let entries, let bytes):
                    statusStr = "purge_ok"
                    entriesRemoved = entries
                    bytesFreed = bytes
                case .failed(let reason):
                    statusStr = "purge_failed"
                    detail = reason.rawValue
                }
                var dict: [String: Any] = [
                    "status": statusStr,
                    "entries_removed": entriesRemoved,
                    "bytes_freed": bytesFreed,
                ]
                if let detail { dict["detail"] = detail }
                let payload = try JSONSerialization.data(withJSONObject: dict)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "native_mtp_tuple_offer":
                let published = modelRuntime.nativeMTPPublishedTupleOffer.current().offer
                let payload = try published.map { try EngineJSONCodec.encode(NativeMTPPublishedTupleOfferWire($0)) }
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "native_mtp_canary":
                guard let args = request.argumentsJSON,
                      let wire = try? EngineJSONCodec.decode(NativeMTPCanaryRequestWire.self, from: args) else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid NativeMTPCanaryRequestWire payload")
                }
                let result = await modelRuntime.runNativeMTPCanary(wire.payloadValue)
                let payload = try EngineJSONCodec.encode(NativeMTPCanaryResultWire(result))
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "native_mtp_park":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let tupleSHA = obj["admission_tuple_sha256"] as? String,
                      let snapshotID = obj["served_snapshot_id"] as? String,
                      let gen = (obj["target_generation"] as? NSNumber)?.uint64Value else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid native_mtp_park arguments")
                }
                let parked = await modelRuntime.parkNativeMTPTupleForReoffer(
                    admissionTupleSHA256: tupleSHA,
                    servedSnapshotID: snapshotID,
                    targetGeneration: gen
                )
                let payload = try JSONSerialization.data(withJSONObject: ["parked": parked])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "native_mtp_disable":
                guard let args = request.argumentsJSON,
                      let obj = try? JSONSerialization.jsonObject(with: args) as? [String: Any],
                      let tupleSHA = obj["admission_tuple_sha256"] as? String,
                      let snapshotID = obj["served_snapshot_id"] as? String,
                      let gen = (obj["target_generation"] as? NSNumber)?.uint64Value,
                      let reasonRaw = obj["reason"] as? String,
                      let reason = NativeMTPStatusReason(rawValue: reasonRaw) else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid native_mtp_disable arguments")
                }
                await modelRuntime.disableNativeMTPTuple(
                    admissionTupleSHA256: tupleSHA,
                    servedSnapshotID: snapshotID,
                    targetGeneration: gen,
                    reason: reason
                )
                return EngineControlResponse(requestID: request.requestID, ok: true)

            case "native_mtp_restore":
                guard let args = request.argumentsJSON,
                      let wire = try? EngineJSONCodec.decode(NativeMTPPublishedTupleOfferWire.self, from: args) else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid NativeMTPPublishedTupleOfferWire payload")
                }
                let outcome = await modelRuntime.restoreParkedNativeMTPTuple(wire.offerValue)
                let label: String
                switch outcome {
                case .restored: label = "restored"
                case .gone: label = "gone"
                case .revoked: label = "revoked"
                case .revocationUnavailable: label = "revocation_unavailable"
                }
                let payload = try JSONSerialization.data(withJSONObject: ["outcome": label])
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "compute_score":
                guard let args = request.argumentsJSON,
                      let wire = try? EngineJSONCodec.decode(ComputeScoreRequestWire.self, from: args) else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid ComputeScoreRequestWire payload")
                }
                let result = await modelRuntime.runComputeScore(wire.requestValue, now: Date())
                let payload = try EngineJSONCodec.encode(ComputeScoreResultWire(result))
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "relay_blind_prepare":
                guard let args = request.argumentsJSON,
                      let wireReq = try? JSONDecoder().decode(ChatCompletionRequestWire.self, from: args) else {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "invalid_arguments", errorMessage: "Invalid ChatCompletionRequestWire payload")
                }
                if wireReq.isPrivacyClass, !isControllerPrivacyEligible() {
                    return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "privacy_class_unavailable", errorMessage: "Engine is not privacy-class eligible")
                }
                var preparedChatReq = try wireReq.toRequest()
                if wireReq.isPrivacyClass {
                    preparedChatReq = preparedChatReq.withConversationKey(nil)
                }
                let prepared = try await modelRuntime.relayBlindPrepare(preparedChatReq)
                await modelRuntime.unregisterInFlight(prepared.handle.registrationID)
                let meta = RelayBlindPreparedMetadataWire(
                    inputTokens: prepared.inputTokens,
                    modelID: prepared.handle.snapshot.modelID,
                    modelHash: prepared.handle.snapshot.modelHash,
                    modelHashAlgorithm: prepared.handle.snapshot.modelHashAlgorithm,
                    weightsManifestSHA256: prepared.handle.snapshot.weightsManifestSHA256,
                    weightsManifestAlgorithm: prepared.handle.snapshot.weightsManifestAlgorithm,
                    templateSupportsThinkingToggle: prepared.handle.snapshot.templateSupportsThinkingToggle,
                    templateSupportsPreserveThinking: prepared.handle.snapshot.templateSupportsPreserveThinking,
                    specDecodeGeneration: prepared.handle.snapshot.specDecodeGeneration
                )
                let payload = try EngineJSONCodec.encode(meta)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            case "warm_set":
                let reply = WarmSetControlReply(
                    action: "status",
                    status: "unavailable",
                    modelID: await modelRuntime.loadedModelID,
                    detail: "warm_set_single_primary_engine_phase1",
                    entries: []
                )
                let payload = try JSONEncoder().encode(reply)
                return EngineControlResponse(requestID: request.requestID, ok: true, payloadJSON: payload)

            default:
                return EngineControlResponse(
                    requestID: request.requestID,
                    ok: false,
                    errorCode: "unsupported_action",
                    errorMessage: "Unsupported engine control action: \(request.action)"
                )
            }
        } catch let notReadyErr as RuntimeStateMachineError {
            return EngineControlResponse(
                requestID: request.requestID,
                ok: false,
                errorCode: "runtime_not_ready",
                errorMessage: "\(notReadyErr)"
            )
        } catch is WarmSwapDisabledError {
            return EngineControlResponse(
                requestID: request.requestID,
                ok: false,
                errorCode: "warm_swap_disabled",
                errorMessage: "Warm swap is disabled"
            )
        } catch let apiError as APIError {
            return EngineControlResponse(
                requestID: request.requestID,
                ok: false,
                errorCode: apiError.code,
                errorMessage: apiError.message
            )
        } catch {
            return EngineControlResponse(
                requestID: request.requestID,
                ok: false,
                errorCode: "engine_control_failed",
                errorMessage: error.localizedDescription
            )
        }
    }

    func runInferenceStream(
        _ request: EngineInferRequest,
        streamID: UInt64,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) async -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) async -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete {
        _ = streamID
        let wireReq: ChatCompletionRequestWire
        do {
            wireReq = try JSONDecoder().decode(ChatCompletionRequestWire.self, from: request.rawRequestJSON)
        } catch {
            throw EngineInferError(status: 400, message: "Malformed ChatCompletionRequestWire: \(error)", type: "invalid_request_error", code: "invalid_request")
        }
        let isPrivacyClass = request.isPrivacyClass || wireReq.isPrivacyClass
        if isPrivacyClass && !isControllerPrivacyEligible() {
            throw EngineInferError(status: 403, message: "Engine is not privacy-class eligible", type: "server_error", code: "privacy_class_unavailable", retryable: false, inferenceRan: false)
        }
        let authorizedGrant: FleetConversationCacheGrant?
        if let wireGrant = wireReq.fleetCacheGrant {
            guard !isPrivacyClass else {
                throw EngineInferError(status: 400, message: "fleet_cache grant forbidden on privacy-class request", type: "invalid_request_error", code: "invalid_fleet_cache_grant", retryable: false, inferenceRan: false)
            }
            do {
                authorizedGrant = try fleetCacheAuthority.authorize(
                    conversationKey: wireGrant.conversationKey,
                    generation: wireGrant.generation
                )
            } catch {
                throw EngineInferError(status: 409, message: "Fleet cache grant rejected or revoked", type: "server_error", code: "fleet_cache_grant_rejected", retryable: false, inferenceRan: false)
            }
        } else {
            authorizedGrant = nil
        }
        var chatReq = try wireReq.toRequest(authorizedFleetGrant: authorizedGrant)
        if isPrivacyClass {
            chatReq = chatReq.withConversationKey(nil)
        }

        let lease: EngineAdmissionLease?
        switch request.tier {
        case .paidMalibu:
            lease = await admissionArbiter.admitMalibu { [providerStatus] in
                Task {
                    await providerStatus.preemptAdmittedLocalWork()
                }
            }
        case .localInteractive:
            lease = await admissionArbiter.admitLocal()
        case .paidExternal:
            // Tier 1 traffic normally enters engine loopback HTTP directly, not control-plane IPC.
            lease = nil
        }

        guard let admittedLease = lease else {
            throw EngineInferError(status: 503, message: "Engine slots full", type: "server_error", code: "capacity_busy", retryable: true, inferenceRan: false)
        }

        let extStateAdmit = await admissionArbiter.externalSlotsState
        await providerStatus.setExternalSlotsOccupied(extStateAdmit.occupied, generation: extStateAdmit.generation)

        var localLease: LocalPreemptionLease?
        var malibuRequestStartedAt: Date?
        var completedResult: CompletionResult?
        var failed = true
        var registeredHandleID: Int?
        var cleanedUp = false
        func cleanupResources() async {
            guard !cleanedUp else { return }
            cleanedUp = true
            if let regID = registeredHandleID {
                registeredHandleID = nil
                await modelRuntime.unregisterInFlight(regID)
            }
            await admissionArbiter.release(
                admittedLease,
                completed: !failed,
                promptTokens: completedResult?.promptTokens ?? 0,
                completionTokens: completedResult?.completionTokens ?? 0
            )
            let extStateRelease = await admissionArbiter.externalSlotsState
            await providerStatus.setExternalSlotsOccupied(extStateRelease.occupied, generation: extStateRelease.generation)
            if let lLease = localLease {
                await providerStatus.finishLocalRequest(lLease, completion: completedResult, failed: failed)
            } else if let started = malibuRequestStartedAt {
                await providerStatus.finishRequest(startedAt: started, completion: completedResult, failed: failed, requestID: request.requestID)
            }
            await broadcastSnapshotUpdate()
        }

        do {
            if request.tier == .localInteractive {
                let lLease = LocalPreemptionLease()
                localLease = lLease
                let statusResult = await providerStatus.beginLocalRequest(lLease, isCancelled: shouldCancel)
                switch statusResult {
                case .admitted:
                    break
                case .preempted:
                    throw EngineInferError(status: 503, message: "Local request preempted by paid buyer work", type: "server_error", code: "local_preempted", retryable: true, inferenceRan: false)
                case .cancelled:
                    throw EngineInferError(status: 499, message: "Local request cancelled", type: "cancelled", code: "request_cancelled", inferenceRan: false, cancelled: true)
                default:
                    throw EngineInferError(status: 503, message: "Local request unavailable", type: "server_error", code: "local_unavailable", retryable: true, inferenceRan: false)
                }
            } else {
                let admission = await providerStatus.admitRequest(requestID: request.requestID)
                switch admission {
                case .admitted(let startedAt):
                    malibuRequestStartedAt = startedAt
                case .pausedOrDraining:
                    throw EngineInferError(status: 503, message: "Engine is draining or unavailable", type: "server_error", code: "provider_draining", retryable: true, inferenceRan: false)
                case .selfCheckAdmissionHold:
                    throw EngineInferError(status: 503, message: "Engine is running continuous-batching self-check", type: "server_error", code: "self_check_hold", retryable: true, inferenceRan: false)
                }
            }
            let cancelCheck: @Sendable () -> Bool
            if let lLease = localLease {
                cancelCheck = { shouldCancel() || lLease.isPreempted }
            } else {
                cancelCheck = shouldCancel
            }

            let handle: RequestHandle
            do {
                if request.tier == .localInteractive {
                    handle = try await modelRuntime.acquireLocalRequestHandle(chatReq)
                } else {
                    handle = try await modelRuntime.acquireRequestHandle(chatReq)
                }
                registeredHandleID = handle.registrationID
                if let expectedModelHash = request.expectedModelHash,
                   handle.snapshot.modelHash != expectedModelHash {
                    throw EngineInferError(
                        status: 409,
                        message: "Engine model hash changed before relay-blind execution",
                        type: "server_error",
                        code: "relay_blind_model_hash_mismatch",
                        retryable: true,
                        inferenceRan: false
                    )
                }
                try await modelRuntime.preflight(chatReq, with: handle)
            } catch let apiError as APIError {
                throw EngineInferError(
                    status: apiError.status,
                    message: apiError.message,
                    type: apiError.type,
                    code: apiError.code,
                    retryable: apiError.retryableOverride,
                    retryableOverride: apiError.retryableOverride,
                    inferenceRan: apiError.inferenceRan,
                    settlementRan: apiError.settlementRan
                )
            } catch let inferErr as EngineInferError {
                throw inferErr
            } catch {
                throw EngineInferError(status: 503, message: error.localizedDescription, type: "server_error", code: "preflight_failed", retryable: true, inferenceRan: false)
            }

            await onAdmitted(EngineInferAdmitted(
                modelID: handle.snapshot.modelID,
                modelHash: handle.snapshot.modelHash,
                modelHashAlgorithm: handle.snapshot.modelHashAlgorithm,
                weightsManifestSHA256: handle.snapshot.weightsManifestSHA256,
                weightsManifestAlgorithm: handle.snapshot.weightsManifestAlgorithm
            ))

            let (chunkStream, chunkContinuation) = AsyncStream<EngineInferChunk>.makeStream()
            let forwardTask = Task {
                for await wireChunk in chunkStream {
                    await onChunk(wireChunk)
                }
            }
            let seqCounter = EngineChunkSeqCounter()

            let result: CompletionResult
            do {
                result = try await LocalPreemptionLease.$current.withValue(localLease) {
                    try await modelRuntime.stream(chatReq, with: handle, shouldCancel: cancelCheck) { chunk in
                        let seq = seqCounter.next()

                        switch chunk {
                        case .content(let text):
                            chunkContinuation.yield(EngineInferChunk(seq: seq, kind: .content, text: text))
                        case .reasoning(let text):
                            chunkContinuation.yield(EngineInferChunk(seq: seq, kind: .reasoning, text: text))
                        case .toolCallDelta(let delta):
                            chunkContinuation.yield(EngineInferChunk(
                                seq: seq,
                                kind: .toolCallDelta,
                                toolCallIndex: delta.index,
                                toolCallID: delta.id,
                                toolCallName: delta.functionName,
                                toolCallArgumentsDelta: delta.arguments
                            ))
                        case .progress:
                            chunkContinuation.yield(EngineInferChunk(seq: seq, kind: .progress))
                        }
                    }
                }
                chunkContinuation.finish()
                await forwardTask.value
            } catch {
                chunkContinuation.finish()
                await forwardTask.value
                throw error
            }
            completedResult = result
            failed = false
            await cleanupResources()

            let wireTools = result.toolCalls?.map {
                EngineWireToolCall(id: $0.id, functionName: $0.functionName, arguments: $0.arguments)
            }
            let updatedSnapshot = await currentEngineSnapshot()
            return EngineInferComplete(
                content: result.content,
                finishReason: result.finishReason,
                stopSequence: result.stopSequence,
                promptTokens: result.promptTokens,
                cachedPromptTokens: result.cachedPromptTokens,
                kvCacheBytesReused: result.kvCacheBytesReused,
                completionTokens: result.completionTokens,
                generatedCompletionTokens: result.generatedCompletionTokens,
                ttftMilliseconds: result.ttftMilliseconds,
                generationMilliseconds: result.generationMilliseconds,
                toolCalls: wireTools,
                modelHashObserved: result.modelHashObserved,
                settlementDisposition: result.settlementDisposition.rawValue,
                specDecodeDraftedTokens: result.specDecodeDraftedTokens,
                specDecodeAcceptedTokens: result.specDecodeAcceptedTokens,
                specDecodeGeneration: result.specDecodeGeneration,
                nativeMTPProposedTokens: result.nativeMTPProposedTokens,
                nativeMTPAcceptedTokens: result.nativeMTPAcceptedTokens,
                reasoningContent: result.reasoningContent,
                reasoningTokens: result.reasoningTokens,
                snapshot: updatedSnapshot
            )
        } catch let inferErr as EngineInferError {
            await cleanupResources()
            throw inferErr
        } catch let apiError as APIError {
            await cleanupResources()
            throw EngineInferError(
                status: apiError.status,
                message: apiError.message,
                type: apiError.type,
                code: apiError.code,
                retryable: apiError.retryableOverride,
                retryableOverride: apiError.retryableOverride,
                inferenceRan: apiError.inferenceRan,
                settlementRan: apiError.settlementRan
            )
        } catch is DrainCancelledError {
            await cleanupResources()
            throw EngineInferError(status: 503, message: "Engine draining", type: "server_error", code: "server_draining", retryable: true, inferenceRan: false)
        } catch is CancellationError {
            await cleanupResources()
            throw EngineInferError(status: 499, message: "Request cancelled", type: "cancelled", code: "request_cancelled", cancelled: true)
        } catch {
            await cleanupResources()
            throw EngineInferError(status: 500, message: error.localizedDescription, type: "server_error", code: "engine_inference_failed")
        }
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {
        FileHandle.standardError.write(Data(
            "malibu-engine controller detached epoch=\(controllerEpoch) keep_warm=\(keepWarm)\n".utf8
        ))
    }
}

private final class EngineChunkSeqCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var nextSeq: UInt64 = 1

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let current = nextSeq
        nextSeq &+= 1
        return current
    }
}
