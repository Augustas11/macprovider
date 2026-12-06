import ArgumentParser
import Foundation
import MacProviderCore

struct ServeLocalMLXLaunchPlan {
    let continuousBatchingPolicy: ContinuousBatchingPolicyLoadResult
    let autoServedSlots: AutoServedSlots.Plan?
    let rowsBeforePolicyCeiling: Int?
    let configuredSlotsForProvisional: Int?
    let startupPagedKVConfig: PagedKVConfig
    let smallMRouteStartupIdentity: String?
    let smallMRouteInputs: SmallMRoute.Inputs
    let appliedSmallMRoute: SmallMRoute
    let cbSelfCheckStore: ContinuousBatchingSelfCheckStore
    let smallMRouteVerdictRecorder: SmallMRouteVerdictRecorder?
    let authorizedSwitchModelIDs: [String]
    let targetAuthorities: [String: ModelRuntimeTargetAuthority]
    let switchMaxContextByTarget: [String: Int]
    let switchMaxBatchByTarget: [String: Int]
    let switchContextProvenanceModelIDs: Set<String>
    let memberCatalogKeys: [String: String]
}

extension ServeCommand {
    /// Computes continuous-batching slots, `ModelSwitchContext` memory bounds, `SmallMRoute` decision,
    /// and target switch authorities identically for monolith `serve` and `malibu-engine` (L9).
    static func prepareLocalMLXLaunchPlan(
        resolved: inout AppConfig,
        startupPreflight: ModelArtifactPreflightOutcome,
        staticInputs: AutotuneStaticInputs = AutotuneStaticInputs(),
        targetResolver: inout CachedModelArtifactResolver,
        noJoin: Bool = false
    ) async throws -> ServeLocalMLXLaunchPlan {
        let continuousBatchingPolicy = await Self.loadContinuousBatchingPolicy(
            catalogTrust: startupPreflight.catalogTrust,
            staticInputs: staticInputs
        )
        let policyEntries = continuousBatchingPolicy.selection.entries
        let currentPolicyKeys = Set([resolved.modelCatalogKey, resolved.model].compactMap { $0 })
        let emergencyOffOverride = ProcessInfo.processInfo.environment["MACPROVIDER_CB_EMERGENCY_OFF"] == "1"
            || (resolved.continuousBatchingExplicitlyConfigured && resolved.continuousBatching == .off)
        if !emergencyOffOverride,
           !resolved.pagedKVEnabledExplicitlyConfigured,
           resolved.pagedKV.errors.isEmpty {
            resolved.pagedKV.enabled = true
        }

        let catalogModelIDAlias = PoolModelServe.requestAlias(
            catalogModelID: resolved.modelCatalogModelID,
            poolModelID: resolved.poolModelID
        )
        let servedFitArtifactPath = startupPreflight.runtimeBinding?.loadPath ?? resolved.modelArtifactPath
        let servedConfigJSONData = servedFitArtifactPath.flatMap {
            try? Data(contentsOf: URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("config.json"))
        }
        let servedCatalogMinRAMGB = (try? AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        )).flatMap { catalog in
            [resolved.modelCatalogKey, resolved.modelCatalogModelID, resolved.model]
                .compactMap { $0 }
                .lazy
                .compactMap { ModelArtifactSignedRowResolver.lookup($0, in: catalog)?.1.minRAMGB }
                .first
        }
        let servedWeightsBytes = ProviderContextWorkflow.liveModelFacts(
            artifactPath: servedFitArtifactPath
        ).weightsBytes
        let startupLoadSHA256 = startupPreflight.runtimeBinding?.loadSHA256 ?? resolved.modelArtifactSHA256
        let startupMetallibSHA256 = ModelRuntime.nativeMTPRuntimeMetallibSHA256()

        var autoServedSlots: AutoServedSlots.Plan? = nil
        var rowsBeforePolicyCeiling: Int? = nil
        var configuredSlotsForProvisional: Int? = nil
        var allowInklingContextRaise = false

