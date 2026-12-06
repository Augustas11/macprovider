import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

/// SPEC-023-R009 / SPEC-038-R011 automatic served slots.
final class AutoServedSlotsTests: XCTestCase {
    // MARK: - Ownership recorded by the config loader

    func testConfigWithoutSourceIsAutotuneDerived() throws {
        let config = try load(file: "max_concurrency_override: 2\n")
        XCTAssertEqual(config.maxConcurrencyOverride, 2)
        XCTAssertNil(config.maxConcurrencySource)
    }

    func testConfigOwnerSourceIsPinned() throws {
        let config = try load(file: "max_concurrency_override: 3\nmax_concurrency_source: owner\n")
        XCTAssertEqual(config.maxConcurrencySource, .owner)
    }

    func testEnvironmentAndFlagAreOwnerValues() throws {
        let env = try load(file: "max_concurrency_override: 2\n", environment: ["MACPROVIDER_MAX_CONCURRENCY_OVERRIDE": "4"])
        XCTAssertEqual(env.maxConcurrencySource, .owner)
        let flag = try load(file: "max_concurrency_override: 2\nmax_concurrency_source: autotune\n", cli: CLIOverrides(maxBatch: 6))
        XCTAssertEqual(flag.maxConcurrencyOverride, 6)
        XCTAssertEqual(flag.maxConcurrencySource, .owner)
    }

    func testUnknownSourceFailsConfigLoad() {
        XCTAssertThrowsError(try load(file: "max_concurrency_source: me\n"))
    }

    // MARK: - Plan precedence

    private func plan(
        configured: Int? = nil,
        source: MaxConcurrencySource? = nil,
        draft: Bool = false,
        emergencyOff: Bool = false,
        provisional: Bool = false,
        recommended: Int = 4
    ) -> AutoServedSlots.Plan {
        AutoServedSlots.plan(
            configuredSlots: configured, source: source, draftConfigured: draft,
            emergencyOff: emergencyOff, provisionalPolicyEntry: provisional,
            recommendedSlots: { recommended }, physicalMemoryBytes: 16 * 1_073_741_824
        )
    }

    func testOwnerPinnedIsKept() {
        let pinned = plan(configured: 2, source: .owner, recommended: 8)
        XCTAssertEqual(pinned, .init(rows: 2, initialServed: 2, ownerPinned: 2, reason: "owner_pinned"))
        XCTAssertTrue(pinned.selfChecked)
    }

    func testAutotuneDerivedStartsAtOneWithRecommendedRows() {
        let pending = plan(configured: 8, source: .autotune, recommended: 4)
        XCTAssertEqual(pending, .init(rows: 4, initialServed: 1, ownerPinned: nil, reason: "self_check_pending"))
    }

    func testProvisionalPolicyEntryKeepsTheConfiguredCount() {
        let provisional = plan(configured: 8, provisional: true, recommended: 4)
        XCTAssertEqual(provisional, .init(rows: 8, initialServed: 8, ownerPinned: nil, reason: "provisional_policy_entry"))
    }

    func testProvisionalGrantStaysWithinAComputableMemoryFit() {
        let bounded = AutoServedSlots.plan(
            configuredSlots: 8, source: nil, draftConfigured: false, emergencyOff: false,
            provisionalPolicyEntry: true, recommendedSlots: { 4 }, memoryFitKnown: true, physicalMemoryBytes: 16 * 1_073_741_824
        )
        XCTAssertEqual(bounded.rows, 4)
        XCTAssertEqual(bounded.initialServed, 4)
        let unknown = AutoServedSlots.plan(
            configuredSlots: 8, source: nil, draftConfigured: false, emergencyOff: false,
            provisionalPolicyEntry: true, recommendedSlots: { 4 }, memoryFitKnown: false, physicalMemoryBytes: 16 * 1_073_741_824
        )
        XCTAssertEqual(unknown.rows, 8)
        XCTAssertEqual(unknown.initialServed, 8)
    }

    func testDraftModelAndEmergencyOffForceOneSlotWithoutSelfCheck() {
        let draft = plan(configured: 4, draft: true, provisional: true, recommended: 8)
        XCTAssertEqual(draft.rows, 1)
        XCTAssertEqual(draft.initialServed, 1)
        XCTAssertFalse(draft.selfChecked)
        let off = plan(configured: 4, emergencyOff: true, recommended: 8)
        XCTAssertEqual(off.initialServed, 1)
        XCTAssertFalse(off.selfChecked)
    }

    func testRowsNeverExceedTheServedHardCap() {
        XCTAssertEqual(plan(recommended: 500).rows, ProviderCapacity.maxConcurrencyOverrideLimit)
    }

    // MARK: - Recommendation for this Mac

