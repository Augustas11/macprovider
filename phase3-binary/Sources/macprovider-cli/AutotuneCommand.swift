import ArgumentParser
import Darwin
import Foundation
import MacProviderCore

struct AutotuneCommand: AsyncParsableCommand {
    static let spec023RecommendationProbeContext = 4_000

    static let configuration = CommandConfiguration(
        commandName: "autotune",
        abstract: "Find the biggest feasible model for this Mac and recommend serve knobs.",
        subcommands: [AutotuneRecommendSimulateCommand.self, AutotuneDumpBakedSnapshotCommand.self]
    )

    @Option(help: "Target context in tokens.")
    var targetContext = 2000

    @Option(help: "Override default ordered model list as comma-separated HuggingFace model IDs (or signed catalog keys with --recommend). Operator order is preserved.")
    var candidateModels: String?

    @Option(help: "Trim the default list above this model size, e.g. 16B. Ignored when --candidate-models is set.")
    var maxModelSize: String?

    @Option(help: "Trim the default list below this model size, e.g. 7B. Ignored when --candidate-models is set.")
    var minModelSize: String?

    @Option(help: "Stage 2 KV-cache bit cells. Use 'unset' for no --kv-bits flag.")
    var kvBitsAxis = "unset,4,8"

    @Option(help: "Stage 2 max-batch cells.")
    var maxBatchAxis = "1,2"

    @Option(help: "Stage 2 max-context cells as absolute token caps. Empty means target-context only.")
    var maxContextAxis = ""

    @Option(help: "Stage 1 replicates per candidate.")
    var stage1Replicates = 1

    @Option(help: "Stage 2 replicates per knob cell.")
    var stage2Replicates = 3

    /// Path-dependent default (#742 / AC-3):
    /// - classic Stage 1/2 (SPEC-013): omitted → 60_000 ms
    /// - paid `--recommend` (SPEC-023): omitted → disabled (0); no 60s default
    /// Explicit `0` disables the ceiling on either path. Buyer-facing paid
    /// selection has a separate post-measurement ceiling below.
    @Option(name: .customLong("gate-ttft-ms"), help: "Maximum p95 TTFT in milliseconds for Stage 1/2 feasibility. 0 disables the ceiling. Classic autotune defaults to 60000 when omitted; --recommend has no TTFT default.")
    var gateTTFTMS: Int?

    @Option(name: .customLong("buyer-ttft-ceiling-ms"), help: "With --recommend, maximum measured p95 TTFT in milliseconds allowed for paid recommendation selection. 0 disables the paid selection ceiling.")
    var buyerTTFTCeilingMS = 0

    @Flag(help: "With --recommend, measure the selected model's largest interactive context before emitting or applying config.")
    var calibrateContext = false

    @Flag(help: "With --recommend, opt-in empirical max-batch calibration: measure the selected model's aggregate concurrent throughput before emitting or applying config.")
    var calibrateConcurrency = false

    @Option(name: .customLong("calibrate-concurrency-prompt-tokens"), help: "With --calibrate-concurrency, prompt tokens per probe request (default 1792; capped at the calibration context minus the reserve and completion).")
    var calibrateConcurrencyPromptTokens: Int?

    @Option(name: .customLong("calibrate-concurrency-completion-tokens"), help: "With --calibrate-concurrency, completion tokens per probe request (default 1024).")
    var calibrateConcurrencyCompletionTokens: Int?

    @Option(help: "Relative throughput tie band for TTFT tiebreak.")
    var tpsTieEpsilon = 0.02

    @Option(help: "Hard wall-clock budget in seconds.")
    var maxDuration = 7_200

    @Option(help: "Grace period in seconds for draining or stopping providers.")
    var drainGrace = 30

    @Option(help: "Local provider port for candidate probes.")
    var port = 18_080

    @Option(help: "SQLite database path.")
    var dbPath = Self.defaultDBPath

    @Option(help: "YAML config path for --apply. Defaults to ~/.config/macprovider/config.yaml.")
    var config: String?

    @Option(help: "Number of recent autotune runs to retain.")
    var retainRuns = 50

    @Flag(name: .customLong("json"), help: "Emit recommendation as JSON.")
    var emitJSON = false

    @Flag(help: "Recommend the best paid-yield model for this Mac from the signed/static market inputs.")
    var recommend = false

    @Flag(name: .customLong("submit-hardware-evidence"), inversion: .prefixedNo, help: "With --recommend, submit local autotune hardware evidence for stats verification when provider credentials are configured.")
    var submitHardwareEvidence = true

    @Flag(name: .customLong("require-hardware-evidence"), help: "With --recommend, fail before applying configuration when hardware evidence cannot be submitted.")
    var requireHardwareEvidence = false

    @Flag(help: "With --recommend, check whether the stored recommendation is fresh without benchmarking.")
    var freshnessCheck = false

    @Flag(
        name: .customLong("recover-hardware-admission"),
        help: "With --recommend, run corrective stranger recovery: drain the running provider, recommend/apply with required evidence submission, and restore the provider. Pending-trust resubmit uses --freshness-check --require-hardware-evidence instead."
    )
    var recoverHardwareAdmission = false

    @Flag(help: "With --recommend and --candidate-models, download and verify the exact signed model artifacts without loading or benchmarking them.")
    var prefetch = false

    @Flag(help: "With --recommend, emit a recommendation without applying config or updating recommendation state.")
    var checkOnly = false

    @Flag(help: "With --recommend and --apply (or --prefetch --prefetch-receipt), re-tune a stale recommendation over every signed row that fits this Mac and switch only to a strictly better admitted model.")
    var upgrade = false

    @Flag(help: "With --upgrade, run as the provider's unattended check: wait for this provider's stagger offset after a catalog release, and retry the same catalog and binary at most once a day.")
    var unattended = false

    /// The pid of the serve process that started this unattended check. The
    /// check stops nothing unless that process is the provider it would stop.
    @Option(name: .customLong("upgrade-parent-pid"), help: .private)
    var upgradeParentPID: Int32?

    @Flag(help: "With --recommend --check-only, emit model_recommendation_check_event.v1 progress frames before the final recommendation JSON.")
    var progressJSON = false

    @Flag(help: "With --recommend --check-only, evaluate only candidates with verified signed artifacts already present locally.")
    var installedOnly = false

    @Option(help: "Private cache staging root for --recommend --check-only progress runs.")
    var isolatedCacheRoot: String?

    @Option(help: "Private receipt path written by --prefetch and required by a cache-only constrained --apply.")
    var prefetchReceipt: String?

    @Option(name: .customLong("warm-set"), help: "With --recommend, also estimate whether this model fits in memory beside the recommended model, and with how much context and how many slots. Nothing is loaded; a running provider decides again when it loads the model (see models warm check).")
    var warmSet: String?

    @Flag(help: "Allow local donor-mode configuration for non-paid-yield rows.")
    var donorMode = false

    @Flag(help: "Write the final recommendation to config.yaml.")
    var apply = false

    @Flag(help: "Classic autotune: drain a live serve before tuning. `--recommend` always stops a live serve before probing; this flag is not required there.")
    var drain = false

    @Flag(help: "After draining a foreground serve process, restart it at exit.")
    var restartForeground = false

    @Flag(help: "Print the candidate plan and exit without serving.")
    var dryRun = false

    @Flag(help: "Re-render the latest persisted report and exit.")
    var reportOnly = false

    @Flag(name: [.short, .long], help: "Stream per-trial details to stderr.")
    var verbose = false

    static let defaultCandidates: [AutotuneCandidate] = [
        AutotuneCandidate(modelID: "mlx-community/Qwen2.5-32B-Instruct-4bit", sizeB: 32),
        AutotuneCandidate(modelID: "mlx-community/Qwen2.5-14B-Instruct-4bit", sizeB: 14),
        AutotuneCandidate(modelID: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit", sizeB: 7),
        AutotuneCandidate(modelID: "mlx-community/Llama-3.2-3B-Instruct-4bit", sizeB: 3),
        AutotuneCandidate(modelID: "mlx-community/Llama-3.2-1B-Instruct-4bit", sizeB: 1),
    ]

    static var defaultDBPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/macprovider/autotune.sqlite")
            .path
    }

    mutating func validate() throws {
        try validateBasicInputs()
        // Surface --candidate-models parse errors (e.g. empty cells from
        // typos like `a,,b`) at flag-parse time per FR-A.1 / FR-B.1
        // "reject invalid cells at flag-parse time." candidatePlan() is a
        // pure function; the call here is just a parse-time gate.
        // `--recommend` does not use the SPEC-013 default list, so a tight
        // `--max-model-size` must not fail closed against those 5 rows.
        if recommend {
            _ = try recommendCandidateModelFilter(catalog: nil)
            _ = try maxModelSize.map(Self.parseSizeB)
            _ = try minModelSize.map(Self.parseSizeB)
            if let minSize = try minModelSize.map(Self.parseSizeB),
               let maxSize = try maxModelSize.map(Self.parseSizeB),
               minSize > maxSize {
                throw ValidationError("--min-model-size must be <= --max-model-size")
            }
        } else {
            _ = try candidatePlan()
        }
    }

    func run() async throws {
        try await run(dependencies: .production)
    }

