import Foundation
import XCTest
@testable import MacProviderCLILib
import MacProviderCore

/// SPEC-001-R019: each warm member's continuous-batching self-check and
/// admission are its own, and another member's load, eviction, promotion or
/// swap never touches them. Fixture runtimes: no model is loaded.
final class WarmMemberPolicyTests: XCTestCase {
    private static let hashA = String(repeating: "a", count: 64)
    private static let hashB = String(repeating: "b", count: 64)
    private static let hashC = String(repeating: "c", count: 64)

    private struct UnexpectedLoad: Error {}

    private static func fixture(_ modelID: String, hash: String, warmSwapEnabled: Bool = false) -> ModelRuntime {
        ModelRuntime(
            modelID: modelID, modelHash: hash, maxBatch: 4, warmSwapEnabled: warmSwapEnabled,
            loader: { _ in throw UnexpectedLoad() },
            testLoader: { target in (target, Self.hashC) })
    }

    /// Records which member's background work was stopped, as `serve` wires it.
    private final class Harness: @unchecked Sendable {
        let table = WarmModelTable<ModelRuntime>()
        let services = WarmSetMemberServices()
        let gate = AsyncGate()
        private let lock = NSLock()
        private var gatedModels: Set<String> = []
        var loader: WarmModelLoader<ModelRuntime>!
        var boot: WarmSetBoot<ModelRuntime>!
        var stopped: [Int] = []

        var gated: Set<String> {
            get { lock.lock(); defer { lock.unlock() }; return gatedModels }
            set { lock.lock(); gatedModels = newValue; lock.unlock() }
        }

        init() {
            let hashes = ["model-b": WarmMemberPolicyTests.hashB, "model-c": WarmMemberPolicyTests.hashC]
            loader = WarmModelLoader(
                table: table, budget: SharedModelMemoryBudget(), limitBytes: { Int.max / 4 }, idlePollNanoseconds: 1_000_000,
                factory: { [unowned self] spec in
                    if self.gated.contains(spec.modelID) { await self.gate.wait() }
                    return WarmMemberPolicyTests.fixture(spec.modelID, hash: hashes[spec.modelID] ?? WarmMemberPolicyTests.hashC)
                },
                beforeUnload: { [unowned self] runtime in
                    self.record(runtime.memoryBudgetMemberID)
                    await self.services.stop(memberID: runtime.memoryBudgetMemberID)
                })
            boot = WarmSetBoot(
                table: table, loader: loader, supportedModels: ["model-a", "model-b", "model-c"],
                loadSpec: { WarmModelLoadSpec(modelID: $0, estimatedResidentBytes: 1, minimumRowKVBytes: 0) },
                memberInfo: { runtime in
                    let rows = await runtime.warmSetRowReservation()
                    let snapshot = await runtime.currentSnapshot()
                    return WarmModelMemberInfo(
                        maxContextTokens: rows.tokensPerRow, slotsTotal: rows.rows,
                        modelHash: await runtime.loadedModelHash,
                        cbSelfCheck: snapshot.continuousBatching?.selfCheck,
                        engine: WarmModelEngineState(snapshot: snapshot))
                },
                log: { _ in })
            services.gate = boot
        }

        private func record(_ memberID: Int) {
            lock.lock(); stopped.append(memberID); lock.unlock()
        }

        var stoppedMembers: [Int] { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    /// Opens once; every waiter before and after proceeds.
    private actor AsyncGate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    /// A stand-in for a member's self-check: runs until cancelled.
    private final class Worker: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelledFlag = false
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelledFlag }
        func task() -> Task<Void, Never> {
            Task {
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
                self.lock.lock(); self.cancelledFlag = true; self.lock.unlock()
            }
        }
    }

    private struct MemberState: Equatable {
        let selfCheck: ContinuousBatchingSelfCheckState
        let continuousBatching: RuntimeContinuousBatchingSnapshot?
        let servedSlots: Int
        let modelHash: String?
    }

    private func state(_ runtime: ModelRuntime) async -> MemberState {
        let snapshot = await runtime.currentSnapshot()
        return MemberState(
            selfCheck: await runtime.continuousBatchingSelfCheckState(),
            continuousBatching: snapshot.continuousBatching,
            servedSlots: await runtime.servedSlotLimitForTest(),
            modelHash: snapshot.modelHash)
    }