    /// #2548 item 13: no chip-family row cap. An M1/M2 Max gets the same
    /// memory-bounded rows as any other chip with the same memory fit, so the
    /// self-check measures 6-8 rows there (the FR-CB2 decode row bound
    /// already splits forwards at 5 rows on those GPUs).
    func testM1AndM2MaxGetTheSameMemoryBoundedRowsAsOtherChips() {
        for fit in [3, 5, 6, 8, 12] {
            let reference = AutoServedSlots.recommendedSlots(chip: "Apple M3 Max", memoryGB: 64, memoryFitCap: fit)
            XCTAssertEqual(reference, fit)
            for chip in ["Apple M1", "Apple M1 Pro", "Apple M1 Max", "Apple M2 Max", "Apple M2", "Apple M1 Ultra"] {
                XCTAssertEqual(
                    AutoServedSlots.recommendedSlots(chip: chip, memoryGB: 64, memoryFitCap: fit), reference, "\(chip) fit \(fit)"
                )
            }
        }
        XCTAssertEqual(AutoServedSlots.recommendedSlots(chip: "Apple M2 Max", memoryGB: 96, memoryFitCap: 8), 8)
        XCTAssertEqual(AutoServedSlots.recommendedSlots(chip: "Apple M2", memoryGB: 16, memoryFitCap: 3), 3)
    }

    func testUnknownMemoryFitFallsBackToTheTierConstant() {
        XCTAssertEqual(AutoServedSlots.recommendedSlots(chip: "Apple M3 Ultra", memoryGB: 256, memoryFitCap: nil), 8)
        XCTAssertEqual(AutoServedSlots.recommendedSlots(chip: "Apple M4", memoryGB: 16, memoryFitCap: nil), 1)
    }

    // MARK: - Provisional grant from the signed policy

    func testPositiveEntryForTheServedModelIsAProvisionalGrant() {
        let keys: Set<String> = ["qwen3.6-35b-a3b"]
        let empty = ContinuousBatchingPolicyLoadResult(
            selection: .emptyOff, status: .absentFallback, policySHA256: nil, signerKeyID: nil
        )
        let live = ContinuousBatchingPolicyLoadResult(
            selection: ContinuousBatchingPolicySelection(
                releaseID: "r", policyVersion: "v", generatedAt: .distantPast, expiresAt: .distantFuture,
                candidateCatalogSHA256: "", signerKeyID: "k", source: "coordinator",
                entries: [Self.entry(modelKey: "qwen3.6-35b-a3b", rollout: .canary)]
            ),
            status: .liveVerified, policySHA256: "p", signerKeyID: "k"
        )
        XCTAssertFalse(AutoServedSlots.policyAuthorizesServedModel(empty, modelKeys: keys, emergencyOff: false))
        XCTAssertTrue(AutoServedSlots.policyAuthorizesServedModel(live, modelKeys: keys, emergencyOff: false))
        XCTAssertFalse(AutoServedSlots.policyAuthorizesServedModel(live, modelKeys: keys, emergencyOff: true))
        XCTAssertFalse(AutoServedSlots.policyAuthorizesServedModel(live, modelKeys: ["llama"], emergencyOff: false))
    }

    // MARK: - Signed served-slot ceiling (SPEC-038 FR-CB11 v0.3.22)

    func testPolicyCeilingCapsEveryPlanAndNeverRaisesOne() {
        func capped(
            configured: Int?, source: MaxConcurrencySource?, provisional: Bool,
            recommended: Int, memoryFitKnown: Bool = false, ceiling: Int?
        ) -> AutoServedSlots.Plan {
            AutoServedSlots.plan(
                configuredSlots: configured, source: source, draftConfigured: false, emergencyOff: false,
                provisionalPolicyEntry: provisional, recommendedSlots: { recommended },
                memoryFitKnown: memoryFitKnown, policyCeiling: ceiling, physicalMemoryBytes: 16 * 1_073_741_824
            )
        }
        // Self-check pending: the ladder's rows stop at the ceiling.
        XCTAssertEqual(
            capped(configured: nil, source: nil, provisional: false, recommended: 16, ceiling: 4),
            .init(rows: 4, initialServed: 1, ownerPinned: nil, reason: "self_check_pending")
        )
        // Provisional grant, with and without a computable memory fit.
        XCTAssertEqual(
            capped(configured: 16, source: nil, provisional: true, recommended: 16, memoryFitKnown: true, ceiling: 4),
            .init(rows: 4, initialServed: 4, ownerPinned: nil, reason: "provisional_policy_entry")
        )
        XCTAssertEqual(
            capped(configured: 16, source: nil, provisional: true, recommended: 8, ceiling: 4),
            .init(rows: 4, initialServed: 4, ownerPinned: nil, reason: "provisional_policy_entry")
        )
        // An owner pin above the ceiling is served at the ceiling; the pin
        // itself is kept for a warm swap to another model.
        XCTAssertEqual(
            capped(configured: 8, source: .owner, provisional: false, recommended: 16, ceiling: 4),
            .init(rows: 4, initialServed: 4, ownerPinned: 8, reason: "owner_pinned")
        )
        // A ceiling above the other caps changes nothing.
        XCTAssertEqual(
            capped(configured: nil, source: nil, provisional: false, recommended: 2, ceiling: 4),
            .init(rows: 2, initialServed: 1, ownerPinned: nil, reason: "self_check_pending")
        )
        XCTAssertEqual(
            capped(configured: 2, source: .owner, provisional: false, recommended: 16, ceiling: 4),
            .init(rows: 2, initialServed: 2, ownerPinned: 2, reason: "owner_pinned")
        )
        XCTAssertEqual(
            capped(configured: 2, source: nil, provisional: true, recommended: 3, memoryFitKnown: true, ceiling: 4),
            .init(rows: 3, initialServed: 2, ownerPinned: nil, reason: "provisional_policy_entry")
        )
    }