    /// `--warm-set`: the arithmetic estimate for that model beside the
    /// recommended one at its recommended context and slots; nil without the
    /// flag or a recommendation.
    func warmSetPlan(beside core: RecommendationCore?) -> AutotuneWarmSetPlan? {
        guard let warmSet, let core else { return nil }
        return AutotuneWarmSetPlan.compute(AutotuneWarmSetPlan.localInputs(
            primaryModelID: core.model,
            primaryLoadPath: core.modelArtifactPath,
            primaryContextTokens: core.knobs.maxContext,
            primarySlots: core.knobs.maxBatch,
            primaryVerified: core.modelArtifactSHA256 != nil,
            memberModelID: warmSet.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// `json` (one object) with a `warm_set` member set to `block` added
    /// last; `json` itself, byte for byte, when `block` is nil.
    static func addingWarmSet(_ block: String?, to json: String) -> String {
        guard let block, json.hasSuffix("}") else { return json }
        return String(json.dropLast()) + ",\"warm_set\":\(block)}"
    }

    func run(dependencies: AutotuneRunDependencies) async throws {
        let upgradeRunLock = try acquireUpgradeRunLock(dependencies: dependencies, at: dependencies.upgradeRunLockURL)
        defer { upgradeRunLock?.release() }
        if recommend {
            if recoverHardwareAdmission {
                try await runHardwareAdmissionRecovery()
                return
            }
            if freshnessCheck {
                try await runRecommendationFreshnessCheck()
                return
            }
            if prefetch {
                try await runRecommendationPrefetch()
                return
            }
            if upgrade, prefetchReceipt == nil {
                try await runModelUpgrade(dependencies: dependencies)
                return
            }
            if checkOnly {
                try await runAutotuneRecommendCheckOnly()
                return
            }
            // Paid recommendation loads candidate models into Metal. Stop an
            // existing provider before Stage 1 so a small-memory Mac never
            // holds the serving model and the probe model at the same time.
            // The non-mutating freshness, prefetch, and check-only paths have
            // already returned above and deliberately do not drain.
            // For two-step `--upgrade --prefetch-receipt`, sample live `/v1/status`
            // Native MTP qualification before stopping the provider.
            var preIsolationLocalNativeMTP: AutotuneModelUpgrade.LocalNativeMTPQualification?
            if upgrade,
               let port = (try? ConfigLoader.load(cli: CLIOverrides(configPath: config)))?.port,
               let status = try? await LocalStatusClient.fetch(port: port, timeoutSeconds: 2.0) {
                preIsolationLocalNativeMTP = AutotuneModelUpgrade.localNativeMTPQualification(fromStatus: status)
            }
            try await withRecommendLiveServeIsolation(dependencies: dependencies) {
                try await runAutotuneRecommend(
                    preIsolationLocalNativeMTP: preIsolationLocalNativeMTP,
                    liveProviderStoppedForIsolation: true
                )
            }
            return
        }

        let plan = try candidatePlan()

        if dryRun {
            printDryRun(plan)
            return
        }

        if reportOnly {
            FileHandle.standardError.write(Data(("autotune --report-only is a v2 feature.\n").utf8))
            throw ExitCode(2)
        }

        if let warning = plan.warning {
            dependencies.writeStderr("\(warning)\n")
        }

        let runID = dependencies.makeRunID()
        let startedAt = dependencies.now()
        let deadline = startedAt.addingTimeInterval(TimeInterval(maxDuration))
        let interruptFlag = dependencies.makeInterruptFlag()
        let signalSources = dependencies.installSignalSources(interruptFlag)
        defer {
            _ = signalSources
        }

        let machine = dependencies.machineFingerprint()
        let db = try dependencies.makeDB(dbPath)
        var recommendationJSON: String?
        var recipeHash: String?
        var applied = false
        var restoredConflict: ProviderConflict = .none

        let cancellationReason: () -> AutotuneCancellationReason? = {
            if interruptFlag.isSet() {
                return .interrupted
            }
            if dependencies.now() > deadline {
                return .budgetExhausted
            }
            return nil
        }

        func updateRun(
            endedAt: Date?,
            exitReason: AutotuneExitReason,
            recommendationJSON: String? = recommendationJSON,
            recipeHash: String? = recipeHash,
            applied: Bool = applied
        ) throws {
            try db.updateRun(
                runID: runID,
                endedAtUTC: endedAt.map(Self.iso8601UTC),
                recommendationJSON: recommendationJSON,
                recipeHash: recipeHash,
                applied: applied,
                exitReason: exitReason
            )
        }

        func emit(_ inputs: RecommendationInputs) throws -> EmittedRecommendation {
            let emitted = try dependencies.emitRecommendation(inputs)
            dependencies.writeStdout("\(emitted.terminalBlock)\n")
            if emitJSON {
                dependencies.writeStdout("\(emitted.jsonString)\n")
            }
            return emitted
        }

        let candidatesJSON = try Self.jsonString(plan.candidates)
        try db.insertRun(AutotuneRunRow(
            runID: runID,
            startedAtUTC: Self.iso8601UTC(startedAt),
            endedAtUTC: nil,
            specVersion: Self.specVersion,
            binaryVersion: machine.binaryVersion,
            machineRAMGB: machine.ramGB,
            machineChip: machine.chip,
            machineOSVersion: machine.osVersion,
            targetContext: targetContext,
            candidateModelsJSON: candidatesJSON,
            stage1Replicates: stage1Replicates,
            stage2Replicates: stage2Replicates,
            gateTTFTMS: resolvedGateTTFTMS(forRecommend: false),
            tpsTieEpsilon: tpsTieEpsilon,
            recommendationJSON: nil,
            recipeHash: nil,
            applied: false,
            exitReason: AutotuneExitReason.internalError.rawValue
        ))
        try db.applyRetentionInTransaction(retainRuns: retainRuns)

        defer {
            if restoredConflict != .none {
                _ = try? dependencies.restoreConflict(restoredConflict, restartForeground)
            }
        }

        do {
            if cancellationReason() == .interrupted {
                try updateRun(endedAt: nil, exitReason: .interrupted)
                throw ExitCode(130)
            }
            if cancellationReason() == .budgetExhausted {
                let endedAt = dependencies.now()
                let inputs = recommendationInputs(
                    plan: plan,
                    machine: machine,
                    runID: runID,
                    startedAt: startedAt,
                    endedAt: endedAt,
                    recommendation: nil,
                    infeasible: []
                )
                _ = try emit(inputs)
                try updateRun(endedAt: endedAt, exitReason: .budgetExhaustedNoModelSelected, recommendationJSON: nil, recipeHash: nil)
                throw ExitCode(1)
            }

            let conflict = try dependencies.detectConflict()
            if conflict != .none {
                guard drain else {
                    let endedAt = dependencies.now()
                    try updateRun(endedAt: endedAt, exitReason: .providerConflict, recommendationJSON: nil, recipeHash: nil)
                    dependencies.writeStderr("autotune: provider conflict: \(Self.describe(conflict)); rerun with --drain to stop it first.\n")
                    throw ExitCode(1)
                }
                // Round-1 audit J.1 MAJOR fix: drain failures (e.g. launchctl
                // bootout failure, foreground SIGTERM failure) are still a
                // conflict scenario and must classify as .providerConflict,
                // not .internalError. The prior code let drainConflict's
                // thrown errors fall through to the generic catch which
                // finalized as internal_error.
                let drainResult: ProviderDrainResult
                do {
                    drainResult = try dependencies.drainConflict(conflict, port, TimeInterval(drainGrace))
                } catch {
                    let endedAt = dependencies.now()
                    try updateRun(endedAt: endedAt, exitReason: .providerConflict, recommendationJSON: nil, recipeHash: nil)
                    dependencies.writeStderr("autotune: provider conflict: --drain failed: \(error)\n")
                    throw ExitCode(1)
                }
                if case .portStillOpen(let heldPort) = drainResult {
                    let endedAt = dependencies.now()
                    try updateRun(endedAt: endedAt, exitReason: .providerConflict, recommendationJSON: nil, recipeHash: nil)
                    dependencies.writeStderr("autotune: provider conflict: port \(heldPort) still open after --drain.\n")
                    throw ExitCode(1)
                }
                restoredConflict = conflict
            }

            let stage1: Stage1IteratorResult
            do {
                stage1 = try await dependencies.runStage1(AutotuneStage1Request(
                    db: db,
                    runID: runID,
                    candidates: plan.candidates,
                    candidatesBySize: Self.candidatesBySize(for: plan),
                    targetContext: targetContext,
                    gateTTFTMS: resolvedGateTTFTMS(forRecommend: false),
                    stage1Replicates: stage1Replicates,
                    port: port,
                    drainGrace: drainGrace,
                    cancellationReason: cancellationReason
                ))
            } catch let error as Stage1IteratorError {
                switch error {
                case .interrupted:
                    try updateRun(endedAt: nil, exitReason: .interrupted, recommendationJSON: nil, recipeHash: nil)
                    throw ExitCode(130)
                case .budgetExhaustedNoModelSelected:
                    let endedAt = dependencies.now()
                    let inputs = recommendationInputs(
                        plan: plan,
                        machine: machine,
                        runID: runID,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        recommendation: nil,
                        infeasible: []
                    )
                    _ = try emit(inputs)
                    try updateRun(endedAt: endedAt, exitReason: .budgetExhaustedNoModelSelected, recommendationJSON: nil, recipeHash: nil)
                    throw ExitCode(1)
                case .noFeasible(_, let trials, _):
                    let endedAt = dependencies.now()
                    let infeasible = Self.infeasibleEntries(
                        reasonsBySurfaceOrder: trials,
                        candidatesBySurfaceOrder: Self.candidatesBySize(for: plan) ?? plan.candidates
                    )
                    let inputs = recommendationInputs(
                        plan: plan,
                        machine: machine,
                        runID: runID,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        recommendation: nil,
                        infeasible: infeasible
                    )
                    _ = try emit(inputs)
                    try updateRun(endedAt: endedAt, exitReason: .noFeasible, recommendationJSON: nil, recipeHash: nil)
                    dependencies.writeStderr(Self.noFeasibleMessage(infeasible: infeasible))
                    throw ExitCode(1)
                case .preWarmIntegrityFailure(let model, let reason, _):
                    let endedAt = dependencies.now()
                    let inputs = recommendationInputs(
                        plan: plan,
                        machine: machine,
                        runID: runID,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        recommendation: nil,
                        infeasible: [InfeasibleEntry(model: model, rank: 1, reason: "pre-warm integrity: \(reason)")]
                    )
                    _ = try emit(inputs)
                    try updateRun(endedAt: endedAt, exitReason: .preWarmIntegrityFailure, recommendationJSON: nil, recipeHash: nil)
                    dependencies.writeStderr("autotune: pre-warm integrity failure for \(model): \(reason)\n")
                    throw ExitCode(1)
                default:
                    throw error
                }
            }

            let stage2: Stage2HillClimbResult
            do {
                stage2 = try await dependencies.runStage2(AutotuneStage2Request(
                    db: db,
                    runID: runID,
                    selectedModel: stage1.selectedModel,
                    kvBitsAxis: try Self.parseKvBitsAxis(kvBitsAxis),
                    maxBatchAxis: try Self.parsePositiveIntAxis(maxBatchAxis, flag: "--max-batch-axis"),
                    maxContextAxis: try Self.parseMaxContextAxis(maxContextAxis, targetContext: targetContext),
                    targetContext: targetContext,
                    gateTTFTMS: resolvedGateTTFTMS(forRecommend: false),
                    stage2Replicates: stage2Replicates,
                    tpsTieEpsilon: tpsTieEpsilon,
                    port: port,
                    drainGrace: drainGrace,
                    cancellationReason: cancellationReason
                ))
            } catch let error as Stage2HillClimbError {
                switch error {
                case .interrupted:
                    try updateRun(endedAt: nil, exitReason: .interrupted, recommendationJSON: nil, recipeHash: nil)
                    throw ExitCode(130)
                case .budgetExhaustedWithPartialRecommendation(let partial):
                    let endedAt = dependencies.now()
                    let recommendation = Self.recommendation(from: partial, targetContext: targetContext, partial: true)
                    let inputs = recommendationInputs(
                        plan: plan,
                        machine: machine,
                        runID: runID,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        recommendation: recommendation,
                        infeasible: []
                    )
                    let emitted = try emit(inputs)
                    recommendationJSON = emitted.jsonString
                    recipeHash = emitted.recipeHash
                    try updateRun(
                        endedAt: endedAt,
                        exitReason: .budgetExhaustedWithPartialRecommendation,
                        recommendationJSON: emitted.jsonString,
                        recipeHash: emitted.recipeHash
                    )
                    throw ExitCode(1)
                case .noFeasibleCell(let reason):
                    let endedAt = dependencies.now()
                    let inputs = recommendationInputs(
                        plan: plan,
                        machine: machine,
                        runID: runID,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        recommendation: nil,
                        infeasible: [InfeasibleEntry(model: stage1.selectedModel, rank: 1, reason: reason)]
                    )
                    _ = try emit(inputs)
                    try updateRun(endedAt: endedAt, exitReason: .noFeasible, recommendationJSON: nil, recipeHash: nil)
                    throw ExitCode(1)
                }
            }

            // Round-1 audit B.1 MAJOR fix: poll cancellation after Stage 2
            // returns to catch SIGINT/SIGTERM that arrived between the last
            // Stage 2 cell boundary and recommendation emission. Without
            // this poll, an interrupt in this window would still apply
            // config and finalize as .ok.
            if cancellationReason() == .interrupted {
                try updateRun(endedAt: nil, exitReason: .interrupted, recommendationJSON: nil, recipeHash: nil)
                throw ExitCode(130)
            }

            let endedAt = dependencies.now()
            let recommendation = Self.recommendation(from: stage2, targetContext: targetContext, partial: false)
            let inputs = recommendationInputs(
                plan: plan,
                machine: machine,
                runID: runID,
                startedAt: startedAt,
                endedAt: endedAt,
                recommendation: recommendation,
                infeasible: []
            )
            let emitted = try emit(inputs)
            recommendationJSON = emitted.jsonString
            recipeHash = emitted.recipeHash

            if apply {
                // Round-1 audit B.1 MAJOR fix (continued): re-poll before
                // applyConfig so an interrupt that arrived during emission
                // does not still write to disk.
                if cancellationReason() == .interrupted {
                    try updateRun(endedAt: nil, exitReason: .interrupted, recommendationJSON: nil, recipeHash: nil)
                    throw ExitCode(130)
                }
                do {
                    let result = try dependencies.applyConfig(recommendation, endedAt, config)
                    applied = true
                    dependencies.writeStdout("\(result.summary)\n")
                    if !drain {
                        dependencies.writeStderr("\(RecommendationEmitter.launchdRestartHint())\n")
                    }
                } catch {
                    applied = false
                    dependencies.writeStderr("autotune: apply failed; recommendation remains valid: \(error)\n")
                }
            }

            try updateRun(
                endedAt: endedAt,
                exitReason: .ok,
                recommendationJSON: emitted.jsonString,
                recipeHash: emitted.recipeHash,
                applied: applied
            )
        } catch let exit as ExitCode {
            throw exit
        } catch {
            try? updateRun(endedAt: dependencies.now(), exitReason: .internalError, recommendationJSON: nil, recipeHash: nil, applied: false)
            throw error
        }
    }

    func candidatePlan() throws -> AutotunePlan {
        if let candidateModels, !candidateModels.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let models = try Self.parseCSVStrict(candidateModels, flag: "--candidate-models")
            guard !models.isEmpty else {
                throw ValidationError("--candidate-models must contain at least one model id")
            }
            let warning: String? = (maxModelSize != nil || minModelSize != nil)
                ? "warning: --candidate-models supplied; ignoring --max-model-size/--min-model-size"
                : nil
            return AutotunePlan(candidates: models, source: .explicit, warning: warning)
        }

        let maxSize = try maxModelSize.map(Self.parseSizeB)
        let minSize = try minModelSize.map(Self.parseSizeB)
        if let minSize, let maxSize, minSize > maxSize {
            throw ValidationError("--min-model-size must be <= --max-model-size")
        }

        let filtered = Self.defaultCandidates.filter { candidate in
            if let maxSize, candidate.sizeB > maxSize {
                return false
            }
            if let minSize, candidate.sizeB < minSize {
                return false
            }
            return true
        }
        guard !filtered.isEmpty else {
            throw ValidationError("model-size filters removed every default candidate")
        }
        return AutotunePlan(candidates: filtered.map(\.modelID), source: .defaultList, warning: nil)
    }

    /// When `--candidate-models` is set, `--recommend` probes only catalog rows
    /// whose catalog key or HuggingFace `model_id` appears in the operator list.
    /// Resolve both forms to model IDs once the signed catalog is available. Otherwise
    /// `--max-model-size` / `--min-model-size` trim signed catalog rows by the
    /// first `N`/`N.N`+`B` token in the model id (e.g. `30B` in `...-30B-A3B-...`).
    func recommendCandidateModelFilter(catalog: CandidateCatalog?) throws -> Set<String>? {
        if let candidateModels, !candidateModels.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let models = try Self.parseCSVStrict(candidateModels, flag: "--candidate-models")
            guard !models.isEmpty else {
                throw ValidationError("--candidate-models must contain at least one model id")
            }
            if catalog != nil, maxModelSize != nil || minModelSize != nil {
                FileHandle.standardError.write(
                    Data("warning: --candidate-models supplied; ignoring --max-model-size/--min-model-size\n".utf8)
                )
            }
            guard let catalog else { return Set(models) }
            return try Self.resolveCandidateModelIDs(Set(models), catalog: catalog)
        }
        guard maxModelSize != nil || minModelSize != nil else {
            return nil
        }
        guard let catalog else {
            return nil
        }
        let maxSize = try maxModelSize.map(Self.parseSizeB)
        let minSize = try minModelSize.map(Self.parseSizeB)
        if let minSize, let maxSize, minSize > maxSize {
            throw ValidationError("--min-model-size must be <= --max-model-size")
        }
        var allowed = Set<String>()
        var skippedUnparsed: [String] = []
        for row in catalog.rows.values {
            guard let size = Self.inferredSizeB(fromModelID: row.modelID) else {
                skippedUnparsed.append(row.modelID)
                continue
            }
            if let maxSize, size > maxSize { continue }
            if let minSize, size < minSize { continue }
            allowed.insert(row.modelID)
        }
        if !skippedUnparsed.isEmpty {
            FileHandle.standardError.write(
                Data(
                    "warning: --max-model-size/--min-model-size skipped catalog rows with no parseable size token: \(skippedUnparsed.sorted().joined(separator: ", "))\n".utf8
                )
            )
        }
        guard !allowed.isEmpty else {
            throw ValidationError("model-size filters removed every signed catalog candidate")
        }
        return allowed
    }

    static func resolveCandidateModelIDs(_ entries: Set<String>, catalog: CandidateCatalog) throws -> Set<String> {
        var modelIDs = Set<String>()
        var unmatched: [String] = []
        for entry in entries.sorted() {
            let matches = catalog.rows.filter { $0.key == entry || $0.value.modelID == entry }
            if matches.isEmpty {
                unmatched.append(entry)
            } else {
                modelIDs.formUnion(matches.values.map(\.modelID))
            }
        }
        guard unmatched.isEmpty else {
            throw ValidationError("--candidate-models: no signed catalog row matches: \(unmatched.joined(separator: ", "))")
        }
        return modelIDs
    }

    /// First standalone `N`/`N.N`+`B` token in a HuggingFace id. `A3B` MoE
    /// expert counts are ignored because they sit behind a letter.
    static func inferredSizeB(fromModelID modelID: String) -> Double? {
        let pattern = #"(?:^|[^0-9A-Za-z])([0-9]+(?:\.[0-9]+)?)[Bb](?:$|[^0-9A-Za-z])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(modelID.startIndex..., in: modelID)
        guard let match = regex.firstMatch(in: modelID, options: [], range: range),
              match.numberOfRanges >= 2,
              let capture = Range(match.range(at: 1), in: modelID)
        else {
            return nil
        }
        return Double(modelID[capture])
    }

    static let specVersion = "SPEC-013 v0.3"

    static func candidatesBySize(for plan: AutotunePlan) -> [String]? {
        switch plan.source {
        case .defaultList:
            let selected = Set(plan.candidates)
            return defaultCandidates
                .filter { selected.contains($0.modelID) }
                .sorted { $0.sizeB < $1.sizeB }
                .map(\.modelID)
        case .explicit:
            // Round-1 audit M.1 CRITICAL fix: operator overrides have no
            // size metadata in v1, so pass the input order EXPLICITLY as
            // the error-surface order. This preserves the LOCKED Stage 7
            // iterator's nil-fallback semantics (reversed) while letting
            // operator-override runs surface infeasibles in the order the
            // operator typed them. The LOCKED fallback is never triggered
            // from production code now.
            return plan.candidates
        }
    }

    private func recommendationInputs(
        plan: AutotunePlan,
        machine: MachineFingerprint,
        runID: String,
        startedAt: Date,
        endedAt: Date,
        recommendation: RecommendationCore?,
        infeasible: [InfeasibleEntry]
    ) -> RecommendationInputs {
        RecommendationInputs(
            specVersion: Self.specVersion,
            runID: runID,
            startedAt: startedAt,
            endedAt: endedAt,
            machine: machine,
            targetContext: targetContext,
            candidateModels: plan.candidates,
            stage1Replicates: stage1Replicates,
            stage2Replicates: stage2Replicates,
            gateTTFTMS: resolvedGateTTFTMS(forRecommend: false),
            tpsTieEpsilon: tpsTieEpsilon,
            recommendation: recommendation,
            infeasible: infeasible,
            dbPath: dbPath
        )
    }

    /// Resolve the TTFT feasibility ceiling.
    /// - `0` means disabled (explicit or paid-path default).
    /// - Classic Stage 1/2 keeps SPEC-013's 60s default when the flag is omitted.
    /// - Paid `--recommend` never inherits that 60s default (#742 AC-3).
    private func resolvedGateTTFTMS(forRecommend: Bool) -> Int {
        if let gateTTFTMS { return gateTTFTMS }
        return forRecommend ? 0 : 60_000
    }

    private static func recommendation(
        from stage2: Stage2HillClimbResult,
        targetContext: Int,
        partial: Bool
    ) -> RecommendationCore {
        RecommendationCore(
            model: stage2.selectedModel,
            targetContext: targetContext,
            knobs: stage2.winningKnobs,
            tpsMedian: stage2.medianTPS,
            ttftP95MS: stage2.p95TTFTMS,
            replicates: stage2.replicates,
            partial: partial
        )
    }

    private static func infeasibleEntries(
        reasonsBySurfaceOrder: [String],
        candidatesBySurfaceOrder: [String]
    ) -> [InfeasibleEntry] {
        zip(candidatesBySurfaceOrder, reasonsBySurfaceOrder).enumerated().map { index, pair in
            InfeasibleEntry(model: pair.0, rank: index + 1, reason: pair.1)
        }
    }

    private static func noFeasibleMessage(infeasible: [InfeasibleEntry]) -> String {
        var lines = ["autotune: no candidate fits this Mac."]
        for entry in infeasible {
            let label = entry.rank == 1 ? "\(Self.shortModelLabel(entry.model)) (smallest)" : Self.shortModelLabel(entry.model)
            lines.append("  \(label): \(entry.reason)")
        }
        lines.append("hint: lower --target-context or pass --candidate-models with a smaller model.")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func shortModelLabel(_ model: String) -> String {
        if let candidate = defaultCandidates.first(where: { $0.modelID == model }) {
            return "\(Int(candidate.sizeB))B"
        }
        return model
    }

    private static func describe(_ conflict: ProviderConflict) -> String {
        switch conflict {
        case .none:
            return "none"
        case .launchdManaged(let pid):
            return "launchd-managed\(pid.map { " pid \($0)" } ?? "")"
        case .foreground(let pid, _):
            return "foreground-PID-\(pid)"
        }
    }

    private static func jsonString(_ strings: [String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: strings, options: [])
        return String(decoding: data, as: UTF8.self)
    }

    private static func iso8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    func printDryRun(_ plan: AutotunePlan) {
        if let warning = plan.warning {
            FileHandle.standardError.write(Data(("\(warning)\n").utf8))
        }
        for line in dryRunLines(plan) {
            print(line)
        }
    }

    /// Builds the dry-run line list for stdout. Exposed so tests can assert
    /// content (especially candidate order) without capturing stdout.
    func dryRunLines(_ plan: AutotunePlan) -> [String] {
        var lines: [String] = []
        lines.append("autotune: dry run")
        lines.append("autotune: target_context=\(targetContext)")
        lines.append("autotune: candidates (\(plan.source.description)):")
        for (index, model) in plan.candidates.enumerated() {
            lines.append("  \(index + 1). \(model)")
        }
        lines.append("autotune: stage1_replicates=\(stage1Replicates) stage2_replicates=\(stage2Replicates)")
        let classicGate = resolvedGateTTFTMS(forRecommend: false)
        lines.append("autotune: gate_ttft_ms=\(classicGate == 0 ? "disabled" : String(classicGate)) tps_tie_epsilon=\(tpsTieEpsilon)")
        lines.append("autotune: kv_bits_axis=\(kvBitsAxis) max_batch_axis=\(maxBatchAxis) max_context_axis=\(maxContextAxis.isEmpty ? "<target-context>" : maxContextAxis)")
        lines.append("autotune: port=\(port) db_path=\(dbPath) retain_runs=\(retainRuns)")
        lines.append("[dry-run] would evaluate Stage 1 candidates in this order and then hill-climb knobs only within the first feasible model.")
        return lines
    }

    private func validateBasicInputs() throws {
        guard targetContext > 0 else {
            throw ValidationError("--target-context must be >= 1")
        }
        guard stage1Replicates >= 1 else {
            throw ValidationError("--stage1-replicates must be >= 1")
        }
        guard stage2Replicates >= 1 else {
            throw ValidationError("--stage2-replicates must be >= 1")
        }
        if let gateTTFTMS, gateTTFTMS < 0 {
            throw ValidationError("--gate-ttft-ms must be >= 0 (0 disables the TTFT feasibility ceiling)")
        }
        guard buyerTTFTCeilingMS >= 0 else {
            throw ValidationError("--buyer-ttft-ceiling-ms must be >= 0 (0 disables the paid selection ceiling)")
        }
        if buyerTTFTCeilingMS > 0 && !recommend {
            throw ValidationError("--buyer-ttft-ceiling-ms requires --recommend")
        }
        if calibrateContext && !recommend {
            throw ValidationError("--calibrate-context requires --recommend")
        }
        if calibrateContext && (checkOnly || prefetch || freshnessCheck) {
            throw ValidationError("--calibrate-context cannot be combined with --check-only, --prefetch, or --freshness-check")
        }
        if calibrateConcurrency && !recommend {
            throw ValidationError("--calibrate-concurrency requires --recommend")
        }
        if calibrateConcurrency && (checkOnly || prefetch || freshnessCheck) {
            throw ValidationError("--calibrate-concurrency cannot be combined with --check-only, --prefetch, or --freshness-check")
        }
        for (flag, value) in [
            ("--calibrate-concurrency-prompt-tokens", calibrateConcurrencyPromptTokens),
            ("--calibrate-concurrency-completion-tokens", calibrateConcurrencyCompletionTokens),
        ] {
            guard let value else { continue }
            if !calibrateConcurrency {
                throw ValidationError("\(flag) requires --calibrate-concurrency")
            }
            if value < 1 {
                throw ValidationError("\(flag) must be >= 1")
            }
        }
        guard tpsTieEpsilon >= 0 else {
            throw ValidationError("--tps-tie-epsilon must be >= 0")
        }
        if freshnessCheck && !recommend {
            throw ValidationError("--freshness-check requires --recommend")
        }
        if recoverHardwareAdmission && !recommend {
            throw ValidationError("--recover-hardware-admission requires --recommend")
        }
        if recoverHardwareAdmission && freshnessCheck {
            throw ValidationError("--recover-hardware-admission cannot be combined with --freshness-check")
        }
        if recoverHardwareAdmission && prefetch {
            throw ValidationError("--recover-hardware-admission cannot be combined with --prefetch")
        }
        if recoverHardwareAdmission && !submitHardwareEvidence {
            throw ValidationError("--recover-hardware-admission cannot be combined with --no-submit-hardware-evidence")
        }
        if prefetch && !recommend {
            throw ValidationError("--prefetch requires --recommend")
        }
        if let warmSet {
            if !recommend { throw ValidationError("--warm-set requires --recommend") }
            if prefetch || freshnessCheck || recoverHardwareAdmission {
                throw ValidationError("--warm-set cannot be combined with --prefetch, --freshness-check, or --recover-hardware-admission")
            }
            if warmSet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("--warm-set needs a model")
            }
        }
        if prefetch && freshnessCheck {
            throw ValidationError("--prefetch cannot be combined with --freshness-check")
        }
        if prefetch && apply {
            throw ValidationError("--prefetch cannot be combined with --apply")
        }
        if prefetch && donorMode {
            throw ValidationError("--prefetch cannot be combined with --donor-mode")
        }
        if prefetch && candidateModels == nil && !upgrade {
            throw ValidationError("--prefetch requires an explicit --candidate-models allowlist")
        }
        if prefetch && prefetchReceipt == nil {
            throw ValidationError("--prefetch requires --prefetch-receipt")
        }
        if prefetchReceipt != nil && !prefetch && !apply {
            throw ValidationError("--prefetch-receipt requires --prefetch or --apply")
        }
        if prefetchReceipt != nil && !recommend {
            throw ValidationError("--prefetch-receipt requires --recommend")
        }
        if prefetchReceipt != nil && apply && candidateModels == nil && !upgrade {
            throw ValidationError("cache-only --apply requires an explicit --candidate-models allowlist")
        }
        if upgrade {
            guard recommend else {
                throw ValidationError("--upgrade requires --recommend")
            }
            guard apply || prefetch else {
                throw ValidationError("--upgrade requires --apply or --prefetch")
            }
            if candidateModels != nil {
                throw ValidationError("--upgrade plans its own candidates and cannot be combined with --candidate-models")
            }
            if checkOnly || freshnessCheck || recoverHardwareAdmission || calibrateContext || calibrateConcurrency {
                throw ValidationError("--upgrade cannot be combined with --check-only, --freshness-check, --recover-hardware-admission, or calibration")
            }
            if donorMode && prefetchReceipt == nil {
                throw ValidationError("--upgrade --donor-mode requires --prefetch-receipt")
            }
        }
        if unattended && (!upgrade || !apply || prefetchReceipt != nil) {
            throw ValidationError("--unattended requires --upgrade --apply without --prefetch-receipt")
        }
        if unattended != (upgradeParentPID != nil) {
            throw ValidationError("--unattended and --upgrade-parent-pid are used together")
        }
        if checkOnly && !recommend {
            throw ValidationError("--check-only requires --recommend")
        }
        if checkOnly && (apply || prefetch || freshnessCheck || recoverHardwareAdmission) {
            throw ValidationError("--check-only cannot be combined with mutating or recovery recommendation modes")
        }
        if checkOnly && submitHardwareEvidence {
            throw ValidationError("--check-only requires --no-submit-hardware-evidence")
        }
        if progressJSON && !checkOnly {
            throw ValidationError("--progress-json requires --check-only")
        }
        if installedOnly && !checkOnly {
            throw ValidationError("--installed-only requires --check-only")
        }
        if let isolatedCacheRoot {
            guard checkOnly else {
                throw ValidationError("--isolated-cache-root requires --check-only")
            }
            guard isolatedCacheRoot.hasPrefix("/") else {
                throw ValidationError("--isolated-cache-root must be an absolute path")
            }
        }
        if requireHardwareEvidence && !recommend {
            throw ValidationError("--require-hardware-evidence requires --recommend")
        }
        if requireHardwareEvidence && !submitHardwareEvidence {
            throw ValidationError("--require-hardware-evidence cannot be combined with --no-submit-hardware-evidence")
        }
        guard maxDuration > 0 else {
            throw ValidationError("--max-duration must be > 0")
        }
        guard drainGrace >= 0 else {
            throw ValidationError("--drain-grace must be >= 0")
        }
        guard port > 0 && port <= 65_535 else {
            throw ValidationError("--port must be in 1...65535")
        }
        guard retainRuns >= 1 else {
            throw ValidationError("--retain-runs must be >= 1")
        }
        _ = try Self.parseKvBitsAxis(kvBitsAxis)
        _ = try Self.parsePositiveIntAxis(maxBatchAxis, flag: "--max-batch-axis")
        _ = try Self.parseMaxContextAxis(maxContextAxis, targetContext: targetContext)
    }

    /// Runs a benchmarking recommendation with exclusive ownership of the
    /// provider port and model residency. A launchd guard is armed before
    /// bootout so abrupt process death still restores service.
    func withRecommendLiveServeIsolation(
        dependencies: AutotuneRunDependencies,
        startLaunchdRestoreGuard: (ProviderConflict) throws -> ProviderLaunchdRestoreGuard? = {
            try ProviderDrainer().startLaunchdCrashRestoreGuard(for: $0)
        },
        operation: () async throws -> Void
    ) async throws {
        let conflict = try dependencies.detectConflict()
        guard conflict != .none else {
            try await operation()
            return
        }

        let interruptFlag = dependencies.makeInterruptFlag()
        let signalSources = dependencies.installSignalSources(interruptFlag)
        defer { _ = signalSources }

        let restoreGuard = try startLaunchdRestoreGuard(conflict)
        dependencies.writeStderr(
            "autotune: stopping the live provider first so this Mac does not load two models at once.\n"
        )

        var primaryError: Error?
        var drainCompleted = false
        var portStillOpen = false
        do {
            let drainResult = try dependencies.drainConflict(conflict, port, TimeInterval(drainGrace))
            drainCompleted = true
            if case .portStillOpen(let heldPort) = drainResult {
                portStillOpen = true
                primaryError = ValidationError(
                    "live provider still occupies port \(heldPort) after stop; quit Malibu and retry"
                )
            } else if interruptFlag.isSet() {
                primaryError = ExitCode(130)
            } else {
                do {
                    try await operation()
                } catch {
                    primaryError = error
                }
            }
        } catch {
            primaryError = ValidationError("could not stop the live provider: \(error)")
        }

        // A returned launchd drain result means bootout succeeded even when
        // the port stayed occupied. Restore in that partial-stop case too.
        // For a foreground process, only restart after a fully drained result;
        // restarting while its port is still held could create a duplicate.
        let shouldRestore: Bool
        switch conflict {
        case .none:
            shouldRestore = false
        case .launchdManaged:
            shouldRestore = drainCompleted
        case .foreground:
            shouldRestore = drainCompleted && !portStillOpen
        }

        var restoreError: Error?
        if shouldRestore {
            do {
                // An upgrade restarts a foreground provider too: on a keep or
                // a failure it serves the unchanged config (the incumbent).
                _ = try dependencies.restoreConflict(conflict, !apply || upgrade)
                restoreGuard?.dismiss()
            } catch {
                restoreError = error
            }
        }

        if let restoreError {
            if let primaryError {
                dependencies.writeStderr("autotune recommend failed before provider restoration: \(primaryError)\n")
            }
            dependencies.writeStderr(
                "autotune: could not restart the provider after recommend: \(restoreError)\n"
            )
            throw restoreError
        }
        if let primaryError {
            throw primaryError
        }
    }

    private func runAutotuneRecommend(
        upgradeReceipt: AutotuneArtifactPrefetchReceipt? = nil,
        upgradeKeep: AutotuneModelUpgrade.RunKeep? = nil,
        upgradeAcceleration: AutotuneModelUpgrade.AccelerationAdmissions? = nil,
        upgradeLeaseHeld: (() -> Bool)? = nil,
        preIsolationLocalNativeMTP: AutotuneModelUpgrade.LocalNativeMTPQualification? = nil,
        liveProviderStoppedForIsolation: Bool = false
    ) async throws {
        // ARCH-M-1 orphan-child fix: become process-group leader BEFORE
        // spawning any CandidateProviderRunner subprocess. Combined with the
        // cascading signal handler below, this lets the caller (App) send
        // one `killpg(cliPid, SIGTERM)` and cleanly tear down every
        // `serve --no-join` grandchild alongside this process.
        _ = autotuneBecomeProcessGroupLeader()
        let interruptFlag = AutotuneInterruptFlag()
        let signalSources = AutotuneSignalSources(flag: interruptFlag, cascadeToProcessGroup: true)
        defer { _ = signalSources }
        let recommendationDeadline = Date().addingTimeInterval(TimeInterval(maxDuration))
        func recommendationDeadlineExceeded() -> Bool {
            Date() > recommendationDeadline
        }
        // Either opt-in calibration defers recommendation-state/config mutation
        // until AFTER the measurement completes, so a mid-calibration failure
        // (probe, baseline, interrupt, deadline) fails closed without touching
        // state or config, leaving the tier-constant recommendation intact.
        let calibrationActive = calibrateContext || calibrateConcurrency

        let staticInputs = AutotuneStaticInputs()
        let inputs = await staticInputs.loadRecommendationInputs()
        let demand = inputs.demand
        let catalog = inputs.candidate
        let rateCard = inputs.rateCard

        let fingerprint = MachineFingerprinter().sample()
        let resolvedConfig = try? ConfigLoader.load(cli: CLIOverrides(configPath: config))
        // #1689: the draft term comes from the file serve reads, not this
        // shell's environment. ConfigApplier re-reads it under the config lock
        // right before writing, so a draft model added during the run caps too.
        let draftModel = try Self.recommendDraftModel(configPath: config, failClosed: apply)
        let secret = try AutotuneHMACSecretStore(path: AutotuneHMACSecretStore.defaultPath).loadOrCreate()
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: resolvedConfig?.providerID)
        let hardware = AutotuneRecommendHardware(fingerprint: fingerprint, hmacIdentity: identity)
        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes)
        var candidateModelFilter = try recommendCandidateModelFilter(catalog: catalog.value)
        let receipt: AutotuneArtifactPrefetchReceipt?
        if let upgradeReceipt {
            receipt = upgradeReceipt
        } else if let prefetchReceipt {
            receipt = try AutotuneArtifactPrefetchReceipt.load(
                from: URL(fileURLWithPath: ConfigLoader.expandTilde(prefetchReceipt))
            )
        } else {
            receipt = nil
        }
        let prefetchedArtifacts: [String: PrefetchedModelArtifact]?
        if let receipt {
            let validated = try receipt.validatedArtifacts(
                candidateCatalog: catalog.value,
                candidateCatalogSHA256: catalogSHA
            )
            let receiptModelIDs = Set(validated.values.map(\.modelID))
            // SPEC-023-R029: an upgrade benchmarks exactly the receipt's rows.
            if upgrade {
                candidateModelFilter = receiptModelIDs
            }
            guard candidateModelFilter == receiptModelIDs else {
                throw ValidationError("--candidate-models must exactly match the prefetch receipt")
            }
            prefetchedArtifacts = validated
        } else {
            prefetchedArtifacts = nil
        }
        let upgradeIncumbentKey: String?
        if upgrade {
            guard receipt != nil else {
                throw ValidationError("model upgrade requires prefetched, verified artifacts")
            }
            upgradeIncumbentKey = AutotuneModelUpgrade.incumbentCatalogKey(config: resolvedConfig, catalog: catalog.value)
            if upgradeIncumbentKey == nil, !donorMode {
                throw ValidationError("model upgrade: the configured model has no signed catalog row")
            }
        } else {
            upgradeIncumbentKey = nil
        }
        // R029 step 6: on every exit after this point, remove what this run
        // downloaded except the incumbent and an applied target. The
        // in-process upgrade owns that cleanup itself (`upgradeKeep`), so it
        // also covers the exits before this point.
        let upgradeRunKeep = upgradeKeep ?? AutotuneModelUpgrade.RunKeep(Set(upgradeIncumbentKey.map { [$0] } ?? []))
        let configPathForCleanup = config
        defer {
            if upgrade, upgradeKeep == nil, let receipt, upgradeIncumbentKey != nil {
                let configured = AutotuneModelUpgrade.configuredCatalogKey(configPath: configPathForCleanup, catalog: catalog.value)
                AutotuneModelUpgrade.removeUnselectedRunDownloads(
                    receipt.artifacts,
                    keepModelKeys: upgradeRunKeep.keys.union(configured.map { [$0] } ?? []),
                    catalog: catalog.value,
                    resolver: CachedModelArtifactResolver.forConfig(resolvedConfig),
                    servedPaths: AutotuneModelUpgrade.servedArtifactPaths(configPath: configPathForCleanup)
                )
            }
        }
        // #2485, #2494: a receipt-bound run drops a row whose probe fails
        // and probes the rest, except a required row: the incumbent of an
        // upgrade, or the single row of a single-row (#585) receipt. An
        // upgrade also removes a dropped row's download at once, under the
        // same keep rules. A dropped row has no benchmark, so it is never
        // eligible and an upgrade never switches to it.
        let requiredModelKeys: Set<String>?
        let upgradeDroppedCleanup: ((String) -> Void)?
        if upgrade, let receipt {
            requiredModelKeys = Set(upgradeIncumbentKey.map { [$0] } ?? [])
            upgradeDroppedCleanup = { modelKey in
                let configured = AutotuneModelUpgrade.configuredCatalogKey(configPath: configPathForCleanup, catalog: catalog.value)
                FileHandle.standardError.write(Data("model_upgrade: dropped \(modelKey) after its probe failed\n".utf8))
                AutotuneModelUpgrade.removeUnselectedRunDownloads(
                    receipt.artifacts.filter { $0.modelKey == modelKey },
                    keepModelKeys: upgradeRunKeep.keys.union(configured.map { [$0] } ?? []),
                    catalog: catalog.value,
                    resolver: CachedModelArtifactResolver.forConfig(resolvedConfig),
                    servedPaths: AutotuneModelUpgrade.servedArtifactPaths(configPath: configPathForCleanup)
                )
            }
        } else if let prefetchedArtifacts {
            requiredModelKeys = prefetchedArtifacts.count == 1 ? Set(prefetchedArtifacts.keys) : []
            upgradeDroppedCleanup = nil
        } else {
            requiredModelKeys = nil
            upgradeDroppedCleanup = nil
        }
        // R029 step 5/6: an upgrade's state and evidence name the row served
        // after the decision, so they are written after it.
        let upgradeDecides = upgradeIncumbentKey != nil && !donorMode
        let now = Date()
        var warnings = Set<AutotuneRecommendWarning>()
        warnings.formUnion(demand.warnings)
        warnings.formUnion(catalog.warnings)
        warnings.formUnion(rateCard.warnings)
        warnings.formUnion(inputs.artifactFeed.warnings)