    private func eventually(_ condition: @escaping @Sendable () async -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("condition not reached")
    }

    // MARK: R019 invariant

    func testAnotherMembersLoadEvictionAndPromotionLeaveAMembersSelfCheckAndAdmissionAlone() async throws {
        let h = Harness()
        let primary = Self.fixture("model-a", hash: Self.hashA)
        try await h.boot.adoptPrimary(modelID: "model-a", runtime: primary)
        let loadedB = await h.boot.load("model-b")
        XCTAssertEqual(loadedB, .loaded)
        let memberB = try XCTUnwrap(h.table.entry(modelID: "model-b")?.runtime)
        let keyB = ContinuousBatchingSelfCheckKey(
            modelSHA256: Self.hashB, metallibSHA256: "m", kernelIdentifier: "k", hardwareClass: "h",
            osBuild: "o", runtimeBuild: "r", decodeWindow: 1)
        let report = ContinuousBatchingSelfCheckReport(decision: "granted", servedSlots: 2, verifiedSlots: 2, key: keyB)
        let applied = await memberB.applyContinuousBatchingSelfCheck(.granted(slots: 2), servedSlots: 2, report: report)
        XCTAssertTrue(applied)
        let workerB = Worker()
        h.services.add(memberID: memberB.memoryBudgetMemberID, workerB.task())
        let before = await state(memberB)
        XCTAssertEqual(before.selfCheck, .granted(slots: 2))
        XCTAssertEqual(before.servedSlots, 2)

        // Another member loads and is evicted.
        let loadedC = await h.boot.load("model-c")
        XCTAssertEqual(loadedC, .loaded)
        let memberC = try XCTUnwrap(h.table.entry(modelID: "model-c")?.runtime)
        let workerC = Worker()
        h.services.add(memberID: memberC.memoryBudgetMemberID, workerC.task())
        let afterLoad = await state(memberB)
        XCTAssertEqual(afterLoad, before)
        try await h.loader.evict("model-c")
        await eventually { workerC.cancelled }
        XCTAssertEqual(h.stoppedMembers, [memberC.memoryBudgetMemberID], "only the evicted member's work stops")
        let afterEvict = await state(memberB)
        XCTAssertEqual(afterEvict, before)

        // The member is promoted, then the old primary is evicted.
        await h.boot.runSwapTurn { try? await h.boot.promoteInSwapTurn("model-b") }
        XCTAssertTrue(h.table.primaryRuntime() === memberB)
        let afterPromotion = await state(memberB)
        XCTAssertEqual(afterPromotion, before, "the promoted primary keeps its own admission and self-check")
        try await h.loader.evict("model-a")
        XCTAssertEqual(h.stoppedMembers, [memberC.memoryBudgetMemberID, primary.memoryBudgetMemberID])
        let afterOldPrimaryEvicted = await state(memberB)
        XCTAssertEqual(afterOldPrimaryEvicted, before)
        XCTAssertFalse(workerB.cancelled, "another member's load, eviction or promotion never stops a member's self-check")
        XCTAssertEqual(h.services.memberIDs(), [memberB.memoryBudgetMemberID])
        await h.services.stop(memberID: memberB.memoryBudgetMemberID)
        XCTAssertTrue(workerB.cancelled)
    }

    func testOnlyTheUnloadedMembersOwnWorkStopsBeforeItsRuntimeUnloads() async throws {
        let h = Harness()
        try await h.boot.adoptPrimary(modelID: "model-a", runtime: Self.fixture("model-a", hash: Self.hashA))
        _ = await h.boot.load("model-b")
        _ = await h.boot.load("model-c")
        let memberB = try XCTUnwrap(h.table.entry(modelID: "model-b")?.runtime)
        let memberC = try XCTUnwrap(h.table.entry(modelID: "model-c")?.runtime)
        let workerB = Worker()
        let workerC = Worker()
        h.services.add(memberID: memberB.memoryBudgetMemberID, workerB.task())
        h.services.add(memberID: memberC.memoryBudgetMemberID, workerC.task())

        let outcome = await h.boot.unload("model-b")
        XCTAssertEqual(outcome, .unloaded)
        XCTAssertTrue(workerB.cancelled, "stopped and awaited before the runtime unloaded")
        XCTAssertFalse(workerC.cancelled)
        XCTAssertEqual(h.stoppedMembers, [memberB.memoryBudgetMemberID])
        XCTAssertEqual(h.services.memberIDs(), [memberC.memoryBudgetMemberID])
        await h.services.stop(memberID: memberC.memoryBudgetMemberID)
    }