    func testAbsentPolicyCeilingKeepsEveryPlanUnchanged() {
        let inputs: [(Int?, MaxConcurrencySource?, Bool, Bool, Bool, Int, Bool)] = [
            (nil, nil, false, false, false, 16, false),
            (8, .autotune, false, false, false, 4, false),
            (8, nil, false, false, true, 4, false),
            (8, nil, false, false, true, 4, true),
            (3, .owner, false, false, false, 16, false),
            (4, nil, true, false, true, 8, false),
            (4, nil, false, true, false, 8, false),
        ]
        for (configured, source, draft, off, provisional, recommended, fit) in inputs {
            let before = AutoServedSlots.plan(
                configuredSlots: configured, source: source, draftConfigured: draft, emergencyOff: off,
                provisionalPolicyEntry: provisional, recommendedSlots: { recommended }, memoryFitKnown: fit, physicalMemoryBytes: 16 * 1_073_741_824
            )
            let after = AutoServedSlots.plan(
                configuredSlots: configured, source: source, draftConfigured: draft, emergencyOff: off,
                provisionalPolicyEntry: provisional, recommendedSlots: { recommended }, memoryFitKnown: fit,
                policyCeiling: nil, physicalMemoryBytes: 16 * 1_073_741_824
            )
            XCTAssertEqual(before, after)
        }
    }

    func testPolicyServedSlotCeilingIsTheLowestForTheServedModel() {
        let thisMac = ContinuousBatchingPolicySelection.thisMacHardwareClass
        var capped = Self.entry(modelKey: "zai-org/glm-5.3-flash", rollout: .on, hardwareClass: thisMac)
        capped.maxServedSlots = 4
        var tighter = Self.entry(modelKey: "zai-org/glm-5.3-flash", rollout: .canary, hardwareClass: thisMac)
        tighter.maxServedSlots = 2
        var revoked = Self.entry(modelKey: "zai-org/glm-5.3-flash", rollout: .off, hardwareClass: thisMac)
        revoked.maxServedSlots = 1
        let unbounded = Self.entry(modelKey: "zai-org/glm-5.3-flash", rollout: .on, hardwareClass: thisMac)
        func load(_ entries: [ContinuousBatchingPolicyEntry], status: ContinuousBatchingPolicyLoadStatus = .liveVerified) -> ContinuousBatchingPolicyLoadResult {
            ContinuousBatchingPolicyLoadResult(
                selection: ContinuousBatchingPolicySelection(
                    releaseID: "r", policyVersion: "v", generatedAt: .distantPast, expiresAt: .distantFuture,
                    candidateCatalogSHA256: "", signerKeyID: "k", source: "coordinator", entries: entries
                ),
                status: status, policySHA256: "p", signerKeyID: "k"
            )
        }
        let keys: Set<String> = ["zai-org/glm-5.3-flash"]
        XCTAssertEqual(AutoServedSlots.policyServedSlotCeiling(load([capped, unbounded]), modelKeys: keys), 4)
        XCTAssertEqual(AutoServedSlots.policyServedSlotCeiling(load([capped, tighter]), modelKeys: keys), 2)
        // A revocation carries no ceiling; an unverified policy none either.
        XCTAssertEqual(AutoServedSlots.policyServedSlotCeiling(load([capped, revoked]), modelKeys: keys), 4)
        XCTAssertNil(AutoServedSlots.policyServedSlotCeiling(load([unbounded]), modelKeys: keys))
        XCTAssertNil(AutoServedSlots.policyServedSlotCeiling(load([capped], status: .integrityFailureFallback), modelKeys: keys))
        XCTAssertNil(AutoServedSlots.policyServedSlotCeiling(load([capped]), modelKeys: ["qwen/qwen3.6-35b-a3b"]))
    }