        if AutotuneRecommendEngine.paidTrustBlocks(warnings) {
            throw ValidationError(AutotuneRecommendEngine.paidTrustBlockMessage(warnings))
        }
        // #582: baked-catalog / network-submission blocks are known before
        // Stage-1 probes. Fail closed immediately when apply/submit is enabled
        // so strangers do not wait hours for an already-rejected evidence class.
        // Offline diagnostics remain available with --no-submit-hardware-evidence
        // (and without --apply / --require-hardware-evidence).
        if AutotuneRecommendEngine.shouldFailClosedBeforeBenchmarks(
            warnings,
            apply: apply,
            submitHardwareEvidence: submitHardwareEvidence,
            requireHardwareEvidence: requireHardwareEvidence
        ) {
            throw ValidationError(AutotuneRecommendEngine.networkSubmissionBlockMessage(warnings))
        }
        if AutotuneRecommendEngine.networkSubmissionBlocks(warnings) {
            let message = AutotuneRecommendEngine.networkSubmissionBlockMessage(warnings)
            FileHandle.standardError.write(Data("[warn] \(message)\n".utf8))
        }

        var request = AutotuneRecommendRequest(
            hardware: hardware,
            demandRank: demand.value,
            candidateCatalog: catalog.value,
            candidateCatalogSHA256: catalogSHA,
            rateCard: rateCard.value,
            benchmarks: [:],
            warnings: warnings,
            generatedAt: now,
            donorMode: donorMode,
            buyerTTFTCeilingMS: buyerTTFTCeilingMS,
            continuousBatchingGains: AutotuneContinuousBatchingGain.load(configPath: resolvedConfig?.configPath, hardware: hardware, catalog: catalog.value)
        )
        let outcomes: BenchmarkOutcomes
        do {
            FileHandle.standardError.write(
                Data("paid-yield: probing eligible catalog models; this can take a long time. Progress is printed per model. Interrupt and re-run to resume cached probes.\n".utf8)
            )
            outcomes = try await AutotuneRecommendationBenchmarker(
                artifactResolver: CachedModelArtifactResolver.forConfig(resolvedConfig),
                runnerFactory: { try CandidateProviderRunner() },
                progress: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                probeCache: AutotuneProbeCacheStore()
            ).benchmarks(
                request: request,
                targetContext: Self.spec023RecommendationProbeContext,
                gateTTFTMS: resolvedGateTTFTMS(forRecommend: true),
                replicates: stage1Replicates,
                port: port,
                interruptFlag: interruptFlag,
                deadline: recommendationDeadline,
                candidateModelIDs: candidateModelFilter,
                prefetchedArtifacts: prefetchedArtifacts,
                requiredModelKeys: requiredModelKeys,
                onCandidateDropped: upgradeDroppedCleanup
            )
        } catch AutotuneContextCalibrationError.deadlineExceeded {
            FileHandle.standardError.write(
                Data("autotune --recommend exceeded --max-duration during benchmark calibration setup; no state or config was changed\n".utf8)
            )
            throw ExitCode(1)
        }
        if interruptFlag.isSet() {
            FileHandle.standardError.write(Data("autotune --recommend interrupted; exiting after subtree cleanup\n".utf8))
            throw ExitCode(130)
        }
        request.benchmarks = outcomes.benchmarks
        for modelKey in outcomes.diagnostics.keys.sorted() {
            let reason = outcomes.diagnostics[modelKey]!
            FileHandle.standardError.write(Data("[warn] Model readiness check: \(modelKey): \(reason)\n".utf8))
        }
        var result = AutotuneRecommendEngine().recommend(request)
        if installedOnly {
            result = Self.disclosingInstalledOnlyEstimate(result)
        }
        result.probeDiagnostics = outcomes.diagnostics
        if !calibrationActive, !upgradeDecides {
            try RecommendationStateStore.write(result, benchmarks: request.benchmarks)
        }
        if AutotuneRecommendEngine.networkSubmissionBlocks(Set(result.warnings)) {
            let message = AutotuneRecommendEngine.networkSubmissionBlockMessage(Set(result.warnings))
            if apply || submitHardwareEvidence || requireHardwareEvidence {
                throw ValidationError(message)
            }
            FileHandle.standardError.write(Data("[warn] \(message)\n".utf8))
        }
        func submitHardwareEvidenceIfNeeded() async throws {
            guard submitHardwareEvidence else { return }
            let submission = await AutotuneHardwareEvidenceSubmitter(config: resolvedConfig).submit(
                result: result,
                benchmarks: request.benchmarks
            )
            // #1616: the outcome below is printed once to stderr and lost. An
            // operator recovering a box hours later needs to be able to ask
            // what happened, so leave a durable local breadcrumb for `doctor`.
            HardwareEvidenceOutcomeStore.record(submission)
            if let reason = Self.requiredHardwareEvidenceBlockReason(
                submission: submission,
                required: requireHardwareEvidence
            ) {
                FileHandle.standardError.write(Data("hardware_evidence_unavailable: \(reason)\n".utf8))
                throw ExitCode(11)
            }
            switch submission {
            case .submitted:
                FileHandle.standardError.write(Data("hardware evidence submitted for stats verification\n".utf8))
            case .skipped:
                break
            case .pending(let reason):
                FileHandle.standardError.write(Data("\(reason)\n".utf8))
            case .failed(let reason):
                FileHandle.standardError.write(Data("[warn] hardware evidence submission failed: \(reason)\n".utf8))
            }
        }
        if !calibrationActive, !upgradeDecides {
            try await submitHardwareEvidenceIfNeeded()
        }
        let paidSelected = result.recommendedModel.flatMap { recommendedModel in
            result.selectedCandidate.flatMap { $0.model == recommendedModel ? $0 : nil }
        }
        if apply, result.recommendedModel != nil, paidSelected == nil, !donorMode {
            throw ValidationError("selected paid recommendation was not available for config apply")
        }
        let donorSelected = donorMode ? result.donorFallbackCandidate : nil
        if apply, donorMode, result.donorFallbackModel != nil, donorSelected == nil {
            throw ValidationError("selected donor recommendation was not available for config apply")
        }
        var selectedForConfig = paidSelected ?? donorSelected
        var applyingDonorFallback = paidSelected == nil && selectedForConfig == donorSelected
        var upgradeSwitching = false
        var upgradeKeepToRecord = false
        var upgradeAccelerationUsed = AutotuneModelUpgrade.AccelerationAdmissions()
        if let upgradeIncumbentKey, !donorMode {
            let acceleration: AutotuneModelUpgrade.AccelerationAdmissions
            if let upgradeAcceleration {
                acceleration = upgradeAcceleration
            } else {
                acceleration = await AutotuneModelUpgrade.loadAccelerationAdmissions(
                    catalog: catalog,
                    rateCard: rateCard.value,
                    localStatusPort: liveProviderStoppedForIsolation ? nil : resolvedConfig?.port,
                    preFetchedLocalQualification: preIsolationLocalNativeMTP
                )
            }
            upgradeAccelerationUsed = acceleration
            let decision = AutotuneModelUpgrade.decide(
                result: result,
                incumbentKey: upgradeIncumbentKey,
                benchmarks: request.benchmarks,
                catalog: catalog.value,
                acceleration: acceleration,
                rateCard: rateCard.value
            )
            if case .switchModel = decision {
                upgradeSwitching = true
            }
            selectedForConfig = AutotuneModelUpgrade.configTarget(
                for: decision,
                result: result,
                incumbentKey: upgradeIncumbentKey,
                benchmarks: request.benchmarks
            )
            // The plan as prefetch made it, re-derived here: a planned row
            // with no benchmark was dropped before or during its probe.
            let plannedModelIDs = AutotuneModelUpgrade.candidateModelIDs(
                catalog: catalog.value,
                demandRank: demand.value,
                rateCard: rateCard.value,
                hardware: hardware,
                incumbentKey: upgradeIncumbentKey,
                cachedBenchmarks: AutotuneProbeCacheStore().loadIdentityMatched(request: request)
            )
            upgradeKeepToRecord = AutotuneModelUpgrade.recordsKeep(
                decision,
                wroteRow: selectedForConfig != nil,
                measuredEveryPlannedRow: AutotuneModelUpgrade.measuredEveryPlannedRow(
                    plannedModelIDs: plannedModelIDs,
                    catalog: catalog.value,
                    benchmarks: request.benchmarks,
                    diagnostics: outcomes.diagnostics
                )
            )
            applyingDonorFallback = false
            switch decision {
            case let .switchModel(from, to, reason):
                FileHandle.standardError.write(Data("model_upgrade: switch from=\(from) to=\(to) reason=\(reason)\n".utf8))
                if ProcessInfo.processInfo.environment["MACPROVIDER_DRAFT_MODEL"] != nil {
                    FileHandle.standardError.write(Data(
                        "[warn] model_upgrade: MACPROVIDER_DRAFT_MODEL is set in this environment; the switch clears draft_model in the config, but a serve that inherits this variable loads that drafter for \(to)\n".utf8
                    ))
                }
            case let .keep(reason):
                let action = selectedForConfig == nil ? "config unchanged" : "re-applying the incumbent row"
                FileHandle.standardError.write(Data("model_upgrade: keep \(upgradeIncumbentKey) reason=\(reason); \(action)\n".utf8))
            }
            result = AutotuneModelUpgrade.servedResult(
                result,
                servedKey: selectedForConfig?.catalogKey ?? upgradeIncumbentKey,
                benchmarks: request.benchmarks
            )
        }
        // A switch clears `draft_model`: the incumbent's drafter does not
        // match the new model's tokenizer, and the benchmark ran without it.
        let configDraftModel = upgradeSwitching ? nil : draftModel
        var serveConfig: RecommendationCore?
        var configurationApplied = false
        if let selected = selectedForConfig,
           let selectedBenchmark = request.benchmarks[selected.catalogKey],
           let selectedRow = catalog.value.rows[selected.catalogKey] {
            serveConfig = Self.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: selectedBenchmark,
                selectedRow: selectedRow,
                catalogVersion: catalog.value.version,
                catalogHash: catalogSHA,
                hardware: hardware,
                draftModel: configDraftModel
            )
        } else {
            serveConfig = nil
        }
        if calibrateContext {
            guard let selected = selectedForConfig,
                  let selectedBenchmark = request.benchmarks[selected.catalogKey],
                  let selectedRow = catalog.value.rows[selected.catalogKey],
                  let safeUpperBound = serveConfig?.knobs.maxContext
            else {
                throw ValidationError("context calibration requires a selected, benchmarked catalog model")
            }
            let calibration: AutotuneContextCalibrationResult
            do {
                calibration = try await AutotuneContextCalibrator(
                    minimumContext: Self.spec023RecommendationProbeContext,
                    ttftCeilingMS: 8_000,
                    quantum: 1_000,
                    finalReplicates: 3
                ).calibrate(
                    safeUpperBound: safeUpperBound,
                    prober: Stage1ContextCalibrationAdapter(
                        model: selectedBenchmark.modelArtifactPath,
                        port: port,
                        artifactBinding: CandidateArtifactBinding(
                            path: selectedBenchmark.modelArtifactPath,
                            sha256: selectedBenchmark.artifactSHA256,
                            sizeBytes: selectedBenchmark.modelArtifactSizeBytes,
                            minRAMGB: selectedRow.minRAMGB,
                            catalogModelID: selectedRow.modelID
                        )
                    ),
                    deadline: recommendationDeadline,
                    isInterrupted: { interruptFlag.isSet() },
                    hasDeadlineExpired: recommendationDeadlineExceeded
                )
            } catch AutotuneContextCalibrationError.interrupted {
                FileHandle.standardError.write(
                    Data("autotune --recommend interrupted during context calibration; no state or config was changed\n".utf8)
                )
                throw ExitCode(130)
            } catch AutotuneContextCalibrationError.deadlineExceeded {
                FileHandle.standardError.write(
                    Data("autotune --recommend context calibration exceeded --max-duration; no state or config was changed\n".utf8)
                )
                throw ExitCode(1)
            }
            result.contextCalibration = calibration
            serveConfig = Self.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: selectedBenchmark,
                selectedRow: selectedRow,
                catalogVersion: catalog.value.version,
                catalogHash: catalogSHA,
                hardware: hardware,
                draftModel: draftModel,
                maxContextOverride: calibration.recommendedContext
            )
        }
        if calibrateConcurrency {
            guard let selected = selectedForConfig,
                  let selectedBenchmark = request.benchmarks[selected.catalogKey],
                  let selectedRow = catalog.value.rows[selected.catalogKey],
                  let core = serveConfig
            else {
                throw ValidationError("concurrency calibration requires a selected, benchmarked catalog model")
            }
            // The calibration context is the emitted production context — the
            // context-calibrated value when --calibrate-context also ran, else
            // the tier context already resolved into the serve config.
            let calibrationContext = core.knobs.maxContext
            // §9.2 step 1: bound the sweep by memory fit. When the verified
            // config/KV geometry is unavailable, fall back to the CONSERVATIVE
            // chip/RAM tier constant (never the served hard cap): a box whose
            // memory fit cannot be proven must not be swept above the capacity
            // it already advertises today, since that value is advertised 1:1 as
            // coordinator slots and over-advertising risks buyer-TTFT breach and
            // thermal/swap pressure under real full-context traffic.
            let hardCap = ProviderCapacity.maxConcurrencyOverrideLimit
            let memoryFitCap: Int
            if let selectedBenchmarkConfigData = selectedBenchmark.modelConfigJSONData,
               let selectedBenchmarkConfigSHA = selectedBenchmark.modelConfigSHA256,
               let fit = AutotuneModelContextCap.memoryFitBatchDepth(
                   configData: selectedBenchmarkConfigData,
                   verifiedConfigSHA256: selectedBenchmarkConfigSHA,
                   hardwareMemoryGB: hardware.memoryGB,
                   catalogMinRAMGB: selectedRow.minRAMGB,
                   calibrationContextTokens: calibrationContext,
                   verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
               ) {
                if draftModel == nil,
                   hardware.recommendedMaxBatch <= 1,
                   let pagedFit = AutotuneModelContextCap.pagedFitBatchDepth(
                       configData: selectedBenchmarkConfigData,
                       verifiedConfigSHA256: selectedBenchmarkConfigSHA,
                       hardwareMemoryGB: hardware.memoryGB,
                       catalogMinRAMGB: selectedRow.minRAMGB,
                       contextTokens: calibrationContext,
                       verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                   ) {
                    memoryFitCap = max(fit, pagedFit)
                } else {
                    memoryFitCap = fit
                }
            } else {
                memoryFitCap = max(1, min(hardware.recommendedMaxBatch, hardCap))
            }
            let draftConfigured = draftModel != nil
            // §9.2 step 3 gates each depth on the buyer-facing TTFT ceiling. Honor
            // the operator's `--buyer-ttft-ceiling-ms` when set (0 = disabled),
            // tightening — never loosening — the fixed 8000ms calibration ceiling,
            // so a stricter buyer SLO cannot be undercut by a slow concurrency
            // depth.
            let calibrationTTFTCeilingMS = buyerTTFTCeilingMS > 0
                ? min(buyerTTFTCeilingMS, 8_000)
                : 8_000
            let calibration: AutotuneConcurrencyCalibrationResult
            do {
                calibration = try await AutotuneConcurrencyCalibrator(ttftCeilingMS: calibrationTTFTCeilingMS).calibrate(
                    memoryFitCap: memoryFitCap,
                    tierConstant: hardware.recommendedMaxBatch,
                    draftConfigured: draftConfigured,
                    calibrationContext: calibrationContext,
                    promptTokens: calibrateConcurrencyPromptTokens
                        ?? AutotuneConcurrencyCalibrator.defaultProbePromptTokens,
                    promptReserveTokens: AutotuneConcurrencyCalibrator.promptReserveTokens,
                    completionTokens: calibrateConcurrencyCompletionTokens
                        ?? AutotuneConcurrencyCalibrator.defaultProbeCompletionTokens,
                    prober: Stage1ConcurrencyCalibrationAdapter(
                        model: selectedBenchmark.modelArtifactPath,
                        port: port,
                        artifactBinding: CandidateArtifactBinding(
                            path: selectedBenchmark.modelArtifactPath,
                            sha256: selectedBenchmark.artifactSHA256,
                            sizeBytes: selectedBenchmark.modelArtifactSizeBytes,
                            minRAMGB: selectedRow.minRAMGB,
                            catalogModelID: selectedRow.modelID
                        ),
                        isInterrupted: { interruptFlag.isSet() }
                    ),
                    deadline: recommendationDeadline,
                    isInterrupted: { interruptFlag.isSet() },
                    hasDeadlineExpired: recommendationDeadlineExceeded
                )
            } catch AutotuneConcurrencyCalibrationError.interrupted {
                FileHandle.standardError.write(
                    Data("autotune --recommend interrupted during concurrency calibration; no state or config was changed\n".utf8)
                )
                throw ExitCode(130)
            } catch AutotuneConcurrencyCalibrationError.deadlineExceeded {
                FileHandle.standardError.write(
                    Data("autotune --recommend concurrency calibration exceeded --max-duration; no state or config was changed\n".utf8)
                )
                throw ExitCode(1)
            }
            result.concurrencyCalibration = calibration
            // Preserve any context calibration by keeping the resolved context,
            // and override the applied/emitted max_concurrency_override with the
            // calibrated depth.
            serveConfig = Self.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: selectedBenchmark,
                selectedRow: selectedRow,
                catalogVersion: catalog.value.version,
                catalogHash: catalogSHA,
                hardware: hardware,
                draftModel: draftModel,
                maxContextOverride: calibrationContext,
                maxBatchOverride: calibration.recommendedMaxBatch
            )
        }
        let calibratedApplyConfig: (() throws -> ConfigApplier.AppliedConfig)?
        if calibrationActive, apply, let selected = selectedForConfig {
            guard request.benchmarks[selected.catalogKey] != nil else {
                throw ValidationError("selected recommendation lacks verified benchmark artifact")
            }
            guard catalog.value.rows[selected.catalogKey] != nil else {
                throw ValidationError("selected recommendation lacks signed catalog row")
            }
            let rawPath = config ?? AppConfig.defaultConfigPath
            let expanded = ConfigLoader.expandTilde(rawPath)
            guard let core = serveConfig else {
                throw ValidationError("selected recommendation lacks serve config")
            }
            calibratedApplyConfig = {
                if applyingDonorFallback {
                    FileHandle.standardError.write(Data("\(Self.donorModeApplyWarning(for: selected.model))\n".utf8))
                }
                return try ConfigApplier(configPath: URL(fileURLWithPath: expanded)).apply(
                    recommendation: core,
                    now: now,
                    donorMode: applyingDonorFallback,
                    benchmarkID: request.benchmarks[selected.catalogKey]?.benchmarkID,
                    draftCapacity: .clamp,
                    physicalMemoryGB: hardware.memoryGB
                )
            }
        } else {
            calibratedApplyConfig = nil
        }
        if calibrationActive {
            configurationApplied = try await Self.commitCalibratedRecommendationMutation(
                interruptFlag: interruptFlag,
                writeInterrupted: {
                    FileHandle.standardError.write(
                        Data("autotune --recommend interrupted before recommendation state/config mutation\n".utf8)
                    )
                },
                hasDeadlineExpired: recommendationDeadlineExceeded,
                writeDeadlineExceeded: {
                    FileHandle.standardError.write(
                        Data("autotune --recommend exceeded --max-duration before recommendation state/config mutation\n".utf8)
                    )
                },
                writeRecommendationState: {
                    try RecommendationStateStore.write(result, benchmarks: request.benchmarks)
                },
                submitHardwareEvidence: submitHardwareEvidenceIfNeeded,
                applyConfig: calibratedApplyConfig,
                emitAppliedSummary: { applied in
                    if emitJSON {
                        FileHandle.standardError.write(Data("\(applied.summary)\n".utf8))
                    } else {
                        print(applied.summary)
                    }
                }
            )
        }
        var applySelectedConfig: (() throws -> Void)?
        if !calibrationActive, apply, let selected = selectedForConfig {
            guard request.benchmarks[selected.catalogKey] != nil else {
                throw ValidationError("selected recommendation lacks verified benchmark artifact")
            }
            guard catalog.value.rows[selected.catalogKey] != nil else {
                throw ValidationError("selected recommendation lacks signed catalog row")
            }
            if applyingDonorFallback {
                FileHandle.standardError.write(Data("\(Self.donorModeApplyWarning(for: selected.model))\n".utf8))
            }
            let rawPath = config ?? AppConfig.defaultConfigPath
            let expanded = ConfigLoader.expandTilde(rawPath)
            guard let core = serveConfig else {
                throw ValidationError("selected recommendation lacks serve config")
            }
            applySelectedConfig = {
                let applied = try ConfigApplier(configPath: URL(fileURLWithPath: expanded)).apply(
                    recommendation: core,
                    now: now,
                    donorMode: applyingDonorFallback,
                    benchmarkID: request.benchmarks[selected.catalogKey]?.benchmarkID,
                    draftCapacity: .clamp,
                    physicalMemoryGB: hardware.memoryGB,
                    clearDraftModel: upgradeSwitching
                )
                configurationApplied = true
                if upgrade {
                    upgradeRunKeep.insert(selected.catalogKey)
                }
                if emitJSON {
                    FileHandle.standardError.write(Data("\(applied.summary)\n".utf8))
                } else {
                    print(applied.summary)
                }
            }
        }
        if upgrade {
            let servedResult = result
            try await Self.commitModelUpgrade(
                leaseHeld: upgradeLeaseHeld,
                applyConfig: applySelectedConfig,
                commitsDecision: upgradeDecides,
                writeRecommendationState: {
                    try RecommendationStateStore.write(servedResult, benchmarks: request.benchmarks)
                },
                submitHardwareEvidence: submitHardwareEvidenceIfNeeded,
                recordKeep: upgradeKeepToRecord ? {
                    let key = AutotuneModelUpgrade.inputsKey(
                        inputDigests: AutotuneModelUpgrade.upgradeInputDigests(
                            catalog: catalog.selectedBytes,
                            rateCard: rateCard.selectedBytes,
                            demandRank: demand.selectedBytes,
                            acceleration: upgradeAccelerationUsed,
                            continuousBatchingGains: request.continuousBatchingGains
                        ),
                        binaryVersion: CoordinatorClient.binaryVersion
                    )
                    do {
                        try AutotuneModelUpgrade.recordKeep(inputsKey: key, at: Date())
                    } catch {
                        FileHandle.standardError.write(Data("[warn] model_upgrade: could not record the keep: \(error)\n".utf8))
                    }
                } : nil
            )
        } else {
            try applySelectedConfig?()
        }
        let plannedWarmSet = warmSetPlan(beside: serveConfig)
        if emitJSON {
            print(Self.addingWarmSet(
                warmSet == nil ? nil : plannedWarmSet?.jsonString ?? "null",
                to: result.jsonString(serveConfig: serveConfig, donorMode: applyingDonorFallback)))
        } else if calibrationActive {
            print(result.calibrationHumanTranscript(configurationApplied: configurationApplied))
        } else {
            print(result.humanTranscript(configurationApplied: configurationApplied))
        }
        if !emitJSON, let warmSet, let plannedWarmSet {
            print(AutotuneWarmSetPlan.estimateLabel + " " + plannedWarmSet.summary(memberModelID: warmSet))
        }
        for warning in result.warnings {
            FileHandle.standardError.write(Data("\(warning.rawValue)\n".utf8))
        }
    }

    /// R029 commit order for an upgrade run: a run that lost its
    /// maintenance lease while the provider was stopped does not write
    /// config (the restart serves the unchanged incumbent); otherwise the
    /// config is applied, then the served state is written, then evidence is
    /// submitted (it names the served row, so only once that row is in the
    /// config), then a final keep is recorded.
    static func commitModelUpgrade(
        leaseHeld: (() -> Bool)?,
        applyConfig: (() throws -> Void)?,
        commitsDecision: Bool,
        writeRecommendationState: () throws -> Void,
        submitHardwareEvidence: () async throws -> Void,
        recordKeep: (() -> Void)?
    ) async throws {
        if let applyConfig {
            if let leaseHeld, !leaseHeld() {
                FileHandle.standardError.write(Data("model_upgrade: the lifecycle lease was lost during the run; the config is unchanged\n".utf8))
                throw ExitCode(75)
            }
            try applyConfig()
        }
        guard commitsDecision else { return }
        try writeRecommendationState()
        try await submitHardwareEvidence()
        recordKeep?()
    }

    static func commitCalibratedRecommendationMutation(
        interruptFlag: AutotuneInterruptFlag,
        writeInterrupted: () -> Void,
        hasDeadlineExpired: () -> Bool = { false },
        writeDeadlineExceeded: () -> Void = {},
        writeRecommendationState: () throws -> Void,
        submitHardwareEvidence: () async throws -> Void,
        applyConfig: (() throws -> ConfigApplier.AppliedConfig)?,
        emitAppliedSummary: (ConfigApplier.AppliedConfig) -> Void
    ) async throws -> Bool {
        guard !interruptFlag.isSet() else {
            writeInterrupted()
            throw ExitCode(130)
        }
        guard !hasDeadlineExpired() else {
            writeDeadlineExceeded()
            throw ExitCode(1)
        }
        // Once the calibrated recommendation commit begins, finish the local
        // state/evidence/config transaction instead of returning 130 halfway
        // through with only some durable artifacts mutated.
        try writeRecommendationState()
        try await submitHardwareEvidence()
        guard let applyConfig else { return false }
        let applied = try applyConfig()
        emitAppliedSummary(applied)
        return true
    }

    private func runAutotuneRecommendCheckOnly() async throws {
        guard emitJSON else {
            throw ValidationError("--check-only requires --json")
        }
        guard installedOnly else {
            throw ValidationError("--check-only requires --installed-only; background checks never benchmark or populate shared caches")
        }
        let checkID = UUID().uuidString.lowercased()
        let candidateModelFilter = try recommendCandidateModelFilter(catalog: nil)
        let candidateEventID = candidateModelFilter?.sorted().joined(separator: ",")
        let startedAt = Date()
        var terminalEventEmitted = false

        func emitEvent(_ type: String, phase: String? = nil, reason: String? = nil, stagingDiscarded: Bool? = nil) throws {
            guard progressJSON else { return }
            try ModelSwitchingWireCodec.printJSON(ModelRecommendationCheckEventWire(
                type: type,
                checkID: checkID,
                candidateModelID: candidateEventID,
                isolatedCacheRoot: isolatedCacheRoot.map { _ in "redacted" },
                stagingOwner: type == "accepted" ? "cli" : nil,
                phase: phase,
                elapsedMS: Int(Date().timeIntervalSince(startedAt) * 1000),
                cancellable: false,
                downloadBytesWritten: nil,
                downloadBytesTotal: nil,
                reason: reason,
                stagingDiscarded: stagingDiscarded,
                installedOnly: installedOnly ? true : nil
            ))
            if type == "completed" || type == "failed" || type == "cancelled" {
                terminalEventEmitted = true
            }
        }

        do {
            try emitEvent("accepted")
            try emitEvent("progress", phase: "planning")

            let staticInputs = AutotuneStaticInputs()
            let inputs = await staticInputs.loadRecommendationInputs()
            let demand = inputs.demand
            let catalog = inputs.candidate
            let rateCard = inputs.rateCard
            let candidateModelFilter = try recommendCandidateModelFilter(catalog: catalog.value)
            let fingerprint = MachineFingerprinter().sample()
            let resolvedConfig = try? ConfigLoader.load(cli: CLIOverrides(configPath: config))
            let draftModel = try Self.recommendDraftModel(configPath: config, failClosed: false)
            let secret = try AutotuneHMACSecretStore(path: AutotuneHMACSecretStore.defaultPath).loadOrCreate()
            let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: resolvedConfig?.providerID)
            let hardware = AutotuneRecommendHardware(fingerprint: fingerprint, hmacIdentity: identity)
            let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes)
            var warnings = Set<AutotuneRecommendWarning>()
            warnings.formUnion(demand.warnings)
            warnings.formUnion(catalog.warnings)
            warnings.formUnion(rateCard.warnings)
            warnings.formUnion(inputs.artifactFeed.warnings)
            if AutotuneRecommendEngine.paidTrustBlocks(warnings) {
                try emitEvent("failed", reason: "benchmark_failed", stagingDiscarded: true)
                throw ValidationError(AutotuneRecommendEngine.paidTrustBlockMessage(warnings))
            }

            var request = AutotuneRecommendRequest(
                hardware: hardware,
                demandRank: demand.value,
                candidateCatalog: catalog.value,
                candidateCatalogSHA256: catalogSHA,
                rateCard: rateCard.value,
                benchmarks: [:],
                warnings: warnings,
                generatedAt: Date(),
                donorMode: donorMode,
                buyerTTFTCeilingMS: buyerTTFTCeilingMS,
                continuousBatchingGains: AutotuneContinuousBatchingGain.load(configPath: resolvedConfig?.configPath, hardware: hardware, catalog: catalog.value)
            )
            let outcomes: BenchmarkOutcomes
            let artifactResolver = CachedModelArtifactResolver.forConfig(resolvedConfig)
            if installedOnly {
                outcomes = try Self.installedOnlyBenchmarkOutcomes(
                    request: request,
                    candidateModelIDs: candidateModelFilter,
                    catalogSHA: catalogSHA,
                    artifactResolver: artifactResolver
                )
            } else {
                try emitEvent("progress", phase: "benchmarking")
                outcomes = try await AutotuneRecommendationBenchmarker(
                    artifactResolver: artifactResolver,
                    runnerFactory: { try CandidateProviderRunner() }
                ).benchmarks(
                    request: request,
                    targetContext: Self.spec023RecommendationProbeContext,
                    gateTTFTMS: resolvedGateTTFTMS(forRecommend: true),
                    replicates: stage1Replicates,
                    port: port,
                    interruptFlag: AutotuneInterruptFlag(),
                    candidateModelIDs: candidateModelFilter
                )
            }
            request.benchmarks = outcomes.benchmarks
            for modelKey in outcomes.diagnostics.keys.sorted() {
                let reason = outcomes.diagnostics[modelKey]!
                FileHandle.standardError.write(Data("[warn] Model readiness check: \(modelKey): \(reason)\n".utf8))
            }
            var result = AutotuneRecommendEngine().recommend(request)
            if installedOnly {
                result = Self.disclosingInstalledOnlyEstimate(result)
            }
            result.probeDiagnostics = outcomes.diagnostics
            let selectedForConfig = result.selectedCandidate
            let serveConfig: RecommendationCore?
            if let selected = selectedForConfig,
               let selectedBenchmark = request.benchmarks[selected.catalogKey],
               let selectedRow = catalog.value.rows[selected.catalogKey] {
                serveConfig = Self.recommendationCoreForConfig(
                    selected: selected,
                    selectedBenchmark: selectedBenchmark,
                    selectedRow: selectedRow,
                    catalogVersion: catalog.value.version,
                    catalogHash: catalogSHA,
                    hardware: hardware,
                    draftModel: draftModel
                )
            } else {
                serveConfig = nil
            }
            print(Self.addingWarmSet(
                warmSet == nil ? nil : warmSetPlan(beside: serveConfig)?.jsonString ?? "null",
                to: result.jsonString(serveConfig: serveConfig, donorMode: false)))
            try emitEvent("completed", phase: "completed", stagingDiscarded: true)
        } catch {
            if !terminalEventEmitted {
                try? emitEvent("failed", reason: "check_failed", stagingDiscarded: true)
            }
            throw error
        }
    }

    static func installedOnlyBenchmarkOutcomes(
        request: AutotuneRecommendRequest,
        candidateModelIDs: Set<String>?,
        catalogSHA: String,
        artifactResolver: CachedModelArtifactResolver
    ) throws -> BenchmarkOutcomes {
        let candidateModelIDs = try candidateModelIDs.map {
            try resolveCandidateModelIDs($0, catalog: request.candidateCatalog)
        }
        var benchmarks: [String: CandidateBenchmark] = [:]
        var diagnostics: [String: String] = [:]
        for modelKey in request.candidateCatalog.rows.keys.sorted() {
            guard let row = request.candidateCatalog.rows[modelKey] else { continue }
            if let candidateModelIDs, !candidateModelIDs.contains(row.modelID) {
                continue
            }
            if request.hardware.memoryGB < row.minRAMGB {
                diagnostics[modelKey] = "requires \(row.minRAMGB)GB RAM"
                continue
            }
            if !request.hardware.bandwidthTier.satisfies(minimum: row.minBandwidthTier) {
                diagnostics[modelKey] = "requires bandwidth tier \(row.minBandwidthTier.rawValue)"
                continue
            }
            do {
                // Check-only never populates shared caches: read the bytes
                // where they are, without durable-store adoption. The path it
                // reports is still the durable copy serve loads, which
                // `models adopt-recommendation` creates only after its checks.
                let artifact = try artifactResolver.inspectedExistingArtifact(for: row)
                let servedPath = (try? artifactResolver.durableStore.artifactURL(
                    modelID: row.modelID,
                    revision: row.modelRevision ?? "",
                    sha256: artifact.sha256
                ))?.standardizedFileURL.path ?? artifact.modelArgument
                let tps = max(row.benchGate.minSustainedTPS, 0.001)
                benchmarks[modelKey] = CandidateBenchmark(
                    modelKey: modelKey,
                    sustainedTPS: tps,
                    ttftMS: row.benchGate.max4KTTFTMS,
                    swapDetected: false,
                    thermalThrottleDetected: false,
                    artifactSHA256: artifact.sha256,
                    modelArtifactPath: servedPath,
                    modelArtifactSizeBytes: artifact.sizeBytes,
                    modelConfigJSONData: artifact.configJSONData,
                    modelConfigSHA256: artifact.configSHA256,
                    benchmarkID: "installed-only-\(modelKey)",
                    generatedAt: request.generatedAt,
                    candidateCatalogSHA256: catalogSHA,
                    binaryVersion: request.hardware.binaryVersion,
                    modelID: row.modelID,
                    hardwareIdentityHash: request.hardware.hardwareIdentityHash,
                    candidateRowIdentity: request.candidateCatalog.rowIdentity(for: modelKey) ?? ""
                )
            } catch {
                diagnostics[modelKey] = "installed_only_missing_verified_artifact"
            }
        }
        return BenchmarkOutcomes(benchmarks: benchmarks, diagnostics: diagnostics)
    }

    static func disclosingInstalledOnlyEstimate(_ result: AutotuneRecommendResult) -> AutotuneRecommendResult {
        var disclosed = result
        func disclose(_ candidate: AutotuneCandidateScore) -> AutotuneCandidateScore {
            var updated = candidate
            updated.confidence = "catalog_estimate"
            updated.explanation.throughputSource = "catalog_estimate"
            updated.explanation.confidence = "catalog_estimate"
            if candidate.eligible {
                updated.explanation.warningState = "advisory"
            }
            if candidate.catalogKey == result.selectedCandidate?.catalogKey {
                updated.why = "\(candidate.model) is the strongest verified installed candidate from signed catalog estimates and current hardware fit."
                updated.explanation.summary = "Selected from signed catalog estimates and current hardware fit; no local throughput benchmark was run."
            } else if candidate.eligible {
                updated.why = "\(candidate.model) is a verified installed alternative from signed catalog estimates and current hardware fit."
                updated.explanation.summary = "Eligible installed alternative from signed catalog estimates; no local throughput benchmark was run."
            }
            return updated
        }
        disclosed.candidates = disclosed.candidates.map(disclose)
        disclosed.allCandidates = disclosed.allCandidates.map(disclose)
        if let selectedKey = disclosed.selectedCandidate?.catalogKey {
            disclosed.selectedCandidate = disclosed.candidates.first { $0.catalogKey == selectedKey }
        }
        if let fallbackKey = disclosed.donorFallbackCandidate?.catalogKey {
            disclosed.donorFallbackCandidate = disclosed.allCandidates.first { $0.catalogKey == fallbackKey }
        }
        return disclosed
    }

    private func runRecommendationPrefetch() async throws {
        let staticInputs = AutotuneStaticInputs()
        let inputs = await staticInputs.loadRecommendationInputs()
        let catalog = inputs.candidate
        let fingerprint = MachineFingerprinter().sample()
        let resolvedConfig = try? ConfigLoader.load(cli: CLIOverrides(configPath: config))
        let secret = try AutotuneHMACSecretStore(path: AutotuneHMACSecretStore.defaultPath).loadOrCreate()
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: resolvedConfig?.providerID)
        let hardware = AutotuneRecommendHardware(fingerprint: fingerprint, hmacIdentity: identity)
        let warnings = Self.recommendationPrefetchTrustWarnings(
            demand: inputs.demand,
            catalog: catalog,
            rateCard: inputs.rateCard,
            artifactFeed: inputs.artifactFeed
        )

        if AutotuneRecommendEngine.paidTrustBlocks(warnings) {
            throw ValidationError(AutotuneRecommendEngine.paidTrustBlockMessage(warnings))
        }

        if upgrade {
            guard let prefetchReceipt else {
                throw ValidationError("--prefetch requires --prefetch-receipt")
            }
            let receipt = try await Self.modelUpgradePrefetchReceipt(
                catalog: catalog,
                demandRank: inputs.demand.value,
                rateCard: inputs.rateCard.value,
                resolvedConfig: resolvedConfig,
                configPath: config,
                hardware: hardware
            )
            try receipt.write(to: URL(fileURLWithPath: ConfigLoader.expandTilde(prefetchReceipt)))
            for artifact in receipt.artifacts.sorted(by: { $0.modelID < $1.modelID }) {
                print("prefetch_verified model=\(artifact.modelID) path=\(artifact.path) sha256=\(artifact.sha256)")
            }
            return
        }

        guard let requestedModelIDs = try recommendCandidateModelFilter(catalog: catalog.value), !requestedModelIDs.isEmpty else {
            throw ValidationError("--prefetch requires an explicit --candidate-models allowlist")
        }
        let outcome = try await AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver.forConfig(resolvedConfig)
        ).prefetchArtifacts(
            candidateCatalog: catalog.value,
            hardware: hardware,
            candidateModelIDs: requestedModelIDs
        )
        let missingRows = requestedModelIDs.subtracting(outcome.matchedModelIDs).sorted()
        guard missingRows.isEmpty else {
            throw ValidationError("prefetch models are absent from the signed catalog: \(missingRows.joined(separator: ", "))")
        }
        let failed = requestedModelIDs.subtracting(outcome.prefetchedModelIDs).sorted()
        guard failed.isEmpty else {
            let details = outcome.diagnostics
                .filter { failed.contains($0.modelID) }
                .sorted { $0.modelID < $1.modelID }
                .map { "\($0.modelID): \($0.reason)" }
                .joined(separator: "; ")
            throw ValidationError("signed model artifact prefetch failed: \(details)")
        }
        guard outcome.artifacts.count == requestedModelIDs.count else {
            throw ValidationError("each prefetch model must match exactly one signed catalog row")
        }
        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes)
        let receipt = AutotuneArtifactPrefetchReceipt(
            schemaVersion: AutotuneArtifactPrefetchReceipt.currentSchemaVersion,
            candidateCatalogSHA256: catalogSHA,
            candidateCatalogVersion: catalog.value.version,
            candidateCatalogPolicyVersion: catalog.value.policyVersion,
            artifacts: outcome.artifacts.sorted { $0.modelKey < $1.modelKey }
        )
        guard let prefetchReceipt else {
            throw ValidationError("--prefetch requires --prefetch-receipt")
        }
        try receipt.write(to: URL(fileURLWithPath: ConfigLoader.expandTilde(prefetchReceipt)))
        for artifact in outcome.artifacts.sorted(by: { $0.modelID < $1.modelID }) {
            print("prefetch_verified model=\(artifact.modelID) path=\(artifact.path) sha256=\(artifact.sha256)")
        }
    }

    /// SPEC-023-R029: every `--upgrade` mode holds the run lock for the whole
    /// process. Attended runs (the installer steps, `malibu-cli update`) wait
    /// for it; the unattended check exits 75 when another run holds it.
    func acquireUpgradeRunLock(
        dependencies: AutotuneRunDependencies,
        at url: URL = AutotuneModelUpgrade.runLockURL
    ) throws -> AutotuneModelUpgrade.RunLock? {
        guard upgrade else { return nil }
        switch AutotuneModelUpgrade.acquireRunLock(at: url, blocking: !unattended) {
        case let .acquired(lock):
            return lock
        case .busy:
            dependencies.writeStderr("model_upgrade: another model upgrade run holds \(url.path); nothing was downloaded or stopped\n")
            throw ExitCode(75)
        case let .failed(reason):
            throw ValidationError("model upgrade: could not take the run lock: \(reason)")
        }
    }

    /// SPEC-023-R029 in one process (`malibu-cli update`): freshness, pins,
    /// prefetch while the incumbent serves, idle wait, then the R022-isolated
    /// benchmark and guarded apply over the verified artifacts only.
    private func runModelUpgrade(dependencies: AutotuneRunDependencies) async throws {
        // The run lock is already held (`acquireUpgradeRunLock`).
        if unattended {
            // Refuse before any feed read or download when the provider this
            // run would stop is not the serve that started it.
            if let reason = AutotuneModelUpgrade.providerMismatch(try dependencies.detectConflict(), expectedPID: upgradeParentPID,
                systemLaunchDaemonInstalled: AutotuneModelUpgrade.systemLaunchDaemonInstalled()) {
                dependencies.writeStderr("model_upgrade: unattended check refused reason=\(reason); nothing was downloaded or stopped\n")
                throw ExitCode(75)
            }
        }
        let resolvedConfig = try? ConfigLoader.load(cli: CLIOverrides(configPath: config))
        let status = await RecommendationFreshnessChecker(providerID: resolvedConfig?.providerID).status()
        switch status {
        case .fresh:
            print("model_upgrade: recommendation_fresh")
            return
        case .trustBlocked:
            if let failure = Self.recommendationFreshnessFailure(for: status) {
                FileHandle.standardError.write(Data(failure.diagnostic.utf8))
                throw failure.exitCode
            }
            return
        case .missing, .stale:
            break
        }
        if let reason = AutotuneModelUpgrade.pinReason(config: resolvedConfig) {
            print("model_upgrade: skipped reason=\(reason); the current model is kept")
            return
        }
        guard let resolvedConfig else { return }

        let inputs = await AutotuneStaticInputs().loadRecommendationInputs()
        let warnings = Self.recommendationPrefetchTrustWarnings(
            demand: inputs.demand,
            catalog: inputs.candidate,
            rateCard: inputs.rateCard,
            artifactFeed: inputs.artifactFeed
        )
        if AutotuneRecommendEngine.paidTrustBlocks(warnings) {
            throw ValidationError(AutotuneRecommendEngine.paidTrustBlockMessage(warnings))
        }
        let fingerprint = MachineFingerprinter().sample()
        let secret = try AutotuneHMACSecretStore(path: AutotuneHMACSecretStore.defaultPath).loadOrCreate()
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: resolvedConfig.providerID)
        // Loaded before the gate: the gate and the recorded keep key on the
        // same admission sets, and the decision reads exactly these.
        let acceleration = await AutotuneModelUpgrade.loadAccelerationAdmissions(
            catalog: inputs.candidate,
            rateCard: inputs.rateCard.value,
            localStatusPort: resolvedConfig.port
        )
        if unattended {
            let gate = AutotuneModelUpgrade.unattendedGate(
                now: Date(),
                feedGeneratedAt: [
                    inputs.candidate.value.generatedAt,
                    inputs.rateCard.value.generatedAt,
                    inputs.demand.value.generatedAt,
                ],
                inputDigests: AutotuneModelUpgrade.upgradeInputDigests(
                    catalog: inputs.candidate.selectedBytes,
                    rateCard: inputs.rateCard.selectedBytes,
                    demandRank: inputs.demand.selectedBytes,
                    acceleration: acceleration,
                    continuousBatchingGains: AutotuneContinuousBatchingGain.load(
                        configPath: resolvedConfig.configPath,
                        hardware: AutotuneRecommendHardware(fingerprint: fingerprint, hmacIdentity: identity),
                        catalog: inputs.candidate.value
                    )
                ),
                binaryVersion: CoordinatorClient.binaryVersion,
                providerKey: identity.diversificationID,
                readRecord: { AutotuneModelUpgrade.readAttempt() },
                writeRecord: { try AutotuneModelUpgrade.writeAttempt($0) }
            )
            switch gate {
            case let .kept(since):
                print("model_upgrade: kept the current model for these inputs at \(ISO8601DateFormatter.autotuneInternet.string(from: since)); nothing to re-check until they change")
                return
            case let .staggered(until):
                print("model_upgrade: staggered until \(ISO8601DateFormatter.autotuneInternet.string(from: until)); the current model keeps serving")
                return
            case let .retryLater(until):
                print("model_upgrade: already tried these inputs; next try after \(ISO8601DateFormatter.autotuneInternet.string(from: until))")
                return
            case let .recordUnwritable(reason):
                dependencies.writeStderr("model_upgrade: could not record the attempt (\(reason)); nothing was downloaded or stopped\n")
                throw ExitCode(75)
            case .proceed:
                break
            }
        }
        let receipt = try await Self.modelUpgradePrefetchReceipt(
            catalog: inputs.candidate,
            demandRank: inputs.demand.value,
            rateCard: inputs.rateCard.value,
            resolvedConfig: resolvedConfig,
            configPath: config,
            hardware: AutotuneRecommendHardware(fingerprint: fingerprint, hmacIdentity: identity)
        )
        guard let incumbentKey = AutotuneModelUpgrade.incumbentCatalogKey(config: resolvedConfig, catalog: inputs.candidate.value) else {
            throw ValidationError("model upgrade: the configured model has no signed catalog row")
        }
        let configPath = config
        try await AutotuneModelUpgrade.withRunDownloadCleanup(
            receipt.artifacts,
            incumbentKey: incumbentKey,
            catalog: inputs.candidate.value,
            resolver: CachedModelArtifactResolver.forConfig(resolvedConfig),
            configuredKey: { AutotuneModelUpgrade.configuredCatalogKey(configPath: configPath, catalog: inputs.candidate.value) },
            servedPaths: { AutotuneModelUpgrade.servedArtifactPaths(configPath: configPath) }
        ) { keep in
            let heldLease = AutotuneModelUpgrade.LeaseSlot()
            try await drainThenIsolate(
                dependencies: dependencies,
                waitForIdle: { await AutotuneModelUpgrade.waitForLocalProviderIdle(port: resolvedConfig.port) },
                isOperatorPaused: { AutotuneModelUpgrade.operatorPausePersisted() },
                acquireLease: {
                    let acquisition = AutotuneModelUpgrade.acquireMaintenanceLease()
                    if case let .acquired(lease) = acquisition { heldLease.lease = lease }
                    return acquisition
                }
            ) {
                try await runAutotuneRecommend(
                    upgradeReceipt: receipt,
                    upgradeKeep: keep,
                    upgradeAcceleration: acceleration,
                    upgradeLeaseHeld: { heldLease.lease?.confirmHeld() ?? false }
                )
            }
        }
    }

    /// R029 step 3: the live provider is stopped only after it reports zero
    /// in-flight and queued requests, the persisted operator pause is clear,
    /// and this run holds the maintenance lifecycle lease; otherwise nothing
    /// is stopped and the run exits 75. The R022 isolation then stops it and
    /// restarts it on every exit of `operation`: success, failure or
    /// interrupt. The lease is released before the restart and on every exit.
    func drainThenIsolate(
        dependencies: AutotuneRunDependencies,
        waitForIdle: () async -> Bool,
        isOperatorPaused: () -> Bool,
        acquireLease: () -> AutotuneModelUpgrade.LeaseAcquisition,
        startLaunchdRestoreGuard: (ProviderConflict) throws -> ProviderLaunchdRestoreGuard? = {
            try ProviderDrainer().startLaunchdCrashRestoreGuard(for: $0)
        },
        operation: () async throws -> Void
    ) async throws {
        let conflict = try dependencies.detectConflict()
        // The unattended check stops only the serve that started it.
        func refuseForeignProvider(_ conflict: ProviderConflict) throws {
            guard unattended,
                  let reason = AutotuneModelUpgrade.providerMismatch(conflict, expectedPID: upgradeParentPID,
                systemLaunchDaemonInstalled: AutotuneModelUpgrade.systemLaunchDaemonInstalled())
            else { return }
            dependencies.writeStderr("model_upgrade: unattended check refused reason=\(reason); the provider was not stopped and the config is unchanged\n")
            throw ExitCode(75)
        }
        try refuseForeignProvider(conflict)
        // No live provider: there is no in-flight work to wait for.
        if conflict != .none {
            guard await waitForIdle() else {
                dependencies.writeStderr(
                    "model_upgrade: the provider was not confirmed idle within \(AutotuneModelUpgrade.idleWaitCeilingSeconds) s; it was not stopped and the config is unchanged\n"
                )
                throw ExitCode(75)
            }
        }
        if isOperatorPaused() {
            dependencies.writeStderr("model_upgrade: the operator paused this provider; it was not stopped and the config is unchanged\n")
            throw ExitCode(75)
        }
        let lease: AutotuneModelUpgrade.MaintenanceLease
        switch acquireLease() {
        case let .acquired(held):
            lease = held
        case let .held(reason):
            dependencies.writeStderr("model_upgrade: the lifecycle lease is held (\(reason)); the provider was not stopped and the config is unchanged\n")
            throw ExitCode(75)
        }
        defer { lease.release() }
        // The restarted provider takes its own startup lease, which a held
        // maintenance lease refuses, so the lease is released right before
        // the restart.
        var isolated = dependencies
        let detect = dependencies.detectConflict
        isolated.detectConflict = {
            let current = try detect()
            try refuseForeignProvider(current)
            return current
        }
        let restore = dependencies.restoreConflict
        isolated.restoreConflict = { conflict, restartForeground in
            lease.release()
            return try restore(conflict, restartForeground)
        }
        try await withRecommendLiveServeIsolation(
            dependencies: isolated,
            startLaunchdRestoreGuard: startLaunchdRestoreGuard,
            operation: operation
        )
    }

    /// SPEC-023-R029 steps 1-2: plan the incumbent plus every row that fits
    /// this Mac (only the incumbent for a pinned config), prefetch and verify
    /// them while the incumbent serves, and drop rows that fail.
    static func modelUpgradePrefetchReceipt(
        catalog: AutotuneStaticSelection<CandidateCatalog>,
        demandRank: DemandRank,
        rateCard: RateCardProjection,
        resolvedConfig: AppConfig?,
        configPath: String?,
        hardware: AutotuneRecommendHardware,
        probeCache: AutotuneProbeCacheStore = AutotuneProbeCacheStore(),
        benchmarker: AutotuneRecommendationBenchmarker? = nil
    ) async throws -> AutotuneArtifactPrefetchReceipt {
        guard let incumbentKey = AutotuneModelUpgrade.incumbentCatalogKey(config: resolvedConfig, catalog: catalog.value),
              let incumbentRow = catalog.value.rows[incumbentKey]
        else {
            throw ValidationError("model upgrade: the configured model has no signed catalog row")
        }
        let catalogSHA256 = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes)
        let planning = AutotuneRecommendRequest(
            hardware: hardware,
            demandRank: demandRank,
            candidateCatalog: catalog.value,
            candidateCatalogSHA256: catalogSHA256,
            rateCard: rateCard,
            benchmarks: [:],
            warnings: [],
            generatedAt: Date(),
            donorMode: false,
            buyerTTFTCeilingMS: 0,
            continuousBatchingGains: AutotuneContinuousBatchingGain.load(configPath: configPath ?? resolvedConfig?.configPath, hardware: hardware, catalog: catalog.value)
        )
        let cachedBenchmarks = probeCache.loadIdentityMatched(request: planning)
        let modelIDs: Set<String>
        if let reason = AutotuneModelUpgrade.pinReason(config: resolvedConfig) {
            FileHandle.standardError.write(Data("model_upgrade: pinned reason=\(reason); re-tuning the incumbent only\n".utf8))
            modelIDs = [incumbentRow.modelID]
        } else {
            modelIDs = AutotuneModelUpgrade.candidateModelIDs(
                catalog: catalog.value,
                demandRank: demandRank,
                rateCard: rateCard,
                hardware: hardware,
                incumbentKey: incumbentKey,
                cachedBenchmarks: cachedBenchmarks
            )
        }
        FileHandle.standardError.write(Data(
            "model_upgrade: prefetching \(modelIDs.count) signed candidate(s) while the current provider keeps serving\n".utf8
        ))
        let prefetcher = Self.budgetedUpgradePrefetcher(benchmarker, resolvedConfig: resolvedConfig, memoryGB: hardware.memoryGB)
        let resolver = prefetcher.artifactResolver
        // The incumbent and the row the config names when cleanup runs.
        let keepOnCleanup = {
            Set([incumbentKey] + (AutotuneModelUpgrade.configuredCatalogKey(configPath: configPath, catalog: catalog.value).map { [$0] } ?? []))
        }
        let outcome = try await prefetcher.prefetchArtifacts(
            candidateCatalog: catalog.value,
            hardware: hardware,
            candidateModelIDs: modelIDs,
            modelKeyOrder: AutotuneModelUpgrade.prefetchOrder(
                request: planning,
                incumbentKey: incumbentKey,
                cachedBenchmarks: cachedBenchmarks
            ),
            removeRunDownloadsOnFailureKeeping: keepOnCleanup,
            stopAtDiskFloor: true
        )
        for diagnostic in outcome.diagnostics.sorted(by: { $0.modelID < $1.modelID }) {
            FileHandle.standardError.write(Data("model_upgrade: dropped \(diagnostic.modelID): \(diagnostic.reason)\n".utf8))
        }
        let artifacts: [PrefetchedModelArtifact]
        do {
            artifacts = try AutotuneModelUpgrade.verifiedUpgradeArtifacts(outcome, incumbentModelID: incumbentRow.modelID)
        } catch {
            AutotuneModelUpgrade.removeUnselectedRunDownloads(
                outcome.artifacts,
                keepModelKeys: keepOnCleanup(),
                catalog: catalog.value,
                resolver: resolver,
                servedPaths: AutotuneModelUpgrade.servedArtifactPaths(configPath: configPath)
            )
            throw error
        }
        return AutotuneArtifactPrefetchReceipt(
            schemaVersion: AutotuneArtifactPrefetchReceipt.currentSchemaVersion,
            candidateCatalogSHA256: catalogSHA256,
            candidateCatalogVersion: catalog.value.version,
            candidateCatalogPolicyVersion: catalog.value.policyVersion,
            artifacts: artifacts
        )
    }

    /// R029 step 2 cap: the prefetcher an upgrade run uses, with the run's
    /// download budget, the free-space floor and the loadable-model-type
    /// check (#2485) installed on its downloader.
    static func budgetedUpgradePrefetcher(
        _ benchmarker: AutotuneRecommendationBenchmarker?,
        resolvedConfig: AppConfig?,
        memoryGB: Int
    ) -> AutotuneRecommendationBenchmarker {
        var resolver = benchmarker?.artifactResolver ?? CachedModelArtifactResolver.forConfig(resolvedConfig)
        let capBytes = AutotuneModelUpgrade.runDownloadCapBytes(memoryGB: memoryGB)
        resolver.downloader.runDownloadBudget = RunDownloadBudget(limitBytes: capBytes)
        let floorBytes = AutotuneModelUpgrade.upgradeFreeSpaceFloorBytes(memoryGB: memoryGB)
        resolver.downloader.freeSpaceReserveBytes = floorBytes
        resolver.downloader.loadableModelType = { await ModelRuntime.probeLoadsModelType($0, modelID: $1) }
        FileHandle.standardError.write(Data(
            "model_upgrade: this run downloads at most \(String(format: "%.1f", Double(capBytes) / 1_000_000_000)) GB and leaves at least \(String(format: "%.1f", Double(floorBytes) / 1_000_000_000)) GB free\n".utf8
        ))
        var prefetcher = benchmarker ?? AutotuneRecommendationBenchmarker()
        prefetcher.artifactResolver = resolver
        return prefetcher
    }

    static func recommendationPrefetchTrustWarnings(
        demand: AutotuneStaticSelection<DemandRank>,
        catalog: AutotuneStaticSelection<CandidateCatalog>,
        rateCard: AutotuneStaticSelection<RateCardProjection>,
        artifactFeed: AutotuneStaticSelection<QualifiedArtifactFeed?>
    ) -> Set<AutotuneRecommendWarning> {
        demand.warnings.union(catalog.warnings).union(rateCard.warnings).union(artifactFeed.warnings)
    }

    /// The draft model serve will use from the config this run applies to
    /// (`ProviderCapacity.servedDraftModel`). A run that writes config fails
    /// closed on a file serve cannot load; a read-only run warns and omits the
    /// draft term, which `models adopt-recommendation` and the config applier
    /// check again against the file before any write.
    static func recommendDraftModel(configPath: String?, failClosed: Bool) throws -> String? {
        do {
            return try ProviderCapacity.servedDraftModel(configPath: configPath)
        } catch {
            if failClosed {
                throw ValidationError("\(error); no state or config was changed")
            }
            FileHandle.standardError.write(Data("[warn] \(error)\n".utf8))
            return nil
        }
    }

    static func recommendationCoreForConfig(
        selected: AutotuneCandidateScore,
        selectedBenchmark: CandidateBenchmark,
        selectedRow: CandidateCatalog.Row,
        catalogVersion: String,
        catalogHash: String,
        hardware: AutotuneRecommendHardware,
        draftModel: String?,
        maxContextOverride: Int? = nil,
        maxBatchOverride: Int? = nil
    ) -> RecommendationCore {
        // SPEC-028: serve refuses more than one slot, or a context above the
        // draft cap, with a draft model. Calibration overrides get the same
        // cap, since serve would refuse them too.
        let draftCap = ProviderCapacity.draftModelContextLimit(
            physicalMemoryGB: hardware.memoryGB,
            draftModel: draftModel
        )
        var maxBatch = maxBatchOverride ?? (draftCap != nil ? 1 : hardware.recommendedMaxBatch)
        var maxContext = maxContextOverride ?? hardware.recommendedServeContext(
            modelID: selectedRow.modelID,
            verifiedConfigJSONData: selectedBenchmark.modelConfigJSONData,
            verifiedConfigSHA256: selectedBenchmark.modelConfigSHA256,
            verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes,
            catalogMinRAMGB: selectedRow.minRAMGB,
            draftModel: draftModel
        )
        if let draftCap, maxBatch > 1 || maxContext > draftCap {
            FileHandle.standardError.write(Data(
                "[warn] draft_model is configured: capping calibrated context \(maxContext) to \(min(maxContext, draftCap)) and max_concurrency \(maxBatch) to 1\n".utf8
            ))
            maxBatch = 1
            maxContext = min(maxContext, draftCap)
        }
        // A draft pin and a calibration override are only lowered. A tier
        // above 1 is only lowered by the full-context fit, which is what the
        // signed-row fleet check locks. A tier of 1 raises to the paged fit at
        // `maxContext` (already the paged-plan context when uncalibrated).
        if draftCap != nil || maxBatchOverride != nil || hardware.recommendedMaxBatch > 1 {
            if draftCap == nil, maxBatchOverride != nil, hardware.recommendedMaxBatch <= 1,
               let configData = selectedBenchmark.modelConfigJSONData,
               let configSHA = selectedBenchmark.modelConfigSHA256 {
                let fullFit = AutotuneModelContextCap.memoryFitBatchDepth(
                    configData: configData,
                    verifiedConfigSHA256: configSHA,
                    hardwareMemoryGB: hardware.memoryGB,
                    catalogMinRAMGB: selectedRow.minRAMGB,
                    calibrationContextTokens: maxContext,
                    verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                )
                let pagedFit = AutotuneModelContextCap.pagedFitBatchDepth(
                    configData: configData,
                    verifiedConfigSHA256: configSHA,
                    hardwareMemoryGB: hardware.memoryGB,
                    catalogMinRAMGB: selectedRow.minRAMGB,
                    contextTokens: maxContext,
                    verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                )
                let cap = max(fullFit ?? 0, pagedFit ?? 0)
                if cap > 0 {
                    maxBatch = max(1, min(maxBatch, cap))
                }
            } else {
                maxBatch = AutotuneModelContextCap.memoryBoundedSlots(
                    maxBatch,
                    context: maxContext,
                    verifiedConfigJSONData: selectedBenchmark.modelConfigJSONData,
                    verifiedConfigSHA256: selectedBenchmark.modelConfigSHA256,
                    hardwareMemoryGB: hardware.memoryGB,
                    catalogMinRAMGB: selectedRow.minRAMGB,
                    verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                )
            }
        } else {
            let configData = selectedBenchmark.modelConfigJSONData
            let configSHA = selectedBenchmark.modelConfigSHA256
            let fullFit = configData.flatMap { data in
                configSHA.flatMap { sha in
                    AutotuneModelContextCap.memoryFitBatchDepth(
                        configData: data,
                        verifiedConfigSHA256: sha,
                        hardwareMemoryGB: hardware.memoryGB,
                        catalogMinRAMGB: selectedRow.minRAMGB,
                        calibrationContextTokens: maxContext,
                        verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                    )
                }
            }
            let pagedFit = configData.flatMap { data in
                configSHA.flatMap { sha in
                    AutotuneModelContextCap.pagedFitBatchDepth(
                        configData: data,
                        verifiedConfigSHA256: sha,
                        hardwareMemoryGB: hardware.memoryGB,
                        catalogMinRAMGB: selectedRow.minRAMGB,
                        contextTokens: maxContext,
                        verifiedArtifactSizeBytes: selectedBenchmark.modelArtifactSizeBytes
                    )
                }
            }
            maxBatch = AutotuneModelContextCap.plannedRowCount(
                tierConstant: hardware.recommendedMaxBatch,
                pagedFit: pagedFit,
                fullContextFit: fullFit,
                hardwareMemoryGB: hardware.memoryGB,
                catalogMinRAMGB: selectedRow.minRAMGB
            )
        }
        return RecommendationCore(
            model: selected.model,
            targetContext: Self.spec023RecommendationProbeContext,
            knobs: WinningKnobs(
                kvBits: nil,
                maxBatch: maxBatch,
                maxContext: maxContext
            ),
            tpsMedian: selected.tokensPerSecond,
            ttftP95MS: 0,
            replicates: 0,
            modelArtifactPath: selectedBenchmark.modelArtifactPath,
            modelArtifactSHA256: selectedBenchmark.artifactSHA256,
            modelCatalogKey: selected.catalogKey,
            modelCatalogModelID: selectedRow.modelID,
            modelCatalogRevision: selectedRow.modelRevision,
            modelCatalogSHA256: selectedRow.modelSHA256,
            modelCatalogVersion: catalogVersion,
            modelCatalogHash: catalogHash
        )
    }

    /// Corrective #582 recovery owned by the CLI:
    /// drain (bootout) → recommend/apply with required evidence → restore.
    /// Pending-trust resubmit is a separate freshness-check path so rejected /
    /// cap / uncatalogued models cannot false-complete via stored evidence.
    private func runHardwareAdmissionRecovery() async throws {
        // Own the process group and cooperative cancellation before mutating
        // launchd so SIGTERM can restore instead of stranding a bootout.
        _ = autotuneBecomeProcessGroupLeader()
        let interruptFlag = AutotuneInterruptFlag()
        let signalSources = AutotuneSignalSources(flag: interruptFlag, cascadeToProcessGroup: true)
        defer { _ = signalSources }

        let conflict = try ProviderConflictDetector().detect()
        let shouldRestore: Bool
        switch conflict {
        case .none:
            shouldRestore = false
        case .launchdManaged, .foreground:
            shouldRestore = true
        }

        let drainer = ProviderDrainer()
        let restoreGuard = shouldRestore
            ? try drainer.startLaunchdCrashRestoreGuard(for: conflict)
            : nil

        let drainResult = try drainer.drain(
            conflict,
            port: port,
            graceSeconds: TimeInterval(drainGrace)
        )

        var recoveryError: Error?
        if case .portStillOpen(let openPort) = drainResult {
            recoveryError = ValidationError(
                "provider port \(openPort) still open after drain; cannot recover hardware admission safely"
            )
        } else if interruptFlag.isSet() {
            recoveryError = ExitCode(130)
        } else {
            do {
                var recovery = self
                recovery.apply = true
                recovery.requireHardwareEvidence = true
                recovery.submitHardwareEvidence = true
                try await recovery.runAutotuneRecommend()
            } catch {
                recoveryError = error
            }
        }

        var restoreError: Error?
        if shouldRestore {
            do {
                _ = try drainer.restore(conflict, restartForeground: true)
                restoreGuard?.dismiss()
            } catch {
                restoreError = error
            }
        }

        if let restoreError {
            if let recoveryError {
                FileHandle.standardError.write(
                    Data("hardware_admission_recovery_failed: \(recoveryError)\n".utf8)
                )
            }
            throw restoreError
        }
        if let recoveryError {
            throw recoveryError
        }
    }

    private func runRecommendationFreshnessCheck() async throws {
        let resolvedConfig = try? ConfigLoader.load(cli: CLIOverrides(configPath: config))
        let status = await RecommendationFreshnessChecker(providerID: resolvedConfig?.providerID).status()
        switch status {
        case .fresh:
            let storedEvidence = try? RecommendationStateStore.read().hardwareEvidence
            let evidenceOutcome = await Self.freshRecommendationEvidenceOutcome(
                storedEvidence: storedEvidence,
                submitEnabled: submitHardwareEvidence,
                submit: { evidence in
                    let submission = await AutotuneHardwareEvidenceSubmitter(config: resolvedConfig)
                        .submit(snapshot: evidence)
                    HardwareEvidenceOutcomeStore.record(submission)
                    if case .pending(let reason) = submission {
                        FileHandle.standardError.write(Data("\(reason)\n".utf8))
                    }
                    return submission
                }
            )
            switch evidenceOutcome {
            case .ready(let submitted):
                if submitted {
                    FileHandle.standardError.write(Data("hardware evidence resubmitted for stats verification\n".utf8))
                }
                print("recommendation_fresh")
            case .rerunRecommendation(let reason):
                FileHandle.standardError.write(Data("recommendation_stale: \(reason)\n".utf8))
                throw ExitCode(10)
            case .blocked(let reason):
                FileHandle.standardError.write(Data("hardware_evidence_unavailable: \(reason)\n".utf8))
                throw ExitCode(11)
            }
        case .missing, .stale, .trustBlocked:
            guard let failure = Self.recommendationFreshnessFailure(for: status) else {
                preconditionFailure("non-fresh recommendation status must have a failure mapping")
            }
            FileHandle.standardError.write(Data(failure.diagnostic.utf8))
            throw failure.exitCode
        }
    }

    struct RecommendationFreshnessFailure: Equatable {
        let diagnostic: String
        let exitCode: ExitCode
    }

    static func recommendationFreshnessFailure(
        for status: RecommendationFreshnessChecker.Status
    ) -> RecommendationFreshnessFailure? {
        switch status {
        case .fresh:
            return nil
        case .missing:
            return RecommendationFreshnessFailure(
                diagnostic: "recommendation_stale: missing stored recommendation\n",
                exitCode: ExitCode(10)
            )
        case .stale(let generatedAt):
            return RecommendationFreshnessFailure(
                diagnostic: "recommendation_stale: inputs changed since \(ISO8601DateFormatter.autotuneInternet.string(from: generatedAt))\n",
                exitCode: ExitCode(10)
            )
        case .trustBlocked(_, let warnings):
            let failures = warnings
                .intersection(AutotuneRecommendEngine.networkSubmissionBlockingWarnings)
                .map(\.rawValue)
                .sorted()
                .joined(separator: ", ")
            return RecommendationFreshnessFailure(
                diagnostic: "catalog_trust_blocked: \(failures)\n",
                exitCode: ExitCode(12)
            )
        }
    }

    static func freshRecommendationEvidenceOutcome(
        storedEvidence: AutotuneHardwareEvidenceSnapshot?,
        submitEnabled: Bool,
        submit: (AutotuneHardwareEvidenceSnapshot) async -> AutotuneHardwareEvidenceSubmission
    ) async -> FreshRecommendationEvidenceOutcome {
        guard submitEnabled else { return .ready(submitted: false) }
        guard let storedEvidence else {
            // Legacy state did not retain enough benchmark detail to recreate
            // verifier evidence safely. Exit 10 makes the installer run the
            // normal recommendation once and seed reusable evidence.
            return .rerunRecommendation("stored hardware evidence is missing")
        }
        switch await submit(storedEvidence) {
        case .submitted:
            return .ready(submitted: true)
        case .pending:
            // Evidence is already queued for this provider; admission waits on
            // the verifier, not on this install or update (SPEC-033-R003).
            return .ready(submitted: false)
        case .skipped(let reason):
            return .blocked(reason)
        case .failed(let reason):
            return .blocked(reason)
        }
    }

    static func requiredHardwareEvidenceBlockReason(
        submission: AutotuneHardwareEvidenceSubmission,
        required: Bool
    ) -> String? {
        guard required else { return nil }
        switch submission {
        case .submitted, .pending:
            return nil
        case .skipped(let reason), .failed(let reason):
            return reason
        }
    }

    /// Tolerant CSV split: trims each token and DROPS empty tokens.
    /// Use for fields where empty cells are operator-irrelevant noise.
    /// Do NOT use for FR-validated lists; use `parseCSVStrict` instead.
    static func parseCSV(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Strict CSV split for FR-validated lists. Preserves empty subsequences
    /// (so a stray comma produces an empty token) and rejects empty tokens
    /// with a clear error naming the flag. Closes round-1 audit A.4 / B.5:
    /// `parseCSV` silently dropped empty cells, allowing
    /// `--max-context-axis 4000,,8000` and `--candidate-models a,,b` to
    /// parse as 2-element lists instead of throwing.
    static func parseCSVStrict(_ raw: String, flag: String) throws -> [String] {
        let tokens = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for token in tokens {
            if token.isEmpty {
                throw ValidationError("\(flag) contains an empty cell; check for stray commas")
            }
        }
        return tokens
    }

    static func parseSizeB(_ raw: String) throws -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixStripped: String
        if trimmed.lowercased().hasSuffix("b") {
            suffixStripped = String(trimmed.dropLast())
        } else {
            suffixStripped = trimmed
        }
        guard let value = Double(suffixStripped), value > 0 else {
            throw ValidationError("model size must be a positive value like 7B")
        }
        return value
    }

    static func parseKvBitsAxis(_ raw: String) throws -> [Int?] {
        let cells = try parseCSVStrict(raw, flag: "--kv-bits-axis")
        guard !cells.isEmpty else {
            throw ValidationError("--kv-bits-axis must contain at least one cell")
        }
        return try cells.map { cell in
            if cell.lowercased() == "unset" {
                return nil
            }
            guard let value = Int(cell), value == 4 || value == 8 else {
                throw ValidationError("--kv-bits-axis cells must be unset, 4, or 8")
            }
            return value
        }
    }

    static func parsePositiveIntAxis(_ raw: String, flag: String) throws -> [Int] {
        let cells = try parseCSVStrict(raw, flag: flag)
        guard !cells.isEmpty else {
            throw ValidationError("\(flag) must contain at least one cell")
        }
        return try cells.map { cell in
            guard let value = Int(cell), value > 0 else {
                throw ValidationError("\(flag) cells must be positive integers")
            }
            return value
        }
    }

    static func parseMaxContextAxis(_ raw: String, targetContext: Int) throws -> [Int] {
        // Empty raw value (the default) maps to a single cell at --target-context
        // per FR-B.1's "empty default treated as [--target-context]" rule. We
        // check the raw form here so a literal empty string is OK while a
        // stray-comma form like "," or "4000,,8000" still fails strict parse.
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [targetContext]
        }
        let cells = try parseCSVStrict(raw, flag: "--max-context-axis")
        let values = try cells.map { cell in
            guard let value = Int(cell), value > 0 else {
                throw ValidationError("--max-context-axis cells must be positive integers")
            }
            guard value >= targetContext else {
                throw ValidationError("--max-context-axis cell \(value) is below --target-context \(targetContext)")
            }
            return value
        }.sorted()
        guard Set(values).count == values.count else {
            throw ValidationError("--max-context-axis must not contain duplicate cells")
        }
        return values
    }

    static func donorModeApplyWarning(for selectedModel: String) -> String {
        "DONOR MODE: \(selectedModel) does not meet rate-card or hardware requirements on this Mac."
    }
}