    /// A member's check starts only while it is warm and no load, eviction
    /// or swap runs; a load never waits for a check.
    func testAMembersSelfCheckWaitsWhileAnotherMemberLoads() async throws {
        let h = Harness()
        try await h.boot.adoptPrimary(modelID: "model-a", runtime: Self.fixture("model-a", hash: Self.hashA))
        _ = await h.boot.load("model-b")
        let memberB = try XCTUnwrap(h.table.entry(modelID: "model-b")?.runtime).memoryBudgetMemberID
        let idle = await h.services.stepAllowed(memberID: memberB)
        XCTAssertTrue(idle)

        h.gated = ["model-c"]
        let load = Task { await h.boot.load("model-c") }
        await eventually { h.table.entry(modelID: "model-c")?.state == .loading }
        let duringLoad = await h.services.stepAllowed(memberID: memberB)
        XCTAssertFalse(duringLoad)
        await h.gate.release()
        let loaded = await load.value
        XCTAssertEqual(loaded, .loaded)
        let afterLoad = await h.services.stepAllowed(memberID: memberB)
        XCTAssertTrue(afterLoad)

        // During a swap turn, and for a member that is not warm.
        let inTurn = await h.loader.exclusive { await h.services.stepAllowed(memberID: memberB) }
        XCTAssertFalse(inTurn)
        let unknown = await h.services.stepAllowed(memberID: -1)
        XCTAssertFalse(unknown)
        let detached = await WarmSetMemberServices().stepAllowed(memberID: memberB)
        XCTAssertFalse(detached, "no member work acts before the warm set exists")
    }

    func testAMembersWireEntryCarriesItsOwnSelfCheckAndEngine() async throws {
        let h = Harness()
        try await h.boot.adoptPrimary(modelID: "model-a", runtime: Self.fixture("model-a", hash: Self.hashA))
        _ = await h.boot.load("model-b")
        let memberB = try XCTUnwrap(h.table.entry(modelID: "model-b")?.runtime)
        let report = ContinuousBatchingSelfCheckReport(decision: "deferred", servedSlots: 1, verifiedSlots: 1, key: nil)
        await memberB.setContinuousBatchingSelfCheckReport(report)
        await h.services.published(memberID: memberB.memoryBudgetMemberID)

        let views = h.table.views.value
        XCTAssertEqual(views.last?.info?.cbSelfCheck, report)
        let entries = WarmModelsWire.entries(
            primaryFields: [
                "model_id": "model-a",
                "cb_self_check": ["decision": "granted"],
                "engine_profile": ["chip_class": "m5_max", "ram_class_gb": 128, "engine_family": "native_mtp"],
            ],
            primarySlotsTotal: 4, primarySlotsFree: 4, views: views)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual((entries[0]["cb_self_check"] as? [String: String])?["decision"], "granted", "top-level is the primary's")
        let member = entries[1]
        XCTAssertEqual((member["cb_self_check"] as? [String: Any])?["decision"] as? String, "deferred")
        let profile = try XCTUnwrap(member["engine_profile"] as? [String: Any])
        XCTAssertEqual(profile["chip_class"] as? String, "m5_max")
        XCTAssertEqual(profile["ram_class_gb"] as? Int, 128)
        XCTAssertEqual(profile["engine_family"] as? String, "general_mlx", "the member's own engine, not the primary's")
        XCTAssertEqual(profile["native_mtp_active"] as? Bool, false)
        XCTAssertEqual(profile["max_stable_context_tokens"] as? Int, views.last?.info?.maxContextTokens)

        // Without a primary engine profile no member profile is sent.
        let bare = WarmModelsWire.entries(
            primaryFields: ["model_id": "model-a"], primarySlotsTotal: 4, primarySlotsFree: 4, views: views)
        XCTAssertNil(bare[1]["engine_profile"])
    }

    func testAPrimaryNeverPublishesIntoTheMemberInfo() async throws {
        let h = Harness()
        let primary = Self.fixture("model-a", hash: Self.hashA)
        try await h.boot.adoptPrimary(modelID: "model-a", runtime: primary)
        await h.services.published(memberID: primary.memoryBudgetMemberID)
        XCTAssertNil(h.table.views.value.first?.info, "the primary's values are the top-level fields")
    }