        let memoryGB = ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil).ramGB
        let configuredSlots = resolved.maxConcurrencyOverride
        configuredSlotsForProvisional = configuredSlots
        let servedContextTokens = ProviderCapacity(
            maxContextOverride: resolved.maxContextOverride,
            maxConcurrencyOverride: nil
        ).maxContextTokens
        let chip = MachineFingerprinter().sample().chip
        let fullContextFit = AutoServedSlots.memoryFitSlots(
            configJSONData: servedConfigJSONData,
            memoryGB: memoryGB,
            catalogMinRAMGB: servedCatalogMinRAMGB,
            contextTokens: servedContextTokens,
            weightsBytes: servedWeightsBytes,
            verifiedArtifactBinding: startupPreflight.runtimeBinding != nil
        )
        let pagedFit = AutoServedSlots.pagedFitSlots(
            configJSONData: servedConfigJSONData,
            memoryGB: memoryGB,
            catalogMinRAMGB: servedCatalogMinRAMGB,
            contextTokens: servedContextTokens,
            weightsBytes: servedWeightsBytes,
            verifiedArtifactBinding: startupPreflight.runtimeBinding != nil
        )
        let startupFamily = ModelRuntime.pagedKVModelCapabilities(
            modelID: resolved.model,
            configJSONData: servedConfigJSONData
        ).modelFamily
        let withheld = continuousBatchingPolicy.status == .liveVerified
            && continuousBatchingPolicy.selection.revokesRunningBuild(
                modelSHA256: startupLoadSHA256,
                modelFamily: startupFamily,
                metallibSHA256: startupMetallibSHA256
            )
        let plannedRows = AutotuneModelContextCap.plannedRowCount(
            tierConstant: AutotuneRecommendHardware.tierBatch(chip: chip, memoryGB: memoryGB),
            pagedFit: pagedFit,
            fullContextFit: fullContextFit,
            withheld: withheld,
            hardwareMemoryGB: memoryGB,
            catalogMinRAMGB: servedCatalogMinRAMGB
        )
        let policyCeiling = AutoServedSlots.policyServedSlotCeiling(
            continuousBatchingPolicy,
            modelKeys: currentPolicyKeys
        )
        let maxConcurrencySource = resolved.maxConcurrencySource
        let maxContextSource = resolved.maxContextSource
        let configuredDraftModel = resolved.draftModel
        let hasDraftConfigured = configuredDraftModel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let planInputs = { (ceiling: Int?) in AutoServedSlots.plan(
            configuredSlots: configuredSlots,
            source: maxConcurrencySource,
            draftConfigured: hasDraftConfigured,
            emergencyOff: emergencyOffOverride,
            provisionalPolicyEntry: AutoServedSlots.policyAuthorizesServedModel(
                continuousBatchingPolicy,
                modelKeys: currentPolicyKeys,
                emergencyOff: emergencyOffOverride
            ),
            recommendedSlots: {
                AutoServedSlots.recommendedSlots(
                    chip: chip,
                    memoryGB: memoryGB,
                    memoryFitCap: plannedRows
                )
            },
            memoryFitKnown: pagedFit != nil,
            policyCeiling: ceiling
        ) }
        let plan = planInputs(policyCeiling)
        rowsBeforePolicyCeiling = policyCeiling == nil ? plan.rows : planInputs(nil).rows
        resolved.maxConcurrencyOverride = plan.rows
        autoServedSlots = plan
        allowInklingContextRaise = !withheld
            && policyCeiling != 1
            && plan.ownerPinned == nil
            && plan.reason != "draft_model"
            && plan.reason != "emergency_off"

        if let root = resolved.modelArtifactRoot, root.hasPrefix("/") {
            targetResolver.durableRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        }
        NativeMTPAdmissionSidecar.registerOwnedModelStoreRoot(targetResolver.durableRoot)

        let switchTargetCatalog = await staticInputs.loadCandidateCatalog().value
        var memberCatalogKeys: [String: String] = [:]
        var switchTargets: [(ids: [String], recomputed: Int, slots: Int, poolTokens: Int)] = []
        let targetAuthorities = Self.localRuntimeTargetAuthorities(
            supportedModels: resolved.supportedModels,
            catalog: switchTargetCatalog,
            artifactResolver: targetResolver,
            onVerifiedTarget: { ids, row, artifact in
                if let key = ids.last {
                    for id in ids { memberCatalogKeys[id] = key; memberCatalogKeys[id.lowercased(with: nil)] = key }
                }
                guard maxContextSource == .recommendationApply else { return }
                let targetKeys = Set(ids)
                let targetCeiling = AutoServedSlots.policyServedSlotCeiling(
                    continuousBatchingPolicy,
                    modelKeys: targetKeys
                )
                let weights = artifact.sizeBytes > 0 ? UInt64(artifact.sizeBytes) : nil
                let draft = ProviderCapacity.servedDraftModel(configured: configuredDraftModel)
                let targetFamily = ModelRuntime.pagedKVModelCapabilities(
                    modelID: row.modelID,
                    configJSONData: artifact.configJSONData
                ).modelFamily
                let targetWithheld = continuousBatchingPolicy.status == .liveVerified
                    && continuousBatchingPolicy.selection.revokesRunningBuild(
                        modelSHA256: artifact.sha256,
                        modelFamily: targetFamily,
                        metallibSHA256: startupMetallibSHA256
                    )
                if maxConcurrencySource == .owner {
                    let pin = max(
                        1,
                        autoServedSlots?.ownerPinned
                            ?? ProviderCapacity.servedSlotCount(maxConcurrencyOverride: configuredSlotsForProvisional)
                    )
                    let slots = targetWithheld ? 1 : min(pin, ProviderCapacity.boundedServingRows(targetCeiling ?? Int.max))
                    let knobs = ModelSwitchContext.recomputedServeKnobs(
                        memoryGB: memoryGB,
                        modelID: row.modelID,
                        catalogMinRAMGB: row.minRAMGB,
                        configJSONData: artifact.configJSONData,
                        configSHA256: artifact.configSHA256,
                        draftModel: draft,
                        slots: slots,
                        modelWeightSizeBytes: weights
                    )
                    switchTargets.append((ids, knobs.context, knobs.slots, AutotuneModelContextCap.servePagedPoolTokens(
                        contextTokens: knobs.context,
                        rows: knobs.slots,
                        configJSONData: artifact.configJSONData,
                        verifiedConfigSHA256: artifact.configSHA256,
                        hardwareMemoryGB: memoryGB,
                        catalogMinRAMGB: row.minRAMGB,
                        weightsBytes: weights,
                        verifiedArtifactBinding: artifact.configSHA256 != nil
                    )))
                    return
                }
                let knobs = ModelSwitchContext.pagedSwitchKnobs(
                    chip: chip,
                    memoryGB: memoryGB,
                    modelID: row.modelID,
                    catalogMinRAMGB: row.minRAMGB,
                    configJSONData: artifact.configJSONData,
                    configSHA256: artifact.configSHA256,
                    draftModel: draft,
                    modelWeightSizeBytes: weights,
                    policyCeiling: targetCeiling,
                    withheld: targetWithheld,
                    emergencyOff: emergencyOffOverride
                )
                switchTargets.append((ids, knobs.context, knobs.slots, AutotuneModelContextCap.servePagedPoolTokens(
                    contextTokens: knobs.context,
                    rows: knobs.slots,
                    configJSONData: artifact.configJSONData,
                    verifiedConfigSHA256: artifact.configSHA256,
                    hardwareMemoryGB: memoryGB,
                    catalogMinRAMGB: row.minRAMGB,
                    weightsBytes: weights,
                    verifiedArtifactBinding: artifact.configSHA256 != nil
                )))
            }
        )

        let servedSlots = ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)
        let ramTierDefaultContext = ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil).maxContextTokens
        let startupBound = resolved.maxConcurrencySource == .owner
            ? ModelSwitchContext.startupBoundedContext(
                config: resolved,
                slots: servedSlots,
                memoryGB: memoryGB,
                configJSONData: servedConfigJSONData,
                catalogMinRAMGB: servedCatalogMinRAMGB,
                modelWeightSizeBytes: servedWeightsBytes
            )
            : ModelSwitchContext.pagedStartupBound(
                config: resolved,
                slots: servedSlots,
                memoryGB: memoryGB,
                configJSONData: servedConfigJSONData,
                catalogMinRAMGB: servedCatalogMinRAMGB,
                modelWeightSizeBytes: servedWeightsBytes,
                allowInklingRaise: allowInklingContextRaise,
                ramTierDefaultContext: ramTierDefaultContext
            )
        let switchMaxContextByTarget = ModelSwitchContext.serveContextsByTarget(
            config: resolved,
            configuredModelIDs: [resolved.model, catalogModelIDAlias].compactMap { $0 },
            targets: switchTargets.map { ($0.ids, $0.recomputed) },
            configuredContext: startupBound?.context
        )
        let switchMaxBatchByTarget = ModelSwitchContext.serveSlotsByTarget(
            config: resolved,
            configuredModelIDs: [resolved.model, catalogModelIDAlias].compactMap { $0 },
            targets: switchTargets.map { ($0.ids, $0.slots) },
            configuredSlots: startupBound?.slots ?? servedSlots
        )
        let switchContextProvenanceModelIDs = ModelSwitchContext.provenanceModelIDs(
            config: resolved,
            configuredModelIDs: [resolved.model, catalogModelIDAlias].compactMap { $0 },
            targets: switchTargets.map { ($0.ids, $0.recomputed) }
        )
        if let startupBound {
            if resolved.maxContextOverride == nil {
                resolved.maxContextSource = .ramTierDefault
            }
            if startupBound.slots != servedSlots {
                resolved.maxConcurrencyOverride = startupBound.slots
            }
            resolved.maxContextOverride = startupBound.context
        }
        let authorizedSwitchModelIDs = Self.localRuntimeTargetModelIDs(
            supportedModels: resolved.supportedModels,
            authorities: targetAuthorities
        )
        let startupLoadPath = startupPreflight.runtimeBinding?.loadPath ?? resolved.modelArtifactPath ?? resolved.model
        let localModelFamily = startupLoadPath.flatMap(ModelRuntime.localModelFamily)
        let finalContextTokens = ProviderCapacity(
            maxContextOverride: resolved.maxContextOverride,
            maxConcurrencyOverride: nil
        ).maxContextTokens
        let finalRows = ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)
        var poolTokens = AutotuneModelContextCap.servePagedPoolTokens(
            contextTokens: finalContextTokens,
            rows: finalRows,
            configJSONData: servedConfigJSONData,
            hardwareMemoryGB: memoryGB,
            catalogMinRAMGB: servedCatalogMinRAMGB,
            weightsBytes: servedWeightsBytes,
            verifiedArtifactBinding: startupPreflight.runtimeBinding != nil
        )
        for target in switchTargets {
            poolTokens = max(poolTokens, target.poolTokens)
        }
        let startupPagedKVConfig = resolved.pagedKV.withFamilyDefaults(modelFamily: localModelFamily ?? "").sizedToCover(
            contextTokens: poolTokens
        )
        let cbSelfCheckStore = ContinuousBatchingSelfCheckStore(configPath: resolved.configPath)
        let smallMRouteVerdictStore = SmallMRouteVerdictStore(selfCheckStore: cbSelfCheckStore)
        let smallMRouteStartupIdentity: String? = startupLoadSHA256.flatMap { sha -> String? in
            guard !sha.isEmpty, autoServedSlots != nil else { return nil }
            let machine = MachineFingerprinter().sample()
            return SmallMRouteVerdictStore.startupIdentity([
                "model": resolved.model ?? "",
                "load_path": startupLoadPath ?? "",
                "load_sha256": sha,
                "binary_version": CoordinatorClient.binaryVersion,
                "decode_path_digest": DecodePathIdentity.digest,
                "runtime_build": ContinuousBatchingSelfCheckKey.currentRuntimeBuild,
                "os_build": ContinuousBatchingSelfCheckKey.currentOSBuild,
                "chip": machine.chip,
                "ram_gb": String(machine.ramGB),
                "cb_policy": "\(continuousBatchingPolicy.status.rawValue)/\(continuousBatchingPolicy.policySHA256 ?? "none")",
                "cb_mode": "\(resolved.continuousBatching.rawValue)/\(resolved.continuousBatchingExplicitlyConfigured)",
                "rows": String(ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)),
                "owner_pinned": autoServedSlots?.ownerPinned.map(String.init) ?? "none",
                "queue_limit": resolved.continuousBatchQueueLimit.map(String.init) ?? "none",
                "max_context": resolved.maxContextOverride.map(String.init) ?? "none",
                "kv_bits": resolved.kvBitsOverride.map(String.init) ?? "none",
                "prefill_step_size": String(resolved.prefillStepSize),
                "cached_turns": String(resolved.continuousBatchingCachedTurns),
                "paged_kv": String(resolved.pagedKV.enabled),
                "paged_kv_pool": SmallMRouteVerdictStore.pagedKVPool(startupPagedKVConfig),
                "native_mtp_mode": resolved.nativeMTPMode.rawValue,
            ])
        }
        let startupModelIDs = Set([resolved.model, catalogModelIDAlias, resolved.modelCatalogKey].compactMap { $0?.lowercased() })
        let smallMRouteInputs = SmallMRoute.Inputs(
            continuousBatching: resolved.continuousBatching,
            continuousBatchingExplicitlyConfigured: resolved.continuousBatchingExplicitlyConfigured,
            nativeMTPMode: resolved.nativeMTPMode,
            nativeMTPAdmission: resolved.nativeMTPMode == .off ? .none : Self.nativeMTPAdmission(
                feedSidecarPath: startupPreflight.runtimeBinding?.nativeMTPAdmissionSidecarPath,
                loadPath: startupLoadPath,
                modelID: resolved.model,
                modelArtifactSHA256: resolved.modelArtifactSHA256
            ),
            draftConfigured: resolved.draftModel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
            shardGroupRole: false,
            autotuneCandidate: false,
            otherSwitchTargets: SmallMRoute.servesOtherModels(
                switchTargets: authorizedSwitchModelIDs,
                startupModelIDs: startupModelIDs,
                warmModels: resolved.warmModels
            ),
            selfCheckVerdict: smallMRouteStartupIdentity.map {
                smallMRouteVerdictStore.verdict(startupIdentity: $0, selfCheckStore: cbSelfCheckStore)
            } ?? .absent,
            stockOrderFallback: smallMRouteStartupIdentity.flatMap {
                smallMRouteVerdictStore.stockOrderFallback(startupIdentity: $0)
            },
            operatorForcesRowInvariant: resolved.smallMRouteRowInvariant,
            naxGPU: resolved.nativeMTPMode != .off && SmallMRoute.processNAXAvailable(),
            inheritedPartialSums: SmallMRoute.keepsInheritedPartialSums
        )
        let smallMRoute = SmallMRoute.decide(smallMRouteInputs)
        let appliedSmallMRoute = SmallMRoute.apply(smallMRoute.route, reason: smallMRoute.reason, mixed: smallMRoute.mixed)
        FileHandle.standardError.write(Data(SmallMRoute.event(
            SmallMRoute.Decision(
                route: appliedSmallMRoute,
                reason: appliedSmallMRoute == smallMRoute.route ? smallMRoute.reason : "already_applied",
                mixed: SmallMRoute.processMixed
            ),
            fields: smallMRouteInputs.logFields
        ).utf8))
        if let mismatch = SmallMRouteScope.processRouteMismatch(applied: appliedSmallMRoute) {
            FileHandle.standardError.write(Data((mismatch + "\n").utf8))
            throw ExitCode(2)
        }
        let smallMRouteVerdictRecorder: SmallMRouteVerdictRecorder? = {
            guard appliedSmallMRoute != .serialOnly,
                  let identity = smallMRouteStartupIdentity,
                  SmallMRoute.verdictDecidesNextStart(smallMRouteInputs) || SmallMRoute.processMixed
            else { return nil }
            return SmallMRouteVerdictRecorder(
                store: smallMRouteVerdictStore,
                selfCheckStore: cbSelfCheckStore,
                startupIdentity: identity,
                route: appliedSmallMRoute,
                inputs: smallMRouteInputs,
                log: { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
            )
        }()
        _ = (policyEntries, noJoin)
        return ServeLocalMLXLaunchPlan(
            continuousBatchingPolicy: continuousBatchingPolicy,
            autoServedSlots: autoServedSlots,
            rowsBeforePolicyCeiling: rowsBeforePolicyCeiling,
            configuredSlotsForProvisional: configuredSlotsForProvisional,
            startupPagedKVConfig: startupPagedKVConfig,
            smallMRouteStartupIdentity: smallMRouteStartupIdentity,
            smallMRouteInputs: smallMRouteInputs,
            appliedSmallMRoute: appliedSmallMRoute,
            cbSelfCheckStore: cbSelfCheckStore,
            smallMRouteVerdictRecorder: smallMRouteVerdictRecorder,
            authorizedSwitchModelIDs: authorizedSwitchModelIDs,
            targetAuthorities: targetAuthorities,
            switchMaxContextByTarget: switchMaxContextByTarget,
            switchMaxBatchByTarget: switchMaxBatchByTarget,
            switchContextProvenanceModelIDs: switchContextProvenanceModelIDs,
            memberCatalogKeys: memberCatalogKeys
        )
    }

    static func configureInitialCBSelfCheck(
        resolved: inout AppConfig,
        modelRuntime: ModelRuntime,
        plan: ServeLocalMLXLaunchPlan
    ) async -> ContinuousBatchingSelfCheckDriver.Provisional? {
        guard let autoPlan = plan.autoServedSlots else { return nil }
        let rows = ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)
        var served = min(autoPlan.initialServed, rows)
        if autoPlan.ownerPinned == nil, !(await modelRuntime.continuousBatchingCapableForServedSlots()) {
            served = 1
        }
        let provisionalModels = Set(
            plan.continuousBatchingPolicy.selection.entries.filter { $0.rollout != .off }.map(\.tuple.modelSHA256)
        )
        let provisional: ContinuousBatchingSelfCheckDriver.Provisional? = !provisionalModels.isEmpty
            ? .init(
                modelSHA256s: provisionalModels,
                slots: ProviderCapacity.servedSlotCount(maxConcurrencyOverride: plan.configuredSlotsForProvisional)
            )
            : nil
        let ownerPinned = autoPlan.ownerPinned
        let store = plan.cbSelfCheckStore
        let resolver: @Sendable (ContinuousBatchingSelfCheckTarget) -> ContinuousBatchingSelfCheckResolution? = { target in
            ContinuousBatchingSelfCheckResolution.resolve(
                store: store, target: target, ownerPinned: ownerPinned, provisional: provisional
            )
        }
        let effectiveRowsBeforeCeiling: Int? = rows < autoPlan.rows
            ? rows
            : (rows > autoPlan.rows ? plan.rowsBeforePolicyCeiling.map { max($0, rows) } ?? rows : plan.rowsBeforePolicyCeiling)
        await modelRuntime.configureServedSlots(
            managed: autoPlan.selfChecked,
            ownerPinned: ownerPinned,
            resolver: autoPlan.selfChecked ? resolver : nil,
            rowsBeforePolicyCeiling: effectiveRowsBeforeCeiling
        )
        if autoPlan.selfChecked,
           let target = await modelRuntime.continuousBatchingSelfCheckTarget(),
           let resolution = ContinuousBatchingSelfCheckResolution.resolve(
               store: store, target: target, ownerPinned: autoPlan.ownerPinned, provisional: provisional
           ) {
            served = resolution.servedSlots
            if let decision = store.decision(for: target.key) {
                plan.smallMRouteVerdictRecorder?.applied(key: target.key, decision: decision)
            }
            await modelRuntime.applyContinuousBatchingSelfCheck(resolution.state, servedSlots: served)
            await modelRuntime.setContinuousBatchingSelfCheckReport(resolution.report)
        } else {
            await modelRuntime.applyServedSlots(served)
        }
        resolved.maxConcurrencyOverride = served

        if plan.appliedSmallMRoute == .serialOnly {
            let stored = plan.smallMRouteStartupIdentity.flatMap {
                SmallMRouteVerdictStore(selfCheckStore: store).oneRowDecision(startupIdentity: $0, selfCheckStore: store)
            }
            let servedNow = ProviderCapacity.servedSlotCount(maxConcurrencyOverride: resolved.maxConcurrencyOverride)
            if let serialServed = await modelRuntime.applySerialOnlySelfCheck(
                stored: stored?.decision,
                key: stored?.key,
                servedSlots: SmallMRoute.serialOnlyServedSlots(
                    stored: stored?.decision, ownerPinned: autoPlan.ownerPinned, servedNow: servedNow
                )
            ), serialServed != servedNow {
                resolved.maxConcurrencyOverride = serialServed
            }
        }
        if plan.appliedSmallMRoute == .stockOrder,
           await modelRuntime.startupPagedKVAttachProbeFailed() {
            plan.smallMRouteVerdictRecorder?.stockOrderFailed(reason: SmallMRoute.stockOrderAttachFailed)
        }
        return provisional
    }
}