struct AutotuneCandidate: Equatable {
    let modelID: String
    let sizeB: Double
}

struct AutotunePlan: Equatable {
    enum Source: Equatable, CustomStringConvertible {
        case defaultList
        case explicit

        var description: String {
            switch self {
            case .defaultList:
                return "largest-first default list"
            case .explicit:
                return "operator-supplied order"
            }
        }
    }

    let candidates: [String]
    let source: Source
    let warning: String?
}

struct AutotuneStage1Request {
    var db: AutotuneDB
    var runID: String
    var candidates: [String]
    var candidatesBySize: [String]?
    var targetContext: Int
    var gateTTFTMS: Int
    var stage1Replicates: Int
    var port: Int
    var drainGrace: Int
    var cancellationReason: () -> AutotuneCancellationReason?
}

struct AutotuneStage2Request {
    var db: AutotuneDB
    var runID: String
    var selectedModel: String
    var kvBitsAxis: [Int?]
    var maxBatchAxis: [Int]
    var maxContextAxis: [Int]
    var targetContext: Int
    var gateTTFTMS: Int
    var stage2Replicates: Int
    var tpsTieEpsilon: Double
    var port: Int
    var drainGrace: Int
    var cancellationReason: () -> AutotuneCancellationReason?
}

enum FreshRecommendationEvidenceOutcome: Equatable {
    case ready(submitted: Bool)
    case rerunRecommendation(String)
    case blocked(String)
}