    /// Issue 2530 item 3.5 (SPEC-038 FR-CB11 v0.3.73): a ceiling signed for
    /// other hardware never caps this Mac; with no entry for this hardware,
    /// or unknown hardware, there is no ceiling.
    func testPolicyServedSlotCeilingIsScopedToThisMacsHardwareClass() {
        let ultra = ContinuousBatchingPolicySelection.hardwareClass(chip: " Apple M3 Ultra\n", ramGB: 256)
        XCTAssertEqual(ultra, "apple-silicon:Apple M3 Ultra:ram-256gb")
        let m3 = ContinuousBatchingPolicySelection.hardwareClass(chip: "Apple M3", ramGB: 16)
        var smallMac = Self.entry(modelKey: "qwen3-8b", rollout: .on, hardwareClass: m3)
        smallMac.maxServedSlots = 4
        let ultraUnbounded = Self.entry(modelKey: "qwen3-8b", rollout: .on, hardwareClass: ultra)
        var ultraCapped = Self.entry(modelKey: "qwen3-8b", rollout: .on, hardwareClass: ultra)
        ultraCapped.maxServedSlots = 12
        var ultraRevoked = Self.entry(modelKey: "qwen3-8b", rollout: .off, hardwareClass: ultra)
        ultraRevoked.maxServedSlots = 1
        func ceiling(_ entries: [ContinuousBatchingPolicyEntry], on hardwareClass: String?) -> Int? {
            AutoServedSlots.policyServedSlotCeiling(
                ContinuousBatchingPolicyLoadResult(
                    selection: ContinuousBatchingPolicySelection(
                        releaseID: "r", policyVersion: "v", generatedAt: .distantPast, expiresAt: .distantFuture,
                        candidateCatalogSHA256: "", signerKeyID: "k", source: "coordinator", entries: entries
                    ),
                    status: .liveVerified, policySHA256: "p", signerKeyID: "k"
                ),
                modelKeys: ["qwen3-8b"],
                hardwareClass: hardwareClass
            )
        }
        // The M3's ceiling no longer caps an Ultra that has its own entry.
        XCTAssertNil(ceiling([smallMac, ultraUnbounded], on: ultra))
        XCTAssertEqual(ceiling([smallMac, ultraCapped], on: ultra), 12)
        XCTAssertEqual(ceiling([smallMac, ultraCapped], on: m3), 4)
        // A rollout-off entry is not a positive entry for this hardware, and
        // the M3's ceiling does not reach the Ultra through it.
        XCTAssertNil(ceiling([smallMac, ultraRevoked], on: ultra))
        // No entry for this hardware (or unknown hardware): no ceiling.
        XCTAssertNil(ceiling([smallMac, ultraCapped], on: "apple-silicon:Apple M5:ram-32gb"))
        XCTAssertNil(ceiling([smallMac, ultraCapped], on: nil))
        // The owner pin follows the scoped ceiling.
        let pinned = AutoServedSlots.plan(
            configuredSlots: 8, source: .owner, draftConfigured: false, emergencyOff: false,
            provisionalPolicyEntry: true, recommendedSlots: { 8 },
            policyCeiling: ceiling([smallMac, ultraUnbounded], on: ultra),
            physicalMemoryBytes: 256 * 1_073_741_824
        )
        XCTAssertEqual(pinned.rows, 8)
        XCTAssertEqual(pinned.ownerPinned, 8)
    }

    // MARK: - Helpers

    private func load(file: String, environment: [String: String] = [:], cli: CLIOverrides = CLIOverrides()) throws -> AppConfig {
        try ConfigLoader.load(cli: cli, environment: environment, fileExists: { _ in true }, readFile: { _ in file })
    }

    static func entry(
        modelKey: String,
        rollout: ContinuousBatchingMode,
        hardwareClass: String = ""
    ) -> ContinuousBatchingPolicyEntry {
        ContinuousBatchingPolicyEntry(
            tupleSHA256: String(repeating: "a", count: 64),
            modelKey: modelKey,
            rollout: rollout,
            tuple: ContinuousBatchingAcceptedTuple(
                modelID: modelKey, modelSHA256: "", cacheClass: "", kvDType: .fp16,
                requiresMoE: false, hardwareClass: hardwareClass, metallibSHA256: "", kernelIdentifier: ""
            ),
            provenance: ContinuousBatchingPolicyProvenance(
                source: "", status: "", evidenceID: "", packageManifestSHA256: "",
                studioCampaignSHA256: "", providerCLIVersion: "", liveExecutableCDHash: ""
            )
        )
    }
}