    // MARK: Served slots, as for a single-model provider of the member's model

    func testAMembersServedSlotsAreSetUpLikeTheBootModels() async throws {
        let store = ContinuousBatchingSelfCheckStore(
            configPath: FileManager.default.temporaryDirectory
                .appendingPathComponent("warm-member-policy-\(UUID().uuidString)").appendingPathComponent("config.yaml").path)
        let plan = AutoServedSlots.Plan(rows: 4, initialServed: 3, ownerPinned: nil, reason: "self_check_pending")
        var made = 0
        let runtime = Self.fixture("model-b", hash: Self.hashB)
        let driver = await WarmSetMemberServices.configureMemberSelfCheck(
            runtime: runtime, plan: plan, serialOnlyRoute: false, store: store, provisional: nil,
            makeDriver: { _ in
                made += 1
                return ContinuousBatchingSelfCheckDriver(
                    runtime: runtime, providerStatus: ProviderStatus(modelID: "model-a", modelLoaded: true, capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)),
                    store: store, ownerPinnedSlots: nil, log: { _ in })
            },
            log: { _ in })
        XCTAssertNotNil(driver)
        XCTAssertEqual(made, 1)
        // A tuple that cannot batch serves one slot, as the boot model would.
        let served = await runtime.servedSlotLimitForTest()
        XCTAssertEqual(served, 1)