struct AutotuneRunDependencies {
    var now: () -> Date
    var makeRunID: () -> String
    var makeInterruptFlag: () -> AutotuneInterruptFlag
    var installSignalSources: (AutotuneInterruptFlag) -> AnyObject?
    var machineFingerprint: () -> MachineFingerprint
    var makeDB: (String) throws -> AutotuneDB
    var detectConflict: () throws -> ProviderConflict
    var drainConflict: (ProviderConflict, Int, TimeInterval) throws -> ProviderDrainResult
    var restoreConflict: (ProviderConflict, Bool) throws -> ProviderRestoreResult
    var runStage1: (AutotuneStage1Request) async throws -> Stage1IteratorResult
    var runStage2: (AutotuneStage2Request) async throws -> Stage2HillClimbResult
    var emitRecommendation: (RecommendationInputs) throws -> EmittedRecommendation
    var applyConfig: (RecommendationCore, Date, String?) throws -> ConfigApplier.AppliedConfig
    var writeStdout: (String) -> Void
    var writeStderr: (String) -> Void
    var upgradeRunLockURL: URL = AutotuneModelUpgrade.runLockURL

    static var production: AutotuneRunDependencies {
        AutotuneRunDependencies(
        now: Date.init,
        makeRunID: { UUID().uuidString },
        makeInterruptFlag: AutotuneInterruptFlag.init,
        installSignalSources: { AutotuneSignalSources(flag: $0) },
        machineFingerprint: { MachineFingerprinter().sample() },
        makeDB: { try AutotuneDB(path: $0) },
        detectConflict: { try ProviderConflictDetector().detect() },
        drainConflict: { conflict, port, grace in
            try ProviderDrainer().drain(conflict, port: port, graceSeconds: grace)
        },
        restoreConflict: { conflict, restartForeground in
            try ProviderDrainer().restore(conflict, restartForeground: restartForeground)
        },
        runStage1: { request in
            try await Stage1Iterator(
                candidateProviderRunner: { try CandidateProviderRunner() },
                providerPreWarmer: ProviderPreWarmer(stopGraceSeconds: Double(request.drainGrace)),
                autotuneDB: request.db,
                runID: request.runID,
                candidates: request.candidates,
                candidatesBySize: request.candidatesBySize,
                targetContext: request.targetContext,
                gateTTFTMS: request.gateTTFTMS,
                stage1Replicates: request.stage1Replicates,
                port: request.port,
                prober: Stage1Prober(stopGraceSeconds: Double(request.drainGrace)),
                cancellationReason: request.cancellationReason
            ).run()
        },
        runStage2: { request in
            try await Stage2HillClimb(
                candidateProviderRunner: { try CandidateProviderRunner() },
                prober: Stage2Prober(stopGraceSeconds: Double(request.drainGrace)),
                autotuneDB: request.db,
                selectedModel: request.selectedModel,
                kvBitsAxis: request.kvBitsAxis,
                maxBatchAxis: request.maxBatchAxis,
                maxContextAxis: request.maxContextAxis,
                targetContext: request.targetContext,
                gateTTFTMS: request.gateTTFTMS,
                stage2Replicates: request.stage2Replicates,
                tpsTieEpsilon: request.tpsTieEpsilon,
                port: request.port,
                runID: request.runID,
                cancellationReason: request.cancellationReason
            ).run()
        },
        emitRecommendation: { try RecommendationEmitter().build($0) },
        applyConfig: { recommendation, now, configPath in
            let rawPath = configPath ?? AppConfig.defaultConfigPath
            let expanded = ConfigLoader.expandTilde(rawPath)
            // The sweep's measured pair is not the SPEC-023-R018 generated
            // pair, so it is written operator-owned (no provenance record).
            return try ConfigApplier(configPath: URL(fileURLWithPath: expanded)).apply(
                recommendation: recommendation,
                now: now,
                recordsProvenance: false
            )
        },
        writeStdout: { FileHandle.standardOutput.write(Data($0.utf8)) },
        writeStderr: { FileHandle.standardError.write(Data($0.utf8)) }
        )
    }
}