        for (plan, serialOnly) in [
            (nil, false),
            (plan, true),
            (AutoServedSlots.Plan(rows: 4, initialServed: 1, ownerPinned: nil, reason: "emergency_off"), false),
        ] as [(AutoServedSlots.Plan?, Bool)] {
            let other = Self.fixture("model-c", hash: Self.hashC)
            let none = await WarmSetMemberServices.configureMemberSelfCheck(
                runtime: other, plan: plan, serialOnlyRoute: serialOnly, store: store, provisional: nil,
                makeDriver: { _ in XCTFail("no driver expected"); return driver! }, log: { _ in })
            XCTAssertNil(none)
        }
    }

    // MARK: One check at a time

    func testSelfCheckTurnIsExclusiveFIFOAndACancelledWaiterLeaves() async throws {
        let turn = ContinuousBatchingSelfCheckTurn()
        let first = await turn.acquire()
        XCTAssertTrue(first)
        let order = OrderLog()
        let second = Task { if await turn.acquire() { order.append("second") } }
        await eventually { await turn.waiterCount == 1 }
        let cancelled = Task { await turn.acquire() }
        await eventually { await turn.waiterCount == 2 }
        let third = Task { if await turn.acquire() { order.append("third") } }
        await eventually { await turn.waiterCount == 3 }
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        XCTAssertFalse(cancelledResult)
        let waiting = await turn.waiterCount
        XCTAssertEqual(waiting, 2, "the cancelled waiter left the queue")
        XCTAssertEqual(order.all, [])
        await turn.release()
        await second.value
        XCTAssertEqual(order.all, ["second"])
        await turn.release()
        await third.value
        XCTAssertEqual(order.all, ["second", "third"])
        await turn.release()
        let held = await turn.isHeld
        XCTAssertFalse(held)
    }

    // MARK: Native MTP per member

    func testAMembersNativeMTPIsResolvedForItsOwnSignedRowAndArtifact() async throws {
        let authority = ModelRuntimeTargetAuthority(
            modelArgument: "/verified/model-b", artifactSHA256: String(repeating: "b", count: 64), catalogRevision: "r7")
        let binding = try ServeCommand.warmSetMemberBinding(
            modelID: "Model-B", authorities: ["model-b": authority],
            catalogKeys: ["model-b": "family/model-b-4bit"], primaryVerified: true)
        XCTAssertEqual(binding.catalogKey, "family/model-b-4bit")
        let trust = ServeCommand.CatalogRuntimeTrust(
            state: "trusted", releaseID: "rel-1", digest: String(repeating: "d", count: 64), signerKeyID: "k", source: "baked")
        let calls = OrderLog()
        let resolve: (ServeCommand.CatalogRuntimeTrust, String, String, String) async -> ServeCommand.NativeMTPResolvedAdmission? = { trust, key, path, sha in
            calls.append("\(trust.releaseID)|\(key)|\(path)|\(sha)")
            return nil
        }
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.nativeMTPMode = .auto
        let resolved = await ServeCommand.warmSetMemberNativeMTP(
            config: config, binding: binding, catalogTrust: trust, resolve: resolve)
        XCTAssertEqual(calls.all, ["rel-1|family/model-b-4bit|/verified/model-b|\(authority.artifactSHA256)"])
        XCTAssertEqual(resolved.mode, .auto, "the member gets the configured mode, as the boot model does")
        XCTAssertNil(resolved.authority, "no signed admission resolved: none is claimed")

        // No resolution without the member's own signed row, a catalog trust, or with the mode off.
        var unkeyed = binding
        unkeyed.catalogKey = nil
        var off = config
        off.nativeMTPMode = .off
        for (cfg, bind, trusted) in [(config, unkeyed, trust as ServeCommand.CatalogRuntimeTrust?), (config, binding, nil), (off, binding, trust)] {
            let inputs = await ServeCommand.warmSetMemberNativeMTP(config: cfg, binding: bind, catalogTrust: trusted, resolve: resolve)
            XCTAssertEqual(inputs.mode, cfg.nativeMTPMode)
            XCTAssertNil(inputs.authority)
            XCTAssertNil(inputs.sidecarPath)
        }
        XCTAssertEqual(calls.all.count, 1)
    }

    func testASwapTargetsNativeMTPIsResolvedForItsOwnSignedRowNotTheStartupModels() async throws {
        // The #2531 swap e2e: a Llama boot whose startup admission resolved no
        // sidecar swapped to Inkling and rejected native MTP with
        // sidecar_missing, so no self-check ran. The target resolves its own.
        let inkling = ModelRuntimeTargetAuthority(
            modelArgument: "/verified/inkling", artifactSHA256: String(repeating: "c", count: 64), catalogRevision: "r3")
        let trust = ServeCommand.CatalogRuntimeTrust(
            state: "trusted", releaseID: "rel-9", digest: String(repeating: "e", count: 64), signerKeyID: "k", source: "lab")
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.nativeMTPMode = .auto
        let calls = OrderLog()
        let resolve: (ServeCommand.CatalogRuntimeTrust, String, String, String) async -> ServeCommand.NativeMTPResolvedAdmission? = { trust, key, path, sha in
            calls.append("\(trust.releaseID)|\(key)|\(path)|\(sha)")
            return nil
        }
        let none = await ServeCommand.switchTargetNativeMTPAdmission(
            modelID: "thinkingmachines/inkling-2-mini", authorities: ["thinkingmachines/inkling-2-mini": inkling],
            catalogKeys: ["thinkingmachines/inkling-2-mini": "thinkingmachines/inkling-2-mini"],
            config: config, catalogTrust: trust, resolve: resolve)
        XCTAssertNil(none, "no signed admission resolved: none is claimed")
        XCTAssertEqual(calls.all, ["rel-9|thinkingmachines/inkling-2-mini|/verified/inkling|\(inkling.artifactSHA256)"])
        // An unverified target is never resolved.
        let unbound = await ServeCommand.switchTargetNativeMTPAdmission(
            modelID: "other/model", authorities: ["thinkingmachines/inkling-2-mini": inkling], catalogKeys: [:],
            config: config, catalogTrust: trust, resolve: resolve)
        XCTAssertNil(unbound)
        XCTAssertEqual(calls.all.count, 1)

        // The runtime loads a target with its own inputs when they resolve,
        // and keeps the startup model's only when they do not.
        let startup = NativeMTPSwapAdmission(sidecarPath: "/startup/native-mtp-admission.json", artifactRoot: "/store")
        let own = NativeMTPSwapAdmission(sidecarPath: "/feed/inkling/native-mtp-admission.json", artifactRoot: "/store")
        let resolver: @Sendable (String) async -> NativeMTPSwapAdmission? = { target in
            target == "thinkingmachines/inkling-2-mini" ? own : nil
        }
        let swapped = await ModelRuntime.nativeMTPAdmissionInputs(
            forTarget: "thinkingmachines/inkling-2-mini", resolver: resolver, startup: startup)
        XCTAssertEqual(swapped, own)
        let back = await ModelRuntime.nativeMTPAdmissionInputs(
            forTarget: "meta-llama/llama-3.2-3b-instruct", resolver: resolver, startup: startup)
        XCTAssertEqual(back, startup)
        let unresolved = await ModelRuntime.nativeMTPAdmissionInputs(
            forTarget: "thinkingmachines/inkling-2-mini", resolver: nil, startup: startup)
        XCTAssertEqual(unresolved, startup)
    }

    /// #2530 4.2: a swap to a row only the live catalog carries (resolved
    /// after startup, so not in the startup authority map) gets its own
    /// signed admission, bound to that catalog's release, and the runtime
    /// then loads the target with those inputs instead of the startup
    /// model's, which no other model's tuple can pass.
    func testASwapToALiveCatalogOnlyTargetResolvesItsOwnNativeMTPAdmission() async throws {
        let sage = "hygaard/sage-s2.1-flash-oq4e-mtp"
        let sageAuthority = ModelRuntimeTargetAuthority(
            modelArgument: "/verified/sage", artifactSHA256: String(repeating: "d", count: 64), catalogRevision: "r7")
        let startupTrust = ServeCommand.CatalogRuntimeTrust(
            state: "trusted", releaseID: "rel-9", digest: String(repeating: "e", count: 64), signerKeyID: "k", source: "baked")
        let liveTrust = ServeCommand.CatalogRuntimeTrust(
            state: "trusted", releaseID: "rel-10", digest: String(repeating: "a", count: 64), signerKeyID: "k", source: "live")
        var config = AppConfig.defaults(configPath: "/tmp/macprovider-test.yaml")
        config.nativeMTPMode = .auto
        let lateCalls = OrderLog()
        let late: (String) async -> ServeCommand.LateSwitchTargetBinding? = { target in
            lateCalls.append(target)
            guard target == sage else { return nil }
            return ServeCommand.LateSwitchTargetBinding(
                authorities: [sage: sageAuthority], catalogKeys: [sage: sage], catalogTrust: liveTrust)
        }
        let resolveCalls = OrderLog()
        let authority = NativeMTPResolvedArtifactAuthority.uncheckedForTesting(
            releaseID: "rel-10", signerKeyID: AutotuneStaticInputs.keyID, feedSHA256: String(repeating: "f", count: 64),
            modelKey: sage, artifactID: "artifact", hashAlgorithm: NativeMTPResolvedArtifactAuthority.nativeMTPHashAlgorithm,
            hash: sageAuthority.artifactSHA256, verificationStatus: "verified", targetURLPath: "/verified/sage",
            targetSHA256: sageAuthority.artifactSHA256)
        let resolve: (ServeCommand.CatalogRuntimeTrust, String, String, String) async -> ServeCommand.NativeMTPResolvedAdmission? = { trust, key, path, sha in
            resolveCalls.append("\(trust.releaseID)|\(key)|\(path)|\(sha)")
            return ServeCommand.NativeMTPResolvedAdmission(
                authority: authority, sidecarPath: "/feed/sage/native-mtp-admission.json", artifactRoot: "/store")
        }

        let admission = await ServeCommand.switchTargetNativeMTPAdmission(
            modelID: sage, authorities: [:], catalogKeys: [:],
            config: config, catalogTrust: startupTrust, late: late, resolve: resolve)
        let own = try XCTUnwrap(admission, "a late target with an admitted tuple gets its own admission")
        XCTAssertEqual(own.sidecarPath, "/feed/sage/native-mtp-admission.json")
        XCTAssertEqual(own.artifactRoot, "/store")
        XCTAssertEqual(own.authority, authority)
        XCTAssertEqual(lateCalls.all, [sage])
        XCTAssertEqual(resolveCalls.all, ["rel-10|\(sage)|/verified/sage|\(sageAuthority.artifactSHA256)"],
                       "bound to the live catalog the target was verified against")

        // The runtime's swap load reads the target's own inputs.
        let startup = NativeMTPSwapAdmission(sidecarPath: "/startup/native-mtp-admission.json", artifactRoot: "/store")
        let loaded = await ModelRuntime.nativeMTPAdmissionInputs(
            forTarget: sage, resolver: { _ in admission }, startup: startup)
        XCTAssertEqual(loaded, own)

        // A startup target never reaches the late path; with native MTP not
        // in auto mode nothing is resolved late either.
        let startupOnly = await ServeCommand.switchTargetNativeMTPAdmission(
            modelID: sage, authorities: [sage: sageAuthority], catalogKeys: [sage: sage],
            config: config, catalogTrust: startupTrust, late: late, resolve: resolve)
        XCTAssertNotNil(startupOnly)
        XCTAssertEqual(lateCalls.all, [sage])
        var off = config
        off.nativeMTPMode = .off
        let offAdmission = await ServeCommand.switchTargetNativeMTPAdmission(
            modelID: sage, authorities: [:], catalogKeys: [:],
            config: off, catalogTrust: startupTrust, late: late, resolve: resolve)
        XCTAssertNil(offAdmission)
        XCTAssertEqual(lateCalls.all, [sage])
    }

    func testOnlyAMembersServePathAdmissionEventNamesItsModel() throws {
        let member = ModelRuntime.nativeMTPServePathRejectionLogLine(
            reasonCode: "target_directory_unavailable", artifactRole: "target", modelID: "model-b")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(member.utf8)) as? [String: String])
        XCTAssertEqual(object["model_id"], "model-b")
        XCTAssertEqual(object["event"], "native_mtp_serve_path_admission")
        let single = ModelRuntime.nativeMTPServePathRejectionLogLine(
            reasonCode: "target_directory_unavailable", artifactRole: "target")
        XCTAssertEqual(
            single,
            #"{"artifact_role":"target","event":"native_mtp_serve_path_admission","reason_code":"target_directory_unavailable","status":"rejected"}"# + "\n",
            "a single-model provider's event is unchanged")
    }

    private final class OrderLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    // MARK: R018 throughput of a demoted primary

    /// After a promotion the demoted boot model's entry reports the
    /// start-up estimate it advertised as the primary, not 0; no probe runs.
    /// With the estimate 0 (an autotune candidate) it stays 0, as the
    /// primary's does.
    func testADemotedPrimaryKeepsItsStartupEstimateAsItsMemberRate() async throws {
        for estimate in [37.5, 0] {
            let services = WarmSetMemberServices()
            let status = ProviderStatus(
                modelID: "model-a", modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 2).withThroughputEstimate(estimate))
            let table = WarmModelTable<ModelRuntime>()
            let factoryCalls = LockedCounter()
            let loader = WarmModelLoader<ModelRuntime>(
                table: table, budget: SharedModelMemoryBudget(), limitBytes: { Int.max / 4 }, idlePollNanoseconds: 1_000_000,
                factory: { spec in
                    factoryCalls.increment()
                    return Self.fixture(spec.modelID, hash: Self.hashB)
                })
            let boot = WarmSetBoot(
                table: table, loader: loader, supportedModels: ["model-a", "model-b"],
                loadSpec: { WarmModelLoadSpec(modelID: $0, estimatedResidentBytes: 1, minimumRowKVBytes: 0) },
                memberInfo: { runtime in
                    let rows = await runtime.warmSetRowReservation()
                    return WarmModelMemberInfo(
                        maxContextTokens: rows.tokensPerRow, slotsTotal: rows.rows,
                        throughputTPSEstimate: services.soloThroughput(memberID: runtime.memoryBudgetMemberID))
                },
                primaryHandoff: WarmSetBoot<ModelRuntime>.modelRuntimePrimaryHandoff(providerStatus: status, memberServices: services),
                log: { _ in })
            let primary = Self.fixture("model-a", hash: Self.hashA)
            await primary.setProviderStatus(status)
            try await boot.adoptPrimary(modelID: "model-a", runtime: primary)
            await status.setPrimaryWarmMember(try XCTUnwrap(boot.primaryMemberKey))
            let loaded = await boot.load("model-b")
            XCTAssertEqual(loaded, .loaded)
            XCTAssertEqual(services.soloThroughput(memberID: primary.memoryBudgetMemberID), 0, "no entry before a demotion")

            await boot.runSwapTurn { try? await boot.promoteInSwapTurn("model-b") }

            XCTAssertEqual(table.entries().map(\.modelID), ["model-b", "model-a"])
            let demoted = try XCTUnwrap(table.views.value.first { $0.modelID == "model-a" })
            XCTAssertEqual(demoted.info?.throughputTPSEstimate, estimate)
            XCTAssertEqual(factoryCalls.value, 1, "the promotion loads and probes nothing")
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
