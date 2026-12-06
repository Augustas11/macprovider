import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class AutotuneRecommendTests: XCTestCase {
    private static var catalogTestdata: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("catalog/autotune/testdata", isDirectory: true)
    }

    func testCandidateCatalogSharedNestedSchemaCorpus() throws {
        XCTAssertNoThrow(try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(contentsOf: Self.catalogTestdata.appendingPathComponent("valid-workload-profile.json"))
        ))
        for fixture in [
            "invalid-workload-profiles-type.json",
            "invalid-draft-candidates-type.json",
            "invalid-workload-no-winner-samples.json",
        ] {
            XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(
                Data(contentsOf: Self.catalogTestdata.appendingPathComponent(fixture))
            ), fixture)
        }
    }

    func testRecommendationSelectsPaidEligibleRowAboveThreshold() throws {
        let request = try makeRequest()

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, "qwen3-coder-30b-a3b-instruct")
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
        XCTAssertGreaterThan(try XCTUnwrap(result.candidates.first?.rawScore), 0)
    }

    // MARK: SPEC-023 §4.1 small dense rows rank by score (#2548 item 10)

    private static let threeBKey = "meta-llama/llama-3.2-3b-instruct"
    private static let eightBKey = "meta-llama/llama-3.1-8b-instruct"
    private static let qwen8BKey = "qwen3-8b"

    /// Builds a request over the three baked small-dense rows (Llama 3.2 3B,
    /// Llama 3.1 8B, Qwen3-8B) with per-model benchmarks reproducing the
    /// #1483 clean `admin` M3 16 GB run (3B ~2× the TPS of the dense 8B rows,
    /// all pinned to one explicit $0.027/M small-dense parity row, no
    /// hard-gate trips).
    private func makeSmallDenseRequest(
        memoryGB: Int,
        benchmarkTPS: [String: Double]
    ) throws -> AutotuneRecommendRequest {
        var demand = try AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8))
        var catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        var rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))
        let keep: Set<String> = [Self.threeBKey, Self.eightBKey, Self.qwen8BKey]
        demand.rows = demand.rows.filter { keep.contains($0.key) }
        catalog.rows = catalog.rows.filter { keep.contains($0.key) }
        // The ranking under test is throughput, not price. Pin all three
        // rows to one explicit small-dense parity rate ($0.0135/$0.027 per
        // Mtok) so the baked market rates (the 2026-11-30 reprice moved the
        // 8B rows above the 3B row) cannot decide the ordering.
        let threeBRow = try XCTUnwrap(rateCard.rows[Self.threeBKey])
        let parity = RateCardProjection.Row(
            promptRatePerMtok: 13_500,
            promptCacheHitRatePerMtok: 3_375,
            completionRatePerMtok: 27_000,
            providerShareBPS: threeBRow.providerShareBPS,
            globalMultiplierPPM: threeBRow.globalMultiplierPPM
        )
        for key in keep {
            rateCard.rows[key] = parity
        }

        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let generatedAt = Self.date("2026-09-11T00:00:00Z")
        let hardware = Self.hardware(chip: "Apple M3", memoryGB: memoryGB, bandwidthTier: .c)

        var benchmarks: [String: CandidateBenchmark] = [:]
        for (key, tps) in benchmarkTPS {
            guard let candidate = catalog.rows[key] else { continue }
            benchmarks[key] = CandidateBenchmark(
                modelKey: key,
                sustainedTPS: tps,
                // TTFT well above the advisory catalog gate — advisory only,
                // must not veto eligibility (§5) or trigger the rule's fallback.
                ttftMS: 20_000,
                swapDetected: false,
                thermalThrottleDetected: false,
                artifactSHA256: candidate.modelSHA256 ?? String(repeating: "f", count: 64),
                modelArtifactPath: "/tmp/\(key)",
                benchmarkID: "bench-1483-\(key)",
                generatedAt: generatedAt,
                candidateCatalogSHA256: catalogSHA,
                binaryVersion: hardware.binaryVersion,
                modelID: candidate.modelID,
                hardwareIdentityHash: hardware.hardwareIdentityHash
            )
        }

        return AutotuneRecommendRequest(
            hardware: hardware,
            demandRank: demand,
            candidateCatalog: catalog,
            candidateCatalogSHA256: catalogSHA,
            rateCard: rateCard,
            benchmarks: benchmarks,
            warnings: [],
            generatedAt: generatedAt,
            donorMode: false,
            buyerTTFTCeilingMS: 0
        )
    }

    /// #2548 item 10: no RAM-class demotion. At one price the 3B row, about
    /// 2x faster, out-earns the 8B rows on a 16 GB Mac and is selected.
    func test16GBRanksSmallDenseRowsByScoreAlone() throws {
        let request = try makeSmallDenseRequest(
            memoryGB: 16,
            benchmarkTPS: [Self.threeBKey: 38.5, Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.threeBKey)
        XCTAssertEqual(result.recommendedModel, result.selectedCandidate?.model)
        let threeB = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.threeBKey })
        let eightB = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.eightBKey })
        let qwen = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.qwen8BKey })
        XCTAssertGreaterThan(threeB.rawScore, eightB.rawScore)
        XCTAssertEqual(threeB.explanation.lostReason, "selected_best_expected_earning_potential")
        XCTAssertEqual(eightB.explanation.lostReason, "lower_expected_earning_potential")
        XCTAssertLessThan(threeB.rank, eightB.rank)
        XCTAssertLessThan(eightB.rank, qwen.rank)
        XCTAssertFalse(result.allCandidates.contains { $0.explanation.lostReason == "deprioritized_ram_class_onboarding_sku" })
    }

    /// The batching gain (item 2) can still put an 8B row first: the score
    /// decides, with no class rule on either side.
    func test16GBBatchingGainCanRankAn8BRowAboveThe3BRow() throws {
        var request = try makeSmallDenseRequest(
            memoryGB: 16,
            benchmarkTPS: [Self.threeBKey: 38.5, Self.eightBKey: 17.2]
        )
        request.continuousBatchingGains = [Self.eightBKey: 2.5]

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.eightBKey)
    }

    func test16GBFallsBackTo3BWhenEveryRAMClassRowFailsHardGate() throws {
        var request = try makeSmallDenseRequest(
            memoryGB: 16,
            benchmarkTPS: [Self.threeBKey: 38.5, Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )
        // Hard swap veto on BOTH dense rows leaves 3B the only eligible row.
        for key in [Self.eightBKey, Self.qwen8BKey] {
            request.benchmarks[key]?.swapDetected = true
        }

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.threeBKey)
        let threeB = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.threeBKey })
        XCTAssertTrue(threeB.eligible)
        // 3B carries the ordinary reason.
        XCTAssertEqual(threeB.explanation.lostReason, "selected_best_expected_earning_potential")
    }

    func test16GBAdvisoryTTFTDoesNotVetoThe8BRow() throws {
        // 8B carries an advisory-high TTFT (default buyer ceiling = 0 → no hard
        // veto); it must stay eligible and remain the pick.
        let request = try makeSmallDenseRequest(
            memoryGB: 16,
            benchmarkTPS: [Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.eightBKey)
    }

    func test8GBStillSelects3BOnboardingSKU() throws {
        // On 8 GB the dense rows fail hardware_fits (12 > 8 − 4) and are
        // ineligible; 3B stays the SPEC-003 / Entry 116 onboarding default.
        let request = try makeSmallDenseRequest(
            memoryGB: 8,
            benchmarkTPS: [Self.threeBKey: 38.5, Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.threeBKey)
        let threeB = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.threeBKey })
        XCTAssertTrue(threeB.eligible)
        XCTAssertEqual(threeB.explanation.lostReason, "selected_best_expected_earning_potential")
        let eightB = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.eightBKey })
        XCTAssertFalse(eightB.eligible)
    }

    // MARK: Epic #2548 item 2: the score counts on-device batching

    func testStoredContinuousBatchingGainMultipliesTheEarningsScore() throws {
        var request = try makeSmallDenseRequest(
            memoryGB: 16,
            benchmarkTPS: [Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )
        let serial = AutotuneRecommendEngine().recommend(request)
        XCTAssertEqual(serial.selectedCandidate?.catalogKey, Self.eightBKey)
        let qwenSerial = try XCTUnwrap(serial.allCandidates.first { $0.catalogKey == Self.qwen8BKey })

        // 8.45 x 2.5 = 21.1 single-stream-equivalent tok/s beats 17.2 x 1.0.
        request.continuousBatchingGains = [Self.qwen8BKey: 2.5]
        let batched = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(batched.selectedCandidate?.catalogKey, Self.qwen8BKey)
        let qwenBatched = try XCTUnwrap(batched.allCandidates.first { $0.catalogKey == Self.qwen8BKey })
        XCTAssertGreaterThan(qwenSerial.orderingScore, 0)
        XCTAssertEqual(qwenBatched.orderingScore / qwenSerial.orderingScore, 2.5, accuracy: 1e-12)
        // The reported single-stream throughput is unchanged.
        XCTAssertEqual(qwenBatched.tokensPerSecond, qwenSerial.tokensPerSecond)
        let eightB = try XCTUnwrap(batched.allCandidates.first { $0.catalogKey == Self.eightBKey })
        let eightBSerial = try XCTUnwrap(serial.allCandidates.first { $0.catalogKey == Self.eightBKey })
        XCTAssertEqual(eightB.orderingScore, eightBSerial.orderingScore)
    }

    func testContinuousBatchingGainMultiplierIsOneWithoutAUsableGrant() {
        for gain in [nil, 0, 0.8, 1.0, -2, Double.nan, Double.infinity] as [Double?] {
            XCTAssertEqual(AutotuneRecommendEngine.continuousBatchingGainMultiplier(gain), 1, "\(String(describing: gain))")
        }
        XCTAssertEqual(AutotuneRecommendEngine.continuousBatchingGainMultiplier(1.6), 1.6)
    }

    /// #2548 M3: only current-probe results count; a gain is clamped to its
    /// granted slots; the newest decided record wins; rows without a result
    /// take the median granted gain (at least 1.0, 1.0 with none).
    func testContinuousBatchingGainUsesCurrentProbeClampedNewestAndAPrior() throws {
        var catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let eightSHA = String(repeating: "a", count: 64)
        let qwenSHA = String(repeating: "b", count: 64)
        catalog.rows[Self.eightBKey]?.modelSHA256 = eightSHA
        catalog.rows[Self.qwen8BKey]?.modelSHA256 = qwenSHA
        let hw = "h"
        func record(
            _ sha: String, probe: String = ContinuousBatchingSelfCheck.probeVersion, slots: Int, gain: Double,
            decidedAt: String? = "2026-12-01T00:00:00Z"
        ) -> ContinuousBatchingSelfCheckStore.Record {
            .init(
                key: ContinuousBatchingSelfCheckKey(
                    modelSHA256: sha, metallibSHA256: "l", kernelIdentifier: "k", hardwareClass: hw, osBuild: "o",
                    runtimeBuild: "r+\(probe)/route1024"),
                decision: slots > 1 ? .init(slots: slots, reason: "granted", verifiedSlots: slots)
                    : .init(slots: 1, reason: "no_net_gain", verifiedSlots: 2),
                serialTPS: 10,
                measurements: [.init(slots: max(2, slots), conformant: true, aggregateTPS: 10 * gain, gain: gain)],
                aloneOutputs: [], inProgressSlots: nil, decidedAt: decidedAt
            )
        }
        // An older probe's gain is ignored: the row is unmeasured.
        XCTAssertTrue(AutotuneContinuousBatchingGain.gains(
            records: [record(eightSHA, probe: "cb-probe-v2", slots: 4, gain: 3)], hardwareClass: hw, catalog: catalog
        ).isEmpty, "no current-probe grant: every row is 1.0")
        // A gain above the granted slots is clamped to them.
        let clamped = AutotuneContinuousBatchingGain.gains(
            records: [record(eightSHA, slots: 2, gain: 7)], hardwareClass: hw, catalog: catalog)
        XCTAssertEqual(clamped[Self.eightBKey], 2)
        XCTAssertEqual(clamped[Self.qwen8BKey], 2, "an unmeasured challenger takes the prior")
        // The newest decided record wins whatever the store order.
        let newest = AutotuneContinuousBatchingGain.gains(
            records: [
                record(eightSHA, slots: 4, gain: 1.8, decidedAt: "2026-12-02T00:00:00Z"),
                record(eightSHA, slots: 4, gain: 3.5, decidedAt: "2026-11-01T00:00:00Z"),
                record(qwenSHA, slots: 1, gain: 1),
            ],
            hardwareClass: hw, catalog: catalog)
        XCTAssertEqual(try XCTUnwrap(newest[Self.eightBKey]), 1.8, accuracy: 1e-12)
        XCTAssertNil(newest[Self.qwen8BKey], "a measured refusal is 1.0, not the prior")
        // #2548 M2: a remeasure in progress (grant 4, measured only at 2) is
        // not a refusal: the next-newest record applies, else the prior.
        var remeasuring = record(eightSHA, slots: 4, gain: 1.5, decidedAt: "2026-12-03T00:00:00Z")
        remeasuring.measurements = [.init(slots: 2, conformant: true, aggregateTPS: 15, gain: 1.5)]
        remeasuring.remeasureInProgress = true
        let midRemeasure = AutotuneContinuousBatchingGain.gains(
            records: [remeasuring, record(eightSHA, slots: 4, gain: 2.4, decidedAt: "2026-11-01T00:00:00Z")],
            hardwareClass: hw, catalog: catalog)
        XCTAssertEqual(try XCTUnwrap(midRemeasure[Self.eightBKey]), 2.4, accuracy: 1e-12)
        let alone = AutotuneContinuousBatchingGain.gains(
            records: [remeasuring, record(qwenSHA, slots: 2, gain: 1.6)], hardwareClass: hw, catalog: catalog)
        XCTAssertEqual(try XCTUnwrap(alone[Self.eightBKey]), 1.6, accuracy: 1e-12, "the prior, not 1.0")
        // The same record after the flag clears (no gain at width 4) is skipped too.
        remeasuring.remeasureInProgress = nil
        let noGainAtGrant = AutotuneContinuousBatchingGain.gains(
            records: [remeasuring, record(qwenSHA, slots: 2, gain: 1.6)], hardwareClass: hw, catalog: catalog)
        XCTAssertEqual(try XCTUnwrap(noGainAtGrant[Self.eightBKey]), 1.6, accuracy: 1e-12)
        XCTAssertEqual(AutotuneContinuousBatchingGain.prior([]), 1)
        XCTAssertEqual(AutotuneContinuousBatchingGain.prior([1.5, 2.5, 3.5]), 2.5)
        XCTAssertEqual(AutotuneContinuousBatchingGain.prior([1.5, 2.5]), 2.0)
        XCTAssertEqual(AutotuneContinuousBatchingGain.prior([0.5]), 1)
    }

    /// #2548: one record this build cannot decode does not hide the others.
    func testContinuousBatchingGainSkipsAnUndecodableRecord() throws {
        let good = ContinuousBatchingSelfCheckStore.Record(
            key: ContinuousBatchingSelfCheckKey(
                modelSHA256: "a", metallibSHA256: "l", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o",
                runtimeBuild: "r+\(ContinuousBatchingSelfCheck.probeVersion)/route1024"),
            decision: .init(slots: 2, reason: "granted", verifiedSlots: 2), serialTPS: 10,
            measurements: [.init(slots: 2, conformant: true, aggregateTPS: 15, gain: 1.5)],
            aloneOutputs: [], inProgressSlots: nil, decidedAt: nil
        )
        let encoded = try JSONEncoder().encode(good)
        let goodObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let document: [String: Any] = [
            "schema_version": ContinuousBatchingSelfCheckStore.schemaVersion,
            "records": [["key": "not-a-key"], goodObject],
        ]
        let data = try JSONSerialization.data(withJSONObject: document)
        XCTAssertEqual(AutotuneContinuousBatchingGain.records(from: data), [good])
    }

    func testContinuousBatchingGainReadsGrantsForThisHardwareClassOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-gain-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configPath = directory.appendingPathComponent("config.yaml").path
        let store = ContinuousBatchingSelfCheckStore(configPath: configPath)
        var catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let eightSHA = String(repeating: "a", count: 64)
        let qwenSHA = String(repeating: "b", count: 64)
        let threeSHA = String(repeating: "c", count: 64)
        catalog.rows[Self.eightBKey]?.modelSHA256 = eightSHA
        catalog.rows[Self.qwen8BKey]?.modelSHA256 = qwenSHA
        catalog.rows[Self.threeBKey]?.modelSHA256 = threeSHA
        let hardware = Self.hardware(chip: "Apple M3", memoryGB: 16, bandwidthTier: .c)
        let thisMac = ContinuousBatchingPolicySelection.hardwareClass(chip: "Apple M3", ramGB: 16)
        func key(_ sha: String, _ hardwareClass: String, metallib: String = "l") -> ContinuousBatchingSelfCheckKey {
            ContinuousBatchingSelfCheckKey(
                modelSHA256: sha, metallibSHA256: metallib, kernelIdentifier: "k", hardwareClass: hardwareClass, osBuild: "o",
                runtimeBuild: "r+\(ContinuousBatchingSelfCheck.probeVersion)/route1024"
            )
        }
        // A grant at 4 rows: the stored median gain at the granted width.
        try store.store(.init(
            key: key(eightSHA, thisMac), decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 20,
            measurements: [
                .init(slots: 2, conformant: true, aggregateTPS: 30, gain: 1.5),
                .init(slots: 4, conformant: true, aggregateTPS: 38, gain: 1.9),
            ],
            aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-12-01T00:00:00Z"
        ))
        // No stored median: aggregate over the record's serial baseline.
        try store.store(.init(
            key: key(qwenSHA, thisMac), decision: .init(slots: 2, reason: "granted", verifiedSlots: 2), serialTPS: 10,
            measurements: [.init(slots: 2, conformant: true, aggregateTPS: 14)],
            aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-12-01T00:00:00Z"
        ))
        // Another Mac's grant and this Mac's refusal give no gain.
        try store.store(.init(
            key: key(threeSHA, "apple-silicon:Apple M5:ram-32gb"), decision: .init(slots: 4, reason: "granted", verifiedSlots: 4),
            serialTPS: 40, measurements: [.init(slots: 4, conformant: true, aggregateTPS: 120, gain: 3)],
            aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-12-01T00:00:00Z"
        ))
        try store.store(.init(
            key: key(threeSHA, thisMac), decision: .init(slots: 1, reason: "no_net_gain", verifiedSlots: 4), serialTPS: 40,
            measurements: [.init(slots: 2, conformant: true, aggregateTPS: 44, gain: 1.1)],
            aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-12-01T00:00:00Z"
        ))

        let gains = AutotuneContinuousBatchingGain.load(configPath: configPath, hardware: hardware, catalog: catalog)

        XCTAssertEqual(try XCTUnwrap(gains[Self.eightBKey]), 1.9, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(gains[Self.qwen8BKey]), 1.4, accuracy: 1e-12)
        XCTAssertNil(gains[Self.threeBKey], "a measured refusal scores 1.0")
        // Rows nobody measured on this Mac take the median granted gain.
        for key in catalog.rows.keys where ![Self.eightBKey, Self.qwen8BKey, Self.threeBKey].contains(key) {
            XCTAssertEqual(try XCTUnwrap(gains[key]), 1.65, accuracy: 1e-12, key)
        }

        // A step still running reads as no grant.
        try store.store(.init(
            key: key(eightSHA, thisMac), decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 20,
            measurements: [.init(slots: 4, conformant: true, aggregateTPS: 38, gain: 1.9)],
            aloneOutputs: [], inProgressSlots: 8, decidedAt: "2026-12-01T00:00:00Z"
        ))
        XCTAssertEqual(
            try XCTUnwrap(AutotuneContinuousBatchingGain.load(configPath: configPath, hardware: hardware, catalog: catalog)[Self.eightBKey]),
            1.4, accuracy: 1e-12, "an unfinished step reads as unmeasured: the prior")
        // No store reads as no gains.
        let empty = directory.appendingPathComponent("none/config.yaml").path
        XCTAssertTrue(AutotuneContinuousBatchingGain.load(configPath: empty, hardware: hardware, catalog: catalog).isEmpty)
    }

    private static let bonsai2BKey = "prism-ml/ternary-bonsai-2-2b-mlx-2bit"

    private func makeBonsaiPreferenceRequest(
        memoryGB: Int = 8, modelKey: String = AutotuneRecommendTests.bonsai2BKey
    ) throws -> AutotuneRecommendRequest {
        var request = try makeSmallDenseRequest(
            memoryGB: memoryGB,
            benchmarkTPS: [Self.threeBKey: 38.5, Self.eightBKey: 17.2, Self.qwen8BKey: 8.45]
        )
        // Synthetic signed-input projection: no production catalog publication.
        var candidate = try XCTUnwrap(request.candidateCatalog.rows[Self.threeBKey])
        candidate.modelID = "prism-ml/Ternary-Bonsai-2-2B-mlx-2bit"
        candidate.minRAMGB = 3
        request.candidateCatalog.rows[modelKey] = candidate
        request.demandRank.rows[modelKey] = request.demandRank.rows[Self.threeBKey]
        request.rateCard.rows[modelKey] = try XCTUnwrap(request.rateCard.rowForRecommendation(modelKey: Self.threeBKey)?.row)
        var benchmark = try XCTUnwrap(request.benchmarks[Self.threeBKey])
        benchmark.modelKey = modelKey
        benchmark.modelID = candidate.modelID
        benchmark.sustainedTPS = 5 // Deliberately lower earnings than incumbent.
        request.benchmarks[modelKey] = benchmark
        return request
    }

    func test8GBPrefersEligibleBonsaiDespiteLowerEarningsWithTruthfulExplanation() throws {
        let request = try makeBonsaiPreferenceRequest()
        let result = AutotuneRecommendEngine().recommend(request)
        let winner = try XCTUnwrap(result.selectedCandidate)
        let incumbent = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.threeBKey })
        XCTAssertEqual(winner.catalogKey, Self.bonsai2BKey)
        XCTAssertTrue(winner.eligible)
        XCTAssertLessThan(winner.rawScore, incumbent.rawScore)
        XCTAssertLessThan(winner.rank, incumbent.rank)
        XCTAssertEqual(winner.explanation.lostReason, "selected_best_expected_earning_potential")
        XCTAssertEqual(winner.explanation.summary, "Selected by the 8 GB model-tier preference after paid eligibility checks.")
        XCTAssertEqual(incumbent.explanation.lostReason, "deprioritized_8gb_model_tier_preference")
        XCTAssertEqual(incumbent.explanation.summary, "Eligible, but the 8 GB policy prefers Bonsai-2 2B on this Mac.")
        XCTAssertEqual(winner.why, winner.explanation.summary)
        XCTAssertEqual(incumbent.why, incumbent.explanation.summary)
        XCTAssertEqual(winner.explanation.expectedEarningPotentialScore, winner.rawScore)
        XCTAssertEqual(incumbent.explanation.expectedEarningPotentialScore, incumbent.rawScore)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let selected = try XCTUnwrap(root["selected_explanation"] as? [String: Any])
        XCTAssertEqual(selected["summary"] as? String, winner.explanation.summary)
        let alternatives = try XCTUnwrap(root["alternative_explanations"] as? [[String: Any]])
        let incumbentAlternative = try XCTUnwrap(alternatives.first { $0["model"] as? String == incumbent.model })
        XCTAssertEqual(incumbentAlternative["summary"] as? String, incumbent.explanation.summary)
        XCTAssertEqual(incumbentAlternative["lost_reason"] as? String, incumbent.explanation.lostReason)
    }

    func test8GBBonsaiPreferenceRetainsEveryEligibilityFallback() throws {
        for failure in ["absent", "listed", "swap", "integrity", "demand", "headroom", "thermal", "unverified"] {
            var request = try makeBonsaiPreferenceRequest()
            switch failure {
            case "absent":
                request.candidateCatalog.rows.removeValue(forKey: Self.bonsai2BKey)
                request.demandRank.rows.removeValue(forKey: Self.bonsai2BKey)
            case "listed": request.candidateCatalog.rows[Self.bonsai2BKey]?.runtimeStatus = "listed"
            case "swap": request.benchmarks[Self.bonsai2BKey]?.swapDetected = true
            case "integrity": request.benchmarks[Self.bonsai2BKey]?.artifactSHA256 = String(repeating: "0", count: 64)
            case "demand": request.demandRank.rows[Self.bonsai2BKey]?.recommendable = false
            case "headroom": request.candidateCatalog.rows[Self.bonsai2BKey]?.minRAMGB = 5
            case "thermal": request.benchmarks[Self.bonsai2BKey]?.thermalThrottleDetected = true
            case "unverified": request.candidateCatalog.rows[Self.bonsai2BKey]?.modelRevision = nil
            default: XCTFail("unknown fixture")
            }
            let result = AutotuneRecommendEngine().recommend(request)
            XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.threeBKey, failure)
            XCTAssertFalse(result.selectedCandidate?.explanation.summary.contains("model-tier preference") ?? true, failure)
        }
    }

    func testBonsaiPreferenceUsesOnlyExactCaseNormalizedCatalogKey() throws {
        let actualCase = try makeBonsaiPreferenceRequest(modelKey: "PRISM-ML/Ternary-Bonsai-2-2B-MLX-2BIT")
        XCTAssertEqual(AutotuneRecommendEngine().recommend(actualCase).selectedCandidate?.catalogKey, "PRISM-ML/Ternary-Bonsai-2-2B-MLX-2BIT")
        for alias in ["bonsai-2b", "prism-ml/ternary-bonsai-2-4b-mlx-2bit", Self.bonsai2BKey + "-other"] {
            let request = try makeBonsaiPreferenceRequest(modelKey: alias)
            XCTAssertEqual(AutotuneRecommendEngine().recommend(request).selectedCandidate?.catalogKey, Self.threeBKey, alias)
        }
    }

    func test16GBSelectsAFasterEligibleBonsaiByScore() throws {
        var request = try makeBonsaiPreferenceRequest(memoryGB: 16)
        request.benchmarks[Self.bonsai2BKey]?.sustainedTPS = 1_000
        let result = AutotuneRecommendEngine().recommend(request)
        XCTAssertEqual(result.selectedCandidate?.catalogKey, Self.bonsai2BKey)
        let bonsai = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == Self.bonsai2BKey })
        XCTAssertTrue(bonsai.eligible)
        XCTAssertEqual(bonsai.explanation.lostReason, "selected_best_expected_earning_potential")
        let twelveGB = try makeBonsaiPreferenceRequest(memoryGB: 12)
        XCTAssertEqual(AutotuneRecommendEngine().recommend(twelveGB).selectedCandidate?.catalogKey, Self.threeBKey)
    }

    func testBakedNemotronInputsArePaidRecommendable() throws {
        let modelKey = "nvidia/nemotron-3-nano-30b-a3b"
        let demand = try AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8))
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))

        let demandRow = try XCTUnwrap(demand.rows[modelKey])
        XCTAssertTrue(demandRow.recommendable)
        // The 2026-11-30 market-pegged release holds Nemotron (no liquid
        // market) at rank null and min(0.30, lowest cohort weight).
        XCTAssertNil(demandRow.rank)
        XCTAssertEqual(demandRow.demandWeight, 0.03982046601652783)
        XCTAssertEqual(demandRow.minProviderTarget, 20)

        let catalogRow = try XCTUnwrap(catalog.rows[modelKey])
        XCTAssertEqual(catalogRow.modelID, "mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit")
        XCTAssertEqual(catalogRow.modelRevision, "832f602eba5d22436c258c1462bdedc5afddb42b")
        XCTAssertEqual(catalogRow.modelSHA256, "1bc78f214f9a042eaeb290b1fa4cb29915df1028f79d8479266349166c40a71f")
        XCTAssertEqual(catalogRow.runtimeStatus, "recommendable")
        XCTAssertEqual(catalogRow.minRAMGB, 32)
        XCTAssertEqual(catalogRow.minBandwidthTier, .c)

        let rateMatch = try XCTUnwrap(rateCard.rowForRecommendation(modelKey: modelKey))
        XCTAssertEqual(rateMatch.key, "nemotron-3-nano-30b-a3b")
        let rateRow = rateMatch.row
        XCTAssertEqual(rateRow.promptRatePerMtok, 80_000)
        XCTAssertEqual(rateRow.completionRatePerMtok, 160_000)
        XCTAssertEqual(rateRow.providerShareBPS, 9_000)
    }

    func testBakedLlama32CatalogUsesVerifiedPinnedSnapshotHash() throws {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        )
        let row = try XCTUnwrap(catalog.rows["meta-llama/llama-3.2-3b-instruct"])

        XCTAssertEqual(row.modelID, "mlx-community/Llama-3.2-3B-Instruct-4bit")
        XCTAssertEqual(row.modelRevision, "7f0dc925e0d0afb0322d96f9255cfddf2ba5636e")
        XCTAssertEqual(row.modelSHA256, "e7e5bff4248768b4db7a53afb3b514ba5867b800f63d1abd0330eaf08e54aa90")
        XCTAssertEqual(row.minRAMGB, 4)
        XCTAssertEqual(row.runtimeStatus, "recommendable")
    }

    func testOlderSignedCatalogFallsBackToCorrectedBakedCatalog() async throws {
        let staleFeed = AutotuneStaticInputs.bakedCandidateCatalogJSON
            .replacingOccurrences(of: "published-2026-07-10-llama32-hash-repair", with: "published-2026-07-07-p2-qwen3-8b")
            .replacingOccurrences(of: "2026-07-10T00:00:00Z", with: "2026-07-07T12:00:00Z")
            .replacingOccurrences(of: "e7e5bff4248768b4db7a53afb3b514ba5867b800f63d1abd0330eaf08e54aa90", with: "3975387f249977e5e8bfb7ed0d352f8258ac3d630f961ce1dd952f428ee7216a")
        let sidecar = Data(#"{"key_id":"streamvc-autotune-static-v4","alg":"ed25519","signature":"AA=="}"#.utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : Data(staleFeed.utf8) },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-10T10:00:00Z") }
        )

        let selection = await inputs.loadCandidateCatalog()
        let row = try XCTUnwrap(selection.value.rows["meta-llama/llama-3.2-3b-instruct"])

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.candidateCatalogFallbackUsed))
        XCTAssertEqual(row.modelSHA256, "e7e5bff4248768b4db7a53afb3b514ba5867b800f63d1abd0330eaf08e54aa90")
    }

    func testPublishedStaticNemotronInputsArePaidRecommendableAndSigned() throws {
        let modelKey = "nvidia/nemotron-3-nano-30b-a3b"
        let staticDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("dist/static")
        let demandBytes = try Data(contentsOf: staticDir.appendingPathComponent("demand-rank.json"))
        let demandSigBytes = try Data(contentsOf: staticDir.appendingPathComponent("demand-rank.json.sig"))
        let catalogBytes = try Data(contentsOf: staticDir.appendingPathComponent("autotune-candidates.json"))
        let catalogSigBytes = try Data(contentsOf: staticDir.appendingPathComponent("autotune-candidates.json.sig"))
        let rateCardBytes = try Data(contentsOf: staticDir.appendingPathComponent("rate-card.json"))
        let rateCardSigBytes = try Data(contentsOf: staticDir.appendingPathComponent("rate-card.json.sig"))
        let publicKeyFile = AutotuneStaticInputs.keyID == "streamvc-autotune-static-v4"
            ? "keys/autotune-static-v4.public.base64"
            : "keys/autotune-static-v5.public.base64"
        let publicKeyBytes = try Data(contentsOf: staticDir.appendingPathComponent(publicKeyFile))

        XCTAssertEqual(String(decoding: publicKeyBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), AutotuneStaticInputs.publicKeyBase64)
        XCTAssertTrue(Self.sidecar(demandSigBytes, hasKeyID: AutotuneStaticInputs.keyID))
        XCTAssertTrue(Self.sidecar(catalogSigBytes, hasKeyID: AutotuneStaticInputs.keyID))
        XCTAssertTrue(Self.sidecar(rateCardSigBytes, hasKeyID: AutotuneStaticInputs.keyID))
        XCTAssertTrue(AutotuneStaticInputs.defaultSignatureVerifier(jsonBytes: demandBytes, sidecarBytes: demandSigBytes))
        XCTAssertTrue(AutotuneStaticInputs.defaultSignatureVerifier(jsonBytes: catalogBytes, sidecarBytes: catalogSigBytes))
        XCTAssertTrue(AutotuneStaticInputs.defaultSignatureVerifier(jsonBytes: rateCardBytes, sidecarBytes: rateCardSigBytes))

        let demand = try AutotuneStaticInputs.decodeDemandRank(demandBytes)
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(catalogBytes)
        let rateCard = try AutotuneStaticInputs.decodeRateCard(rateCardBytes)

        let demandRow = try XCTUnwrap(demand.rows[modelKey])
        XCTAssertTrue(demandRow.recommendable)
        // The 2026-11-30 market-pegged release holds Nemotron (no liquid
        // market) at rank null and min(0.30, lowest cohort weight).
        XCTAssertNil(demandRow.rank)
        XCTAssertEqual(demandRow.demandWeight, 0.03982046601652783)
        XCTAssertEqual(demandRow.minProviderTarget, 20)

        let catalogRow = try XCTUnwrap(catalog.rows[modelKey])
        XCTAssertEqual(catalogRow.modelID, "mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit")
        XCTAssertEqual(catalogRow.modelRevision, "832f602eba5d22436c258c1462bdedc5afddb42b")
        XCTAssertEqual(catalogRow.modelSHA256, "1bc78f214f9a042eaeb290b1fa4cb29915df1028f79d8479266349166c40a71f")
        XCTAssertEqual(catalogRow.runtimeStatus, "recommendable")
        XCTAssertEqual(catalogRow.minRAMGB, 32)
        XCTAssertEqual(catalogRow.minBandwidthTier, .c)

        let rateMatch = try XCTUnwrap(rateCard.rowForRecommendation(modelKey: modelKey))
        XCTAssertEqual(rateMatch.key, "nemotron-3-nano-30b-a3b")
        XCTAssertEqual(rateMatch.row.promptRatePerMtok, 80_000)
        XCTAssertEqual(rateMatch.row.promptCacheHitRatePerMtok, 20_000)
        XCTAssertEqual(rateMatch.row.completionRatePerMtok, 160_000)
    }

    func testCandidateCatalogDecodesSpec029WorkloadProfiles() throws {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(Self.spec029CatalogJSON(workloadProfilesJSON: Self.validSpec029ProfilesJSON).utf8)
        )
        let row = try XCTUnwrap(catalog.rows["fixture-model"])
        let profiles = try XCTUnwrap(row.workloadProfiles)

        let code = try XCTUnwrap(profiles["code_completion"]?["16gb"])
        XCTAssertEqual(code.status, "winner")
        XCTAssertEqual(code.recommended?.kvBits, 4)
        XCTAssertEqual(code.recommended?.draftModelArtifactSHA256, String(repeating: "0", count: 64))
        XCTAssertEqual(code.recommended?.numDraftTokens, 4)
        XCTAssertEqual(code.profileMetrics.sampleCount, 20)
        XCTAssertEqual(code.source, "spec029-report-fixture")
        XCTAssertEqual(code.candidateSource, "research_fixture:spec029-test")

        let short = try XCTUnwrap(profiles["short_chat"]?["8gb"])
        XCTAssertEqual(short.recommended?.kvBits, 8)
        XCTAssertNil(short.recommended?.draftModel)

        let long = try XCTUnwrap(profiles["long_context"]?["16gb"])
        XCTAssertEqual(long.status, "no_winner")
        XCTAssertEqual(long.noWinnerReason, "insufficient_samples")
        XCTAssertNil(long.recommended)
        XCTAssertNil(long.profileMetrics.medianTPS)
        XCTAssertEqual(long.profileMetrics.sampleCount, 7)

        let staticProfiles = #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(candidateSource: "static_draft_candidates:fixture"))}}"#
        let staticCatalog = try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(Self.spec029CatalogJSON(workloadProfilesJSON: staticProfiles, draftCandidatesJSON: Self.spec029DraftCandidatesJSON).utf8)
        )
        let staticProfile = try XCTUnwrap(staticCatalog.rows["fixture-model"]?.workloadProfiles?["code_completion"]?["16gb"])
        XCTAssertEqual(staticProfile.candidateSource, "static_draft_candidates:fixture")
    }

    func testCandidateCatalogRejectsInvalidSpec029WorkloadProfiles() throws {
        let invalidProfiles: [(String, String)] = [
            ("invalid tier", #"{"code_completion":{"24gb":\#(Self.spec029WinnerProfileJSON())}}"#),
            ("unknown workload", #"{"unknown_workload":{"16gb":\#(Self.spec029WinnerProfileJSON())}}"#),
            ("streaming probe published", #"{"streaming_check":{"16gb":\#(Self.spec029WinnerProfileJSON())}}"#),
            ("empty source", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(source: ""))}}"#),
            ("generic draft candidate source", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(candidateSource: "fixture"))}}"#),
            ("missing draft candidate source", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(candidateSource: nil))}}"#),
            ("static draft missing catalog binding", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(candidateSource: "static_draft_candidates:fixture"))}}"#),
            ("unknown no-winner reason", #"{"long_context":{"16gb":\#(Self.spec029NoWinnerProfileJSON(reason: "unknown"))}}"#),
            ("missing no-winner reason", #"{"long_context":{"16gb":{"status":"no_winner","gate_policy":{"min_samples":20,"max_p95_ttft_ms":60000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"median_tps":null,"p95_ttft_ms":null,"stop_token_leak_rate":null,"spec_decode_acceptance_rate":null,"sample_count":7},"source":"fixture"}}}"#),
            ("no cells with sample count", #"{"long_context":{"16gb":\#(Self.spec029NoWinnerProfileJSON(reason: "no_cells_evaluated", sampleCount: 1))}}"#),
            ("insufficient samples with zero count", #"{"long_context":{"16gb":\#(Self.spec029NoWinnerProfileJSON(reason: "insufficient_samples", sampleCount: 0))}}"#),
            ("gate unmet below min samples", #"{"long_context":{"16gb":\#(Self.spec029NoWinnerProfileJSON(reason: "gate_unmet", sampleCount: 19))}}"#),
            ("no-winner with recommended", #"{"long_context":{"16gb":{"status":"no_winner","no_winner_reason":"insufficient_samples","recommended":{"kv_bits":4,"max_context_override":20000,"max_concurrency_override":1},"gate_policy":{"min_samples":20,"max_p95_ttft_ms":60000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"median_tps":null,"p95_ttft_ms":null,"stop_token_leak_rate":null,"spec_decode_acceptance_rate":null,"sample_count":7},"source":"fixture"}}}"#),
            ("winner missing required metrics", #"{"code_completion":{"16gb":{"status":"winner","recommended":{"kv_bits":4,"max_context_override":20000,"max_concurrency_override":1},"gate_policy":{"min_samples":20,"max_p95_ttft_ms":12000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"median_tps":8.5,"p95_ttft_ms":null,"stop_token_leak_rate":0,"spec_decode_acceptance_rate":null,"sample_count":20},"source":"fixture"}}}"#),
            ("winner p95 fails gate", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(p95TTFTMS: 12_001))}}"#),
            ("winner leak fails gate", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(stopTokenLeakRate: 0.01))}}"#),
            ("partial draft tuple", #"{"code_completion":{"16gb":{"status":"winner","recommended":{"kv_bits":4,"max_context_override":20000,"max_concurrency_override":1,"draft_model":"mlx-community/Fixture-Draft-4bit"},"gate_policy":{"min_samples":20,"max_p95_ttft_ms":12000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"median_tps":8.5,"p95_ttft_ms":2400,"stop_token_leak_rate":0,"spec_decode_acceptance_rate":null,"sample_count":20},"source":"fixture","candidate_source":"research_fixture:spec029-test"}}}"#),
            ("invalid draft hash", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(draftHash: "ABC"))}}"#),
            ("uppercase draft hash", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(draftHash: String(repeating: "A", count: 64)))}}"#),
            ("invalid draft tokens", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(numDraftTokens: 17))}}"#),
            ("draft context over cap", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(maxContext: 50_000))}}"#),
            ("draft concurrency over cap", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(maxConcurrency: 2))}}"#),
            ("non-default gate", #"{"code_completion":{"16gb":\#(Self.spec029WinnerProfileJSON(maxP95TTFTMS: 999_999))}}"#),
            ("omitted gate null", #"{"code_completion":{"16gb":{"status":"winner","recommended":{"kv_bits":4,"max_context_override":20000,"max_concurrency_override":1},"gate_policy":{"min_samples":20,"max_p95_ttft_ms":12000,"max_stop_token_leak_rate":0},"profile_metrics":{"median_tps":8.5,"p95_ttft_ms":2400,"stop_token_leak_rate":0,"spec_decode_acceptance_rate":null,"sample_count":20},"source":"fixture"}}}"#),
            ("omitted nullable metric", #"{"code_completion":{"16gb":{"status":"winner","recommended":{"kv_bits":4,"max_context_override":20000,"max_concurrency_override":1},"gate_policy":{"min_samples":20,"max_p95_ttft_ms":12000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"p95_ttft_ms":2400,"stop_token_leak_rate":0,"spec_decode_acceptance_rate":null,"sample_count":20},"source":"fixture"}}}"#),
        ]

        for (label, profiles) in invalidProfiles {
            XCTAssertThrowsError(
                try AutotuneStaticInputs.decodeCandidateCatalog(Data(Self.spec029CatalogJSON(workloadProfilesJSON: profiles).utf8)),
                label
            )
        }

        XCTAssertThrowsError(
            try AutotuneStaticInputs.decodeCandidateCatalog(
                Data(Self.spec029CatalogJSON(workloadProfilesJSON: Self.validSpec029ProfilesJSON, rowExtraJSON: #""per_class":{}"#).utf8)
            ),
            "forbidden per_class alias"
        )
    }

    func testSpec029WorkloadProfilesDoNotChangeRecommendationSelection() throws {
        let baseline = try makeRequest()
        var profiled = baseline
        let fixture = try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(Self.spec029CatalogJSON(workloadProfilesJSON: Self.validSpec029ProfilesJSON).utf8)
        )
        profiled.candidateCatalog.rows["qwen3-coder-30b-a3b-instruct"]?.workloadProfiles =
            fixture.rows["fixture-model"]?.workloadProfiles

        let engine = AutotuneRecommendEngine()
        let baselineResult = engine.recommend(baseline)
        let profiledResult = engine.recommend(profiled)

        XCTAssertEqual(profiled.candidateCatalog.rows["qwen3-coder-30b-a3b-instruct"]?.workloadProfiles?.isEmpty, false)
        XCTAssertEqual(profiledResult.recommendedModel, baselineResult.recommendedModel)
        XCTAssertEqual(profiledResult.candidates, baselineResult.candidates)
        XCTAssertEqual(profiledResult.warnings, baselineResult.warnings)
    }

    /// `--warm-set` is additive: without it the printed recommendation is
    /// the recommendation JSON byte for byte; with it a `warm_set` member
    /// is added last.
    func testRecommendationJSONWithoutWarmSetIsUnchangedAndWarmSetIsAddedLast() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let core = RecommendationCore(
            model: selected.model, targetContext: 4000, knobs: WinningKnobs(kvBits: nil, maxBatch: 1, maxContext: 4000),
            tpsMedian: selected.tokensPerSecond, ttftP95MS: 0, replicates: 0)
        let json = result.jsonString(serveConfig: core)

        let plain = try AutotuneCommand.parse(["--recommend", "--json"])
        XCTAssertNil(plain.warmSetPlan(beside: core))
        XCTAssertEqual(AutotuneCommand.addingWarmSet(nil, to: json), json)
        XCTAssertEqual(Array(AutotuneCommand.addingWarmSet(nil, to: json).utf8), Array(json.utf8))

        let withBlock = AutotuneCommand.addingWarmSet("{\"decision\":\"fits\"}", to: json)
        XCTAssertTrue(withBlock.hasPrefix(String(json.dropLast())))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(withBlock.utf8)) as? [String: Any])
        XCTAssertEqual((root["warm_set"] as? [String: Any])?["decision"] as? String, "fits")
        XCTAssertEqual(Set(root.keys).subtracting(["warm_set"]),
                       Set(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]).keys))
        let noPlan = AutotuneCommand.addingWarmSet("null", to: json)
        XCTAssertTrue(noPlan.hasSuffix(",\"warm_set\":null}"))
        // The plan's own block says it is an estimate.
        let plan = AutotuneWarmSetPlan(
            decision: .fits, reason: "fits", members: [], primaryFit: nil, limitBytes: 1, requiredBytes: 1)
        let estimated = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(AutotuneCommand.addingWarmSet(plan.jsonString, to: json).utf8)) as? [String: Any])
        XCTAssertEqual((estimated["warm_set"] as? [String: Any])?["estimate"] as? Bool, true)
        XCTAssertTrue(AutotuneWarmSetPlan.estimateLabel.hasPrefix("Estimate"))
    }

    func testRecommendationJSONIncludesApplyReadyServeConfigWhenProvided() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let core = RecommendationCore(
            model: selected.model,
            targetContext: 4000,
            knobs: WinningKnobs(kvBits: nil, maxBatch: 1, maxContext: 4000),
            tpsMedian: selected.tokensPerSecond,
            ttftP95MS: 0,
            replicates: 0,
            modelArtifactPath: benchmark.modelArtifactPath,
            modelArtifactSHA256: benchmark.artifactSHA256,
            modelCatalogKey: selected.catalogKey,
            modelCatalogModelID: row.modelID,
            modelCatalogRevision: row.modelRevision,
            modelCatalogSHA256: row.modelSHA256,
            modelCatalogVersion: request.candidateCatalog.version,
            modelCatalogHash: request.candidateCatalogSHA256
        )

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(
            Set(serveConfig.keys),
            // The apply writes the provenance record itself, and the depth key
            // only appears for a depth above the legacy limit of 8.
            Set(ConfigApplier.recommendationOwnedKeys)
                .subtracting([MaxContextProvenance.configKey, AppConfig.maxConcurrencyDepthOverrideKey, AppConfig.maxConcurrencySourceKey]),
            "the apply writes the provenance record itself"
        )
        XCTAssertEqual(serveConfig["model"] as? String, selected.model)
        XCTAssertEqual(serveConfig["model_artifact_path"] as? String, benchmark.modelArtifactPath)
        XCTAssertEqual(serveConfig["model_artifact_sha256"] as? String, benchmark.artifactSHA256)
        XCTAssertEqual(serveConfig["model_catalog_key"] as? String, selected.catalogKey)
        XCTAssertEqual(serveConfig["model_catalog_model_id"] as? String, row.modelID)
        XCTAssertEqual(serveConfig["model_catalog_revision"] as? String, row.modelRevision)
        XCTAssertEqual(serveConfig["model_catalog_sha256"] as? String, row.modelSHA256)
        XCTAssertEqual(serveConfig["model_catalog_version"] as? String, request.candidateCatalog.version)
        XCTAssertEqual(serveConfig["model_catalog_hash"] as? String, request.candidateCatalogSHA256)
        XCTAssertEqual(serveConfig["max_context_override"] as? Int, 4000)
        XCTAssertEqual(serveConfig["max_concurrency_override"] as? Int, 1)
        XCTAssertEqual(serveConfig["donor_mode"] as? Bool, false)
        XCTAssertEqual(root["recommended_model"] as? String, result.recommendedModel)
    }

    func testConcurrencyCalibrationJSONAndApplyAreOptIn() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])

        // Opt-out: without --calibrate-concurrency the field is absent and the
        // serve config carries the rows planned for unknown geometry (#2548
        // item 11): this request binds no config, so the catalog min_ram_gb
        // decides whether rows open past the chip/RAM tier constant.
        let tierCore = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        let baselineRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: tierCore).utf8)) as? [String: Any]
        )
        XCTAssertFalse(baselineRoot.keys.contains("concurrency_calibration"))
        let baselineServe = try XCTUnwrap(baselineRoot["serve_config"] as? [String: Any])
        XCTAssertEqual(
            baselineServe["max_concurrency_override"] as? Int,
            AutotuneModelContextCap.unknownGeometryRows(
                tierConstant: request.hardware.recommendedMaxBatch,
                hardwareMemoryGB: request.hardware.memoryGB,
                catalogMinRAMGB: row.minRAMGB
            )
        )

        // Opt-in: a successful calibration attaches the field and overrides the
        // emitted/applied max_concurrency_override with the measured depth.
        let calibration = AutotuneConcurrencyCalibrationResult(
            recommendedMaxBatch: 3,
            tierConstantMaxBatch: request.hardware.recommendedMaxBatch,
            memoryFitCap: 5,
            hardCap: 8,
            ttftCeilingMS: 8_000,
            minAggregateGainFraction: 0.15,
            calibrationContextTokens: tierCore.knobs.maxContext,
            probePromptTokens: 1_792,
            promptReserveTokens: 256,
            completionTokens: 1_024,
            draftPinned: false,
            measurements: [
                AutotuneConcurrencyCalibrationMeasurement(
                    batchDepth: 1, streams: 1, aggregateTPS: 100, perStreamP95TTFTMS: 1_000, passed: true
                ),
                AutotuneConcurrencyCalibrationMeasurement(
                    batchDepth: 3, streams: 3, aggregateTPS: 240, perStreamP95TTFTMS: 1_200, passed: true
                ),
            ]
        )
        var calibrated = result
        calibrated.concurrencyCalibration = calibration
        let calibratedCore = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil,
            maxBatchOverride: calibration.recommendedMaxBatch
        )
        let calibratedJSON = calibrated.jsonString(serveConfig: calibratedCore)
        let calibratedRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(calibratedJSON.utf8)) as? [String: Any]
        )
        let concurrency = try XCTUnwrap(calibratedRoot["concurrency_calibration"] as? [String: Any])
        XCTAssertEqual(concurrency["recommended_max_batch"] as? Int, 3)
        XCTAssertEqual(concurrency["schema_version"] as? String, "autotune_concurrency_calibration.v2")
        // Fixed §6 order: concurrency_calibration follows serve_config.
        let serveIdx = try XCTUnwrap(calibratedJSON.range(of: "\"serve_config\""))
        let concIdx = try XCTUnwrap(calibratedJSON.range(of: "\"concurrency_calibration\""))
        XCTAssertLessThan(serveIdx.lowerBound, concIdx.lowerBound)
        let calibratedServe = try XCTUnwrap(calibratedRoot["serve_config"] as? [String: Any])
        XCTAssertEqual(calibratedServe["max_concurrency_override"] as? Int, 3)

        // With both calibrations, concurrency_calibration follows context_calibration.
        calibrated.contextCalibration = AutotuneContextCalibrationResult(
            recommendedContext: 8_000,
            safeUpperBound: 50_000,
            minimumContext: 4_000,
            ttftCeilingMS: 8_000,
            quantum: 1_000,
            measurements: []
        )
        let bothJSON = calibrated.jsonString(serveConfig: calibratedCore)
        let contextIdx = try XCTUnwrap(bothJSON.range(of: "\"context_calibration\""))
        let concurrencyIdx = try XCTUnwrap(bothJSON.range(of: "\"concurrency_calibration\""))
        XCTAssertLessThan(contextIdx.lowerBound, concurrencyIdx.lowerBound)

        // Apply writes the calibrated depth as max_concurrency_override.
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent("config.yaml")
        try "".write(to: configURL, atomically: true, encoding: .utf8)
        _ = try ConfigApplier(configPath: configURL).apply(
            recommendation: calibratedCore,
            now: Date(),
            donorMode: false
        )
        let loaded = try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path))
        XCTAssertEqual(loaded.maxConcurrencyOverride, 3)
    }

    func testRecommendationJSONUsesNullServeConfigWhenNotProvided() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])

        XCTAssertTrue(root.keys.contains("serve_config"))
        XCTAssertTrue(root["serve_config"] is NSNull)
    }

    func testRecommendationJSONCarriesStructuredEarningExplanation() throws {
        var request = try makeMultiCandidateRequest(modelKeys: [
            "qwen3-coder-30b-a3b-instruct",
            "meta-llama/llama-3.2-3b-instruct",
        ])
        request.demandRank.rows["qwen3-coder-30b-a3b-instruct"]?.supplyDeficitMultiplier = 2
        request.demandRank.rows["qwen3-coder-30b-a3b-instruct"]?.readyProviderCount = 3
        request.demandRank.rows["qwen3-coder-30b-a3b-instruct"]?.minProviderTarget = 12

        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let selectedExplanation = try XCTUnwrap(root["selected_explanation"] as? [String: Any])
        let candidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let candidateExplanation = try XCTUnwrap(candidate["explanation"] as? [String: Any])
        let memory = try XCTUnwrap(selectedExplanation["memory_fit"] as? [String: Any])
        let demand = try XCTUnwrap(selectedExplanation["demand_signal"] as? [String: Any])
        let rate = try XCTUnwrap(selectedExplanation["rate_signal"] as? [String: Any])
        let earning = try XCTUnwrap(selectedExplanation["earning_potential"] as? [String: Any])
        let alternatives = try XCTUnwrap(root["alternative_explanations"] as? [[String: Any]])

        XCTAssertEqual(selectedExplanation["measured_tps"] as? Double, selected.tokensPerSecond)
        XCTAssertEqual(memory["total_gb"] as? Int, request.hardware.memoryGB)
        XCTAssertEqual(memory["safety_margin_gb"] as? Int, AutotuneRecommendEngine.safetyMarginGB)
        XCTAssertEqual(memory["headroom_gb"] as? Double, selected.memoryHeadroomGB)
        XCTAssertEqual(demand["supply_deficit_multiplier"] as? Double, 2)
        XCTAssertEqual(demand["ready_provider_count"] as? Int, 3)
        XCTAssertEqual(demand["min_provider_target"] as? Int, 12)
        XCTAssertEqual(rate["provider_share_bps"] as? Int, Int(request.rateCard.rows[selected.catalogKey]?.providerShareBPS ?? 0))
        XCTAssertEqual(earning["kind"] as? String, "relative_ranking_score")
        XCTAssertTrue((earning["note"] as? String)?.contains("actual rewards depend") == true)
        XCTAssertEqual(selectedExplanation["throughput_source"] as? String, "measured")
        XCTAssertEqual(selectedExplanation["lost_reason"] as? String, "selected_best_expected_earning_potential")
        XCTAssertEqual(candidateExplanation["summary"] as? String, selectedExplanation["summary"] as? String)
        let explanationData = try JSONSerialization.data(withJSONObject: selectedExplanation)
        let explanationPayload = try XCTUnwrap(String(data: explanationData, encoding: .utf8))
        for forbiddenField in [
            "model_artifact_path",
            "model_artifact_sha256",
            "provider_id",
            "provider_identity",
            "hardware_identity_hash",
            "daily_income",
            "daily_usd",
            "guaranteed_income",
        ] {
            XCTAssertFalse(explanationPayload.contains(forbiddenField), "\(forbiddenField) leaked into explanation payload")
        }
        XCTAssertFalse(alternatives.isEmpty)
        // #2548 item 10: no RAM-class demotion; the 3B alternative lost on score.
        XCTAssertEqual(alternatives.first?["lost_reason"] as? String, "lower_expected_earning_potential")
    }

    func testInstalledOnlyRecommendationUsesOnlyExistingVerifiedArtifacts() throws {
        var request = try makeRequest()
        let modelKey = try XCTUnwrap(request.candidateCatalog.rows.keys.sorted().first)
        request.candidateCatalog.rows[modelKey]?.modelRevision = String(repeating: "a", count: 40)
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = String(repeating: "b", count: 64)
        let hubRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-installed-only-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        let resolver = CachedModelArtifactResolver(hubRoot: hubRoot)

        let outcomes = try AutotuneCommand.installedOnlyBenchmarkOutcomes(
            request: request,
            candidateModelIDs: [request.candidateCatalog.rows[modelKey]!.modelID],
            catalogSHA: request.candidateCatalogSHA256,
            artifactResolver: resolver
        )

        XCTAssertTrue(outcomes.benchmarks.isEmpty)
        XCTAssertEqual(outcomes.diagnostics[modelKey], "installed_only_missing_verified_artifact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubRoot.path))
    }

    func testInstalledOnlyRecommendationAcceptsCatalogKeyAndRejectsUnmatchedEntry() throws {
        let request = try makeRequest()
        let modelKey = try XCTUnwrap(request.candidateCatalog.rows.keys.sorted().first)
        let hubRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-installed-only-filter-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        let resolver = CachedModelArtifactResolver(hubRoot: hubRoot)
        let modelID = try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelID)
        let byKey = try AutotuneCommand.installedOnlyBenchmarkOutcomes(
            request: request,
            candidateModelIDs: [modelKey],
            catalogSHA: request.candidateCatalogSHA256,
            artifactResolver: resolver
        )
        let byID = try AutotuneCommand.installedOnlyBenchmarkOutcomes(
            request: request,
            candidateModelIDs: [modelID],
            catalogSHA: request.candidateCatalogSHA256,
            artifactResolver: resolver
        )

        XCTAssertEqual(byKey.diagnostics, byID.diagnostics)
        XCTAssertEqual(Set(byKey.diagnostics.keys), [modelKey])
        XCTAssertThrowsError(try AutotuneCommand.installedOnlyBenchmarkOutcomes(
            request: request,
            candidateModelIDs: [modelKey, "missing/catalog-key"],
            catalogSHA: request.candidateCatalogSHA256,
            artifactResolver: resolver
        )) { error in
            XCTAssertTrue(String(describing: error).contains("missing/catalog-key"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubRoot.path))
    }

    /// #1689 F7: a background check-only run verifies bytes where they are
    /// and never populates the durable store.
    func testInstalledOnlyCheckNeverPopulatesTheDurableStore() throws {
        var request = try makeRequest()
        let modelKey = try XCTUnwrap(request.candidateCatalog.rows.keys.sorted().first)
        let modelID = try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelID)
        let revision = String(repeating: "a", count: 40)
        let root = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-installed-only-hf-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let durableRoot = root.appendingPathComponent("durable", isDirectory: true)
        let resolver = CachedModelArtifactResolver(hubRoot: root.appendingPathComponent("hub", isDirectory: true), durableRoot: durableRoot)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data(#"{"max_position_embeddings": 32768}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        request.candidateCatalog.rows[modelKey]?.modelRevision = revision
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)

        let outcomes = try AutotuneCommand.installedOnlyBenchmarkOutcomes(
            request: request,
            candidateModelIDs: [modelID],
            catalogSHA: request.candidateCatalogSHA256,
            artifactResolver: resolver
        )

        XCTAssertNotNil(outcomes.benchmarks[modelKey], "\(outcomes.diagnostics)")
        let durable = try resolver.durableStore.artifactURL(
            modelID: modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        XCTAssertEqual(
            outcomes.benchmarks[modelKey]?.modelArtifactPath,
            durable.standardizedFileURL.path,
            "the reported path is the durable copy serve loads after adoption"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: durableRoot.path), "check-only never writes the durable store")
    }

    func testCheckOnlyFlagsRejectMutationAndRequireExplicitNoSubmission() throws {
        XCTAssertThrowsError(try AutotuneCommand.parse([
            "--recommend", "--check-only", "--json",
        ]))
        XCTAssertThrowsError(try AutotuneCommand.parse([
            "--recommend", "--check-only", "--json", "--apply", "--no-submit-hardware-evidence",
        ]))
        XCTAssertThrowsError(try AutotuneCommand.parse([
            "--recommend", "--check-only", "--json", "--no-submit-hardware-evidence",
            "--isolated-cache-root", "relative/path",
        ]))
        XCTAssertNoThrow(try AutotuneCommand.parse([
            "--recommend", "--check-only", "--json", "--progress-json", "--installed-only",
            "--no-submit-hardware-evidence", "--isolated-cache-root", "/private/check-cache",
        ]))
    }

    func testInstalledOnlyDisclosureDoesNotClaimMeasuredPerformance() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)

        let disclosed = AutotuneCommand.disclosingInstalledOnlyEstimate(result)

        XCTAssertEqual(disclosed.selectedCandidate?.confidence, "catalog_estimate")
        XCTAssertTrue(disclosed.selectedCandidate?.why.contains("signed catalog estimates") == true)
        XCTAssertFalse(disclosed.selectedCandidate?.why.contains("measured throughput") == true)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(disclosed.jsonString().utf8)) as? [String: Any])
        let explanation = try XCTUnwrap(root["selected_explanation"] as? [String: Any])
        XCTAssertEqual(explanation["throughput_source"] as? String, "catalog_estimate")
        XCTAssertEqual(explanation["warning_state"] as? String, "advisory")
        XCTAssertEqual(explanation["confidence"] as? String, "catalog_estimate")
    }

    func testInstalledOnlyDisclosureDoesNotCallAlternativesSelected() throws {
        let request = try makeMultiCandidateRequest(modelKeys: [
            "qwen3-coder-30b-a3b-instruct",
            "meta-llama/llama-3.2-3b-instruct",
        ])
        let result = AutotuneRecommendEngine().recommend(request)

        let disclosed = AutotuneCommand.disclosingInstalledOnlyEstimate(result)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(disclosed.jsonString().utf8)) as? [String: Any])
        let alternatives = try XCTUnwrap(root["alternative_explanations"] as? [[String: Any]])
        let summary = try XCTUnwrap(alternatives.first?["summary"] as? String)

        XCTAssertFalse(summary.contains("Selected from signed catalog estimates"))
        XCTAssertTrue(summary.contains("Eligible installed alternative"))
    }

    func testInstalledOnlyDisclosureLabelsBlockedCandidateAsCatalogEstimate() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.demandRank.rows = [:]

        let result = AutotuneRecommendEngine().recommend(request)
        let disclosed = AutotuneCommand.disclosingInstalledOnlyEstimate(result)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(disclosed.jsonString().utf8)) as? [String: Any])
        let candidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(candidate["explanation"] as? [String: Any])

        XCTAssertEqual(candidate["model"] as? String, modelKey)
        XCTAssertEqual(explanation["throughput_source"] as? String, "catalog_estimate")
        XCTAssertEqual(explanation["warning_state"] as? String, "blocked")
        XCTAssertEqual(explanation["confidence"] as? String, "catalog_estimate")
    }

    func testRecommendApplyServeConfigKeepsProbeContextAtSafetyMarginBoundary() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M5", memoryGB: 32, bandwidthTier: .c)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        Self.bindContextConfig(Self.contextConfigJSON(maxContext: 262_144), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path
        let configData = try XCTUnwrap(benchmark.modelConfigJSONData)
        XCTAssertEqual(AutotuneModelContextCap.declaredMaxContextTokens(configData: configData), 262_144)
        XCTAssertEqual(
            AutotuneModelContextCap.memorySafeContextTokens(
                configData: configData,
                hardwareMemoryGB: request.hardware.memoryGB,
                catalogMinRAMGB: row.minRAMGB
            ),
            AutotuneModelContextCap.minimumServeContext
        )

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(core.targetContext, AutotuneCommand.spec023RecommendationProbeContext)
        XCTAssertEqual(row.minRAMGB, request.hardware.memoryGB - AutotuneRecommendEngine.safetyMarginGB)
        XCTAssertEqual(core.knobs.maxContext, AutotuneModelContextCap.minimumServeContext)
        XCTAssertEqual(serveConfig["max_context_override"] as? Int, AutotuneModelContextCap.minimumServeContext)
    }

    func testMatchedFloorSmallDenseRowsUseVerifiedArtifactSizeInsteadOfCatalogMinRAMAsResidency() throws {
        let artifactSizes = try Self.signedCandidateArtifactSizeBytes()
        try assertMatchedFloorUsesVerifiedArtifactSize(
            modelKey: Self.eightBKey,
            memoryGB: 16,
            artifactSizeBytes: try XCTUnwrap(artifactSizes[Self.eightBKey]),
            minimumExpectedContext: 30_000
        )
        try assertMatchedFloorUsesVerifiedArtifactSize(
            modelKey: Self.threeBKey,
            memoryGB: 8,
            artifactSizeBytes: try XCTUnwrap(artifactSizes[Self.threeBKey]),
            minimumExpectedContext: 12_000
        )
    }

    private func assertMatchedFloorUsesVerifiedArtifactSize(
        modelKey: String,
        memoryGB: Int,
        artifactSizeBytes: Int,
        minimumExpectedContext: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var request = try makeRequest(modelKey: modelKey)
        request.hardware = Self.hardware(chip: "Apple M5", memoryGB: memoryGB, bandwidthTier: .c)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate, file: file, line: line)
        XCTAssertEqual(selected.catalogKey, modelKey, file: file, line: line)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey], file: file, line: line)
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey], file: file, line: line)
        let geometry = try XCTUnwrap(Self.signedCandidateConfigGeometry[modelKey], file: file, line: line)
        XCTAssertEqual(geometry.revision, row.modelRevision, file: file, line: line)
        Self.bindContextConfig(geometry.json, to: &benchmark)
        benchmark.modelArtifactSizeBytes = artifactSizeBytes
        let configData = try XCTUnwrap(benchmark.modelConfigJSONData, file: file, line: line)
        let configSHA = try XCTUnwrap(benchmark.modelConfigSHA256, file: file, line: line)

        XCTAssertEqual(
            AutotuneModelContextCap.memorySafeContextTokens(
                configData: configData,
                hardwareMemoryGB: memoryGB,
                catalogMinRAMGB: row.minRAMGB
            ),
            AutotuneModelContextCap.minimumServeContext,
            "catalog min_ram_gb remains an eligibility/fallback floor at the matched boundary",
            file: file,
            line: line
        )
        let artifactSizedMemoryCap = try XCTUnwrap(
            AutotuneModelContextCap.memorySafeContextTokens(
                configData: configData,
                hardwareMemoryGB: memoryGB,
                catalogMinRAMGB: row.minRAMGB,
                verifiedArtifactSizeBytes: artifactSizeBytes
            ),
            file: file,
            line: line
        )
        XCTAssertGreaterThan(artifactSizedMemoryCap, minimumExpectedContext, file: file, line: line)
        XCTAssertGreaterThan(
            try XCTUnwrap(AutotuneModelContextCap.memoryFitBatchDepth(
                configData: configData,
                verifiedConfigSHA256: configSHA,
                hardwareMemoryGB: memoryGB,
                catalogMinRAMGB: row.minRAMGB,
                calibrationContextTokens: AutotuneModelContextCap.minimumServeContext,
                verifiedArtifactSizeBytes: artifactSizeBytes
            ), file: file, line: line),
            1,
            "slot fit should be based on verified bytes, not the zero-spare catalog boundary",
            file: file,
            line: line
        )

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )

        XCTAssertGreaterThan(core.knobs.maxContext, AutotuneModelContextCap.minimumServeContext, file: file, line: line)
        XCTAssertGreaterThanOrEqual(core.knobs.maxContext, minimumExpectedContext, file: file, line: line)
    }

    func testRecommendApplyServeConfigRaisesQwenEightBContextOnThirtyTwoGBMac() throws {
        var request = try makeRequest(modelKey: "qwen3-8b")
        request.hardware = Self.hardware(chip: "Apple M5", memoryGB: 32, bandwidthTier: .c)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        Self.bindContextConfig(Self.contextConfigJSON(maxContext: 262_144), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(result.recommendedModel, "qwen3-8b")
        XCTAssertEqual(row.minRAMGB, 12)
        XCTAssertEqual(request.hardware.memoryGB - row.minRAMGB - AutotuneRecommendEngine.safetyMarginGB, 16)
        XCTAssertEqual(core.targetContext, AutotuneCommand.spec023RecommendationProbeContext)
        XCTAssertEqual(core.knobs.maxContext, 120_000)
        XCTAssertEqual(serveConfig["max_context_override"] as? Int, 120_000)
    }

    func testRecommendApplyServeConfigClampsServeContextToModelConfig() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        Self.bindContextConfig(Self.contextConfigJSON(maxContext: 32_768), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(core.targetContext, AutotuneCommand.spec023RecommendationProbeContext)
        XCTAssertEqual(core.knobs.maxContext, 32_768)
        XCTAssertEqual(serveConfig["max_context_override"] as? Int, 32_768)
    }

    func testRecommendApplyServeConfigUsesKnownModelBoundWhenConfigMissing() throws {
        let hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 512, bandwidthTier: .s)

        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/Qwen2.5-Coder-32B-Instruct-4bit",
                verifiedConfigJSONData: nil,
                verifiedConfigSHA256: nil,
                catalogMinRAMGB: 48,
                draftModel: nil
            ),
            32_768
        )
    }

    func testModelContextParserRejectsOutOfRangeDoubleWithoutTrapping() throws {
        XCTAssertNil(
            AutotuneModelContextCap.declaredMaxContextTokens(
                configData: Data(#"{"max_position_embeddings":1e100}"#.utf8)
            )
        )
    }

    func testRecommendApplyServeConfigUsesRAMTierAndModelBoundForOverflowingKVGeometry() throws {
        let configData = Data(Self.contextConfigJSON(
            maxContext: 262_144,
            hiddenSize: 1_000_000_000,
            attentionHeads: 1,
            kvHeads: 1_000_000_000,
            layers: 1_000_000_000
        ).utf8)
        let hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 512, bandwidthTier: .s)

        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/overflowing-geometry-4bit",
                verifiedConfigJSONData: configData,
                verifiedConfigSHA256: Self.sha256Hex(configData),
                catalogMinRAMGB: 1,
                draftModel: nil
            ),
            200_000
        )
    }

    func testRecommendApplyServeConfigUsesRAMTierAndModelBoundForBooleanKVGeometry() throws {
        let configData = Data(#"""
        {
          "max_position_embeddings": 262144,
          "hidden_size": true,
          "num_attention_heads": true,
          "num_key_value_heads": true,
          "num_hidden_layers": true
        }
        """#.utf8)
        let hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 512, bandwidthTier: .s)

        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/boolean-geometry-4bit",
                verifiedConfigJSONData: configData,
                verifiedConfigSHA256: Self.sha256Hex(configData),
                catalogMinRAMGB: 1,
                draftModel: nil
            ),
            200_000
        )
    }

    func testRecommendApplyServeConfigIgnoresDuplicateTopLevelConfigKeysAndUsesRAMTier() throws {
        let configData = Data(#"""
        {
          "max_position_embeddings": 32768,
          "max_position_embeddings": 262144,
          "hidden_size": 128,
          "num_attention_heads": 4,
          "num_key_value_heads": 1,
          "num_hidden_layers": 1
        }
        """#.utf8)
        let hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 512, bandwidthTier: .s)

        XCTAssertNil(AutotuneModelContextCap.declaredMaxContextTokens(configData: configData))
        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/duplicate-top-level-config-4bit",
                verifiedConfigJSONData: configData,
                verifiedConfigSHA256: Self.sha256Hex(configData),
                catalogMinRAMGB: 1,
                draftModel: nil
            ),
            200_000
        )
    }

    // MARK: #2548 item 9: the paged pool follows the memory budget

    func testPagedPoolTokensRiseToTheMemoryBudgetAndNeverFallBelowThePromise() {
        // Today's promise: one 32K row and three rows at the 4,000 floor.
        let promised = 32_768 + 3 * 4_000
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4), promised)
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4, memoryBudgetTokens: nil), promised)
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4, memoryBudgetTokens: 1_000), promised)
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4, memoryBudgetTokens: 500_000), 500_000)
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 8_192, rows: 1, memoryBudgetTokens: 0), 8_192)
        XCTAssertEqual(AutotuneModelContextCap.pagedPoolTokens(contextTokens: 8_192, rows: 1, memoryBudgetTokens: 64_000), 64_000)
    }

    func testMemoryBudgetPoolTokensDividesTheKVEnvelopeByPerTokenBytes() throws {
        let configData = Data(#"""
        {"num_hidden_layers": 2, "hidden_size": 256, "num_attention_heads": 2, "num_key_value_heads": 2, "head_dim": 128}
        """#.utf8)
        let sha = Self.sha256Hex(configData)
        let bytesPerToken = try XCTUnwrap(AutotuneModelContextCap.kvCacheBytesPerToken(configData: configData))
        XCTAssertEqual(bytesPerToken, 2 * 2 * 128 * 2 * 2)
        let budget = AutotuneModelContextCap.usableKVBytes(
            hardwareMemoryGB: 32, catalogMinRAMGB: 8, verifiedArtifactSizeBytes: nil
        )
        let tokens = try XCTUnwrap(AutotuneModelContextCap.memoryBudgetPoolTokens(
            configData: configData, verifiedConfigSHA256: sha, hardwareMemoryGB: 32, catalogMinRAMGB: 8, rows: 4
        ))
        XCTAssertEqual(tokens, Int(budget / UInt64(bytesPerToken)))
        // 3/4 of (32 - 8 - 4) GiB at 2,048 bytes a token: far above 32K + 3 x 4K.
        XCTAssertEqual(tokens, 7_864_320)
        XCTAssertGreaterThan(
            AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4, memoryBudgetTokens: tokens),
            AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4)
        )
        // Verified weight bytes replace the catalog estimate.
        let withWeights = try XCTUnwrap(AutotuneModelContextCap.memoryBudgetPoolTokens(
            configData: configData, verifiedConfigSHA256: sha, hardwareMemoryGB: 32, catalogMinRAMGB: 8, rows: 4,
            verifiedArtifactSizeBytes: 16 * 1_073_741_824
        ))
        // 3/4 of (32 - 16 - 4) GiB = 9 GiB.
        XCTAssertEqual(withWeights, 9 * 1_073_741_824 / 2_048)
        // No room after weights: zero, so the promise stands.
        XCTAssertEqual(AutotuneModelContextCap.memoryBudgetPoolTokens(
            configData: configData, verifiedConfigSHA256: sha, hardwareMemoryGB: 8, catalogMinRAMGB: 8, rows: 4
        ), 0)
        // A wrong digest or unreadable geometry: unknown.
        XCTAssertNil(AutotuneModelContextCap.memoryBudgetPoolTokens(
            configData: configData, verifiedConfigSHA256: String(repeating: "0", count: 64),
            hardwareMemoryGB: 32, catalogMinRAMGB: 8, rows: 4
        ))
        let bare = Data(#"{"model_type": "x"}"#.utf8)
        XCTAssertNil(AutotuneModelContextCap.memoryBudgetPoolTokens(
            configData: bare, verifiedConfigSHA256: Self.sha256Hex(bare), hardwareMemoryGB: 32, catalogMinRAMGB: 8, rows: 4
        ))
    }

    func testServePagedPoolTokensUsesTheBudgetOnlyWhenTheServedFactsAreKnown() {
        let configData = Data(#"""
        {"num_hidden_layers": 2, "hidden_size": 256, "num_attention_heads": 2, "num_key_value_heads": 2, "head_dim": 128}
        """#.utf8)
        let promise = AutotuneModelContextCap.pagedPoolTokens(contextTokens: 32_768, rows: 4)
        let pool = { (data: Data?, sha: String?, minRAM: Int?, weights: UInt64?, verified: Bool) in
            AutotuneModelContextCap.servePagedPoolTokens(
                contextTokens: 32_768, rows: 4, configJSONData: data, verifiedConfigSHA256: sha,
                hardwareMemoryGB: 32, catalogMinRAMGB: minRAM, weightsBytes: weights, verifiedArtifactBinding: verified
            )
        }
        // Config bytes and the catalog min_ram_gb: the budget sizes the pool.
        XCTAssertEqual(pool(configData, nil, 8, nil, false), 7_864_320)
        XCTAssertEqual(pool(configData, Self.sha256Hex(configData), 8, nil, false), 7_864_320)
        // A verified binding's weight bytes stand in for a missing min_ram_gb.
        XCTAssertEqual(pool(configData, nil, nil, 16 * 1_073_741_824, true), 9 * 1_073_741_824 / 2_048)
        // Any missing input, or a config that is not the verified one: today's promise.
        XCTAssertEqual(pool(nil, nil, 8, nil, false), promise)
        XCTAssertEqual(pool(configData, nil, nil, nil, true), promise)
        XCTAssertEqual(pool(configData, nil, nil, 16 * 1_073_741_824, false), promise)
        XCTAssertEqual(pool(configData, String(repeating: "0", count: 64), 8, nil, false), promise)
        // A budget below the promise never shrinks the pool.
        XCTAssertEqual(
            AutotuneModelContextCap.servePagedPoolTokens(
                contextTokens: 32_768, rows: 4, configJSONData: configData,
                hardwareMemoryGB: 8, catalogMinRAMGB: 8, weightsBytes: nil, verifiedArtifactBinding: false
            ),
            promise
        )
        // #2548: a warm member counts the models resident beside it. 32 GiB,
        // this model at its 8 GB min_ram_gb and an 8 GiB boot model: 3/4 of
        // (32 - 8 - 8 - 4) GiB = 9 GiB.
        let member = { (others: [UInt64]) in
            AutotuneModelContextCap.servePagedPoolTokens(
                contextTokens: 32_768, rows: 4, configJSONData: configData,
                hardwareMemoryGB: 32, catalogMinRAMGB: 8, weightsBytes: nil, verifiedArtifactBinding: false,
                otherResidentWeightsBytes: others
            )
        }
        XCTAssertEqual(member([8 * 1_073_741_824]), 9 * 1_073_741_824 / 2_048)
        XCTAssertLessThan(member([8 * 1_073_741_824]), member([]))
        // An unknown resident size keeps the promise.
        XCTAssertEqual(member([0]), promise)
        XCTAssertEqual(member([8 * 1_073_741_824, 0]), promise)
    }

    // MARK: #2548 item 11: unknown geometry plans rows from min_ram_gb

    func testUnknownGeometryRowsOpenWhenTheCatalogMinRAMLeavesKVRoom() {
        let tier = { (chip: String, memoryGB: Int) in AutotuneRecommendHardware.tierBatch(chip: chip, memoryGB: memoryGB) }
        // Base, Pro, Max under 48 GB and Ultra under 96 GB: tier constant 1.
        XCTAssertEqual(tier("Apple M4", 32), 1)
        XCTAssertEqual(tier("Apple M4 Pro", 48), 1)
        XCTAssertEqual(tier("Apple M3 Max", 36), 1)
        XCTAssertEqual(tier("Apple M2 Ultra", 64), 1)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 32, catalogMinRAMGB: 12), 8)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 48, catalogMinRAMGB: 28), 8)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 64, catalogMinRAMGB: 48), 8)
        // The 8 GB memory tier keeps its three-row cap.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 8, catalogMinRAMGB: 1), 3)
        // Rows scale with the KV room: one per 512 MiB, at least one. 8 GB
        // with min_ram_gb 3 leaves 1 GB spare, 768 MiB of KV room: one row;
        // with min_ram_gb 2, 1.5 GiB: three rows.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 8, catalogMinRAMGB: 3), 1)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 8, catalogMinRAMGB: 2), 3)
        // 17 GB with min_ram_gb 12: 768 MiB of room, one row, not eight.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 17, catalogMinRAMGB: 12), 1)
        // 19 GB: 2.25 GiB of room, four rows.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 19, catalogMinRAMGB: 12), 4)
        // No KV room after min_ram_gb and the 4 GB margin: the tier constant.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 16, catalogMinRAMGB: 12), 1)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 64, catalogMinRAMGB: 64), 1)
        // No catalog row: the tier constant.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 1, hardwareMemoryGB: 64, catalogMinRAMGB: nil), 1)
        // Never below a larger tier constant.
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 8, hardwareMemoryGB: 256, catalogMinRAMGB: 90), 8)
        XCTAssertEqual(AutotuneModelContextCap.unknownGeometryRows(tierConstant: 2, hardwareMemoryGB: 48, catalogMinRAMGB: 48), 2)
    }

    func testPlannedRowCountUsesUnknownGeometryRowsOnlyWhenBothFitsAreUnknown() {
        // Unknown geometry with memory: rows open to the estimate.
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: nil, fullContextFit: nil, hardwareMemoryGB: 48, catalogMinRAMGB: 28
        ), 8)
        // Callers that pass no memory keep the tier constant.
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(tierConstant: 1, pagedFit: nil), 1)
        // A known fit still decides.
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: 3, fullContextFit: 1, hardwareMemoryGB: 48, catalogMinRAMGB: 28
        ), 3)
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: nil, fullContextFit: 2, hardwareMemoryGB: 48, catalogMinRAMGB: 28
        ), 2)
        // The policy ceiling and a withheld build still bound it.
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: nil, policyCeiling: 2, hardwareMemoryGB: 48, catalogMinRAMGB: 28
        ), 2)
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: nil, withheld: true, hardwareMemoryGB: 48, catalogMinRAMGB: 28
        ), 1)
    }

    /// Every signed catalog row prices per-token KV from its pinned config,
    /// so the unknown-geometry plan is reached only without verified config
    /// bytes (or for an uncatalogued model).
    func testEverySignedCatalogRowHasKnownKVGeometry() throws {
        for (key, geometry) in Self.signedCandidateConfigGeometry.sorted(by: { $0.key < $1.key }) {
            let bytes = try XCTUnwrap(AutotuneModelContextCap.kvCacheBytesPerToken(configData: Data(geometry.json.utf8)), key)
            XCTAssertGreaterThan(bytes, 0, key)
        }
    }

    func testRecommendApplyServeConfigUsesRAMTierAndModelBoundForDuplicateNestedConfigKeys() throws {
        let configData = Data(#"""
        {
          "max_position_embeddings": 262144,
          "hidden_size": 128,
          "num_attention_heads": 4,
          "num_key_value_heads": 1,
          "text_config": {
            "num_hidden_layers": 1,
            "num_hidden_layers": 2
          }
        }
        """#.utf8)
        let hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 512, bandwidthTier: .s)

        XCTAssertNil(
            AutotuneModelContextCap.memorySafeContextTokens(
                configData: configData,
                hardwareMemoryGB: hardware.memoryGB,
                catalogMinRAMGB: 1
            )
        )
        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/duplicate-nested-config-4bit",
                verifiedConfigJSONData: configData,
                verifiedConfigSHA256: Self.sha256Hex(configData),
                catalogMinRAMGB: 1,
                draftModel: nil
            ),
            200_000
        )
    }

    func testRecommendApplyServeConfigUsesVerifiedConfigBytesNotMutableArtifactPath() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        try Data(Self.contextConfigJSON(maxContext: 262_144).utf8)
            .write(to: snapshot.appendingPathComponent("config.json"))
        Self.bindContextConfig(Self.contextConfigJSON(maxContext: 32_768), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )

        XCTAssertEqual(core.knobs.maxContext, 32_768)
    }

    func testRecommendApplyServeConfigUsesRAMTierWithoutModelContextEvidence() throws {
        let hardware = Self.hardware(chip: "Apple M4 Ultra", memoryGB: 256, bandwidthTier: .s)

        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/unknown-context-model-4bit",
                verifiedConfigJSONData: nil,
                verifiedConfigSHA256: nil,
                catalogMinRAMGB: 1,
                draftModel: nil
            ),
            200_000
        )
    }

    /// #1689 regression: the live Qwen3.6-27B switch on a 256 GB Mac Studio
    /// wrote `max_context_override: 4000`. The pinned artifact's config.json
    /// declares `head_dim` 256 with 24 heads over `hidden_size` 5120 (not
    /// divisible), which the KV-geometry reader rejected, dropping every
    /// recommendation for the row onto the 4,000-token floor.
    func testQwen36HybridConfigOn256GBMacDoesNotRecommendFourKContext() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        var row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        row.minRAMGB = 24
        Self.bindContextConfig(Self.qwen36TwentySevenBConfigJSON, to: &benchmark)
        let configData = try XCTUnwrap(benchmark.modelConfigJSONData)

        XCTAssertEqual(AutotuneModelContextCap.declaredMaxContextTokens(configData: configData), 262_144)
        let memoryCap = try XCTUnwrap(AutotuneModelContextCap.memorySafeContextTokens(
            configData: configData,
            hardwareMemoryGB: 256,
            catalogMinRAMGB: 24
        ))
        XCTAssertGreaterThan(memoryCap, 200_000)
        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: configData), 16 * 4 * 256 * 2 * 2,
                       "only the 16 full-attention layers of the hybrid stack hold a per-token KV cache")

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        XCTAssertNotEqual(core.knobs.maxContext, 4_000)
        XCTAssertEqual(core.knobs.maxContext, 200_000)
    }

    func testDraftModelCapsTheAppliedContextAndSlotsSoServePreflightAcceptsThem() throws {
        // SPEC-023-R018 draft term (SPEC-028): with `draft_model` configured,
        // serve refuses an override above the draft cap or more than one slot,
        // so the value an apply writes must already respect both.
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        var row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        row.minRAMGB = 24
        Self.bindContextConfig(Self.qwen36TwentySevenBConfigJSON, to: &benchmark)
        let draftModel = "mlx-community/Qwen3-0.6B-4bit"
        func core(draftModel: String?) -> RecommendationCore {
            AutotuneCommand.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: benchmark,
                selectedRow: row,
                catalogVersion: request.candidateCatalog.version,
                catalogHash: request.candidateCatalogSHA256,
                hardware: request.hardware,
                draftModel: draftModel
            )
        }

        XCTAssertEqual(core(draftModel: nil).knobs.maxContext, 200_000, "no draft model: the Qwen3.6 256 GB value is unchanged")
        XCTAssertEqual(core(draftModel: " ").knobs.maxContext, 200_000, "a blank draft_model is no draft model")
        let drafted = core(draftModel: draftModel)
        XCTAssertEqual(drafted.knobs.maxContext, ProviderCapacity.draftContextCap(forPhysicalMemoryGB: 256))
        XCTAssertEqual(drafted.knobs.maxContext, 120_000)
        XCTAssertEqual(drafted.knobs.maxBatch, 1)

        let configURL = try tempDir().appendingPathComponent("config.yaml")
        try "model: m\ndraft_model: \(draftModel)\n".write(to: configURL, atomically: true, encoding: .utf8)
        _ = try ConfigApplier(configPath: configURL).apply(recommendation: drafted, now: Date(), donorMode: false, physicalMemoryGB: 256)
        var applied = try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:])
        XCTAssertEqual(applied.maxContextOverride, 120_000)
        XCTAssertEqual(applied.maxContextSource, .recommendationApply)
        var undrafted = applied
        XCTAssertNoThrow(try ServeCommand.runSpecDecodeCapacityPreflight(&applied, physicalMemoryGB: 256))
        XCTAssertEqual(applied.maxContextOverride, 120_000)

        undrafted.maxContextOverride = core(draftModel: nil).knobs.maxContext
        XCTAssertThrowsError(
            try ServeCommand.runSpecDecodeCapacityPreflight(&undrafted, physicalMemoryGB: 256),
            "the value written without the draft term is the one serve refuses"
        )
    }

    /// #1689 INFO1: calibration overrides are capped by the draft term too,
    /// because serve refuses a larger context or more than one slot.
    func testCalibrationOverridesAreCappedWhenADraftModelIsConfigured() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        func core(draftModel: String?) -> RecommendationCore {
            AutotuneCommand.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: benchmark,
                selectedRow: row,
                catalogVersion: request.candidateCatalog.version,
                catalogHash: request.candidateCatalogSHA256,
                hardware: request.hardware,
                draftModel: draftModel,
                maxContextOverride: 200_000,
                maxBatchOverride: 4
            )
        }
        XCTAssertEqual(core(draftModel: nil).knobs.maxContext, 200_000)
        XCTAssertEqual(core(draftModel: nil).knobs.maxBatch, 4)
        let drafted = core(draftModel: "d")
        XCTAssertEqual(drafted.knobs.maxContext, ProviderCapacity.draftContextCap(forPhysicalMemoryGB: 256))
        XCTAssertEqual(drafted.knobs.maxBatch, 1)
    }

    /// #1689 M2: the draft model that caps a write is the one serve reads from
    /// the config file. The launchd service does not inherit this shell, so an
    /// empty or invalid shell variable must not hide the file's draft model.
    func testServedDraftModelComesFromTheConfigFileNotTheShellEnvironment() throws {
        let configURL = try tempDir().appendingPathComponent("config.yaml")
        try "model: m\ndraft_model: mlx-community/Qwen3-0.6B-4bit\n".write(to: configURL, atomically: true, encoding: .utf8)
        func withEnvironment(_ key: String, _ value: String, _ body: () throws -> Void) rethrows {
            let previous = getenv(key).map { String(cString: $0) }
            setenv(key, value, 1)
            defer {
                if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
            }
            try body()
        }
        try withEnvironment("MACPROVIDER_DRAFT_MODEL", "") {
            XCTAssertEqual(try ProviderCapacity.servedDraftModel(configPath: configURL.path), "mlx-community/Qwen3-0.6B-4bit")
        }
        try withEnvironment("MACPROVIDER_MAX_CONTEXT_OVERRIDE", "not-a-number") {
            XCTAssertEqual(try ProviderCapacity.servedDraftModel(configPath: configURL.path), "mlx-community/Qwen3-0.6B-4bit")
        }
        XCTAssertNil(try ProviderCapacity.servedDraftModel(
            configPath: configURL.deletingLastPathComponent().appendingPathComponent("absent.yaml").path
        ), "no config file: serve runs without a draft model")

        // A blank draft_model is not "no draft model": serve refuses the file
        // (`--draft-model must be non-empty`), so the writers refuse it too.
        try "model: m\ndraft_model: \"  \"\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProviderCapacity.servedDraftModel(configPath: configURL.path))
        // A file serve cannot load fails closed instead of reading as "no draft".
        try "model: m\ndraft_model: d\nmax_context_override: lots\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProviderCapacity.servedDraftModel(configPath: configURL.path))
    }

    /// #1689 M2: the config writer re-reads the draft model from the file under
    /// the config lock, so a draft_model added after recommend took its
    /// snapshot still caps what is written.
    func testConfigApplyCapsAgainstADraftModelAddedAfterTheSnapshot() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshotCore = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil,
            maxContextOverride: 200_000,
            maxBatchOverride: 8
        )
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent("config.yaml")
        // Added after the snapshot, before the write.
        try "model: m\ndraft_model: d\n".write(to: configURL, atomically: true, encoding: .utf8)

        let before = try String(contentsOf: configURL)
        XCTAssertThrowsError(
            try ConfigApplier(configPath: configURL).apply(recommendation: snapshotCore, now: Date(), draftCapacity: .refuse, physicalMemoryGB: 256)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("draft_model_capacity_shortfall"), "\(error)")
        }
        XCTAssertEqual(try String(contentsOf: configURL), before, "a refused write changes nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".bak-") }, [])

        _ = try ConfigApplier(configPath: configURL).apply(recommendation: snapshotCore, now: Date(), draftCapacity: .clamp, physicalMemoryGB: 256)
        var applied = try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:])
        XCTAssertEqual(applied.maxContextOverride, 120_000)
        XCTAssertEqual(applied.maxConcurrencyOverride, 1)
        XCTAssertEqual(applied.maxContextSource, .recommendationApply, "the provenance records the value written")
        XCTAssertNoThrow(try ServeCommand.runSpecDecodeCapacityPreflight(&applied, physicalMemoryGB: 256))

        // A config serve cannot load is never overwritten with an uncapped value.
        try "model: m\ndraft_model: d\nmax_context_override: lots\n".write(to: configURL, atomically: true, encoding: .utf8)
        let unreadable = try String(contentsOf: configURL)
        XCTAssertThrowsError(
            try ConfigApplier(configPath: configURL).apply(recommendation: snapshotCore, now: Date(), draftCapacity: .clamp, physicalMemoryGB: 256)
        )
        XCTAssertEqual(try String(contentsOf: configURL), unreadable)
    }

    /// #2329: a nemotron_h_puzzle config (Nemotron 3.5 Bolt) has no layer
    /// count, only `layers_block_type`; its 8 `attention` entries of 88 hold
    /// KV. A declared count still wins, and an empty stack stays unreadable.
    func testLayersBlockTypeCountsOnlyAttentionWhenNoLayerCountIsDeclared() throws {
        let geometry = try XCTUnwrap(Self.signedCandidateConfigGeometry["nvidia/nemotron-3.5-bolt-74b-a9b"])
        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: Data(geometry.json.utf8)), 8 * 2 * 128 * 2 * 2)
        let declared = Data(#"{"num_hidden_layers": 4, "hidden_size": 1024, "num_attention_heads": 8, "num_key_value_heads": 2, "head_dim": 128, "layers_block_type": ["mamba", "attention", "moe", "mamba"]}"#.utf8)
        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: declared), 4 * 2 * 128 * 2 * 2)
        let empty = Data(#"{"hidden_size": 1024, "num_attention_heads": 8, "num_key_value_heads": 2, "head_dim": 128, "layers_block_type": []}"#.utf8)
        XCTAssertNil(AutotuneModelContextCap.kvCacheBytesPerToken(configData: empty))
        let notList = Data(#"{"hidden_size": 1024, "num_attention_heads": 8, "num_key_value_heads": 2, "head_dim": 128, "layers_block_type": "attention"}"#.utf8)
        XCTAssertNil(AutotuneModelContextCap.kvCacheBytesPerToken(configData: notList))
    }

    /// #2329: a vision-wrapped config carries the stack under `text_config`.
    func testLayersBlockTypeUnderTextConfigCountsOnlyAttention() {
        let nested = Data(#"{"text_config": {"hidden_size": 1024, "num_attention_heads": 8, "num_key_value_heads": 2, "head_dim": 128, "layers_block_type": ["mamba", "attention", "moe", "attention"]}}"#.utf8)
        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: nested), 2 * 2 * 128 * 2 * 2)
    }

    /// #2530 item 3.1: continuous batching stores every Inkling visit's full
    /// history (48 × 4,096 bytes per token). The serial rotating cache still
    /// prices 8 growing visits and 40 fixed 1,024-token windows, and that
    /// price must not size a continuous-batching row. Unreadable head geometry
    /// stays unknown.
    func testInklingKVBytesFollowThePagedLayout() throws {
        let priced = Data(#"""
        {"model_type": "inkling2_loop",
         "text_config": {"model_type": "inkling2_loop_text", "num_hidden_layers": 24,
          "hidden_size": 2048, "num_attention_heads": 16, "num_key_value_heads": 8, "head_dim": 128,
          "sliding_window_size": 1024,
          "local_layer_ids": [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22],
          "loop_config": {"core_start": 6, "core_end": 18, "num_passes": 3, "is_varloop": false}}}
        """#.utf8)
        let perVisit = 8 * 128 * 2 * 2
        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: priced), 48 * perVisit)
        XCTAssertEqual(AutotuneModelContextCap.recurrentStateBytesPerSequence(configData: priced), 0)
        let serial = try XCTUnwrap(AutotuneModelContextCap.inklingSerialRotatingKVPricing(configData: priced))
        XCTAssertEqual(serial.perToken, 8 * perVisit)
        XCTAssertEqual(serial.fixed, 40 * 1024 * perVisit)
        let bare = Data(PagedKVInkling2Tests.miniConfig.utf8)
        XCTAssertNil(AutotuneModelContextCap.kvCacheBytesPerToken(configData: bare))
        XCTAssertEqual(AutotuneModelContextCap.recurrentStateBytesPerSequence(configData: bare), 0)
        XCTAssertNil(AutotuneModelContextCap.inklingSerialRotatingKVPricing(configData: bare))
        let barePlan = AutotuneModelContextCap.pagedServePlan(
            context: 120_000,
            tierConstant: 1,
            fullContextFit: nil,
            pagedFit: nil,
            verifiedConfigJSONData: bare,
            verifiedConfigSHA256: Self.sha256Hex(bare),
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28
        )
        XCTAssertEqual(barePlan.context, 120_000)
        XCTAssertEqual(barePlan.slots, 1)
    }

    /// #2530: a 32 GB Mac cannot store two full 120k Inkling histories. The
    /// paged reservation still serves two rows, at the longest context where
    /// one row holds that context and the other holds 4,000 tokens.
    /// #2530 item 3.2 / #2542: the operator's 32 GB M5 served Inkling 2 Mini
    /// (15.7 GiB of weights) at the 120k RAM-tier default with one row, so the
    /// CB self-check could only answer single_row. The RAM-tier default now
    /// gives way like a generated context: two rows at a shorter context.
    func testRAMTierDefaultContextGivesWayToTwoInklingRowsOnA32GBMac() throws {
        let config = Data(Self.inklingPagedLayoutJSON.utf8)
        let weights: UInt64 = 16_873_811_514
        let defaults = AppConfig.defaults()
        XCTAssertNil(defaults.maxContextOverride)
        func bound(_ appConfig: AppConfig, raise: Bool) -> (context: Int, slots: Int)? {
            ModelSwitchContext.pagedStartupBound(
                config: appConfig, slots: 1, memoryGB: 32, configJSONData: config,
                catalogMinRAMGB: 28, modelWeightSizeBytes: weights,
                allowInklingRaise: raise, ramTierDefaultContext: 120_000)
        }
        let raised = try XCTUnwrap(bound(defaults, raise: true))
        XCTAssertGreaterThanOrEqual(raised.slots, 2, "the paged budget fits two rows before collapsing to one")
        XCTAssertLessThan(raised.context, 120_000)
        XCTAssertGreaterThanOrEqual(raised.context, AutotuneModelContextCap.minimumServeContext)
        let pair = AutotuneModelContextCap.pagedBoundedServePair(
            context: raised.context, slots: raised.slots,
            verifiedConfigJSONData: config, verifiedConfigSHA256: Self.sha256Hex(config),
            hardwareMemoryGB: 32, catalogMinRAMGB: 28, verifiedArtifactSizeBytes: Int(weights))
        XCTAssertEqual(pair.context, raised.context, "the raised pair fits the paged-KV budget")
        XCTAssertEqual(pair.slots, raised.slots)
        // Without the raise one row still gets a context the cache can hold.
        let single = try XCTUnwrap(bound(defaults, raise: false))
        XCTAssertEqual(single.slots, 1)
        XCTAssertLessThan(single.context, 120_000)
        // An operator value is never lowered.
        var owned = defaults
        owned.maxContextOverride = 120_000
        owned.maxContextSource = .operatorConfig
        XCTAssertNil(bound(owned, raise: true))
        // No RAM-tier default handed in: nothing changes.
        XCTAssertNil(ModelSwitchContext.pagedStartupBound(
            config: defaults, slots: 1, memoryGB: 32, configJSONData: config,
            catalogMinRAMGB: 28, modelWeightSizeBytes: weights, allowInklingRaise: true))
    }

    func testPagedRowCountRaisesA32GBMacAboveOneSerialRow() throws {
        let artifactSizes = try Self.signedCandidateArtifactSizeBytes()
        let inklingBytes = try XCTUnwrap(artifactSizes["thinkingmachines/inkling-2-mini"])
        let hardware = Self.hardware(chip: "Apple M5", memoryGB: 32, bandwidthTier: .c)
        XCTAssertEqual(hardware.recommendedMaxBatch, 1)
        XCTAssertEqual(hardware.recommendedMaxContext, 120_000)
        let config = Data(Self.inklingPagedLayoutJSON.utf8)
        let sha = Self.sha256Hex(config)
        let context = hardware.recommendedMaxContext(
            modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            verifiedConfigJSONData: config,
            verifiedConfigSHA256: sha,
            verifiedArtifactSizeBytes: inklingBytes,
            catalogMinRAMGB: 28,
            draftModel: nil
        )
        XCTAssertLessThan(context, 120_000, "one full 120k continuous-batching row does not fit")
        let fullFitAtTier = try XCTUnwrap(AutotuneModelContextCap.memoryFitBatchDepth(
            configData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            calibrationContextTokens: 120_000,
            verifiedArtifactSizeBytes: inklingBytes
        ))
        XCTAssertEqual(fullFitAtTier, 1)
        let pagedAtTier = try XCTUnwrap(AutotuneModelContextCap.pagedFitBatchDepth(
            configData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            contextTokens: 120_000,
            verifiedArtifactSizeBytes: inklingBytes
        ))
        XCTAssertEqual(pagedAtTier, 1)
        let fullFit = AutotuneModelContextCap.memoryFitBatchDepth(
            configData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            calibrationContextTokens: context,
            verifiedArtifactSizeBytes: inklingBytes
        )
        let paged = AutotuneModelContextCap.pagedFitBatchDepth(
            configData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            contextTokens: context,
            verifiedArtifactSizeBytes: inklingBytes
        )
        let plan = AutotuneModelContextCap.pagedServePlan(
            context: context,
            tierConstant: 1,
            fullContextFit: fullFit,
            pagedFit: paged,
            verifiedConfigJSONData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            verifiedArtifactSizeBytes: inklingBytes
        )
        XCTAssertGreaterThanOrEqual(plan.slots, 2)
        XCTAssertGreaterThanOrEqual(plan.context, AutotuneModelContextCap.minimumServeContext)
        XCTAssertLessThan(plan.context, context)
        let fits = AutotuneModelContextCap.pagedBoundedServePair(
            context: plan.context,
            slots: 2,
            verifiedConfigJSONData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            verifiedArtifactSizeBytes: inklingBytes
        )
        XCTAssertEqual(fits.context, plan.context)
        XCTAssertEqual(fits.slots, 2)
        let oneMore = AutotuneModelContextCap.pagedBoundedServePair(
            context: plan.context + 1,
            slots: 2,
            verifiedConfigJSONData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            verifiedArtifactSizeBytes: inklingBytes
        )
        XCTAssertEqual(oneMore.context, plan.context, "one more token does not fit two rows")
        let withheld = AutotuneModelContextCap.pagedServePlan(
            context: 120_000,
            tierConstant: 1,
            fullContextFit: 1,
            pagedFit: 1,
            withheld: true,
            verifiedConfigJSONData: config,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 28,
            verifiedArtifactSizeBytes: inklingBytes
        )
        XCTAssertEqual(withheld.slots, 1)
        XCTAssertLessThan(withheld.context, 120_000, "one withheld row is still a context the cache can store")
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(tierConstant: 8, pagedFit: 12), 12)
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(tierConstant: 8, pagedFit: 3), 8)
        XCTAssertEqual(
            AutotuneModelContextCap.plannedRowCount(tierConstant: 8, pagedFit: 3, fullContextFit: 8),
            8
        )
        XCTAssertEqual(
            AutotuneModelContextCap.plannedRowCount(tierConstant: 2, pagedFit: 1, fullContextFit: 32),
            32
        )
        XCTAssertEqual(AutotuneModelContextCap.plannedRowCount(tierConstant: 1, pagedFit: nil), 1)
        XCTAssertEqual(
            AutotuneModelContextCap.plannedRowCount(tierConstant: 1, pagedFit: paged, withheld: true),
            1
        )

        let llamaJSON = try XCTUnwrap(Self.signedCandidateConfigGeometry["meta-llama/llama-3.1-8b-instruct"]).json
        let llamaConfig = Data(llamaJSON.utf8)
        let llamaSHA = Self.sha256Hex(llamaConfig)
        let llamaBytes = try XCTUnwrap(artifactSizes["meta-llama/llama-3.1-8b-instruct"])
        let llamaContext = hardware.recommendedMaxContext(
            modelID: "mlx-community/Meta-Llama-3.1-8B-Instruct-4bit",
            verifiedConfigJSONData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            verifiedArtifactSizeBytes: llamaBytes,
            catalogMinRAMGB: 12,
            draftModel: nil
        )
        XCTAssertEqual(llamaContext, 120_000)
        XCTAssertEqual(try XCTUnwrap(AutotuneModelContextCap.memoryFitBatchDepth(
            configData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 12,
            calibrationContextTokens: llamaContext,
            verifiedArtifactSizeBytes: llamaBytes
        )), 1, "four full 120k Llama caches do not fit a 32 GB Mac")
        let llamaPaged = try XCTUnwrap(AutotuneModelContextCap.pagedFitBatchDepth(
            configData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 12,
            contextTokens: llamaContext,
            verifiedArtifactSizeBytes: llamaBytes
        ))
        XCTAssertGreaterThanOrEqual(llamaPaged, 4)
        let llamaSlots = AutotuneModelContextCap.plannedRowCount(
            tierConstant: 1, pagedFit: llamaPaged, policyCeiling: 4
        )
        XCTAssertEqual(llamaSlots, 4, "the signed max_served_slots of 4 caps the paged fit and does not leave the Mac at 1")
        let llamaPagedPair = AutotuneModelContextCap.pagedBoundedServePair(
            context: llamaContext,
            slots: llamaSlots,
            verifiedConfigJSONData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 12,
            verifiedArtifactSizeBytes: llamaBytes
        )
        XCTAssertEqual(llamaPagedPair.context, 120_000)
        XCTAssertEqual(llamaPagedPair.slots, 4)
        let llamaOneRow = AutotuneModelContextCap.pagedBoundedServePair(
            context: llamaContext,
            slots: 1,
            verifiedConfigJSONData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 12,
            verifiedArtifactSizeBytes: llamaBytes
        )
        XCTAssertEqual(llamaOneRow.context, llamaContext)
        XCTAssertEqual(llamaOneRow.slots, 1)
        let llamaFullPair = AutotuneModelContextCap.memoryBoundedServePair(
            context: llamaContext,
            slots: 4,
            verifiedConfigJSONData: llamaConfig,
            verifiedConfigSHA256: llamaSHA,
            hardwareMemoryGB: 32,
            catalogMinRAMGB: 12,
            verifiedArtifactSizeBytes: llamaBytes
        )
        XCTAssertLessThan(llamaFullPair.context, 120_000, "the full-context bound is what the paged reservation no longer does")

        let switched = ModelSwitchContext.pagedSwitchKnobs(
            chip: "Apple M5",
            memoryGB: 32,
            modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            catalogMinRAMGB: 28,
            configJSONData: config,
            configSHA256: sha,
            draftModel: nil,
            modelWeightSizeBytes: UInt64(inklingBytes),
            policyCeiling: nil,
            withheld: false
        )
        XCTAssertGreaterThanOrEqual(switched.slots, 2)
        XCTAssertLessThan(switched.context, 120_000)
        XCTAssertEqual(switched.context, plan.context)
        let draftedSwitch = ModelSwitchContext.pagedSwitchKnobs(
            chip: "Apple M5",
            memoryGB: 32,
            modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            catalogMinRAMGB: 28,
            configJSONData: config,
            configSHA256: sha,
            draftModel: "mlx-community/Qwen3-0.6B-4bit",
            modelWeightSizeBytes: UInt64(inklingBytes)
        )
        XCTAssertEqual(draftedSwitch.slots, 1)
        let emergencyOffSwitch = ModelSwitchContext.pagedSwitchKnobs(
            chip: "Apple M5",
            memoryGB: 32,
            modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            catalogMinRAMGB: 28,
            configJSONData: config,
            configSHA256: sha,
            draftModel: nil,
            modelWeightSizeBytes: UInt64(inklingBytes),
            policyCeiling: nil,
            withheld: false,
            emergencyOff: true
        )
        XCTAssertEqual(emergencyOffSwitch.slots, 1)
    }

    /// The recommend writer raises a tier of 1 and does not raise a draft pin
    /// or a calibration override. Both plain and `--calibrate-concurrency` emit
    /// the same tier-1 paged-plan context so `models adopt-recommendation`
    /// validates them under one rule.
    func testRecommendWriterRaisesTierOnePagedFitAndLeavesDraftAndCalibration() throws {
        var request = try makeRequest(modelKey: "qwen3-8b")
        request.hardware = Self.hardware(chip: "Apple M5", memoryGB: 32, bandwidthTier: .c)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        Self.bindContextConfig(Self.inklingPagedLayoutJSON, to: &benchmark)
        benchmark.modelArtifactSizeBytes = try XCTUnwrap(
            Self.signedCandidateArtifactSizeBytes()["thinkingmachines/inkling-2-mini"]
        )
        func core(draftModel: String?, maxBatchOverride: Int? = nil) -> RecommendationCore {
            AutotuneCommand.recommendationCoreForConfig(
                selected: selected,
                selectedBenchmark: benchmark,
                selectedRow: row,
                catalogVersion: request.candidateCatalog.version,
                catalogHash: request.candidateCatalogSHA256,
                hardware: request.hardware,
                draftModel: draftModel,
                maxBatchOverride: maxBatchOverride
            )
        }
        let raised = core(draftModel: nil)
        XCTAssertGreaterThanOrEqual(raised.knobs.maxBatch, 2)
        XCTAssertLessThan(raised.knobs.maxContext, 120_000)
        let calibrated = core(draftModel: nil, maxBatchOverride: 1)
        XCTAssertEqual(calibrated.knobs.maxBatch, 1)
        XCTAssertEqual(calibrated.knobs.maxContext, raised.knobs.maxContext)
        let calibratedTwo = core(draftModel: nil, maxBatchOverride: 2)
        XCTAssertEqual(calibratedTwo.knobs.maxBatch, 2)
        XCTAssertEqual(calibratedTwo.knobs.maxContext, raised.knobs.maxContext)
        let calibratedOverCap = core(draftModel: nil, maxBatchOverride: 3)
        XCTAssertEqual(calibratedOverCap.knobs.maxBatch, 2)
        XCTAssertEqual(core(draftModel: "mlx-community/Qwen3-0.6B-4bit").knobs.maxBatch, 1)
    }

    func testCompleteLayerTypesWithoutFullAttentionLeaveTheMemoryTermNonBinding() throws {
        // SPEC-023-R018 item 5: a complete layer_types stack counts only its
        // full_attention layers. Zero of them means no per-token KV cache, so
        // the memory-safe term binds nothing (no divide by zero, no fallback
        // to every layer).
        let linearOnly = Data(#"""
        {"num_hidden_layers": 4, "hidden_size": 1024, "num_attention_heads": 8, "num_key_value_heads": 2,
         "max_position_embeddings": 131072,
         "layer_types": ["linear_attention", "linear_attention", "linear_attention", "linear_attention"]}
        """#.utf8)
        let sha = Self.sha256Hex(linearOnly)
        let hardware = Self.hardware(chip: "Apple M2", memoryGB: 16, bandwidthTier: .c)

        XCTAssertEqual(AutotuneModelContextCap.kvCacheBytesPerToken(configData: linearOnly), 0)
        XCTAssertNil(AutotuneModelContextCap.memorySafeContextTokens(configData: linearOnly, hardwareMemoryGB: 16, catalogMinRAMGB: 12))
        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/linear-only-4bit",
                verifiedConfigJSONData: linearOnly,
                verifiedConfigSHA256: sha,
                catalogMinRAMGB: 12,
                draftModel: nil
            ),
            min(ProviderCapacity.defaultContextTokens(forPhysicalMemoryGB: 16), 131_072)
        )
        XCTAssertNil(AutotuneModelContextCap.memoryFitBatchDepth(
            configData: linearOnly,
            verifiedConfigSHA256: sha,
            hardwareMemoryGB: 16,
            catalogMinRAMGB: 12,
            calibrationContextTokens: 32_768
        ))
    }

    func testUnprovableMemoryFitNeverFallsToTheFourKFloorOnAHighMemoryMac() throws {
        let hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        let noGeometry = Data(#"{"max_position_embeddings": 131072}"#.utf8)

        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/no-geometry-4bit",
                verifiedConfigJSONData: noGeometry,
                verifiedConfigSHA256: Self.sha256Hex(noGeometry),
                catalogMinRAMGB: 24,
                draftModel: nil
            ),
            131_072,
            "without a memory proof the model's declared bound and the RAM-tier default decide"
        )
        let geometryWithoutDeclaredMax = Data(Self.contextConfigJSON(maxContext: 0).utf8)
        XCTAssertEqual(
            hardware.recommendedMaxContext(
                modelID: "mlx-community/no-declared-max-4bit",
                verifiedConfigJSONData: geometryWithoutDeclaredMax,
                verifiedConfigSHA256: Self.sha256Hex(geometryWithoutDeclaredMax),
                catalogMinRAMGB: 24,
                draftModel: nil
            ),
            200_000
        )
    }

    func testRecommendApplyServeConfigDerivesMemorySafeContextFromKVGeometry() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M5", memoryGB: 36, bandwidthTier: .c)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        Self.bindContextConfig(Self.contextConfigJSON(
            maxContext: 262_144,
            hiddenSize: 2_048,
            attentionHeads: 16,
            kvHeads: 4,
            layers: 48
        ), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )

        XCTAssertEqual(row.minRAMGB, 28)
        XCTAssertEqual(core.knobs.maxContext, 36_768)
    }

    func testRecommendApplyServeConfigUsesHardwareDerivedMaxBatch() throws {
        var request = try makeRequest()
        request.hardware = Self.hardware(chip: "Apple M4 Max", memoryGB: 64, bandwidthTier: .a)
        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let snapshot = try tempDir()
        Self.bindContextConfig(Self.contextConfigJSON(maxContext: 262_144), to: &benchmark)
        benchmark.modelArtifactPath = snapshot.path

        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: request.hardware,
            draftModel: nil
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(core.knobs.maxBatch, 2)
        XCTAssertEqual(core.knobs.maxContext, 200_000)
        XCTAssertEqual(serveConfig["max_concurrency_override"] as? Int, 2)
        XCTAssertEqual(serveConfig["max_context_override"] as? Int, 200_000)
    }

    /// The generated serve pair for one signed row on one Mac, through the
    /// same path `autotune --recommend --apply` writes.
    private func generatedServePair(
        catalogKey: String,
        row: CandidateCatalog.Row,
        hardware: AutotuneRecommendHardware,
        draftModel: String? = nil,
        artifactSizeBytes: Int? = nil
    ) throws -> (context: Int, slots: Int, configData: Data) {
        var request = try makeRequest()
        request.hardware = hardware
        let selected = try XCTUnwrap(AutotuneRecommendEngine().recommend(request).selectedCandidate)
        var benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let geometry = try XCTUnwrap(Self.signedCandidateConfigGeometry[catalogKey], "no pinned config geometry for \(catalogKey)")
        XCTAssertEqual(geometry.revision, row.modelRevision, "\(catalogKey): geometry fixture is for another revision")
        Self.bindContextConfig(geometry.json, to: &benchmark)
        benchmark.modelArtifactSizeBytes = try XCTUnwrap(
            artifactSizeBytes ?? Self.signedCandidateArtifactSizeBytes()[catalogKey],
            "no pinned artifact size for \(catalogKey)"
        )
        let core = AutotuneCommand.recommendationCoreForConfig(
            selected: selected,
            selectedBenchmark: benchmark,
            selectedRow: row,
            catalogVersion: request.candidateCatalog.version,
            catalogHash: request.candidateCatalogSHA256,
            hardware: hardware,
            draftModel: draftModel
        )
        return (core.knobs.maxContext, core.knobs.maxBatch, try XCTUnwrap(benchmark.modelConfigJSONData))
    }

    /// #1689 audit HIGH: the generated context is sized for one full-context
    /// KV cache and the slot count is the chip/RAM tier constant, so the pair
    /// could jointly exceed memory. For every signed candidate row on 256,
    /// 128 and 64 GB Macs, `slots` full-context KV caches plus the catalog
    /// `min_ram_gb` and the safety margin must fit physical memory, and the
    /// slots must fit the `memoryFitBatchDepth` envelope at that context.
    func testGeneratedContextAndSlotsFitMemoryForEverySignedCandidateRow() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("catalog/autotune/autotune-candidates.json")
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(contentsOf: catalogURL))
        XCTAssertEqual(Set(catalog.rows.keys), Set(Self.signedCandidateConfigGeometry.keys), "every signed row needs a pinned geometry fixture")
        let artifactSizes = try Self.signedCandidateArtifactSizeBytes()
        XCTAssertEqual(Set(catalog.rows.keys), Set(artifactSizes.keys), "every signed row needs a measured primary artifact-size fixture")
        let gib: UInt64 = 1 << 30
        let safetyBytes = UInt64(AutotuneRecommendEngine.safetyMarginGB) * gib
        let machines = [
            Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s),
            Self.hardware(chip: "Apple M3 Ultra", memoryGB: 128, bandwidthTier: .s),
            Self.hardware(chip: "Apple M4 Max", memoryGB: 64, bandwidthTier: .a),
        ]
        var checked = 0
        for hardware in machines {
            for (key, row) in catalog.rows.sorted(by: { $0.key < $1.key }) {
                let artifactSizeBytes = try XCTUnwrap(artifactSizes[key], "missing artifact size for \(key)")
                let occupiedBytes = UInt64(artifactSizeBytes) + safetyBytes
                let physicalBytes = UInt64(hardware.memoryGB) * gib
                guard occupiedBytes < physicalBytes else { continue }
                let pair = try generatedServePair(
                    catalogKey: key,
                    row: row,
                    hardware: hardware,
                    artifactSizeBytes: artifactSizeBytes
                )
                let label = "\(key) on \(hardware.memoryGB) GB: context \(pair.context) x \(pair.slots) slots"
                let bytesPerToken = try XCTUnwrap(AutotuneModelContextCap.kvCacheBytesPerToken(configData: pair.configData), label)
                let fixedBytes = AutotuneModelContextCap.recurrentStateBytesPerSequence(configData: pair.configData)
                let kvBytes = (UInt64(bytesPerToken) * UInt64(pair.context) + UInt64(fixedBytes)) * UInt64(pair.slots)
                XCTAssertLessThanOrEqual(kvBytes + occupiedBytes, physicalBytes, label)
                XCTAssertGreaterThanOrEqual(pair.slots, 1, label)
                XCTAssertLessThanOrEqual(pair.slots, hardware.recommendedMaxBatch, label)
                if pair.slots > 1 {
                    let fit = try XCTUnwrap(AutotuneModelContextCap.memoryFitBatchDepth(
                        configData: pair.configData,
                        verifiedConfigSHA256: Self.sha256Hex(pair.configData),
                        hardwareMemoryGB: hardware.memoryGB,
                        catalogMinRAMGB: row.minRAMGB,
                        calibrationContextTokens: pair.context,
                        verifiedArtifactSizeBytes: artifactSizeBytes
                    ), label)
                    XCTAssertLessThanOrEqual(pair.slots, fit, label)
                }
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 2 * catalog.rows.count)
    }

    /// SPEC-039 FR-PKV13 `glm5_next` sizing input: the signed GLM-5.3-Flash
    /// config has no per-head K/V. Each of its 11 sparse layers and its next-N
    /// layer cache 512 × 2 + 128 × 2 / 4 = 1,088 bytes per token, and each of
    /// its 34 KDA layers holds 4,341,760 bytes of fixed state, so one 64k row
    /// is 1,003,257,856 bytes. Counting it as zero per-token bytes would
    /// leave the slots unbounded by memory.
    func testGLM53FlashKVSizingMatchesSPEC039GLM5NextSizingInput() throws {
        let geometry = try XCTUnwrap(Self.signedCandidateConfigGeometry["zai-org/glm-5.3-flash"])
        let config = Data(geometry.json.utf8)
        let bytesPerToken = try XCTUnwrap(AutotuneModelContextCap.kvCacheBytesPerToken(configData: config))
        XCTAssertEqual(bytesPerToken, 12 * 1_088)
        let fixedBytes = AutotuneModelContextCap.recurrentStateBytesPerSequence(configData: config)
        XCTAssertEqual(fixedBytes, 34 * 4_341_760)
        XCTAssertEqual(bytesPerToken * 65_536 + fixedBytes, 1_003_257_856)
    }

    /// The auditor's case: signed GLM-4.5-Air on a 256 GB Ultra kept its
    /// declared 131,072-token context beside the 8-slot tier constant. The
    /// context stays; the slots come down to the verified artifact byte cap.
    func testGLM45AirOn256GBUltraKeepsItsContextAndLowersSlotsToFitMemory() throws {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let row = try XCTUnwrap(catalog.rows["z-ai/glm-4.5-air"])
        let hardware = Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s)
        XCTAssertEqual(hardware.recommendedMaxBatch, 8)

        let pair = try generatedServePair(catalogKey: "z-ai/glm-4.5-air", row: row, hardware: hardware)

        XCTAssertEqual(pair.context, 131_072, "R018 context is unchanged")
        XCTAssertLessThan(pair.slots, 8)
        XCTAssertEqual(pair.slots, 6)

        let qwen = try XCTUnwrap(catalog.rows["qwen/qwen3.6-27b"])
        let qwenPair = try generatedServePair(catalogKey: "qwen/qwen3.6-27b", row: qwen, hardware: hardware)
        XCTAssertEqual(qwenPair.context, 200_000, "the Qwen3.6-27B 256 GB context is unchanged")
        XCTAssertEqual(qwenPair.slots, 8, "sixteen full-attention layers leave room for all eight slots")

        let drafted = try generatedServePair(
            catalogKey: "z-ai/glm-4.5-air",
            row: row,
            hardware: hardware,
            draftModel: "mlx-community/Qwen3-0.6B-4bit"
        )
        XCTAssertEqual(drafted.slots, 1, "a draft model still pins one slot")
        XCTAssertEqual(drafted.context, 120_000)
    }

    func testAllRowsFailingEligibilityEmitsNoEligibleWarning() throws {
        var request = try makeRequest()
        request.benchmarks = [:]

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(result.humanTranscript().contains("Recommendation: donor mode only"))
        XCTAssertTrue(result.humanTranscript().contains("Best compatible option: none"))
    }

    func testDonorModeDoesNotTurnListedRowsIntoPaidDefaults() throws {
        var request = try makeRequest(modelKey: "qwen3-32b")
        request.donorMode = true
        request.hardware.bandwidthTier = .a
        request.candidateCatalog.rows["qwen3-32b"]?.runtimeStatus = "listed"

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(AutotuneRecommendEngine.donorModeAdmitted(
            modelKey: "qwen3-32b",
            candidate: request.candidateCatalog.rows["qwen3-32b"],
            request: request
        ))
    }

    func testNormalRecommendationTranscriptNamesListedDonorCompatibleFallback() throws {
        var request = try makeRequest(modelKey: "qwen3-32b")
        request.donorMode = false
        request.hardware.bandwidthTier = .a
        request.demandRank.rows["qwen3-32b"]?.recommendable = false
        request.candidateCatalog.rows["qwen3-32b"]?.runtimeStatus = "listed"

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertEqual(result.donorFallbackModel, "qwen3-32b")
        XCTAssertTrue(result.humanTranscript().contains("Best compatible option: qwen3-32b"))
    }

    func testDonorFallbackOutsideTopFiveIsStillCarriedForApplyLookup() throws {
        var request = try makeRequest()
        request.donorMode = true
        let candidateTemplate = try XCTUnwrap(request.candidateCatalog.rows.values.first)
        let demandTemplate = try XCTUnwrap(request.demandRank.rows.values.first)
        let rateTemplate = try XCTUnwrap(request.rateCard.rows.values.first)
        request.candidateCatalog.rows = [:]
        request.demandRank.rows = [:]
        request.rateCard.rows = [:]
        request.benchmarks = [:]

        for index in 0..<6 {
            let key = "blocked-high-raw-\(index)"
            var candidate = candidateTemplate
            candidate.runtimeStatus = "blocked"
            request.candidateCatalog.rows[key] = candidate
            var demand = demandTemplate
            demand.demandWeight = 10
            demand.rank = index + 1
            demand.recommendable = true
            request.demandRank.rows[key] = demand
            request.rateCard.rows[key] = RateCardProjection.Row(
                promptRatePerMtok: rateTemplate.promptRatePerMtok,
                completionRatePerMtok: 9_000_000,
                providerShareBPS: rateTemplate.providerShareBPS,
                globalMultiplierPPM: rateTemplate.globalMultiplierPPM
            )
            request.benchmarks[key] = CandidateBenchmark(
                modelKey: key,
                sustainedTPS: 1_000,
                ttftMS: 1,
                swapDetected: false,
                thermalThrottleDetected: false,
                artifactSHA256: candidate.modelSHA256!,
                modelArtifactPath: "/tmp/\(key)",
                benchmarkID: "bench-\(key)",
                generatedAt: request.generatedAt,
                candidateCatalogSHA256: request.candidateCatalogSHA256,
                binaryVersion: request.hardware.binaryVersion,
                modelID: candidate.modelID,
                hardwareIdentityHash: request.hardware.hardwareIdentityHash
            )
        }

        let donorKey = "listed-donor-fallback"
        var donorCandidate = candidateTemplate
        donorCandidate.runtimeStatus = "listed"
        request.candidateCatalog.rows[donorKey] = donorCandidate
        var donorDemand = demandTemplate
        donorDemand.demandWeight = 0.1
        donorDemand.rank = 99
        donorDemand.recommendable = false
        request.demandRank.rows[donorKey] = donorDemand
        request.rateCard.rows[donorKey] = rateTemplate
        request.benchmarks[donorKey] = CandidateBenchmark(
            modelKey: donorKey,
            sustainedTPS: 100,
            ttftMS: 1,
            swapDetected: false,
            thermalThrottleDetected: false,
            artifactSHA256: donorCandidate.modelSHA256!,
            modelArtifactPath: "/tmp/\(donorKey)",
            benchmarkID: "bench-\(donorKey)",
            generatedAt: request.generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion,
            modelID: donorCandidate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertEqual(result.candidates.count, 6)
        XCTAssertTrue(result.candidates.contains { $0.catalogKey == donorKey })
        XCTAssertEqual(result.donorFallbackModel, donorKey)
        XCTAssertEqual(result.donorFallbackCandidate?.catalogKey, donorKey)
        XCTAssertFalse(result.jsonString().contains("donorFallbackCandidate"))
        XCTAssertFalse(result.jsonString().contains("donor_fallback_candidate"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let fallback = try XCTUnwrap(root["donor_fallback_explanation"] as? [String: Any])
        XCTAssertEqual(fallback["warning_state"] as? String, "blocked")
        XCTAssertEqual(fallback["lost_reason"] as? String, "demand_not_recommendable")
        let earning = try XCTUnwrap(fallback["earning_potential"] as? [String: Any])
        XCTAssertEqual(earning["kind"] as? String, "relative_ranking_score")
    }

    func testDonorModeRejectsBlockedRows() throws {
        var request = try makeRequest(modelKey: "google-gemma-4-26b-a4b-it")
        request.donorMode = true
        request.candidateCatalog.rows["google-gemma-4-26b-a4b-it"]?.modelRevision = String(repeating: "6", count: 40)
        request.candidateCatalog.rows["google-gemma-4-26b-a4b-it"]?.modelSHA256 = String(repeating: "f", count: 64)

        XCTAssertFalse(AutotuneRecommendEngine.donorModeAdmitted(
            modelKey: "google-gemma-4-26b-a4b-it",
            candidate: request.candidateCatalog.rows["google-gemma-4-26b-a4b-it"],
            request: request
        ))
    }

    func testDonorTranscriptDoesNotNameBlockedRowsAsCompatible() throws {
        var request = try makeRequest(modelKey: "google-gemma-4-26b-a4b-it")
        request.donorMode = true
        request.candidateCatalog.rows["google-gemma-4-26b-a4b-it"]?.modelRevision = String(repeating: "6", count: 40)
        request.candidateCatalog.rows["google-gemma-4-26b-a4b-it"]?.modelSHA256 = String(repeating: "f", count: 64)

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.humanTranscript().contains("Best compatible option: none"))
        XCTAssertFalse(result.humanTranscript().contains("Best compatible option: google-gemma-4-26b-a4b-it"))
    }

    func testCachedBenchmarkAdmissionRejectsEveryMismatch() throws {
        let request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let baseline = try XCTUnwrap(request.benchmarks[modelKey])
        XCTAssertTrue(AutotuneRecommendEngine.cachedBenchmarkAdmitted(baseline, request: request, modelKey: modelKey))

        var catalogMismatch = baseline
        catalogMismatch.candidateCatalogSHA256 = "mismatch"
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(catalogMismatch, request: request, modelKey: modelKey))

        var binaryVersionOnlyChange = baseline
        binaryVersionOnlyChange.binaryVersion = "other"
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(binaryVersionOnlyChange, request: request, modelKey: modelKey))

        var modelMismatch = baseline
        modelMismatch.modelID = "other/model"
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(modelMismatch, request: request, modelKey: modelKey))

        var artifactMismatch = baseline
        artifactMismatch.artifactSHA256 = String(repeating: "0", count: 64)
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(artifactMismatch, request: request, modelKey: modelKey))

        var hardwareMismatch = baseline
        hardwareMismatch.hardwareIdentityHash = "other"
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(hardwareMismatch, request: request, modelKey: modelKey))

        var stale = baseline
        stale.generatedAt = request.generatedAt.addingTimeInterval(-(AutotuneRecommendEngine.maxBenchmarkAge + 1))
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(stale, request: request, modelKey: modelKey))
    }

    func testCachedBenchmarkRejectsCLIVersionOnlyBump() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        XCTAssertEqual(benchmark.binaryVersion, request.hardware.binaryVersion)

        request.hardware = AutotuneRecommendHardware(
            machine: request.hardware.machine,
            chip: request.hardware.chip,
            memoryGB: request.hardware.memoryGB,
            bandwidthTier: request.hardware.bandwidthTier,
            osVersion: request.hardware.osVersion,
            binaryVersion: "1.8.57",
            diversificationID: request.hardware.diversificationID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        XCTAssertNotEqual(benchmark.binaryVersion, request.hardware.binaryVersion)
        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey))

        let result = AutotuneRecommendEngine().recommend(request)
        XCTAssertNil(result.recommendedModel)
    }

    func test8GBLlama32FeasibleFallbackRejectsCLIVersionOnlyBump() throws {
        let modelKey = "meta-llama/llama-3.2-3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware = AutotuneRecommendHardware(
            machine: request.hardware.machine,
            chip: "Apple M1",
            memoryGB: 8,
            bandwidthTier: request.hardware.bandwidthTier,
            osVersion: request.hardware.osVersion,
            binaryVersion: request.hardware.binaryVersion,
            diversificationID: request.hardware.diversificationID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )
        // Keep swap false: #742 makes swap a paid hard veto; this test isolates
        // binary-version binding of cached evidence admission.
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.swapDetected = false
        request.benchmarks[modelKey] = benchmark

        request.hardware = AutotuneRecommendHardware(
            machine: request.hardware.machine,
            chip: request.hardware.chip,
            memoryGB: request.hardware.memoryGB,
            bandwidthTier: request.hardware.bandwidthTier,
            osVersion: request.hardware.osVersion,
            binaryVersion: "1.8.57",
            diversificationID: request.hardware.diversificationID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertFalse(result.warnings.contains(.swapObservedUnderLoad))
    }

    func testRowIdentityPreservesEvidenceAcrossUnrelatedCatalogChange() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.candidateRowIdentity = try XCTUnwrap(request.candidateCatalog.rowIdentity(for: modelKey))
        benchmark.candidateCatalogSHA256 = "previous-release-digest"
        request.benchmarks[modelKey] = benchmark
        request.candidateCatalog.rows["qwen3-8b"]?.notes = "unrelated release note"

        XCTAssertTrue(AutotuneRecommendEngine.cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey))
    }

    func testRowIdentityRejectsChangedSelectedCatalogRow() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.candidateRowIdentity = try XCTUnwrap(request.candidateCatalog.rowIdentity(for: modelKey))
        request.candidateCatalog.rows[modelKey]?.benchGate.minSustainedTPS += 1

        XCTAssertFalse(AutotuneRecommendEngine.cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey))
    }

    func testRowIdentityBindsCanonicalDraftAndWorkloadPolicy() throws {
        let raw = Self.policyIdentityCatalogJSON()
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(raw.utf8))
        let identity = try XCTUnwrap(catalog.rowIdentity(for: "fixture"))

        XCTAssertEqual(identity, "e6591bdf9f126f3b3013daf325e1cfbd33a8d5c08f35f785569b5ed1a46b1acf")

        let changedDraft = try AutotuneStaticInputs.decodeCandidateCatalog(Data(
            raw.replacingOccurrences(
                of: String(repeating: "0", count: 64),
                with: String(repeating: "1", count: 64)
            ).utf8
        ))
        let changedWorkload = try AutotuneStaticInputs.decodeCandidateCatalog(Data(
            raw.replacingOccurrences(of: "shared-schema-corpus", with: "changed-source").utf8
        ))
        let equivalentPolicy = try AutotuneStaticInputs.decodeCandidateCatalog(Data(
            raw.replacingOccurrences(
                of: "\"source\":\"shared-schema-corpus\"",
                with: "\"source\":\"shared-schema-corpus\",\"candidate_source\":null,\"ignored_nested\":true"
            ).utf8
        ))

        XCTAssertNotEqual(changedDraft.rowIdentity(for: "fixture"), identity)
        XCTAssertNotEqual(changedWorkload.rowIdentity(for: "fixture"), identity)
        XCTAssertEqual(equivalentPolicy.rowIdentity(for: "fixture"), identity)
    }

    func testRateCardUsesDefaultWhenSpecificRecommendationRowIsMissing() throws {
        let rateCard = RateCardProjection(
            version: "test",
            policyVersion: "autotune-policy-v1",
            generatedAt: Self.date("2026-07-01T00:00:00Z"),
            usdPerMillionCredits: 1.0,
            rows: ["default": RateCardProjection.Row(promptRatePerMtok: 1, completionRatePerMtok: 1, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000)]
        )

        XCTAssertEqual(rateCard.rowForRecommendation(modelKey: "qwen3-coder-30b-a3b-instruct")?.key, "default")
        XCTAssertEqual(rateCard.rowForRecommendation(modelKey: "meta-llama/llama-3.1-8b-instruct")?.key, "default")
        XCTAssertEqual(rateCard.rowForRecommendation(modelKey: "default")?.key, "default")
    }

    func testRateCardReturnsNilWhenNoDefaultAndNoMatch() throws {
        let rateCard = RateCardProjection(
            version: "test",
            policyVersion: "autotune-policy-v1",
            generatedAt: Self.date("2026-07-01T00:00:00Z"),
            usdPerMillionCredits: 1.0,
            rows: ["qwen3-32b": RateCardProjection.Row(promptRatePerMtok: 1, completionRatePerMtok: 1, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000)]
        )

        XCTAssertNil(rateCard.rowForRecommendation(modelKey: "unknown-model"))
    }

    func testRateCardPrefersSpecificRowOverDefault() throws {
        // v1.7.6 Track A1: exact/normalized specific row wins over "default".
        let rateCard = RateCardProjection(
            version: "test",
            policyVersion: "autotune-policy-v1",
            generatedAt: Self.date("2026-07-01T00:00:00Z"),
            usdPerMillionCredits: 1.0,
            rows: [
                "default": RateCardProjection.Row(promptRatePerMtok: 9, completionRatePerMtok: 9, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000),
                "qwen3-32b": RateCardProjection.Row(promptRatePerMtok: 1, completionRatePerMtok: 1, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000),
            ]
        )

        let match = rateCard.rowForRecommendation(modelKey: "qwen3-32b")
        XCTAssertEqual(match?.key, "qwen3-32b")
        XCTAssertEqual(match?.row.promptRatePerMtok, 1)
    }

    func testNormalizedRateCardLookupRecordsNormalizedKey() throws {
        let rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))

        let row = rateCard.rowForRecommendation(modelKey: "mlx-community/gpt-oss-20b-MXFP4-Q8")

        XCTAssertEqual(row?.key, "openai/gpt-oss-20b")
    }

    func testNemotronRateCardLookupUsesNormalizedCoordinatorKey() throws {
        let rateCard = RateCardProjection(
            version: "test",
            policyVersion: "autotune-policy-v1",
            generatedAt: Self.date("2026-07-06T00:00:00Z"),
            usdPerMillionCredits: 1.0,
            rows: [
                "default": RateCardProjection.Row(promptRatePerMtok: 500_000, promptCacheHitRatePerMtok: 125_000, completionRatePerMtok: 1_000_000, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000),
                "nemotron-3-nano-30b-a3b": RateCardProjection.Row(promptRatePerMtok: 117_500, promptCacheHitRatePerMtok: 29_375, completionRatePerMtok: 235_000, providerShareBPS: 9_000, globalMultiplierPPM: 1_000_000),
            ]
        )

        for modelKey in [
            "nvidia/nemotron-3-nano-30b-a3b",
            "mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit",
        ] {
            let row = rateCard.rowForRecommendation(modelKey: modelKey)
            XCTAssertEqual(row?.key, "nemotron-3-nano-30b-a3b")
            XCTAssertEqual(row?.row.promptRatePerMtok, 117_500)
            XCTAssertEqual(row?.row.completionRatePerMtok, 235_000)
        }
    }

    func testGLMRateCardLookupUsesCatalogKey() throws {
        let rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))

        for modelKey in [
            "z-ai/glm-4.5-air",
            "glm-4.5-air",
            "mlx-community/GLM-4.5-Air-4bit",
        ] {
            let row = rateCard.rowForRecommendation(modelKey: modelKey)
            XCTAssertEqual(row?.key, "z-ai/glm-4.5-air", modelKey)
            XCTAssertEqual(row?.row.promptRatePerMtok, 112_000)
            XCTAssertEqual(row?.row.completionRatePerMtok, 688_000)
        }
    }

    func testNemotronRecommendationKeepsPublicServedModelWithNormalizedRateCard() throws {
        let modelKey = "nvidia/nemotron-3-nano-30b-a3b"
        var request = try makeRequest(modelKey: modelKey)
        request.rateCard.rows = [
            "nemotron-3-nano-30b-a3b": RateCardProjection.Row(
                promptRatePerMtok: 117_500,
                completionRatePerMtok: 235_000,
                providerShareBPS: 9_000,
                globalMultiplierPPM: 1_000_000
            ),
        ]

        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let benchmark = try XCTUnwrap(request.benchmarks[selected.catalogKey])
        let row = try XCTUnwrap(request.candidateCatalog.rows[selected.catalogKey])
        let core = RecommendationCore(
            model: selected.model,
            targetContext: 4000,
            knobs: WinningKnobs(kvBits: nil, maxBatch: 1, maxContext: 4000),
            tpsMedian: selected.tokensPerSecond,
            ttftP95MS: 0,
            replicates: 0,
            modelArtifactPath: benchmark.modelArtifactPath,
            modelArtifactSHA256: benchmark.artifactSHA256,
            modelCatalogKey: selected.catalogKey,
            modelCatalogModelID: row.modelID,
            modelCatalogRevision: row.modelRevision,
            modelCatalogSHA256: row.modelSHA256,
            modelCatalogVersion: request.candidateCatalog.version,
            modelCatalogHash: request.candidateCatalogSHA256
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString(serveConfig: core).utf8)) as? [String: Any])
        let serveConfig = try XCTUnwrap(root["serve_config"] as? [String: Any])

        XCTAssertEqual(result.recommendedModel, modelKey)
        XCTAssertEqual(selected.model, modelKey)
        XCTAssertEqual(selected.catalogKey, modelKey)
        XCTAssertEqual(serveConfig["model"] as? String, modelKey)
        XCTAssertEqual(serveConfig["model_catalog_key"] as? String, modelKey)
        XCTAssertEqual(request.rateCard.rowForRecommendation(modelKey: modelKey)?.key, "nemotron-3-nano-30b-a3b")
    }

    func testNormalizedRecommendationKeepsCatalogKeyForBenchmarkLookup() throws {
        let alias = "mlx-community/gpt-oss-20b-MXFP4-Q8"
        let normalized = "openai/gpt-oss-20b"
        var request = try makeRequest(modelKey: normalized)
        request.candidateCatalog.rows[alias] = request.candidateCatalog.rows.removeValue(forKey: normalized)
        request.demandRank.rows[alias] = request.demandRank.rows.removeValue(forKey: normalized)
        var benchmark = try XCTUnwrap(request.benchmarks.removeValue(forKey: normalized))
        benchmark.modelKey = alias
        benchmark.benchmarkID = "bench-alias"
        request.benchmarks[alias] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, normalized)
        XCTAssertEqual(result.candidates.first?.model, normalized)
        XCTAssertEqual(result.candidates.first?.catalogKey, alias)
        XCTAssertEqual(result.benchmarkID, "bench-alias")
        XCTAssertFalse(result.jsonString().contains("catalogKey"))
        XCTAssertFalse(result.jsonString().contains("catalog_key"))
    }

    func testRecommendedModelIsAlwaysTopRankedEligibleRow() throws {
        var request = try makeRequest()
        let candidateTemplate = try XCTUnwrap(request.candidateCatalog.rows.values.first)
        let demandTemplate = try XCTUnwrap(request.demandRank.rows.values.first)
        let rateTemplate = try XCTUnwrap(request.rateCard.rows.values.first)
        request.candidateCatalog.rows = [:]
        request.demandRank.rows = [:]
        request.rateCard.rows = [:]
        request.benchmarks = [:]

        for index in 0..<6 {
            let key = "candidate-\(index)"
            var candidate = candidateTemplate
            candidate.modelID = "test/\(key)"
            candidate.modelRevision = String(repeating: "\(index)", count: 40)
            candidate.modelSHA256 = String(repeating: "a", count: 64)
            candidate.runtimeStatus = "recommendable"
            request.candidateCatalog.rows[key] = candidate
            request.demandRank.rows[key] = demandTemplate
            request.rateCard.rows[key] = rateTemplate
            request.benchmarks[key] = CandidateBenchmark(
                modelKey: key,
                sustainedTPS: 100,
                ttftMS: 1,
                swapDetected: false,
                thermalThrottleDetected: false,
                artifactSHA256: candidate.modelSHA256!,
                modelArtifactPath: "/tmp/\(key)",
                benchmarkID: "bench-\(key)",
                generatedAt: request.generatedAt,
                candidateCatalogSHA256: request.candidateCatalogSHA256,
                binaryVersion: request.hardware.binaryVersion,
                modelID: candidate.modelID,
                hardwareIdentityHash: request.hardware.hardwareIdentityHash
            )
        }

        let result = AutotuneRecommendEngine().recommend(request)
        let recommended = try XCTUnwrap(result.recommendedModel)
        let selected = try XCTUnwrap(result.selectedCandidate)
        XCTAssertEqual(selected.model, recommended)
        XCTAssertEqual(selected.rank, 1)
        XCTAssertTrue(result.candidates.contains { $0.model == recommended })
        XCTAssertEqual(result.candidates.first?.model, recommended)
        XCTAssertFalse(result.jsonString().contains("selectedCandidate"))
        XCTAssertFalse(result.jsonString().contains("selected_candidate"))
    }

    func testExpectedEarningsScoreIncludesThroughputAndDemand() throws {
        var request = try makeRequest()
        let candidateTemplate = try XCTUnwrap(request.candidateCatalog.rows.values.first)
        let demandTemplate = try XCTUnwrap(request.demandRank.rows.values.first)
        request.candidateCatalog.rows = [:]
        request.demandRank.rows = [:]
        request.rateCard.rows = [:]
        request.benchmarks = [:]

        let highPayoutKey = "high-payout-low-throughput"
        var highPayoutCandidate = candidateTemplate
        highPayoutCandidate.modelID = "test/high-payout"
        highPayoutCandidate.modelRevision = String(repeating: "1", count: 40)
        highPayoutCandidate.modelSHA256 = String(repeating: "b", count: 64)
        request.candidateCatalog.rows[highPayoutKey] = highPayoutCandidate
        request.demandRank.rows[highPayoutKey] = demandTemplate
        request.rateCard.rows[highPayoutKey] = RateCardProjection.Row(
            promptRatePerMtok: 450_000,
            completionRatePerMtok: 900_000,
            providerShareBPS: 9_000,
            globalMultiplierPPM: 1_000_000
        )
        request.benchmarks[highPayoutKey] = CandidateBenchmark(
            modelKey: highPayoutKey,
            sustainedTPS: 1,
            ttftMS: 1,
            swapDetected: false,
            thermalThrottleDetected: false,
            artifactSHA256: highPayoutCandidate.modelSHA256!,
            modelArtifactPath: "/tmp/high-payout",
            benchmarkID: "bench-high-payout",
            generatedAt: request.generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion,
            modelID: highPayoutCandidate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        let highThroughputKey = "low-payout-high-throughput"
        var highThroughputCandidate = candidateTemplate
        highThroughputCandidate.modelID = "test/high-throughput"
        highThroughputCandidate.modelRevision = String(repeating: "2", count: 40)
        highThroughputCandidate.modelSHA256 = String(repeating: "c", count: 64)
        request.candidateCatalog.rows[highThroughputKey] = highThroughputCandidate
        var highDemand = demandTemplate
        highDemand.demandWeight = 1
        request.demandRank.rows[highThroughputKey] = highDemand
        request.rateCard.rows[highThroughputKey] = RateCardProjection.Row(
            promptRatePerMtok: 13_500,
            completionRatePerMtok: 27_000,
            providerShareBPS: 9_000,
            globalMultiplierPPM: 1_000_000
        )
        request.benchmarks[highThroughputKey] = CandidateBenchmark(
            modelKey: highThroughputKey,
            sustainedTPS: 1_000,
            ttftMS: 1,
            swapDetected: false,
            thermalThrottleDetected: false,
            artifactSHA256: highThroughputCandidate.modelSHA256!,
            modelArtifactPath: "/tmp/high-throughput",
            benchmarkID: "bench-high-throughput",
            generatedAt: request.generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion,
            modelID: highThroughputCandidate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, highThroughputKey)
        XCTAssertGreaterThan(
            try XCTUnwrap(result.allCandidates.first { $0.model == highThroughputKey }?.rawScore),
            try XCTUnwrap(result.allCandidates.first { $0.model == highPayoutKey }?.rawScore)
        )
    }

    // MARK: - SPEC-023-R023 v0.20.2 full-economics payout ranking (#1734)

    /// Installs a fully-eligible candidate (catalog row, demand row, rate-card
    /// row, and passing benchmark) into `request`, cloned from `template`.
    /// Used by the full-economics payout ranking tests below.
    private func installFullEconomicsCandidate(
        into request: inout AutotuneRecommendRequest,
        key: String,
        template: CandidateCatalog.Row,
        demand: DemandRank.Row,
        revisionChar: Character,
        shaChar: Character,
        promptRatePerMtok: Int64,
        promptCacheHitRatePerMtok: Int64? = nil,
        completionRatePerMtok: Int64,
        providerShareBPS: Int64 = 9_000,
        globalMultiplierPPM: Int64,
        sustainedTPS: Double
    ) {
        var candidate = template
        candidate.modelID = "test/\(key)"
        candidate.modelRevision = String(repeating: revisionChar, count: 40)
        candidate.modelSHA256 = String(repeating: shaChar, count: 64)
        request.candidateCatalog.rows[key] = candidate
        request.demandRank.rows[key] = demand
        request.rateCard.rows[key] = RateCardProjection.Row(
            promptRatePerMtok: promptRatePerMtok,
            promptCacheHitRatePerMtok: promptCacheHitRatePerMtok,
            completionRatePerMtok: completionRatePerMtok,
            providerShareBPS: providerShareBPS,
            globalMultiplierPPM: globalMultiplierPPM
        )
        request.benchmarks[key] = CandidateBenchmark(
            modelKey: key,
            sustainedTPS: sustainedTPS,
            ttftMS: 1,
            swapDetected: false,
            thermalThrottleDetected: false,
            artifactSHA256: candidate.modelSHA256!,
            modelArtifactPath: "/tmp/\(key)",
            benchmarkID: "bench-\(key)",
            generatedAt: request.generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion,
            modelID: candidate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )
    }

    private func emptyEconomicsRequest() throws
        -> (request: AutotuneRecommendRequest, template: CandidateCatalog.Row, demand: DemandRank.Row) {
        var request = try makeRequest()
        let template = try XCTUnwrap(request.candidateCatalog.rows.values.first)
        let demand = try XCTUnwrap(request.demandRank.rows.values.first)
        request.candidateCatalog.rows = [:]
        request.demandRank.rows = [:]
        request.rateCard.rows = [:]
        request.benchmarks = [:]
        return (request, template, demand)
    }

    /// A row with a HIGHER prompt rate but EQUAL completion rate (and equal
    /// tps/demand/global-multiplier) must now score strictly higher, proving
    /// prompt economics entered the ranking. Under the pre-0.20.0
    /// completion-only rule the two rows tied.
    func testHigherPromptRateScoresStrictlyHigherAtEqualCompletionRate() throws {
        var (request, template, demand) = try emptyEconomicsRequest()

        installFullEconomicsCandidate(
            into: &request,
            key: "high-prompt",
            template: template,
            demand: demand,
            revisionChar: "1",
            shaChar: "b",
            promptRatePerMtok: 400_000,
            completionRatePerMtok: 900_000,
            globalMultiplierPPM: 1_000_000,
            sustainedTPS: 100
        )
        installFullEconomicsCandidate(
            into: &request,
            key: "low-prompt",
            template: template,
            demand: demand,
            revisionChar: "2",
            shaChar: "c",
            promptRatePerMtok: 100_000,
            completionRatePerMtok: 900_000,
            globalMultiplierPPM: 1_000_000,
            sustainedTPS: 100
        )

        let result = AutotuneRecommendEngine().recommend(request)
        let highPromptScore = try XCTUnwrap(result.allCandidates.first { $0.model == "high-prompt" }?.rawScore)
        let lowPromptScore = try XCTUnwrap(result.allCandidates.first { $0.model == "low-prompt" }?.rawScore)
        XCTAssertGreaterThan(highPromptScore, lowPromptScore)
        XCTAssertEqual(result.recommendedModel, "high-prompt")
    }

    /// `global_multiplier_ppm` is a release-GLOBAL value (identical across every
    /// row of one card), so scaling it means scaling the WHOLE card by one
    /// factor. Doing so must scale every payout score by exactly that factor
    /// and leave the eligible order unchanged. Before 0.20.0 the multiplier was
    /// never applied to the payout term, so scaling the card left scores flat.
    func testGlobalMultiplierScalesWholeCardPayoutScores() throws {
        // Build the same two-row card at two whole-card multipliers and compare.
        func scores(multiplierPPM: Int64) throws -> (a: Double, b: Double, recommended: String?) {
            var (request, template, demand) = try emptyEconomicsRequest()
            installFullEconomicsCandidate(
                into: &request, key: "row-a", template: template, demand: demand,
                revisionChar: "1", shaChar: "b",
                promptRatePerMtok: 300_000, completionRatePerMtok: 600_000,
                globalMultiplierPPM: multiplierPPM, sustainedTPS: 100
            )
            installFullEconomicsCandidate(
                into: &request, key: "row-b", template: template, demand: demand,
                revisionChar: "2", shaChar: "c",
                promptRatePerMtok: 100_000, completionRatePerMtok: 300_000,
                globalMultiplierPPM: multiplierPPM, sustainedTPS: 100
            )
            let result = AutotuneRecommendEngine().recommend(request)
            let a = try XCTUnwrap(result.allCandidates.first { $0.model == "row-a" }?.orderingScore)
            let b = try XCTUnwrap(result.allCandidates.first { $0.model == "row-b" }?.orderingScore)
            return (a, b, result.recommendedModel)
        }

        let base = try scores(multiplierPPM: 1_000_000)   // 1.0x whole card
        let scaled = try scores(multiplierPPM: 3_000_000) // 3.0x whole card

        // Every payout score scales by the whole-card factor (3x)...
        XCTAssertEqual(scaled.a, base.a * 3, accuracy: base.a * 1e-9)
        XCTAssertEqual(scaled.b, base.b * 3, accuracy: base.b * 1e-9)
        // ...and the order is unchanged (row-a outranks row-b at both scales).
        XCTAssertGreaterThan(base.a, base.b)
        XCTAssertGreaterThan(scaled.a, scaled.b)
        XCTAssertEqual(base.recommended, "row-a")
        XCTAssertEqual(scaled.recommended, "row-a")

        // Arithmetic-only cross-check (not a production feed shape): the payout
        // term is (completion + R × prompt) × global_multiplier × provider_share
        // with C = 0.0, then × tps × demandScore × shortage. Assert row-a's base
        // ordering score matches that closed form.
        let R = AutotuneRecommendEngine.payoutPromptCompletionRatio
        let share = 9_000.0 / 10_000.0
        let payoutA = (600_000.0 + R * 300_000.0) * 1.0 * share
        let demandScore = max(base.a / (payoutA * 100.0), 0) // recovered demand×shortage factor
        XCTAssertEqual(base.a, payoutA * 100.0 * demandScore, accuracy: base.a * 1e-9)
    }

    /// When two rows have GENUINELY EQUAL unrounded ordering scores, ranking
    /// must still break the tie by tps, then demand, then model key. Each
    /// sub-case holds the ordering score exactly equal (compensating payout
    /// against the varied field) so the fallback is actually exercised, and
    /// names the rows so a wrong fallback would pick the other row.
    func testEqualUnroundedScoresTiebreakByTpsThenDemandThenModel() throws {
        // tps fallback: equal ordering score (payout×tps compensated), higher
        // tps wins. "z-fast" is lexically last, so a model-key fallback would
        // pick "a-slow" instead — asserting "z-fast" proves tps decided.
        do {
            var (request, template, demand) = try emptyEconomicsRequest()
            // payout ∝ completion (prompt 0, mult 1, share 0.9).
            // z-fast: completion 200_000, tps 200 → score ∝ 200_000×200
            // a-slow: completion 400_000, tps 100 → score ∝ 400_000×100 (equal)
            installFullEconomicsCandidate(
                into: &request, key: "z-fast", template: template, demand: demand,
                revisionChar: "1", shaChar: "b",
                promptRatePerMtok: 0, completionRatePerMtok: 200_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 200
            )
            installFullEconomicsCandidate(
                into: &request, key: "a-slow", template: template, demand: demand,
                revisionChar: "2", shaChar: "c",
                promptRatePerMtok: 0, completionRatePerMtok: 400_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 100
            )
            let result = AutotuneRecommendEngine().recommend(request)
            let fast = try XCTUnwrap(result.allCandidates.first { $0.model == "z-fast" }?.orderingScore)
            let slow = try XCTUnwrap(result.allCandidates.first { $0.model == "a-slow" }?.orderingScore)
            XCTAssertEqual(fast, slow, accuracy: max(fast, slow) * 1e-9) // genuine tie
            XCTAssertEqual(result.recommendedModel, "z-fast")
        }

        // demand fallback: equal ordering score (payout×demand compensated) and
        // equal tps, higher demand weight wins. "z-high-demand" lexically last.
        do {
            var (request, template, demand) = try emptyEconomicsRequest()
            var highDemand = demand
            highDemand.demandWeight = 0.5
            highDemand.supplyDeficitMultiplier = 1.0
            var lowDemand = demand
            lowDemand.demandWeight = 0.4
            lowDemand.supplyDeficitMultiplier = 1.0
            // score ∝ completion × demandWeight (tps equal, shortage equal).
            // z-high-demand: 400_000 × 0.5 == a-low-demand: 500_000 × 0.4
            installFullEconomicsCandidate(
                into: &request, key: "z-high-demand", template: template, demand: highDemand,
                revisionChar: "1", shaChar: "b",
                promptRatePerMtok: 0, completionRatePerMtok: 400_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 100
            )
            installFullEconomicsCandidate(
                into: &request, key: "a-low-demand", template: template, demand: lowDemand,
                revisionChar: "2", shaChar: "c",
                promptRatePerMtok: 0, completionRatePerMtok: 500_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 100
            )
            let result = AutotuneRecommendEngine().recommend(request)
            let high = try XCTUnwrap(result.allCandidates.first { $0.model == "z-high-demand" }?.orderingScore)
            let low = try XCTUnwrap(result.allCandidates.first { $0.model == "a-low-demand" }?.orderingScore)
            XCTAssertEqual(high, low, accuracy: max(high, low) * 1e-9) // genuine tie
            XCTAssertEqual(result.recommendedModel, "z-high-demand")
        }

        // model fallback: fully equal payout, tps, and demand fall back to the
        // model key ordering (ascending).
        do {
            var (request, template, demand) = try emptyEconomicsRequest()
            installFullEconomicsCandidate(
                into: &request, key: "aaa-model", template: template, demand: demand,
                revisionChar: "1", shaChar: "b",
                promptRatePerMtok: 200_000, completionRatePerMtok: 400_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 100
            )
            installFullEconomicsCandidate(
                into: &request, key: "zzz-model", template: template, demand: demand,
                revisionChar: "2", shaChar: "c",
                promptRatePerMtok: 200_000, completionRatePerMtok: 400_000,
                globalMultiplierPPM: 1_000_000, sustainedTPS: 100
            )
            let result = AutotuneRecommendEngine().recommend(request)
            let a = try XCTUnwrap(result.allCandidates.first { $0.model == "aaa-model" }?.orderingScore)
            let z = try XCTUnwrap(result.allCandidates.first { $0.model == "zzz-model" }?.orderingScore)
            XCTAssertEqual(a, z, accuracy: max(a, z) * 1e-9) // genuine tie
            XCTAssertEqual(result.recommendedModel, "aaa-model")
        }
    }

    /// Regression for the core defect: ranking must compare the UNROUNDED
    /// ordering score, not the 6-decimal JSON `rawScore`. Two rows land in the
    /// same rounded6 bucket (identical `rawScore`) but have different true
    /// economics; the lower-true-score row is given a HIGHER tps. If ranking
    /// sorted by the rounded value it would tie and the higher-tps row would
    /// win — the fix must instead pick the higher true score.
    func testUnroundedOrderingScoreBeatsRoundedTieRegardlessOfTps() throws {
        var (request, template, demand) = try emptyEconomicsRequest()
        var flatDemand = demand
        flatDemand.demandWeight = 1.0            // demandScore = 1.0
        flatDemand.supplyDeficitMultiplier = 1.0 // shortage = 1.0

        // provider_share = 1.0, global_multiplier = 1.0, prompt = 0, so
        // ordering score = completion × tps. Both land at rawScore 100.0.
        // z-true-winner: 2 × 50.0000002 = 100.0000004 (LOWER tps)
        // a-tps-decoy:   1 × 100.0000003 = 100.0000003 (HIGHER tps)
        installFullEconomicsCandidate(
            into: &request, key: "z-true-winner", template: template, demand: flatDemand,
            revisionChar: "1", shaChar: "b",
            promptRatePerMtok: 0, completionRatePerMtok: 2,
            providerShareBPS: 10_000, globalMultiplierPPM: 1_000_000,
            sustainedTPS: 50.0000002
        )
        installFullEconomicsCandidate(
            into: &request, key: "a-tps-decoy", template: template, demand: flatDemand,
            revisionChar: "2", shaChar: "c",
            promptRatePerMtok: 0, completionRatePerMtok: 1,
            providerShareBPS: 10_000, globalMultiplierPPM: 1_000_000,
            sustainedTPS: 100.0000003
        )

        let result = AutotuneRecommendEngine().recommend(request)
        let winner = try XCTUnwrap(result.allCandidates.first { $0.model == "z-true-winner" })
        let decoy = try XCTUnwrap(result.allCandidates.first { $0.model == "a-tps-decoy" })
        // Same rounded6 bucket (the JSON-visible values tie)...
        XCTAssertEqual(winner.rawScore, decoy.rawScore)
        // ...but true economics differ and the decoy has the higher tps.
        XCTAssertGreaterThan(winner.orderingScore, decoy.orderingScore)
        XCTAssertGreaterThan(decoy.tokensPerSecond, winner.tokensPerSecond)
        // The higher TRUE score wins despite the lower tps and later model key.
        XCTAssertEqual(result.recommendedModel, "z-true-winner")
    }

    /// Exact-formula assertion covering R, provider_share, global_multiplier,
    /// and the nil-rate → score 0 case.
    func testPayoutScoreExactFormulaAndNilRateScoresZero() throws {
        var (request, template, demand) = try emptyEconomicsRequest()
        var pricedDemand = demand
        pricedDemand.demandWeight = 0.5            // demandScore = max(0.5, floor) = 0.5
        pricedDemand.supplyDeficitMultiplier = 1.0 // shortage = 1.0

        installFullEconomicsCandidate(
            into: &request, key: "priced", template: template, demand: pricedDemand,
            revisionChar: "1", shaChar: "b",
            promptRatePerMtok: 100_000, completionRatePerMtok: 300_000,
            providerShareBPS: 9_000, globalMultiplierPPM: 1_500_000,
            sustainedTPS: 100
        )

        // A candidate with catalog + demand + benchmark but NO rate-card row.
        var noRate = template
        noRate.modelID = "test/no-rate"
        noRate.modelRevision = String(repeating: "2", count: 40)
        noRate.modelSHA256 = String(repeating: "c", count: 64)
        request.candidateCatalog.rows["no-rate"] = noRate
        request.demandRank.rows["no-rate"] = pricedDemand
        request.benchmarks["no-rate"] = CandidateBenchmark(
            modelKey: "no-rate", sustainedTPS: 100, ttftMS: 1,
            swapDetected: false, thermalThrottleDetected: false,
            artifactSHA256: noRate.modelSHA256!, modelArtifactPath: "/tmp/no-rate",
            benchmarkID: "bench-no-rate", generatedAt: request.generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion, modelID: noRate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )

        let result = AutotuneRecommendEngine().recommend(request)

        // Exact closed-form for the priced row.
        let R = AutotuneRecommendEngine.payoutPromptCompletionRatio
        let C = AutotuneRecommendEngine.payoutPromptCacheHitFraction
        let effectivePrompt = (1.0 - C) * 100_000.0 + C * 100_000.0 // cache-hit rate defaults to prompt rate
        let payout = (300_000.0 + R * effectivePrompt) * (1_500_000.0 / 1_000_000.0) * (9_000.0 / 10_000.0)
        let expected = payout * 100.0 * 0.5 * 1.0
        let priced = try XCTUnwrap(result.allCandidates.first { $0.model == "priced" })
        XCTAssertEqual(priced.orderingScore, expected, accuracy: expected * 1e-9)
        let expectedRounded6 = (expected * 1_000_000).rounded() / 1_000_000
        XCTAssertEqual(priced.rawScore, expectedRounded6, accuracy: 1e-6)

        // A row with no rate-card row scores exactly 0.
        let noRateScore = try XCTUnwrap(result.allCandidates.first { $0.model == "no-rate" })
        XCTAssertEqual(noRateScore.orderingScore, 0)
        XCTAssertEqual(noRateScore.rawScore, 0)
    }

    func testBuyerTTFTCeilingBlocksPaidRecommendationWithoutUsingCatalogGate() throws {
        var request = try makeRequest()
        request.buyerTTFTCeilingMS = 1_800
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        let catalogCeiling = try XCTUnwrap(request.candidateCatalog.rows[modelKey]).benchGate.max4KTTFTMS
        XCTAssertGreaterThan(catalogCeiling, request.buyerTTFTCeilingMS)
        benchmark.ttftMS = request.buyerTTFTCeilingMS + 1
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.buyerTTFTCeilingExceeded))
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        let scored = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == modelKey })
        XCTAssertFalse(scored.eligible)
        XCTAssertTrue(scored.buyerTTFTCeilingExceeded)
        XCTAssertTrue(scored.why.contains("buyer TTFT ceiling"))
        XCTAssertFalse(result.warnings.contains(.ttftAboveGate))
    }

    func testBuyerTTFTCeilingStillBlocksPaidRecommendationInDonorMode() throws {
        var request = try makeRequest()
        request.donorMode = true
        request.buyerTTFTCeilingMS = 1_800
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.ttftMS = request.buyerTTFTCeilingMS + 1
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.buyerTTFTCeilingExceeded))
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertEqual(result.donorFallbackModel, modelKey)
        let scored = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == modelKey })
        XCTAssertFalse(scored.eligible)
        XCTAssertTrue(scored.buyerTTFTCeilingExceeded)
    }

    func testBuyerTTFTCeilingSelectsNextCleanPaidCandidate() throws {
        var request = try makeMultiCandidateRequest(modelKeys: [
            "qwen3-coder-30b-a3b-instruct",
            "openai/gpt-oss-20b",
        ])
        request.buyerTTFTCeilingMS = 1_800
        let blockedKey = "qwen3-coder-30b-a3b-instruct"
        var blocked = try XCTUnwrap(request.benchmarks[blockedKey])
        blocked.ttftMS = request.buyerTTFTCeilingMS + 1
        request.benchmarks[blockedKey] = blocked

        let fallbackKey = "openai/gpt-oss-20b"
        var fallback = try XCTUnwrap(request.benchmarks[blockedKey])
        let fallbackRow = try XCTUnwrap(request.candidateCatalog.rows[fallbackKey])
        fallback.modelKey = fallbackKey
        fallback.sustainedTPS = 40
        fallback.ttftMS = request.buyerTTFTCeilingMS
        fallback.artifactSHA256 = try XCTUnwrap(fallbackRow.modelSHA256)
        fallback.modelArtifactPath = "/tmp/\(fallbackKey)"
        fallback.modelID = fallbackRow.modelID
        request.benchmarks[fallbackKey] = fallback

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, fallbackKey)
        XCTAssertFalse(result.warnings.contains(.buyerTTFTCeilingExceeded))
        XCTAssertTrue(try XCTUnwrap(result.allCandidates.first { $0.catalogKey == blockedKey }).buyerTTFTCeilingExceeded)
        XCTAssertFalse(try XCTUnwrap(result.selectedCandidate).buyerTTFTCeilingExceeded)
    }

    func testRecommendationJSONCarriesBenchGateProvenanceAndDrift() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.candidateCatalog.rows[modelKey]?.benchGate.provenance = CandidateCatalog.BenchGate.Provenance(
            source: "measured_single_host",
            hardware: "M5 32GB",
            measuredAt: "2026-07-25",
            notes: "fixture"
        )
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.sustainedTPS = 1
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let candidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let provenance = try XCTUnwrap(candidate["bench_gate_provenance"] as? [String: Any])
        let drift = try XCTUnwrap(candidate["bench_gate_drift"] as? [String])

        XCTAssertEqual(provenance["source"] as? String, "measured_single_host")
        XCTAssertEqual(provenance["hardware"] as? String, "M5 32GB")
        XCTAssertEqual(provenance["measured_at"] as? String, "2026-07-25")
        XCTAssertEqual(drift, ["tps_below_gate"])
        XCTAssertEqual(candidate["confidence"] as? String, "low")
        XCTAssertEqual(candidate["buyer_ttft_ceiling_exceeded"] as? Bool, false)

        let transcript = result.humanTranscript()
        XCTAssertTrue(transcript.contains("Confidence: low"), transcript)
        XCTAssertTrue(transcript.contains("Bench gate provenance: source=measured_single_host, hardware=M5 32GB, measured_at=2026-07-25, notes=fixture"), transcript)
        XCTAssertTrue(transcript.contains("Bench gate drift: tps_below_gate"), transcript)
    }

    func testTranscriptSanitizesBenchGateProvenanceControlCharacters() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.candidateCatalog.rows[modelKey]?.benchGate.provenance = CandidateCatalog.BenchGate.Provenance(
            source: "measured_single_host",
            hardware: "M5\n32GB",
            measuredAt: "2026-07-25",
            notes: "fixture\n\u{001B}[31mforged-line"
        )

        let result = AutotuneRecommendEngine().recommend(request)
        let transcript = result.humanTranscript()

        XCTAssertTrue(transcript.contains("hardware=M5 32GB"), transcript)
        XCTAssertTrue(transcript.contains("notes=fixture [31mforged-line"), transcript)
        XCTAssertFalse(transcript.contains("hardware=M5\n32GB"), transcript)
        XCTAssertFalse(transcript.contains("notes=fixture\n"), transcript)
    }

    func testJSONCandidatesExcludeIneligibleDiagnosticsWhenEligibleRowsExist() throws {
        let eligibleKey = "qwen3-coder-30b-a3b-instruct"
        let diagnosticKey = "diagnostic-listed-row"
        var request = try makeRequest(modelKey: eligibleKey)
        var diagnosticRow = try XCTUnwrap(request.candidateCatalog.rows[eligibleKey])
        diagnosticRow.runtimeStatus = "listed"
        request.candidateCatalog.rows[diagnosticKey] = diagnosticRow
        request.demandRank.rows[diagnosticKey] = DemandRank.Row(
            demandWeight: 0.5,
            rank: 2,
            recommendable: false,
            minProviderTarget: 0
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.candidates.map(\.catalogKey), [eligibleKey])
    }

    func testBandwidthTierOrderingAndDerivation() {
        XCTAssertTrue(BandwidthTier.a.satisfies(minimum: .b))
        XCTAssertFalse(BandwidthTier.b.satisfies(minimum: .a))
        XCTAssertEqual(BandwidthTier.derive(chip: "Apple M4 Ultra"), .s)
        XCTAssertEqual(BandwidthTier.derive(chip: "Apple M3 Max"), .a)
        XCTAssertEqual(BandwidthTier.derive(chip: "Apple M5 Max"), .a)
        XCTAssertEqual(BandwidthTier.derive(chip: "Apple M2 Max"), .a)
        XCTAssertEqual(BandwidthTier.derive(chip: "Apple M2 Pro"), .b)
    }

    /// Epic #2548 item 6: non-Ultra chips are tiered by published bandwidth,
    /// so M1/M2 Max (400 GB/s) and M4/M5 Pro rank with M3 Max (300 GB/s).
    func testBandwidthTierFollowsPublishedBandwidth() {
        let expected: [(String, BandwidthTier)] = [
            ("Apple M1", .c), ("Apple M2", .c), ("Apple M3", .c), ("Apple M4", .c),
            ("Apple M5", .b),
            ("Apple M1 Pro", .b), ("Apple M2 Pro", .b), ("Apple M3 Pro", .b),
            ("Apple M4 Pro", .a), ("Apple M5 Pro", .a),
            ("Apple M1 Max", .a), ("Apple M2 Max", .a), ("Apple M3 Max", .a), ("Apple M4 Max", .a), ("Apple M5 Max", .a),
            // Ultra keeps its rule; unknown generations keep the name rule.
            ("Apple M1 Ultra", .a), ("Apple M2 Ultra", .a), ("Apple M3 Ultra", .s),
            ("Apple M9 Max", .a), ("Apple M9 Pro", .b), ("Apple M9", .c),
        ]
        for (chip, tier) in expected {
            XCTAssertEqual(BandwidthTier.derive(chip: chip), tier, chip)
        }
        XCTAssertEqual(BandwidthTier.publishedBandwidthGBps("apple m4 pro"), 273)
        XCTAssertNil(BandwidthTier.publishedBandwidthGBps("apple m3 ultra"))
    }

    func testSixtyFourGBM1MaxAndM4ProPassTierAGatesForQwenCoder32B() throws {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let row = try XCTUnwrap(catalog.rows["qwen2.5-coder-32b-instruct"])
        XCTAssertEqual(row.minBandwidthTier, .a)
        for chip in ["Apple M1 Max", "Apple M2 Max", "Apple M4 Pro"] {
            let hardware = Self.hardware(chip: chip, memoryGB: 64, bandwidthTier: BandwidthTier.derive(chip: chip))
            XCTAssertTrue(hardware.bandwidthTier.satisfies(minimum: row.minBandwidthTier), chip)
            XCTAssertLessThanOrEqual(row.minRAMGB, hardware.memoryGB - AutotuneRecommendEngine.safetyMarginGB, chip)
        }
        XCTAssertFalse(BandwidthTier.derive(chip: "Apple M3 Pro").satisfies(minimum: row.minBandwidthTier))
    }

    func testRecommendedMaxBatchKeepsBaseAndProSingleSlot() {
        XCTAssertEqual(Self.hardware(chip: "Apple M5", memoryGB: 32, bandwidthTier: .c).recommendedMaxBatch, 1)
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Pro", memoryGB: 64, bandwidthTier: .b).recommendedMaxBatch, 1)
    }

    func testRecommendedMaxBatchBumpsMaxAndUltraTiers() {
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Max", memoryGB: 48, bandwidthTier: .a).recommendedMaxBatch, 2)
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Ultra", memoryGB: 96, bandwidthTier: .s).recommendedMaxBatch, 3)
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Ultra", memoryGB: 128, bandwidthTier: .s).recommendedMaxBatch, 4)
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Ultra", memoryGB: 192, bandwidthTier: .s).recommendedMaxBatch, 4)
        XCTAssertEqual(Self.hardware(chip: "Apple M3 Ultra", memoryGB: 256, bandwidthTier: .s).recommendedMaxBatch, 8)
        XCTAssertEqual(Self.hardware(chip: "Apple M4 Ultra", memoryGB: 256, bandwidthTier: .s).recommendedMaxBatch, 8)
    }

    func testRecommendedMaxBatchDoesNotBumpLowRamMaxOrUltra() {
        XCTAssertEqual(Self.hardware(chip: "Apple M3 Max", memoryGB: 36, bandwidthTier: .a).recommendedMaxBatch, 1)
        XCTAssertEqual(Self.hardware(chip: "Apple M2 Ultra", memoryGB: 64, bandwidthTier: .a).recommendedMaxBatch, 1)
    }

    func testMinProviderTargetDoesNotAffectScoringOrEligibility() throws {
        var request = try makeRequest()
        let first = AutotuneRecommendEngine().recommend(request)
        request.demandRank.rows["qwen3-coder-30b-a3b-instruct"]?.minProviderTarget = 999_999
        let second = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(first.recommendedModel, second.recommendedModel)
        XCTAssertEqual(first.candidates.first?.rawScore, second.candidates.first?.rawScore)
    }

    func testSupplyDeficitMultiplierChangesExpectedEarningsScore() throws {
        var request = try makeRequest(modelKey: "qwen3-coder-30b-a3b-instruct")
        let baseline = try XCTUnwrap(AutotuneRecommendEngine().recommend(request).selectedCandidate?.rawScore)
        request.demandRank.rows["qwen3-coder-30b-a3b-instruct"]?.supplyDeficitMultiplier = 2
        let shortage = try XCTUnwrap(AutotuneRecommendEngine().recommend(request).selectedCandidate?.rawScore)

        XCTAssertEqual(shortage, baseline * 2, accuracy: 0.000001)
    }

    func testCatalogIntegrityWarningBlocksPaidRecommendation() throws {
        var request = try makeRequest(modelKey: "qwen3-coder-30b-a3b-instruct")
        request.warnings.insert(.candidateCatalogIntegrityFailure)

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.allCandidates.allSatisfy { !$0.eligible })
    }

    func testPaidTrustBlockLeavesCatalogFallbackForLocalDiagnostics() {
        XCTAssertTrue(AutotuneRecommendEngine.paidTrustBlocks([.candidateCatalogIntegrityFailure]))
        XCTAssertTrue(AutotuneRecommendEngine.paidTrustBlocks([.demandRankUpdateRequired]))
        XCTAssertTrue(AutotuneRecommendEngine.paidTrustBlocks([.rateCardIntegrityFailure]))
        XCTAssertTrue(AutotuneRecommendEngine.paidTrustBlocks([.rateCardUpdateRequired]))
        XCTAssertFalse(AutotuneRecommendEngine.paidTrustBlocks([.candidateCatalogFallbackUsed, .rateCardFallbackUsed]))
        XCTAssertTrue(AutotuneRecommendEngine.networkSubmissionBlocks([.candidateCatalogFallbackUsed]))
        XCTAssertFalse(AutotuneRecommendEngine.networkSubmissionBlocks([.rateCardFallbackUsed, .candidateCatalogStale]))
        XCTAssertTrue(
            AutotuneRecommendEngine.shouldFailClosedBeforeBenchmarks(
                [.candidateCatalogFallbackUsed],
                apply: false,
                submitHardwareEvidence: true,
                requireHardwareEvidence: false
            )
        )
        XCTAssertFalse(
            AutotuneRecommendEngine.shouldFailClosedBeforeBenchmarks(
                [.candidateCatalogFallbackUsed],
                apply: false,
                submitHardwareEvidence: false,
                requireHardwareEvidence: false
            )
        )
    }

    func testCatalogFallbackBlocksNetworkSubmissionWithActionableMessage() throws {
        var request = try makeRequest(modelKey: "qwen3-coder-30b-a3b-instruct")
        request.warnings.insert(.candidateCatalogFallbackUsed)

        let result = AutotuneRecommendEngine().recommend(request)
        let message = AutotuneRecommendEngine.networkSubmissionBlockMessage([.candidateCatalogFallbackUsed])

        // Offline recommend diagnostics remain available; only network submit/apply fail closed.
        XCTAssertNotNil(result.recommendedModel)
        XCTAssertTrue(message.contains("signed live catalog unavailable"))
        XCTAssertTrue(message.contains("candidate_catalog_fallback_used"))
        XCTAssertTrue(message.contains("cannot be submitted"))
    }

    func testArtifactFeedStaleWarningDoesNotDowngradePaidRecommendation() throws {
        var request = try makeRequest(modelKey: "qwen3-coder-30b-a3b-instruct")
        request.warnings.insert(.catalogArtifactFeedStale)

        let result = AutotuneRecommendEngine().recommend(request)
        let selected = try XCTUnwrap(result.selectedCandidate)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let jsonCandidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(jsonCandidate["explanation"] as? [String: Any])

        XCTAssertEqual(result.recommendedModel, "qwen3-coder-30b-a3b-instruct")
        XCTAssertEqual(selected.confidence, "high")
        XCTAssertEqual(explanation["warning_state"] as? String, "ready")
        XCTAssertTrue(result.warnings.contains(.catalogArtifactFeedStale))
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
        XCTAssertFalse(AutotuneRecommendEngine.paidTrustBlocks(Set(result.warnings)))
        XCTAssertFalse(AutotuneRecommendEngine.networkSubmissionBlocks(Set(result.warnings)))
    }

    func testRecommendationIsDeterministicForSameDiversificationID() throws {
        let request = try makeRequest()

        let first = AutotuneRecommendEngine().recommend(request)
        let second = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(first.recommendedModel, second.recommendedModel)
        XCTAssertEqual(first.candidates, second.candidates)
    }

    func testJSONFieldOrderStartsWithLockedSchemaOrder() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())
        let json = result.jsonString()

        XCTAssertTrue(json.hasPrefix(#"{"schema_version":"autotune_recommend.v1","generated_at":"#), json)
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""hardware":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""inputs":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""inputs":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""recommended_model":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""recommended_model":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""prompt_rate_usd_per_million_tokens":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""prompt_rate_usd_per_million_tokens":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""completion_rate_usd_per_million_tokens":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""completion_rate_usd_per_million_tokens":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""serve_config":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""serve_config":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""candidates":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""candidates":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""warnings":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""warnings":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""selected_explanation":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""selected_explanation":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""alternative_explanations":"#)?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(json.range(of: #""alternative_explanations":"#)?.lowerBound), try XCTUnwrap(json.range(of: #""donor_fallback_explanation":"#)?.lowerBound))
    }

    func testContextCalibrationJSONAndHumanApplyInstructionAreOptIn() throws {
        var result = AutotuneRecommendEngine().recommend(try makeRequest())
        XCTAssertFalse(result.jsonString().contains("\"context_calibration\""))
        XCTAssertFalse(result.storedStateJSON().contains("\"context_calibration\""))

        result.contextCalibration = AutotuneContextCalibrationResult(
            recommendedContext: 8_000,
            safeUpperBound: 50_000,
            minimumContext: 4_000,
            ttftCeilingMS: 8_000,
            quantum: 1_000,
            measurements: [
                AutotuneContextCalibrationMeasurement(
                    contextTokens: 8_000,
                    ttftP95MS: 7_500,
                    decodeTPS: 42.5,
                    replicates: 3,
                    passed: true
                ),
            ]
        )

        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any]
        )
        XCTAssertNotNil(root["context_calibration"] as? [String: Any])
        XCTAssertTrue(result.storedStateJSON().contains("\"context_calibration\""))
        let stored = try JSONDecoder().decode(LastRecommendationState.self, from: Data(result.storedStateJSON().utf8))
        XCTAssertEqual(stored.contextCalibration?.recommendedContext, 8_000)
        let transcript = result.contextCalibrationHumanTranscript(configurationApplied: false)
        XCTAssertTrue(transcript.contains("Interactive context: 8000 tokens"), transcript)
        XCTAssertTrue(transcript.contains("--calibrate-context --apply"), transcript)
    }

    func testSignedStaticFallbackAndStaleWarnings() async throws {
        let fetchedAt = try Self.bakedStaticGeneratedAt().addingTimeInterval(300)
        let validFetched = Data(try Self.jsonReplacingTopLevelString(
            try Self.jsonReplacingTopLevelString(
                AutotuneStaticInputs.bakedDemandRankJSON,
                key: "version",
                with: "published-2026-10-18-fetched-v1"
            ),
            key: "generated_at",
            with: ISO8601DateFormatter.autotuneInternet.string(from: fetchedAt)
        ).utf8)
        let signature = Data(repeating: 0, count: 64).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        let staleInputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : validFetched },
            verifySignature: { _, _ in true },
            now: { fetchedAt.addingTimeInterval(15 * 86_400) }
        )

        let stale = await staleInputs.loadDemandRank()

        XCTAssertFalse(stale.usedFallback)
        XCTAssertEqual(stale.value.version, "published-2026-10-18-fetched-v1")
        XCTAssertTrue(stale.warnings.contains(.demandRankStale))

        let fallbackInputs = AutotuneStaticInputs(
            fetch: { _ in validFetched },
            verifySignature: { _, _ in false },
            now: { fetchedAt.addingTimeInterval(3_600) }
        )
        let fallback = await fallbackInputs.loadDemandRank()
        XCTAssertTrue(fallback.usedFallback)
        XCTAssertTrue(fallback.warnings.contains(.demandRankFallbackUsed))
    }

    func testSignedRateCardAcceptsVerifiedLiveBytes() async throws {
        let fetchedAt = try Self.bakedStaticGeneratedAt().addingTimeInterval(3_600)
        let payload = Data(try Self.jsonReplacingTopLevelString(
            AutotuneStaticInputs.bakedRateCardJSON,
            key: "generated_at",
            with: ISO8601DateFormatter.autotuneInternet.string(from: fetchedAt)
        ).utf8)
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-v4"
        let signature = try privateKey.signature(for: payload).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"\(keyID)\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        var keyring = AutotuneStaticInputs.defaultTrustedPublicKeys
        keyring[keyID] = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : payload },
            trustedPublicKeys: keyring,
            now: { fetchedAt.addingTimeInterval(3_600) }
        )

        let selection = await inputs.loadRateCard()

        XCTAssertFalse(selection.usedFallback)
        XCTAssertEqual(selection.signerKeyID, keyID)
        XCTAssertFalse(selection.warnings.contains(.rateCardIntegrityFailure))
        XCTAssertEqual(selection.value.generatedAt, fetchedAt)
    }

    func testSignedRateCardMissingSidecarFallsBackWithIntegrityWarning() async throws {
        let payload = Data(AutotuneStaticInputs.bakedRateCardJSON.utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                if url.path.hasSuffix(".sig") { throw URLError(.fileDoesNotExist) }
                return payload
            },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-29T10:00:00Z") }
        )

        let selection = await inputs.loadRateCard()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.rateCardFallbackUsed))
        XCTAssertTrue(selection.warnings.contains(.rateCardIntegrityFailure))
    }

    func testSignedRateCardRejectsUnknownSchemaField() async throws {
        let payload = Data(AutotuneStaticInputs.bakedRateCardJSON
            .replacingOccurrences(of: "\"rows\":{", with: "\"unexpected\":true,\"rows\":{")
            .utf8)
        let selection = await Self.loadSignedRateCardWithAcceptedSignature(payload)

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.rateCardIntegrityFailure))
    }

    func testSignedRateCardRejectsWrongProjectionVersion() async throws {
        let payload = Data(AutotuneStaticInputs.bakedRateCardJSON
            .replacingOccurrences(
                of: #"\"version\":\"[0-9a-f]{64}\""#,
                with: "\"version\":\"\(String(repeating: "0", count: 64))\"",
                options: .regularExpression
            )
            .utf8)
        let selection = await Self.loadSignedRateCardWithAcceptedSignature(payload)

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.rateCardIntegrityFailure))
    }

    func testRecommendationInputsRejectRateCardReleaseMismatch() async throws {
        // Both fetched documents must pass freshness first, so this tests
        // cross-feed release pairing rather than rollback rejection.
        let fetchedAt = try Self.bakedStaticGeneratedAt().addingTimeInterval(3_600)
        let demandPayload = Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
        let candidatePayload = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let rateCardPayload = Data(try Self.jsonReplacingTopLevelString(
            AutotuneStaticInputs.bakedRateCardJSON,
            key: "generated_at",
            with: ISO8601DateFormatter.autotuneInternet.string(from: fetchedAt)
        ).utf8)
        let sidecar = Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(Data(repeating: 0, count: 64).base64EncodedString())\"}".utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                if url.path.hasSuffix(".sig") { return sidecar }
                switch url.path {
                case _ where url.path.hasSuffix("/demand-rank"):
                    return demandPayload
                case _ where url.path.hasSuffix("/autotune-candidates"):
                    return candidatePayload
                case _ where url.path.hasSuffix("/rate-card"):
                    return rateCardPayload
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            verifySignature: { _, _ in true },
            now: { fetchedAt.addingTimeInterval(3_600) }
        )

        let loaded = await inputs.loadRecommendationInputs()

        XCTAssertTrue(loaded.rateCard.warnings.contains(.rateCardIntegrityFailure))
        XCTAssertTrue(loaded.demand.warnings.contains(.demandRankIntegrityFailure))
        XCTAssertTrue(loaded.candidate.warnings.contains(.candidateCatalogIntegrityFailure))
    }

    func testSignedStaticInputsOlderThanThirtyDaysRemainSelectedWithStaleWarnings() async throws {
        let stamp = try [
            AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8)).generatedAt,
        ].max()!
        let generatedAt = ISO8601DateFormatter.autotuneInternet.string(from: stamp)
        let demandPayload = try Data(Self.jsonReplacingTopLevelString(
            AutotuneStaticInputs.bakedDemandRankJSON,
            key: "generated_at",
            with: generatedAt
        ).utf8)
        let candidatePayload = try Data(Self.jsonReplacingTopLevelString(
            AutotuneStaticInputs.bakedCandidateCatalogJSON,
            key: "generated_at",
            with: generatedAt
        ).utf8)
        let rateCardPayload = try Data(Self.jsonReplacingTopLevelString(
            AutotuneStaticInputs.bakedRateCardJSON,
            key: "generated_at",
            with: generatedAt
        ).utf8)
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-v4"
        let demandSidecar = try Self.sidecar(for: demandPayload, keyID: keyID, privateKey: privateKey)
        let candidateSidecar = try Self.sidecar(for: candidatePayload, keyID: keyID, privateKey: privateKey)
        let rateCardSidecar = try Self.sidecar(for: rateCardPayload, keyID: keyID, privateKey: privateKey)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case _ where url.path.hasSuffix("/demand-rank.sig"):
                    return demandSidecar
                case _ where url.path.hasSuffix("/demand-rank"):
                    return demandPayload
                case _ where url.path.hasSuffix("/autotune-candidates.sig"):
                    return candidateSidecar
                case _ where url.path.hasSuffix("/autotune-candidates"):
                    return candidatePayload
                case _ where url.path.hasSuffix("/rate-card.sig"):
                    return rateCardSidecar
                case _ where url.path.hasSuffix("/rate-card"):
                    return rateCardPayload
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            trustedPublicKeys: [keyID: privateKey.publicKey.rawRepresentation.base64EncodedString()],
            now: { stamp.addingTimeInterval(365 * 24 * 3600) }
        )

        let loaded = await inputs.loadRecommendationInputs(includeArtifactFeed: false)
        let warnings = loaded.demand.warnings
            .union(loaded.candidate.warnings)
            .union(loaded.rateCard.warnings)

        XCTAssertFalse(loaded.demand.usedFallback)
        XCTAssertFalse(loaded.candidate.usedFallback)
        XCTAssertFalse(loaded.rateCard.usedFallback)
        XCTAssertEqual(loaded.demand.selectedBytes, demandPayload)
        XCTAssertEqual(loaded.candidate.selectedBytes, candidatePayload)
        XCTAssertEqual(loaded.rateCard.selectedBytes, rateCardPayload)
        XCTAssertEqual(loaded.demand.warnings, [.demandRankStale])
        XCTAssertEqual(loaded.candidate.warnings, [.candidateCatalogStale])
        XCTAssertEqual(loaded.rateCard.warnings, [.rateCardStale])
        XCTAssertFalse(AutotuneRecommendEngine.paidTrustBlocks(warnings))
        XCTAssertFalse(AutotuneRecommendEngine.networkSubmissionBlocks(warnings))
    }

    func testSignedStaticRejectsSidecarWithExtraFields() async throws {
        let fetched = Data(try Self.jsonReplacingTopLevelString(
            try Self.jsonReplacingTopLevelString(
                AutotuneStaticInputs.bakedDemandRankJSON,
                key: "version",
                with: "fetched-2026-07-29"
            ),
            key: "generated_at",
            with: "2026-07-29T09:00:00Z"
        ).utf8)
        let sidecar = Data(#"{"key_id":"streamvc-autotune-static-v4","alg":"ed25519","signature":"AA==","extra":true}"#.utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : fetched },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-26T17:00:00Z") }
        )

        let selection = await inputs.loadDemandRank()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.demandRankFallbackUsed))
    }

    func testSignedStaticRejectsDuplicateSidecarKeys() async throws {
        let payload = Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
        let signature = Data(repeating: 0, count: 64).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : payload },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-26T17:00:00Z") }
        )

        let selection = await inputs.loadDemandRank()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.demandRankIntegrityFailure))
    }

    func testDemandJSONSuccessWithMissingSidecarIsIntegrityFailure() async {
        let payload = Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                if url.path.hasSuffix(".sig") { throw URLError(.fileDoesNotExist) }
                return payload
            }
        )

        let selection = await inputs.loadDemandRank()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.demandRankIntegrityFailure))
    }

    func testCandidateJSONSuccessWithMissingSidecarIsIntegrityFailure() async {
        let payload = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                if url.path.hasSuffix(".sig") { throw URLError(.fileDoesNotExist) }
                return payload
            }
        )

        let selection = await inputs.loadCandidateCatalog()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.candidateCatalogIntegrityFailure))
    }

    func testSignedStaticAcceptsPinnedJuly10TransitionReleaseBeforeFeedActivation() async throws {
        let demandPayload = try Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.demand-rank.json"))
        let candidatePayload = try Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.autotune-candidates.json"))
        XCTAssertEqual(AutotuneStaticInputs.candidateCatalogSHA256(bytes: demandPayload), "27cdfc12a43b78db32710926ee16699aadce0c4ddd9d8282baca2532f780c5e2")
        XCTAssertEqual(AutotuneStaticInputs.candidateCatalogSHA256(bytes: candidatePayload), "776182f6230eff098345b188322dba0c7fce47a6da46447432991ffdc37eabda")
        XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(candidatePayload))

        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-v4"
        let demandSidecar = try Self.sidecar(for: demandPayload, keyID: keyID, privateKey: privateKey)
        let candidateSidecar = try Self.sidecar(for: candidatePayload, keyID: keyID, privateKey: privateKey)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case _ where url.path.hasSuffix("/demand-rank.sig"):
                    return demandSidecar
                case _ where url.path.hasSuffix("/demand-rank"):
                    return demandPayload
                case _ where url.path.hasSuffix("/autotune-candidates.sig"):
                    return candidateSidecar
                case _ where url.path.hasSuffix("/autotune-candidates"):
                    return candidatePayload
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            trustedPublicKeys: [keyID: privateKey.publicKey.rawRepresentation.base64EncodedString()],
            now: { Self.date("2026-07-29T12:00:00Z") }
        )

        let release = await inputs.loadCatalogRelease()

        XCTAssertFalse(release.demand.usedFallback)
        XCTAssertFalse(release.candidate.usedFallback)
        XCTAssertEqual(release.demand.value.version, "published-2026-07-10-catalog-recovery-v1")
        XCTAssertEqual(release.candidate.value.version, "published-2026-07-10-catalog-recovery-v1")
        XCTAssertFalse(release.demand.warnings.contains(.demandRankUpdateRequired))
        XCTAssertFalse(release.candidate.warnings.contains(.candidateCatalogUpdateRequired))
        XCTAssertFalse(release.candidate.warnings.contains(.candidateCatalogIntegrityFailure))
        XCTAssertTrue(release.demand.warnings.contains(.demandRankStale))
        XCTAssertTrue(release.candidate.warnings.contains(.candidateCatalogStale))
    }

    func testSignedStaticRejectsUnpinnedMissingProvenanceTransitionShape() async throws {
        let demandPayload = try Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.demand-rank.json"))
        let candidatePayload = try Self.dataReplacing(
            Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.autotune-candidates.json")),
            "\"min_ram_gb\":28",
            "\"min_ram_gb\":29"
        )
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-v4"
        let demandSidecar = try Self.sidecar(for: demandPayload, keyID: keyID, privateKey: privateKey)
        let candidateSidecar = try Self.sidecar(for: candidatePayload, keyID: keyID, privateKey: privateKey)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case _ where url.path.hasSuffix("/demand-rank.sig"):
                    return demandSidecar
                case _ where url.path.hasSuffix("/demand-rank"):
                    return demandPayload
                case _ where url.path.hasSuffix("/autotune-candidates.sig"):
                    return candidateSidecar
                case _ where url.path.hasSuffix("/autotune-candidates"):
                    return candidatePayload
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            trustedPublicKeys: [keyID: privateKey.publicKey.rawRepresentation.base64EncodedString()],
            now: { Self.date("2026-07-29T12:00:00Z") }
        )

        let release = await inputs.loadCatalogRelease()

        XCTAssertTrue(release.candidate.usedFallback)
        XCTAssertTrue(release.candidate.warnings.contains(.candidateCatalogIntegrityFailure))
        XCTAssertTrue(release.candidate.warnings.contains(.candidateCatalogFallbackUsed))
    }

    func testSignedStaticRejectsPinnedJuly10TransitionUnderWrongSigner() async throws {
        let demandPayload = try Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.demand-rank.json"))
        let candidatePayload = try Data(contentsOf: Self.catalogTestdata.appendingPathComponent("published-2026-07-10-catalog-recovery-v1.autotune-candidates.json"))
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-v5"
        let demandSidecar = try Self.sidecar(for: demandPayload, keyID: keyID, privateKey: privateKey)
        let candidateSidecar = try Self.sidecar(for: candidatePayload, keyID: keyID, privateKey: privateKey)
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case _ where url.path.hasSuffix("/demand-rank.sig"):
                    return demandSidecar
                case _ where url.path.hasSuffix("/demand-rank"):
                    return demandPayload
                case _ where url.path.hasSuffix("/autotune-candidates.sig"):
                    return candidateSidecar
                case _ where url.path.hasSuffix("/autotune-candidates"):
                    return candidatePayload
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            trustedPublicKeys: [keyID: privateKey.publicKey.rawRepresentation.base64EncodedString()],
            now: { Self.date("2026-07-29T12:00:00Z") }
        )

        let release = await inputs.loadCatalogRelease()

        XCTAssertTrue(release.demand.usedFallback)
        XCTAssertTrue(release.candidate.usedFallback)
        XCTAssertTrue(release.demand.warnings.contains(.demandRankUpdateRequired))
        XCTAssertTrue(release.candidate.warnings.contains(.candidateCatalogUpdateRequired))
        XCTAssertFalse(release.demand.warnings.contains(.demandRankIntegrityFailure))
        XCTAssertFalse(release.candidate.warnings.contains(.candidateCatalogIntegrityFailure))
    }

    func testSignedStaticAcceptsBridgeKeyFromTrustedKeyring() async throws {
        let now = try Self.bakedStaticGeneratedAt().addingTimeInterval(3_600)
        let payload = Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
        let privateKey = Curve25519.Signing.PrivateKey()
        let signature = try privateKey.signature(for: payload).base64EncodedString()
        let keyID = "streamvc-autotune-static-v5"
        let sidecar = Data("{\"key_id\":\"\(keyID)\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        var keyring = AutotuneStaticInputs.defaultTrustedPublicKeys
        keyring[keyID] = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : payload },
            trustedPublicKeys: keyring,
            now: { now }
        )

        let selection = await inputs.loadDemandRank()

        XCTAssertFalse(selection.usedFallback)
        XCTAssertFalse(selection.warnings.contains(.demandRankIntegrityFailure))
    }

    func testSignedStaticUnknownKeyIsIntegrityFailure() async throws {
        let payload = Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
        let signature = Data(repeating: 0, count: 64).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"unknown-v9\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : payload },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-11T00:00:00Z") }
        )

        let selection = await inputs.loadDemandRank()

        XCTAssertTrue(selection.usedFallback)
        XCTAssertTrue(selection.warnings.contains(.demandRankIntegrityFailure))
    }

    func testPinnedPublicKeyIsValidCurve25519SigningKey() {
        let keyData = Data(base64Encoded: AutotuneStaticInputs.publicKeyBase64)

        XCTAssertEqual(keyData?.count, 32)
        XCTAssertNotNil(try? Curve25519.Signing.PublicKey(rawRepresentation: try XCTUnwrap(keyData)))
    }

    func testCandidateCatalogHashChangesWithWhitespace() {
        let compact = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let spaced = Data((AutotuneStaticInputs.bakedCandidateCatalogJSON + "\n").utf8)

        XCTAssertNotEqual(
            AutotuneStaticInputs.candidateCatalogSHA256(bytes: compact),
            AutotuneStaticInputs.candidateCatalogSHA256(bytes: spaced)
        )
    }

    func testCandidateCatalogRejectsUppercaseRevisionAndSHA() throws {
        let json = """
        {"version":"test","generated_at":"2026-07-01T00:00:00Z","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"model-a":{"model_id":"namespace/model","model_revision":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","model_sha256":"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"policy","notes":"test fixture"}},"runtime_status":"recommendable"}}}
        """

        XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(Data(json.utf8)))
    }

    func testBakedCandidateCatalogCarriesBenchGateProvenanceInBand() throws {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let row = try XCTUnwrap(catalog.rows["qwen2.5-coder-32b-instruct"])
        XCTAssertEqual(row.benchGate.provenance.source, "policy")
        XCTAssertEqual(row.benchGate.provenance.notes, "#744 audit: gate set by operator policy to broaden eligibility.")
    }

    func testCandidateCatalogRejectsMissingBenchGateProvenance() throws {
        let json = try Self.bakedCandidateCatalogRemovingFirstProvenance()

        XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(Data(json.utf8)))
    }

    private static func bakedCandidateCatalogRemovingFirstProvenance() throws -> String {
        let data = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var rows = try XCTUnwrap(root["rows"] as? [String: Any])
        let firstKey = try XCTUnwrap(rows.keys.sorted().first)
        var row = try XCTUnwrap(rows[firstKey] as? [String: Any])
        var benchGate = try XCTUnwrap(row["bench_gate"] as? [String: Any])
        benchGate.removeValue(forKey: "provenance")
        row["bench_gate"] = benchGate
        rows[firstKey] = row
        root["rows"] = rows
        let mutated = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return try XCTUnwrap(String(data: mutated, encoding: .utf8))
    }

    private static func sidecar(for payload: Data, keyID: String, privateKey: Curve25519.Signing.PrivateKey) throws -> Data {
        let signature = try privateKey.signature(for: payload).base64EncodedString()
        return Data("{\"key_id\":\"\(keyID)\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
    }

    private static func loadSignedRateCardWithAcceptedSignature(_ payload: Data) async -> AutotuneStaticSelection<RateCardProjection> {
        let signature = Data(repeating: 0, count: 64).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? sidecar : payload },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-29T10:00:00Z") }
        )
        return await inputs.loadRateCard()
    }

    private static func bakedStaticGeneratedAt() throws -> Date {
        try [
            AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8)).generatedAt,
        ].max()!
    }

    private static func jsonReplacingTopLevelString(_ json: String, key: String, with value: String) throws -> String {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertNotNil(root[key] as? String)
        root[key] = value
        let mutated = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return try XCTUnwrap(String(data: mutated, encoding: .utf8))
    }

    private static func dataReplacing(_ data: Data, _ old: String, _ new: String) throws -> Data {
        let string = try XCTUnwrap(String(data: data, encoding: .utf8))
        let updated = string.replacingOccurrences(of: old, with: new, options: [], range: string.range(of: old))
        XCTAssertNotEqual(updated, string)
        return Data(updated.utf8)
    }

    func testCandidateCatalogRejectsMissingBenchGateProvenanceInFetchedRelease() throws {
        let json = """
        {"version":"new-release","generated_at":"2026-07-26T00:00:00Z","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"model-a":{"model_id":"mlx-community/Test-Model-4bit","model_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","model_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000},"runtime_status":"recommendable"}}}
        """

        XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(Data(json.utf8)))
    }

    func testCandidateCatalogRejectsNullBenchGateProvenanceOptional() throws {
        let json = """
        {"version":"new-release","generated_at":"2026-07-26T00:00:00Z","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"model-a":{"model_id":"mlx-community/Test-Model-4bit","model_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","model_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":null}},"runtime_status":"recommendable"}}}
        """

        XCTAssertThrowsError(try AutotuneStaticInputs.decodeCandidateCatalog(Data(json.utf8)))
    }

    func testHFAssetRedirectAllowsKnownCDNAndStripsAuthorization() {
        let session = URLSession.shared
        let original = URL(string: "https://huggingface.co/mlx-community/model/resolve/rev/model.safetensors")!
        let task = session.dataTask(with: original)
        let response = HTTPURLResponse(
            url: original,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://us.aws.cdn.hf.co/model.safetensors"]
        )!
        var newRequest = URLRequest(url: URL(string: "https://us.aws.cdn.hf.co/model.safetensors")!)
        newRequest.setValue("Bearer secret", forHTTPHeaderField: "Authorization")

        let waiter = expectation(description: "redirect completion")
        var redirected: URLRequest?
        HFAssetRedirectGuard().urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest
        ) { request in
            redirected = request
            waiter.fulfill()
        }
        wait(for: [waiter], timeout: 1)
        task.cancel()

        XCTAssertEqual(redirected?.url?.host, "us.aws.cdn.hf.co")
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Authorization"))
    }

    func testHFAssetRedirectRejectsUnknownHost() {
        let session = URLSession.shared
        let original = URL(string: "https://huggingface.co/mlx-community/model/resolve/rev/model.safetensors")!
        let task = session.dataTask(with: original)
        let response = HTTPURLResponse(
            url: original,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://evil.example.com/model.safetensors"]
        )!
        let newRequest = URLRequest(url: URL(string: "https://evil.example.com/model.safetensors")!)

        let waiter = expectation(description: "redirect completion")
        var redirected: URLRequest?
        HFAssetRedirectGuard().urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest
        ) { request in
            redirected = request
            waiter.fulfill()
        }
        wait(for: [waiter], timeout: 1)
        task.cancel()

        XCTAssertNil(redirected)
    }

    // MARK: - downloadWithResume (v1.7.4 retry-with-resume for HF -1005 drops)

    private static func makeDownloadRetryPolicyNoDelay(
        maxAttempts: Int,
        sleepCalls: SleepCounter
    ) -> HuggingFaceSnapshotDownloader.DownloadRetryPolicy {
        HuggingFaceSnapshotDownloader.DownloadRetryPolicy(
            maxAttempts: maxAttempts,
            baseDelaySeconds: 0.0,
            backoffMultiplier: 1.0,
            sleep: { ns in await sleepCalls.record(ns) }
        )
    }

    private actor SleepCounter {
        var invocations: [UInt64] = []
        func record(_ ns: UInt64) { invocations.append(ns) }
        func snapshot() -> [UInt64] { invocations }
    }

    private actor TimeoutRecorder {
        var values: [TimeInterval] = []
        func record(_ value: TimeInterval) { values.append(value) }
        func snapshot() -> [TimeInterval] { values }
    }

    private static let dummyOKResponse: HTTPURLResponse = HTTPURLResponse(
        url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
    )!

    private static func fakeDownloadedFileURL(name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hf-download-resume-\(UUID().uuidString)-\(name)")
        try Data("stub".utf8).write(to: url)
        return url
    }

    func testDownloadWithResumeSucceedsOnFirstAttempt() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)
        let temp = try Self.fakeDownloadedFileURL(name: "first-attempt")

        let initialCalls = SleepCounter()
        let (localURL, response) = try await HuggingFaceSnapshotDownloader.downloadWithResume(
            request: request,
            policy: policy,
            initialDownload: { req in
                await initialCalls.record(UInt64(req.url?.absoluteString.count ?? 0))
                return (temp, Self.dummyOKResponse)
            },
            resumeDownload: { _ in
                XCTFail("resume should not be invoked when initial download succeeds")
                return (temp, Self.dummyOKResponse)
            }
        )

        XCTAssertEqual(localURL, temp)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let calls = await initialCalls.snapshot()
        XCTAssertEqual(calls.count, 1)
        let sleeps = await counter.snapshot()
        XCTAssertTrue(sleeps.isEmpty, "no backoff sleep expected on first-try success")
        try? FileManager.default.removeItem(at: temp)
    }

    func testDownloadWithResumeUsesResumeDataOnTransientFailure() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)
        let resumeBlob = Data("resume-state-bytes".utf8)
        let temp = try Self.fakeDownloadedFileURL(name: "resume-hit")

        let resumeCalls = SleepCounter()
        let (localURL, _) = try await HuggingFaceSnapshotDownloader.downloadWithResume(
            request: request,
            policy: policy,
            initialDownload: { _ in
                throw URLError(
                    .networkConnectionLost,
                    userInfo: [NSURLSessionDownloadTaskResumeData: resumeBlob]
                )
            },
            resumeDownload: { data in
                XCTAssertEqual(data, resumeBlob, "resume must carry the exact bytes URLSession serialized")
                await resumeCalls.record(UInt64(data.count))
                return (temp, Self.dummyOKResponse)
            }
        )

        XCTAssertEqual(localURL, temp)
        let calls = await resumeCalls.snapshot()
        XCTAssertEqual(calls.count, 1)
        let sleeps = await counter.snapshot()
        XCTAssertEqual(sleeps.count, 1, "one backoff sleep expected between attempts 1 and 2")
        try? FileManager.default.removeItem(at: temp)
    }

    func testDownloadWithResumeRetriesFreshWhenNoResumeDataProvided() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)
        let temp = try Self.fakeDownloadedFileURL(name: "no-resume-fresh")

        let initialCalls = SleepCounter()
        _ = try await HuggingFaceSnapshotDownloader.downloadWithResume(
            request: request,
            policy: policy,
            initialDownload: { req in
                await initialCalls.record(UInt64(req.url?.absoluteString.count ?? 0))
                let count = await initialCalls.snapshot().count
                if count == 1 {
                    throw URLError(.timedOut)
                }
                return (temp, Self.dummyOKResponse)
            },
            resumeDownload: { _ in
                XCTFail("resume must not run when no resume data was captured")
                return (temp, Self.dummyOKResponse)
            }
        )

        let calls = await initialCalls.snapshot()
        XCTAssertEqual(calls.count, 2, "second attempt is a fresh initialDownload when no resume data")
        try? FileManager.default.removeItem(at: temp)
    }

    func testDownloadWithResumeExhaustsAttemptsThenThrowsLast() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)
        let final = URLError(.networkConnectionLost)

        do {
            _ = try await HuggingFaceSnapshotDownloader.downloadWithResume(
                request: request,
                policy: policy,
                initialDownload: { _ in throw URLError(.timedOut) },
                resumeDownload: { _ in throw final }
            )
            XCTFail("expected throw after all attempts fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut, "no resume data ever captured, initial keeps running; last=timedOut")
        }
        let sleeps = await counter.snapshot()
        XCTAssertEqual(sleeps.count, 2, "sleeps=maxAttempts-1 between failing attempts")
    }

    func testDownloadWithResumeRethrowsNonTransientImmediately() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)

        // .cancelled (-999) is programmatic cancel — never retry.
        do {
            _ = try await HuggingFaceSnapshotDownloader.downloadWithResume(
                request: request,
                policy: policy,
                initialDownload: { _ in throw URLError(.cancelled) },
                resumeDownload: { _ in
                    XCTFail("resume must not run on non-transient error")
                    return (URL(fileURLWithPath: "/tmp/x"), Self.dummyOKResponse)
                }
            )
            XCTFail("expected cancellation to propagate")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        let sleeps = await counter.snapshot()
        XCTAssertTrue(sleeps.isEmpty, "non-transient errors skip backoff and skip retry")
    }

    func testDownloadWithResumeRethrowsNonURLErrorImmediately() async throws {
        struct SpecificError: Error, Equatable {}
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 3, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)

        do {
            _ = try await HuggingFaceSnapshotDownloader.downloadWithResume(
                request: request,
                policy: policy,
                initialDownload: { _ in throw SpecificError() },
                resumeDownload: { _ in
                    XCTFail("resume must not run on non-URLError")
                    return (URL(fileURLWithPath: "/tmp/x"), Self.dummyOKResponse)
                }
            )
            XCTFail("expected non-URLError to propagate")
        } catch is SpecificError {
            // expected
        } catch {
            XCTFail("expected SpecificError; got \(error)")
        }
        let sleeps = await counter.snapshot()
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testDownloadWithResumeDeadlineCancelsProgressingInitialDownload() async throws {
        let counter = SleepCounter()
        let policy = Self.makeDownloadRetryPolicyNoDelay(maxAttempts: 1, sleepCalls: counter)
        let request = URLRequest(url: URL(string: "https://huggingface.co/repo/resolve/main/file.safetensors")!)
        let deadline = Date().addingTimeInterval(0.05)
        let started = Date()

        do {
            _ = try await HuggingFaceSnapshotDownloader.downloadWithResume(
                request: request,
                policy: policy,
                deadline: deadline,
                initialDownload: { _ in
                    while !Task.isCancelled {
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    try Task.checkCancellation()
                    throw URLError(.cancelled)
                },
                resumeDownload: { _ in
                    XCTFail("resume must not run when the initial attempt is still progressing")
                    return (URL(fileURLWithPath: "/tmp/x"), Self.dummyOKResponse)
                }
            )
            XCTFail("expected deadline cancellation")
        } catch {
            XCTAssertEqual(error as? AutotuneContextCalibrationError, .deadlineExceeded)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        let sleeps = await counter.snapshot()
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testIsTransientDownloadErrorCoversExpectedSet() {
        let transient: [URLError.Code] = [
            .networkConnectionLost, .timedOut, .notConnectedToInternet,
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
            .resourceUnavailable
        ]
        for code in transient {
            XCTAssertTrue(
                HuggingFaceSnapshotDownloader.isTransientDownloadError(URLError(code)),
                "\(code) should be considered transient"
            )
        }
        let nonTransient: [URLError.Code] = [
            .cancelled, .badURL, .unsupportedURL, .badServerResponse,
            .userAuthenticationRequired, .fileDoesNotExist
        ]
        for code in nonTransient {
            XCTAssertFalse(
                HuggingFaceSnapshotDownloader.isTransientDownloadError(URLError(code)),
                "\(code) should NOT be considered transient"
            )
        }
    }

    func testExtractResumeDataReturnsNilWhenAbsent() {
        let e = URLError(.networkConnectionLost)
        XCTAssertNil(HuggingFaceSnapshotDownloader.extractResumeData(from: e))
    }

    func testExtractResumeDataReturnsBytesWhenPresent() {
        let blob = Data("captured-resume-state".utf8)
        let e = URLError(
            .networkConnectionLost,
            userInfo: [NSURLSessionDownloadTaskResumeData: blob]
        )
        XCTAssertEqual(HuggingFaceSnapshotDownloader.extractResumeData(from: e), blob)
    }

    func testHMACIdentityUsesSeparateDomainsAndSecretFileIs0600() throws {
        let dir = try tempDir()
        let secretURL = dir.appendingPathComponent("autotune-hmac-secret")
        let secret = try AutotuneHMACSecretStore(path: secretURL, randomBytes: { Data(repeating: 7, count: $0) }).loadOrCreate()
        let fingerprint = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15", binaryVersion: "test")
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint)
        let upgraded = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15.1", binaryVersion: "next")
        let upgradedIdentity = HMACIdentity.derive(secret: secret, fingerprint: upgraded)
        let providerIdentity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: "provider-a")
        let providerUpgradeIdentity = HMACIdentity.derive(secret: secret, fingerprint: upgraded, providerID: "provider-a")
        let otherProviderIdentity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: "provider-b")
        let otherLocalIdentity = HMACIdentity.derive(secret: Data(repeating: 8, count: 32), fingerprint: fingerprint)

        XCTAssertNotEqual(identity.diversificationID, identity.cacheIdentityHash)
        XCTAssertEqual(identity.diversificationID, upgradedIdentity.diversificationID)
        XCTAssertEqual(identity.cacheIdentityHash, upgradedIdentity.cacheIdentityHash)
        XCTAssertEqual(providerIdentity.diversificationID, providerUpgradeIdentity.diversificationID)
        XCTAssertNotEqual(providerIdentity.diversificationID, otherProviderIdentity.diversificationID)
        XCTAssertNotEqual(identity.diversificationID, otherLocalIdentity.diversificationID)
        var st = stat()
        XCTAssertEqual(lstat(secretURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    // Locks the 2026-07-03 fix that removed the keychain code path from
    // AutotuneHMACSecretStore.loadOrCreate. Any future refactor that
    // reintroduces `SecItemCopyMatching` / `SecItemAdd` calls against the
    // legacy `live.malibu.provider.autotune` service in this file
    // will fail this test. Keychain access is what caused every
    // auto-updated provider to see a "login keychain password" prompt on
    // interactive autotune runs after a version bump, because the ACL of
    // the keychain item is bound to the specific creating binary's
    // code-signature hash and auto-update replaces the binary.
    func testHMACSecretStoreDoesNotCallKeychainAPIs() {
        // Reflect the file bytes for any lingering keychain-service or
        // account literal so this test tracks the *source*, not just the
        // runtime behaviour. Fixed-string check keeps the invariant tight.
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/macprovider-cli/AutotuneRecommend.swift")
        let source = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        XCTAssertFalse(source.contains("SecItemCopyMatching"), "AutotuneRecommend.swift must not call SecItemCopyMatching — see 2026-07-03 keychain-prompt fix")
        XCTAssertFalse(source.contains("SecItemAdd"), "AutotuneRecommend.swift must not call SecItemAdd — see 2026-07-03 keychain-prompt fix")
        // Note: the legacy service literal `live.malibu.provider.autotune`
        // is intentionally allowed in comments (so operators can grep the
        // source for the name they need to delete via `security` CLI).
        // Only the runtime `kSecAttrService:` binding must not reappear.
        XCTAssertFalse(source.contains("kSecAttrService"), "AutotuneRecommend.swift must not bind kSecAttrService — see 2026-07-03 keychain-prompt fix")
    }

    func testHMACSecretFileRotatesRecoverableRegularFileFailuresAndRejectsSymlink() throws {
        let worldDir = try tempDir()
        let worldURL = worldDir.appendingPathComponent("secret")
        try Data(repeating: 1, count: 32).write(to: worldURL)
        XCTAssertEqual(chmod(worldURL.path, 0o644), 0)
        let worldSecret = try AutotuneHMACSecretStore(path: worldURL, randomBytes: { Data(repeating: 2, count: $0) }).loadOrCreate()
        XCTAssertEqual(worldSecret, Data(repeating: 2, count: 32))
        var st = stat()
        XCTAssertEqual(lstat(worldURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let shortDir = try tempDir()
        let shortURL = shortDir.appendingPathComponent("secret")
        try Data(repeating: 1, count: 31).write(to: shortURL)
        XCTAssertEqual(chmod(shortURL.path, 0o600), 0)
        let shortSecret = try AutotuneHMACSecretStore(path: shortURL, randomBytes: { Data(repeating: 3, count: $0) }).loadOrCreate()
        XCTAssertEqual(shortSecret, Data(repeating: 3, count: 32))

        let symlinkDir = try tempDir()
        let target = symlinkDir.appendingPathComponent("target")
        let linkURL = symlinkDir.appendingPathComponent("secret")
        try Data(repeating: 1, count: 32).write(to: target)
        XCTAssertEqual(chmod(target.path, 0o600), 0)
        XCTAssertEqual(symlink("target", linkURL.path), 0)
        XCTAssertThrowsError(try AutotuneHMACSecretStore(path: linkURL).loadOrCreate())
    }

    func testModelArtifactHashRejectsSymlinkAndHardlink() throws {
        let symlinkDir = try tempDir()
        try Data("model".utf8).write(to: symlinkDir.appendingPathComponent("weights.bin"))
        XCTAssertEqual(symlink("weights.bin", symlinkDir.appendingPathComponent("link.bin").path), 0)
        XCTAssertThrowsError(try ModelArtifactVerifier.canonicalArtifactHash(directory: symlinkDir))

        let hardlinkDir = try tempDir()
        let original = hardlinkDir.appendingPathComponent("weights.bin")
        let hardlink = hardlinkDir.appendingPathComponent("weights-copy.bin")
        try Data("model".utf8).write(to: original)
        guard link(original.path, hardlink.path) == 0 else {
            throw XCTSkip("hardlinks are unavailable on this filesystem")
        }
        XCTAssertThrowsError(try ModelArtifactVerifier.canonicalArtifactHash(directory: hardlinkDir))
    }

    func testModelArtifactHashRejectsControlCharactersInRelativePath() throws {
        let dir = try tempDir()
        try Data("model".utf8).write(to: dir.appendingPathComponent("weights\nmetadata.bin"))

        XCTAssertThrowsError(try ModelArtifactVerifier.canonicalArtifactHash(directory: dir)) { error in
            XCTAssertTrue(String(describing: error).contains("unsafe path"), "\(error)")
        }
    }

    func testSnapshotDownloaderRejectsControlCharactersBeforeDownload() async throws {
        let infoURL = URL(string: "https://huggingface.co/api/models/namespace/model/revision/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?blobs=true")!
        let downloader = HuggingFaceSnapshotDownloader(
            fetch: { request in
                XCTAssertEqual(request.url, infoURL)
                return (
                    Data(#"{"siblings":[{"rfilename":"weights\nmetadata.bin"}]}"#.utf8),
                    HTTPURLResponse(url: infoURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            },
            download: { _ in
                XCTFail("download must not start for an unsafe snapshot path")
                return (
                    URL(fileURLWithPath: "/tmp/unreachable"),
                    HTTPURLResponse(url: infoURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            }
        )

        do {
            try await downloader.downloadSnapshot(
                modelID: "namespace/model",
                revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                to: try tempDir().appendingPathComponent("snapshot", isDirectory: true)
            )
            XCTFail("unsafe snapshot path unexpectedly downloaded")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unsafe HuggingFace path"), "\(error)")
        }
    }

    func testModelArtifactHashIsDeterministicForSameFiles() throws {
        let first = try tempDir()
        let second = try tempDir()
        try Data("a".utf8).write(to: first.appendingPathComponent("a.bin"))
        try Data("b".utf8).write(to: first.appendingPathComponent("b.bin"))
        try Data("b".utf8).write(to: second.appendingPathComponent("b.bin"))
        try Data("a".utf8).write(to: second.appendingPathComponent("a.bin"))

        let firstInspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: first)
        let secondInspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: second)
        XCTAssertEqual(
            firstInspection.sha256,
            secondInspection.sha256
        )
        XCTAssertEqual(firstInspection.sizeBytes, 2)
        XCTAssertEqual(secondInspection.sizeBytes, 2)
    }

    func testModelArtifactHashIncludesHiddenFiles() throws {
        let dir = try tempDir()
        try Data("visible".utf8).write(to: dir.appendingPathComponent("weights.bin"))
        let withoutHidden = try ModelArtifactVerifier.canonicalArtifactHash(directory: dir)
        try Data("hidden".utf8).write(to: dir.appendingPathComponent(".weights.index"))

        XCTAssertNotEqual(withoutHidden, try ModelArtifactVerifier.canonicalArtifactHash(directory: dir))
    }

    func testModelArtifactHashDeadlineStopsLargeFileRead() throws {
        let dir = try tempDir()
        let largeFile = dir.appendingPathComponent("weights.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: largeFile.path, contents: nil))
        let handle = try FileHandle(forWritingTo: largeFile)
        let chunk = Data(repeating: 0x5a, count: 1024 * 1024)
        for _ in 0..<64 {
            try handle.write(contentsOf: chunk)
        }
        try handle.close()
        let deadline = Date().addingTimeInterval(0.002)
        let started = Date()

        XCTAssertThrowsError(try ModelArtifactVerifier.canonicalArtifactHash(directory: dir, deadline: deadline)) { error in
            XCTAssertEqual(error as? AutotuneContextCalibrationError, .deadlineExceeded)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }

    func testCachedArtifactResolverRequiresExactRevisionAndHash() throws {
        let hub = try tempDir()
        let revision = String(repeating: "a", count: 40)
        let snapshot = hub
            .appendingPathComponent("models--namespace--model", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )

        let verified = try CachedModelArtifactResolver(hubRoot: hub).verifiedExistingArtifact(for: row)
        let durable = try CachedModelArtifactResolver(hubRoot: hub).durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        )

        XCTAssertEqual(verified.sha256, expected)
        XCTAssertEqual(verified.modelArgument, durable.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: durable.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))

        try FileManager.default.removeItem(at: snapshot)
        let afterCacheDelete = try CachedModelArtifactResolver(hubRoot: hub).verifiedExistingArtifact(for: row)
        XCTAssertEqual(afterCacheDelete.modelArgument, durable.path)

        var mismatch = row
        mismatch.modelSHA256 = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try CachedModelArtifactResolver(hubRoot: hub).verifiedExistingArtifact(for: mismatch))
    }

    func testResolverForConfigOverlaysYAMLRootAndAdoptsThere() throws {
        let hub = try tempDir()
        let customRoot = try tempDir()
        let revision = String(repeating: "a", count: 40)
        let snapshot = hub
            .appendingPathComponent("models--namespace--model", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        var config = AppConfig.defaults()
        config.modelArtifactRoot = customRoot.path
        var resolver = CachedModelArtifactResolver.forConfig(config)
        resolver.hubRoot = hub
        let verified = try resolver.verifiedExistingArtifact(for: row)
        let expectedDurable = try DurableModelArtifactStore(root: customRoot).artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        )
        XCTAssertEqual(verified.modelArgument, expectedDurable.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDurable.path))
        let defaultResolver = CachedModelArtifactResolver(hubRoot: hub)
        XCTAssertNotEqual(
            defaultResolver.durableRoot.standardizedFileURL.path,
            customRoot.standardizedFileURL.path
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: defaultResolver.durableRoot
                    .appendingPathComponent("namespace--model", isDirectory: true)
                    .path
            )
        )
    }

    func testPrefetchVerifiesOnlyExplicitSignedArtifactWithoutStartingBenchmarkRuntime() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("prefetched-weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("prefetch must not start a provider runtime") },
            prober: RecordingStage1Prober(results: [:]),
            safetySampler: StaticProbeSafetySampler()
        )

        let outcome = try await benchmarker.prefetchArtifacts(
            candidateCatalog: request.candidateCatalog,
            hardware: request.hardware,
            candidateModelIDs: [row.modelID]
        )

        XCTAssertEqual(outcome.matchedModelIDs, [row.modelID])
        XCTAssertEqual(outcome.prefetchedModelIDs, [row.modelID])
        let durable = try resolver.durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        XCTAssertEqual(outcome.artifacts.map(\.path), [durable.path])
        XCTAssertTrue(outcome.diagnostics.isEmpty)
    }

    func testPrefetchRejectsDuplicateSignedRowsBeforeArtifactAcquisition() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        request.candidateCatalog.rows["duplicate-row"] = row
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(
                hubRoot: try tempDir(),
                downloader: HuggingFaceSnapshotDownloader(
                    fetch: { _ in
                        throw AutotuneRecommendError.invalidArtifact("artifact acquisition must not start")
                    },
                    download: { _ in
                        throw AutotuneRecommendError.invalidArtifact("artifact acquisition must not start")
                    }
                )
            ),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("prefetch must not start a provider runtime") },
            prober: RecordingStage1Prober(results: [:]),
            safetySampler: StaticProbeSafetySampler()
        )

        do {
            _ = try await benchmarker.prefetchArtifacts(
                candidateCatalog: request.candidateCatalog,
                hardware: request.hardware,
                candidateModelIDs: [row.modelID]
            )
            XCTFail("duplicate signed rows must fail before artifact acquisition")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("exactly one signed catalog row"))
            XCTAssertTrue(message.contains(modelKey))
            XCTAssertTrue(message.contains("duplicate-row"))
            XCTAssertFalse(message.contains("artifact acquisition must not start"))
        }
    }

    func testPrefetchPreservesMismatchedIncumbentSnapshotWhileAcquiringReplacement() async throws {
        let hub = try tempDir()
        let revision = String(repeating: "c", count: 40)
        let canonical = CachedModelArtifactResolver(hubRoot: hub)
            .snapshotURL(modelID: "namespace/model", revision: revision)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        try Data("incumbent".utf8).write(to: canonical.appendingPathComponent("weights.bin"))

        let expectedDirectory = try tempDir()
        try Data("replacement".utf8).write(to: expectedDirectory.appendingPathComponent("weights.bin"))
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: expectedDirectory)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let downloader = HuggingFaceSnapshotDownloader(
            fetch: { request in
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                ))
                return (Data(#"{"siblings":[{"rfilename":"weights.bin","size":11}]}"#.utf8), response)
            },
            download: { _ in
                let downloaded = FileManager.default.temporaryDirectory
                    .appendingPathComponent("autotune-prefetch-\(UUID().uuidString).bin")
                try Data("replacement".utf8).write(to: downloaded)
                return (
                    downloaded,
                    URLResponse(
                        url: URL(string: "https://example.test/weights.bin")!,
                        mimeType: nil,
                        expectedContentLength: 11,
                        textEncodingName: nil
                    )
                )
            }
        )

        let artifact = try await CachedModelArtifactResolver(hubRoot: hub, downloader: downloader)
            .prefetchedArtifactPreservingExisting(for: row)

        XCTAssertNotEqual(artifact.modelArgument, canonical.path)
        XCTAssertEqual(artifact.sha256, expected)
        XCTAssertEqual(try String(contentsOf: canonical.appendingPathComponent("weights.bin")), "incumbent")
        XCTAssertEqual(
            try String(contentsOf: URL(fileURLWithPath: artifact.modelArgument).appendingPathComponent("weights.bin")),
            "replacement"
        )
    }

    func testVerifiedStagedArtifactPreservingExistingVerifiesHashQualifiedSnapshotWithoutDurableAdoption() throws {
        let hub = try tempDir()
        let durable = try tempDir()
        let revision = String(repeating: "d", count: 40)
        let expectedDirectory = try tempDir()
        try Data("staged-replacement".utf8).write(to: expectedDirectory.appendingPathComponent("weights.bin"))
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: expectedDirectory)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let resolver = CachedModelArtifactResolver(hubRoot: hub, durableRoot: durable)
        let staged = resolver.prefetchSnapshotURL(modelID: row.modelID, revision: revision, sha256: expected)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("staged-replacement".utf8).write(to: staged.appendingPathComponent("weights.bin"))

        let artifact = try resolver.verifiedStagedArtifactPreservingExisting(for: row)
        let durableArtifact = try resolver.durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        )

        XCTAssertEqual(artifact.modelArgument, staged.path)
        XCTAssertEqual(artifact.sha256, expected)
        XCTAssertEqual(try String(contentsOf: staged.appendingPathComponent("weights.bin")), "staged-replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: durableArtifact.path))
    }

    func testVerifiedStagedArtifactPreservingExistingRejectsHashMismatchWithoutDurableAdoption() throws {
        let hub = try tempDir()
        let durable = try tempDir()
        let revision = String(repeating: "e", count: 40)
        let expected = String(repeating: "1", count: 64)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let resolver = CachedModelArtifactResolver(hubRoot: hub, durableRoot: durable)
        let staged = resolver.prefetchSnapshotURL(modelID: row.modelID, revision: revision, sha256: expected)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("unexpected".utf8).write(to: staged.appendingPathComponent("weights.bin"))

        do {
            _ = try resolver.verifiedStagedArtifactPreservingExisting(for: row)
            XCTFail("staged artifact hash mismatch must fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("hash mismatch"))
        }
        let durableArtifact = try resolver.durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: durableArtifact.path))
    }

    func testVerifiedStagedArtifactPreservingExistingRejectsSymlinkedSnapshotAncestor() throws {
        let hub = try tempDir()
        let outside = try tempDir()
        let revision = String(repeating: "f", count: 40)
        let modelRoot = hub.appendingPathComponent("models--namespace--model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: modelRoot.appendingPathComponent("snapshots", isDirectory: true),
            withDestinationURL: outside
        )
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: String(repeating: "2", count: 64),
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )

        do {
            _ = try CachedModelArtifactResolver(hubRoot: hub)
                .verifiedStagedArtifactPreservingExisting(for: row)
            XCTFail("symlinked snapshots ancestor must fail closed")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("symlink in Hugging Face cache path"), message)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func testPrefetchReceiptRejectsCatalogDriftAndBenchmarkNeverDownloadsAfterBinding() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("receipt-weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.candidateCatalogSHA256 = String(repeating: "d", count: 64)
        let outcome = try await AutotuneRecommendationBenchmarker(artifactResolver: resolver).prefetchArtifacts(
            candidateCatalog: request.candidateCatalog,
            hardware: request.hardware,
            candidateModelIDs: [row.modelID]
        )
        let receipt = AutotuneArtifactPrefetchReceipt(
            schemaVersion: AutotuneArtifactPrefetchReceipt.currentSchemaVersion,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            candidateCatalogVersion: request.candidateCatalog.version,
            candidateCatalogPolicyVersion: request.candidateCatalog.policyVersion,
            artifacts: outcome.artifacts
        )
        let bindings = try receipt.validatedArtifacts(
            candidateCatalog: request.candidateCatalog,
            candidateCatalogSHA256: request.candidateCatalogSHA256
        )

        var drifted = request.candidateCatalog
        drifted.rows[modelKey]?.modelRevision = String(repeating: "e", count: 40)
        XCTAssertThrowsError(try receipt.validatedArtifacts(
            candidateCatalog: drifted,
            candidateCatalogSHA256: request.candidateCatalogSHA256
        ))

        try FileManager.default.removeItem(at: URL(fileURLWithPath: try XCTUnwrap(bindings[modelKey]).path))
        let offlineBenchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(
                hubRoot: hub,
                downloader: HuggingFaceSnapshotDownloader(
                    fetch: { _ in throw AutotuneRecommendError.invalidArtifact("downloader must not run after cutover") },
                    download: { _ in throw AutotuneRecommendError.invalidArtifact("downloader must not run after cutover") }
                )
            ),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("runner must not start without receipt bytes") }
        )
        do {
            _ = try await offlineBenchmarker.benchmarks(
                request: request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18_080,
                candidateModelIDs: [row.modelID],
                prefetchedArtifacts: bindings
            )
            XCTFail("cache-only receipt binding must fail when prefetched bytes disappear")
        } catch {
            XCTAssertTrue(String(describing: error).contains("missing pinned snapshot"))
            XCTAssertFalse(String(describing: error).contains("downloader must not run"))
        }
    }

    func testVerifiedArtifactRepairsMismatchedCachedSnapshot() async throws {
        let hub = try tempDir()
        let revision = String(repeating: "b", count: 40)
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: "namespace/model", revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))

        let expectedDir = try tempDir()
        try Data("fresh".utf8).write(to: expectedDir.appendingPathComponent("weights.bin"))
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: expectedDir)
        let row = CandidateCatalog.Row(
            modelID: "namespace/model",
            modelRevision: revision,
            modelSHA256: expected,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )

        let downloader = HuggingFaceSnapshotDownloader(
            fetch: { request in
                let data = Data(#"{"siblings":[{"rfilename":"weights.bin","size":5}]}"#.utf8)
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )
                )
                return (data, response)
            },
            download: { _ in
                let downloaded = FileManager.default.temporaryDirectory
                    .appendingPathComponent("autotune-download-\(UUID().uuidString).bin")
                try Data("fresh".utf8).write(to: downloaded)
                return (downloaded, URLResponse(url: URL(string: "https://example.test/weights.bin")!, mimeType: nil, expectedContentLength: 5, textEncodingName: nil))
            }
        )

        let verified = try await CachedModelArtifactResolver(hubRoot: hub, downloader: downloader)
            .verifiedArtifact(for: row)

        XCTAssertEqual(verified.modelArgument, try resolver.durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        ).path)
        XCTAssertEqual(verified.sha256, expected)
        XCTAssertEqual(try String(contentsOf: snapshot.appendingPathComponent("weights.bin")), "fresh")
    }

    func testBenchmarksDiagnosesRowsSkippedByArtifactHashMismatch() async throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.benchmarks = [:]
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(
                hubRoot: hub,
                downloader: HuggingFaceSnapshotDownloader(
                    fetch: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") },
                    download: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") }
                )
            ),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("runner should not start") }
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("hash mismatch"))
    }

    // Malibu.app onboarding (CLIInstallRunner.ActivityMonitor.autotuneStepDetail)
    // parses these per-model stderr lines; keep the format stable.
    func testSweepProgressLinesKeepTheFormatOnboardingParses() async throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(try XCTUnwrap(row.modelRevision), isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.benchmarks = [:]
        final class Lines: @unchecked Sendable { var all: [String] = [] }
        let lines = Lines()
        var benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(
                hubRoot: hub,
                downloader: HuggingFaceSnapshotDownloader(
                    fetch: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") },
                    download: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") }
                )
            ),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("runner should not start") }
        )
        benchmarker.progress = { lines.all.append($0) }

        _ = try await benchmarker.benchmarks(request: request, targetContext: 4_000, gateTTFTMS: 3_000, replicates: 1, port: 18080)

        let pattern = try NSRegularExpression(
            pattern: #"^paid-yield: \[\d+/\d+\] (downloading\+benchmarking|done|reused cached probe for|skipped) mlx-community/\S+"#
        )
        let perModel = lines.all.filter { $0.hasPrefix("paid-yield: [") }
        XCTAssertFalse(perModel.isEmpty, "\(lines.all)")
        for line in perModel {
            XCTAssertNotNil(pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), line)
        }
    }

    // A catalog model too large for the remaining disk must be diagnosed and
    // skipped like any other unusable candidate, not end the whole sweep
    // (which fails install.sh before its retry loop).
    func testBenchmarksDiagnosesRowsSkippedForInsufficientDiskSpace() async throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        XCTAssertNotNil(request.candidateCatalog.rows[modelKey])
        request.benchmarks = [:]
        var downloader = HuggingFaceSnapshotDownloader(
            fetch: { request in
                let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(#"{"siblings":[{"rfilename":"model.safetensors","size":17000000000}]}"#.utf8), response)
            },
            download: { _ in throw AutotuneRecommendError.invalidStaticJSON("download must not start") }
        )
        downloader.availableDiskBytes = { _ in 2_000_000_000 }
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: try tempDir(), downloader: downloader),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("runner should not start") }
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("not enough free disk space"), diagnostic)
    }

    func testSnapshotDownloaderRejectsMissingAdvertisedSizeBeforeDownload() async throws {
        let infoURL = URL(string: "https://huggingface.co/api/models/namespace/model/revision/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?blobs=true")!
        var downloader = HuggingFaceSnapshotDownloader(
            fetch: { _ in
                (
                    Data(#"{"siblings":[{"rfilename":"weights.bin"}]}"#.utf8),
                    HTTPURLResponse(url: infoURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            },
            download: { _ in
                XCTFail("download must not start without an advertised size")
                throw AutotuneRecommendError.invalidArtifact("unexpected download")
            }
        )
        downloader.freeSpaceReserveBytes = 0

        do {
            try await downloader.downloadSnapshot(
                modelID: "namespace/model",
                revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                to: try tempDir().appendingPathComponent("snapshot", isDirectory: true)
            )
            XCTFail("missing advertised size must fail closed")
        } catch {
            XCTAssertTrue(String(describing: error).contains("missing or invalid advertised size"), "\(error)")
        }
    }

    func testSnapshotDownloaderRejectsActualBytesAboveAdvertisedSize() async throws {
        let infoURL = URL(string: "https://huggingface.co/api/models/namespace/model/revision/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?blobs=true")!
        var downloader = HuggingFaceSnapshotDownloader(
            fetch: { _ in
                (
                    Data(#"{"siblings":[{"rfilename":"weights.bin","size":4}]}"#.utf8),
                    HTTPURLResponse(url: infoURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            },
            download: { _ in
                let downloaded = FileManager.default.temporaryDirectory
                    .appendingPathComponent("underreported-\(UUID().uuidString).bin")
                try Data("12345".utf8).write(to: downloaded)
                return (downloaded, URLResponse(url: infoURL, mimeType: nil, expectedContentLength: 5, textEncodingName: nil))
            }
        )
        downloader.freeSpaceReserveBytes = 0
        downloader.availableDiskBytes = { _ in 1_000_000 }

        do {
            try await downloader.downloadSnapshot(
                modelID: "namespace/model",
                revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                to: try tempDir().appendingPathComponent("snapshot", isDirectory: true)
            )
            XCTFail("actual bytes above the advertised bound must fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("exceeds allowed size"), "\(error)")
        }
    }

    func testDiskAdmissionChecksTemporaryAndDestinationVolumesIndependently() throws {
        var downloader = HuggingFaceSnapshotDownloader()
        let temporary = URL(fileURLWithPath: "/tmp/autotune-urlsession-volume", isDirectory: true)
        let destination = URL(fileURLWithPath: "/Volumes/model-cache/snapshot", isDirectory: true)
        downloader.freeSpaceReserveBytes = 100
        downloader.temporaryDownloadDirectory = { temporary }
        downloader.availableDiskBytes = { url in
            url.path == temporary.path ? 149 : 10_000
        }

        XCTAssertThrowsError(
            try downloader.requireDiskSpace(bytes: [50], modelID: "namespace/model", destination: destination)
        ) { error in
            guard case .insufficientDiskSpace(_, let required, let available) = error as? AutotuneRecommendError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(required, 150)
            XCTAssertEqual(available, 149)
        }

        downloader.availableDiskBytes = { url in
            url.path == destination.path ? 149 : 10_000
        }
        XCTAssertThrowsError(
            try downloader.requireDiskSpace(bytes: [50], modelID: "namespace/model", destination: destination)
        )
    }

    func testBenchmarkRecommendContinuesWhenUnrelatedRowHasArtifactMismatch() async throws {
        let badKey = "meta-llama/llama-3.1-8b-instruct"
        let goodKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: goodKey)
        let badRow = try XCTUnwrap(
            try AutotuneStaticInputs.decodeCandidateCatalog(
                Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
            ).rows[badKey]
        )
        request.candidateCatalog.rows[badKey] = badRow
        request.demandRank.rows[badKey] = try XCTUnwrap(
            try AutotuneStaticInputs.decodeDemandRank(
                Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)
            ).rows[badKey]
        )
        request.rateCard.rows[badKey] = try XCTUnwrap(
            try AutotuneStaticInputs.decodeRateCard(
                Data(AutotuneStaticInputs.bakedRateCardJSON.utf8)
            ).rows[badKey]
        )
        request.benchmarks = [:]

        let hub = try tempDir()
        let badRevision = try XCTUnwrap(badRow.modelRevision)
        let badSnapshot = hub
            .appendingPathComponent("models--mlx-community--Meta-Llama-3.1-8B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(badRevision, isDirectory: true)
        try FileManager.default.createDirectory(at: badSnapshot, withIntermediateDirectories: true)
        try Data("stale-llama".utf8).write(to: badSnapshot.appendingPathComponent("weights.bin"))

        let goodRow = try XCTUnwrap(request.candidateCatalog.rows[goodKey])
        let goodRevision = try XCTUnwrap(goodRow.modelRevision)
        let goodSnapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(goodRevision, isDirectory: true)
        try FileManager.default.createDirectory(at: goodSnapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: goodSnapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[goodKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: goodSnapshot)
        let goodArtifactPath = try durableArtifactPath(
            hubRoot: hub,
            modelID: goodRow.modelID,
            revision: goodRevision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[goodKey]?.modelSHA256)
        )

        let prober = RecordingStage1Prober(results: [
            goodArtifactPath: .feasible(medianTPS: 88, p95TTFTMS: 900)
        ])
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(
                hubRoot: hub,
                downloader: HuggingFaceSnapshotDownloader(
                    fetch: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") },
                    download: { _ in throw AutotuneRecommendError.invalidArtifact("test network unavailable") }
                )
            ),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") }
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[badKey])
        XCTAssertTrue(try XCTUnwrap(outcomes.diagnostics[badKey]).contains("hash mismatch"))
        XCTAssertNotNil(outcomes.benchmarks[goodKey])
        XCTAssertEqual(prober.probedModels, [goodArtifactPath])
        XCTAssertEqual(prober.probedArtifactBindings.count, 1)
        XCTAssertEqual(prober.probedArtifactBindings[0]?.path, goodArtifactPath)
        XCTAssertEqual(
            prober.probedArtifactBindings[0]?.sha256,
            request.candidateCatalog.rows[goodKey]?.modelSHA256
        )
    }

    func testBenchmarksScopesToCandidateModelsWhenFilterProvided() async throws {
        let goodKey = "qwen3-coder-30b-a3b-instruct"
        let skippedKey = "meta-llama/llama-3.1-8b-instruct"
        var request = try makeRequest(modelKey: goodKey)
        let skippedRow = try XCTUnwrap(
            try AutotuneStaticInputs.decodeCandidateCatalog(
                Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
            ).rows[skippedKey]
        )
        request.candidateCatalog.rows[skippedKey] = skippedRow
        request.benchmarks = [:]

        let goodRow = try XCTUnwrap(request.candidateCatalog.rows[goodKey])
        let revision = try XCTUnwrap(goodRow.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[goodKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let artifactPath = try durableArtifactPath(
            hubRoot: hub,
            modelID: goodRow.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[goodKey]?.modelSHA256)
        )

        let prober = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 88, p95TTFTMS: 900)
        ])
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080,
            candidateModelIDs: Set([goodRow.modelID])
        )

        XCTAssertNotNil(outcomes.benchmarks[goodKey])
        XCTAssertNil(outcomes.benchmarks[skippedKey])
        XCTAssertNil(outcomes.diagnostics[skippedKey])
        XCTAssertEqual(prober.probedModels, [artifactPath])
    }

    // #2530 item 1.3: one warm sample must not decide the hard bench gate.
    func testMissesBenchGateFlagsOnlyValidFeasibleGateMisses() throws {
        let request = try makeRequest()
        let row = try XCTUnwrap(request.candidateCatalog.rows["qwen3-coder-30b-a3b-instruct"])
        let gateTTFT = Double(row.benchGate.max4KTTFTMS)
        let gateTPS = row.benchGate.minSustainedTPS
        XCTAssertFalse(AutotuneRecommendationBenchmarker.missesBenchGate(
            .feasible(medianTPS: gateTPS + 1, p95TTFTMS: gateTTFT), row: row
        ))
        XCTAssertTrue(AutotuneRecommendationBenchmarker.missesBenchGate(
            .feasible(medianTPS: gateTPS + 1, p95TTFTMS: gateTTFT + 0.5), row: row
        ))
        XCTAssertTrue(AutotuneRecommendationBenchmarker.missesBenchGate(
            .feasible(medianTPS: gateTPS / 2, p95TTFTMS: 1), row: row
        ))
        XCTAssertFalse(AutotuneRecommendationBenchmarker.missesBenchGate(
            .infeasible(reason: "HTTP 500", nErr: 1), row: row
        ))
        XCTAssertFalse(AutotuneRecommendationBenchmarker.missesBenchGate(
            .feasible(medianTPS: .nan, p95TTFTMS: 1), row: row
        ))
    }

    func testBenchmarksReMeasuresABenchGateMissBeforeRecordingIt() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.benchmarks = [:]
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let gateTTFT = Double(row.benchGate.max4KTTFTMS)
        let tps = row.benchGate.minSustainedTPS * 3
        let probeRequest = request

        func run(_ sequence: [Stage1ProbeResult]) async throws -> (BenchmarkOutcomes, SequencedStage1Prober) {
            let prober = SequencedStage1Prober(results: sequence)
            let benchmarker = AutotuneRecommendationBenchmarker(
                artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
                runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
                prober: prober,
                safetySampler: StaticProbeSafetySampler()
            )
            let outcomes = try await benchmarker.benchmarks(
                request: probeRequest,
                targetContext: 4_000,
                gateTTFTMS: 0,
                replicates: 1,
                port: 18080
            )
            return (outcomes, prober)
        }

        // A miss followed by a clean sample records the clean sample.
        let (recovered, recoveredProber) = try await run([
            .feasible(medianTPS: tps, p95TTFTMS: gateTTFT + 183),
            .feasible(medianTPS: tps, p95TTFTMS: gateTTFT - 100),
        ])
        XCTAssertEqual(recoveredProber.probeCount, 2)
        XCTAssertEqual(recovered.benchmarks[modelKey]?.ttftMS, row.benchGate.max4KTTFTMS - 100)

        // A miss whose re-measure fails keeps the first, real sample.
        let (kept, keptProber) = try await run([
            .feasible(medianTPS: tps, p95TTFTMS: gateTTFT + 183),
            .infeasible(reason: "HTTP 500", nErr: 1),
        ])
        XCTAssertEqual(keptProber.probeCount, 2)
        XCTAssertEqual(kept.benchmarks[modelKey]?.ttftMS, row.benchGate.max4KTTFTMS + 183)

        // A sample inside the gate is not re-measured.
        let (clean, cleanProber) = try await run([
            .feasible(medianTPS: tps, p95TTFTMS: gateTTFT - 100),
        ])
        XCTAssertEqual(cleanProber.probeCount, 1)
        XCTAssertEqual(clean.benchmarks[modelKey]?.ttftMS, row.benchGate.max4KTTFTMS - 100)
    }

    func testBenchmarksEmitsPerModelProgressAndReusesDurableProbeCache() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.benchmarks = [:]
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let artifactPath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let cacheURL = (try tempDir()).appendingPathComponent("autotune-probe-cache.json")
        var progress: [String] = []
        let firstProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 88, p95TTFTMS: 900)
        ])
        let first = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: firstProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            progress: { progress.append($0) },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        )
        let firstOutcomes = try await first.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(firstProber.probedModels, [artifactPath])
        XCTAssertEqual(firstOutcomes.benchmarks[modelKey]?.sustainedTPS, 88)
        XCTAssertTrue(progress.contains(where: { $0.contains("starting 1 eligible") }))
        XCTAssertTrue(progress.contains(where: { $0.contains("downloading+benchmarking") }))
        XCTAssertTrue(progress.contains(where: { $0.contains("done \(row.modelID)") }))

        progress.removeAll()
        let secondProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 1, p95TTFTMS: 9_000)
        ])
        let second = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("cached probe must not start a runner") },
            prober: secondProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            progress: { progress.append($0) },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        )
        let secondOutcomes = try await second.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(secondProber.probedModels, [])
        XCTAssertEqual(secondOutcomes.benchmarks[modelKey]?.sustainedTPS, 88)
        XCTAssertTrue(progress.contains(where: { $0.contains("reused cached probe") }))
        XCTAssertFalse(progress.contains(where: { $0.contains("downloading+benchmarking") }))

        progress.removeAll()
        var bumpedRequest = request
        bumpedRequest.hardware = AutotuneRecommendHardware(
            machine: request.hardware.machine,
            chip: request.hardware.chip,
            memoryGB: request.hardware.memoryGB,
            bandwidthTier: request.hardware.bandwidthTier,
            osVersion: request.hardware.osVersion,
            binaryVersion: "1.8.57",
            diversificationID: request.hardware.diversificationID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )
        let bumpedProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 77, p95TTFTMS: 950)
        ])
        let bumped = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: bumpedProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            progress: { progress.append($0) },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        )
        let bumpedOutcomes = try await bumped.benchmarks(
            request: bumpedRequest,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(bumpedProber.probedModels, [artifactPath])
        XCTAssertEqual(bumpedOutcomes.benchmarks[modelKey]?.sustainedTPS, 77)
        XCTAssertFalse(progress.contains(where: { $0.contains("reused cached probe") }))
        XCTAssertTrue(progress.contains(where: { $0.contains("downloading+benchmarking") }))
    }

    func testProbeCacheDoesNotReuseSwapOrThermalVetoes() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.benchmarks = [:]
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let artifactPath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let cacheURL = (try tempDir()).appendingPathComponent("autotune-probe-cache.json")
        let firstProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 88, p95TTFTMS: 900)
        ])
        let first = try await AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: firstProber,
            safetySampler: CriticalProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        ).benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(firstProber.probedModels, [artifactPath])
        XCTAssertEqual(first.benchmarks[modelKey]?.swapDetected, true)

        let secondProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 40, p95TTFTMS: 1_200)
        ])
        let second = try await AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: secondProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        ).benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(secondProber.probedModels, [artifactPath])
        XCTAssertEqual(second.benchmarks[modelKey]?.sustainedTPS, 40)
        XCTAssertEqual(second.benchmarks[modelKey]?.swapDetected, false)
    }

    func testProbeCacheRejectsStaleOrMismatchedHardware() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.benchmarks = [:]
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let artifactPath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let cacheURL = (try tempDir()).appendingPathComponent("autotune-probe-cache.json")
        let firstProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 88, p95TTFTMS: 900)
        ])
        _ = try await AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: firstProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        ).benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        request.hardware.hardwareIdentityHash = "other-hardware"
        let secondProber = RecordingStage1Prober(results: [
            artifactPath: .feasible(medianTPS: 40, p95TTFTMS: 1_200)
        ])
        let mismatched = try await AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: secondProber,
            safetySampler: StaticProbeSafetySampler(),
            clock: { Self.date("2026-07-02T00:00:00Z") },
            probeCache: AutotuneProbeCacheStore(url: cacheURL, now: { Self.date("2026-07-02T00:00:00Z") })
        ).benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )
        XCTAssertEqual(secondProber.probedModels, [artifactPath])
        XCTAssertEqual(mismatched.benchmarks[modelKey]?.sustainedTPS, 40)
    }

    func testBenchmarkingRethrowsUnexpectedRunnerFailures() async throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let snapshot = hub
            .appendingPathComponent("models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.benchmarks = [:]
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: hub),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("runner failed") }
        )

        do {
            _ = try await benchmarker.benchmarks(
                request: request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18080
            )
            XCTFail("unexpected benchmark infrastructure errors must fail closed")
        } catch AutotuneRecommendError.invalidStaticJSON(let message) {
            XCTAssertEqual(message, "runner failed")
        }
    }

    func testBenchmarkingIncludesListedDonorCompatibleRowsBeforeDonorMode() async throws {
        let modelKey = "qwen3-32b"
        var request = try makeRequest(modelKey: modelKey)
        request.donorMode = false
        request.hardware.bandwidthTier = .a
        request.demandRank.rows[modelKey]?.recommendable = false
        request.candidateCatalog.rows[modelKey]?.runtimeStatus = "listed"
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.benchmarks = [:]
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        // A result that clears the row's bench gate: a miss is probed once
        // more (#2530 item 1.3), which this listed-row test does not exercise.
        let prober = RecordingStage1Prober(results: [
            durablePath: .feasible(medianTPS: row.benchGate.minSustainedTPS + 1,
                                   p95TTFTMS: Double(min(900, row.benchGate.max4KTTFTMS))),
        ])
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNotNil(outcomes.benchmarks[modelKey])
        XCTAssertEqual(prober.probedModels, [durablePath])
    }

    func testProbeSafetyAssessmentFailsClosedOnUnavailableTelemetry() {
        // Whole-series unknown pressure => fail closed (matches the prior
        // nil-fail-closed contract). All-unknown thermal also throttles.
        let unavailable = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .unknown, thermalState: nil),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: nil),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: nil),
        ])
        XCTAssertTrue(unavailable.swapDetected)
        XCTAssertTrue(unavailable.thermalThrottleDetected)
        XCTAssertFalse(unavailable.swapObservedUnderLoad)

        // Healthy series: sustained normal pressure, benign thermal.
        let safe = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .fair),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
        ])
        XCTAssertFalse(safe.swapDetected)
        XCTAssertFalse(safe.thermalThrottleDetected)
        XCTAssertFalse(safe.swapObservedUnderLoad)
    }

    func testProbeSafetyAssessmentDetectsSustainedCriticalThrash() {
        // #742's real incident: a genuinely thrashing node holds CRITICAL
        // memory pressure across the probe => hard swap veto.
        let thrash = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .warning, thermalState: .fair),
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
        ])
        XCTAssertTrue(thrash.swapDetected)
    }

    func testProbeSafetyAssessmentDoesNotBlockIncidentalPressureOn8GB() {
        // 8 GB Mac running the smallest model: mostly normal pressure with a
        // single transient WARNING blip. This must NOT be read as thrash, so
        // llama-3.2-3b stays paid-eligible (the growth-blocker fix).
        let incidental = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .warning, thermalState: .fair),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
        ])
        XCTAssertFalse(incidental.swapDetected)
        XCTAssertFalse(incidental.swapObservedUnderLoad)
    }

    func testProbeSafetyAssessmentFlagsAdvisoryOnWarningMajority() {
        // Sustained WARNING majority (no critical majority): do not block, but
        // flag the advisory observation for operators / telemetry.
        let warned = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .warning, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .warning, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .warning, thermalState: .nominal),
        ])
        XCTAssertFalse(warned.swapDetected)
        XCTAssertTrue(warned.swapObservedUnderLoad)
    }

    func testProbeSafetyAssessmentSingleTransientUnknownDoesNotBlock() {
        // A lone unknown reading amid healthy samples must not fail closed.
        let transient = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
        ])
        XCTAssertFalse(transient.swapDetected)
    }

    func testProbeSafetyAssessmentShortProbeSustainedCriticalStillBlocks() {
        // Round-1 audit fix (MEDIUM): a short probe that yields only the two
        // synchronous samples must still veto when both read CRITICAL — the old
        // >= 3 total-sample floor let this fail open.
        let shortThrash = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
        ])
        XCTAssertTrue(shortThrash.swapDetected)
    }

    func testProbeSafetyAssessmentLoneCriticalSpikeDoesNotBlock() {
        // A single incidental CRITICAL reading among healthy samples is not
        // sustained thrash (requires >= 2 critical), so it must not block.
        let spike = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
        ])
        XCTAssertFalse(spike.swapDetected)
    }

    func testProbeSafetyAssessmentTransientThermalThrottleDoesNotBlock() {
        // #1269: the install-time probe runs while the Mac is hot from
        // unpacking/verifying/signing, so a lone transient throttle amid a benign
        // fair/nominal oscillation must NOT trip the hard thermal veto — otherwise
        // a perfectly capable Mac is rolled back at upgrade. Requires >= 2 throttling
        // AND a majority, so this single .serious blip stays paid-eligible.
        let transient = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .fair),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal),
        ])
        XCTAssertFalse(transient.thermalThrottleDetected)
    }

    func testProbeSafetyAssessmentSustainedThermalThrottleStillBlocks() {
        // A genuinely thermally-throttled node (sustained .serious/.critical
        // majority) must still hard-block the paid path — the veto is preserved,
        // only the single-transient-sample trigger is removed.
        let throttled = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .critical),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .fair),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
        ])
        XCTAssertTrue(throttled.thermalThrottleDetected)
    }

    func testProbeSafetyAssessmentShortProbeSustainedThermalStillBlocks() {
        // Mirror the swap short-probe fix: two synchronous samples both throttling
        // must still veto (no >= 3 total-sample floor).
        let shortThrottle = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
        ])
        XCTAssertTrue(shortThrottle.thermalThrottleDetected)
    }

    func testProbeSafetyAssessmentUnknownThermalDoesNotDiluteThrottleMajority() {
        // .unknown thermal readings must not dilute the denominator: two throttling
        // among many unknown is a majority of the READABLE thermal samples => veto.
        let throttled = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: nil),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: nil),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .critical),
            ProbeSafetySample(pressureLevel: .normal, thermalState: nil),
        ])
        XCTAssertTrue(throttled.thermalThrottleDetected)
    }

    func testProbeSafetyAssessmentLoneThermalSpikeAmidUnknownDoesNotBlock() {
        // A single throttling sample among otherwise-unreadable thermal states is
        // not sustained (needs >= 2), so it must not veto — and the lone readable
        // throttle must not fail-closed just because the rest are unreadable.
        let spike = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .normal, thermalState: nil),
            ProbeSafetySample(pressureLevel: .normal, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .normal, thermalState: nil),
        ])
        XCTAssertFalse(spike.thermalThrottleDetected)
    }

    func testProbeSafetyAssessmentUnknownDoesNotDiluteCriticalMajority() {
        // Round-1 audit fix (MEDIUM): .unknown readings must not dilute the
        // denominator. Two CRITICAL among many UNKNOWN is a critical majority of
        // the READABLE samples and must veto (the old raw-count denominator let
        // this fail open).
        let diluted = ProbeSafetyAssessment.assess(samples: [
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .critical, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: .serious),
            ProbeSafetySample(pressureLevel: .unknown, thermalState: .serious),
        ])
        XCTAssertTrue(diluted.swapDetected)
    }

    func testBothMarketFallbacksProduceLowConfidence() throws {
        var request = try makeRequest()
        request.warnings = [.rateCardFallbackUsed, .demandRankFallbackUsed]

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.candidates.first?.confidence, "low")
    }

    func testStaleMarketInputsProduceLowConfidence() throws {
        var request = try makeRequest()
        request.warnings = [.candidateCatalogStale]

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.candidates.first?.confidence, "low")
    }

    func testStatusStaleHelperComparesStoredAndCurrentState() async throws {
        let dir = try tempDir()
        let secretURL = dir.appendingPathComponent("secret")
        try Data(repeating: 9, count: 32).write(to: secretURL)
        XCTAssertEqual(chmod(secretURL.path, 0o600), 0)
        let stateURL = dir.appendingPathComponent("last-recommendation.json")
        try Data("""
        {"generated_at":"2026-07-01T00:00:00Z","rate_card_version":"old","demand_rank_version":"published-2026-07-07-p2-qwen3-8b","candidate_catalog_version":"published-2026-07-07-p2-qwen3-8b","candidate_catalog_sha256":"old","benchmark_id":"bench-1","benchmark_generated_at":"2026-07-01T00:00:00Z","binary_version":"test","hardware_identity_hash":"old","recommended_model":"qwen3-coder-30b-a3b-instruct"}
        """.utf8).write(to: stateURL)
        let staticInputs = AutotuneStaticInputs(
            fetch: { _ in throw AutotuneRecommendError.invalidStaticJSON("offline") },
            now: { Self.date("2026-07-02T00:00:00Z") }
        )
        let fingerprint = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15", binaryVersion: "test")

        let staleSince = await StatusCommand.staleRecommendationSince(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            hmacSecretURL: secretURL,
            stateURL: stateURL,
            now: Self.date("2026-07-02T00:00:00Z")
        )

        XCTAssertEqual(staleSince, Optional(Self.date("2026-07-01T00:00:00Z")))
    }

    func testIsStaleDetectsCLIVersionOnlyChange() throws {
        let generatedAt = Self.date("2026-07-01T00:00:00Z")
        let stored = LastRecommendationState(
            generatedAt: generatedAt,
            rateCardVersion: "rate-1",
            demandRankVersion: "demand-1",
            candidateCatalogVersion: "catalog-1",
            candidateCatalogSHA256: "catalog-sha-1",
            benchmarkID: "bench-1",
            benchmarkGeneratedAt: generatedAt,
            binaryVersion: "1.8.55",
            hardwareIdentityHash: "hw-1",
            recommendedModel: "meta-llama/llama-3.2-3b-instruct"
        )
        var current = stored
        current.binaryVersion = "1.8.56"

        XCTAssertTrue(RecommendationStateStore.isStale(
            stored: stored,
            current: current,
            now: generatedAt
        ))
    }

    func testIsStaleDetectsCompatibilityInputChanges() throws {
        let generatedAt = Self.date("2026-07-01T00:00:00Z")
        let stored = LastRecommendationState(
            generatedAt: generatedAt,
            rateCardVersion: "rate-1",
            demandRankVersion: "demand-1",
            candidateCatalogVersion: "catalog-1",
            candidateCatalogSHA256: "catalog-sha-1",
            benchmarkID: "bench-1",
            benchmarkGeneratedAt: generatedAt,
            binaryVersion: "1.8.55",
            hardwareIdentityHash: "hw-1",
            recommendedModel: "meta-llama/llama-3.2-3b-instruct"
        )

        var catalogDigestChanged = stored
        catalogDigestChanged.candidateCatalogSHA256 = "catalog-sha-2"
        XCTAssertTrue(RecommendationStateStore.isStale(stored: stored, current: catalogDigestChanged, now: generatedAt))

        var hardwareChanged = stored
        hardwareChanged.hardwareIdentityHash = "hw-2"
        XCTAssertTrue(RecommendationStateStore.isStale(stored: stored, current: hardwareChanged, now: generatedAt))

        var catalogVersionChanged = stored
        catalogVersionChanged.candidateCatalogVersion = "catalog-2"
        XCTAssertTrue(RecommendationStateStore.isStale(stored: stored, current: catalogVersionChanged, now: generatedAt))
    }

    func testStatusStaleHelperMarksStoredStateStaleWhenSecretCannotBeReused() async throws {
        let dir = try tempDir()
        let secretURL = dir.appendingPathComponent("secret")
        try Data(repeating: 9, count: 32).write(to: secretURL)
        XCTAssertEqual(chmod(secretURL.path, 0o644), 0)
        let stateURL = dir.appendingPathComponent("last-recommendation.json")
        try Data("""
        {"generated_at":"2026-07-01T00:00:00Z","rate_card_version":"baked-2026-07-03","demand_rank_version":"published-2026-07-07-p2-qwen3-8b","candidate_catalog_version":"published-2026-07-07-p2-qwen3-8b","candidate_catalog_sha256":"old","benchmark_id":"bench-1","benchmark_generated_at":"2026-07-01T00:00:00Z","binary_version":"test","hardware_identity_hash":"old","recommended_model":"qwen3-coder-30b-a3b-instruct"}
        """.utf8).write(to: stateURL)
        let staticInputs = AutotuneStaticInputs(
            fetch: { _ in throw AutotuneRecommendError.invalidStaticJSON("offline") },
            now: { Self.date("2026-07-02T00:00:00Z") }
        )
        let fingerprint = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15", binaryVersion: "test")

        let staleSince = await StatusCommand.staleRecommendationSince(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            hmacSecretURL: secretURL,
            stateURL: stateURL,
            now: Self.date("2026-07-02T00:00:00Z")
        )

        XCTAssertEqual(staleSince, Optional(Self.date("2026-07-01T00:00:00Z")))
    }

    func testStatusFreshnessUsesConfiguredProviderIDIdentity() async throws {
        let dir = try tempDir()
        let secretURL = dir.appendingPathComponent("secret")
        let secret = Data(repeating: 9, count: 32)
        try secret.write(to: secretURL)
        XCTAssertEqual(chmod(secretURL.path, 0o600), 0)
        let stateURL = dir.appendingPathComponent("last-recommendation.json")
        let staticInputs = AutotuneStaticInputs(
            fetch: { _ in throw AutotuneRecommendError.invalidStaticJSON("offline") },
            now: { Self.date("2026-07-02T00:00:00Z") }
        )
        let fingerprint = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15", binaryVersion: "test")
        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: "provider-a")
        try Data("""
        {"generated_at":"2026-07-02T00:00:00Z","rate_card_version":"baked-2026-07-07-p2-drift","demand_rank_version":"published-2026-07-10-catalog-recovery-v1","candidate_catalog_version":"published-2026-07-10-catalog-recovery-v1","candidate_catalog_sha256":"\(catalogSHA)","benchmark_id":"bench-1","benchmark_generated_at":"2026-07-02T00:00:00Z","binary_version":"test","hardware_identity_hash":"\(identity.cacheIdentityHash)","recommended_model":"qwen3-coder-30b-a3b-instruct"}
        """.utf8).write(to: stateURL)

        let staleSince = await StatusCommand.staleRecommendationSince(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            providerID: "provider-a",
            hmacSecretURL: secretURL,
            stateURL: stateURL,
            now: Self.date("2026-07-02T00:00:00Z")
        )
        let staleWithDifferentProvider = await StatusCommand.staleRecommendationSince(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            providerID: "provider-b",
            hmacSecretURL: secretURL,
            stateURL: stateURL,
            now: Self.date("2026-07-02T00:00:00Z")
        )

        // Offline transport uses baked catalog fallback, which blocks network
        // evidence freshness even when the stored SHA matches baked (#582).
        XCTAssertEqual(staleSince, Optional(Self.date("2026-07-02T00:00:00Z")))
        XCTAssertEqual(staleWithDifferentProvider, Optional(Self.date("2026-07-02T00:00:00Z")))
    }

    func testFreshnessTrustBlockIsDistinctFromOrdinaryStaleness() async throws {
        let dir = try tempDir()
        let secretURL = dir.appendingPathComponent("secret")
        let secret = Data(repeating: 9, count: 32)
        try secret.write(to: secretURL)
        XCTAssertEqual(chmod(secretURL.path, 0o600), 0)
        let stateURL = dir.appendingPathComponent("last-recommendation.json")
        let fingerprint = MachineFingerprint(ramGB: 64, chip: "Apple M4 Pro", osVersion: "macOS 15", binaryVersion: "test")
        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: "provider-a")
        let catalogBytes = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalogBytes)
        try Data("""
        {"generated_at":"2026-07-02T00:00:00Z","rate_card_version":"baked-2026-07-07-p2-drift","demand_rank_version":"published-2026-07-10-catalog-recovery-v1","candidate_catalog_version":"published-2026-07-10-catalog-recovery-v1","candidate_catalog_sha256":"\(catalogSHA)","benchmark_id":"bench-1","benchmark_generated_at":"2026-07-02T00:00:00Z","binary_version":"test","hardware_identity_hash":"\(identity.cacheIdentityHash)","recommended_model":"qwen3-coder-30b-a3b-instruct"}
        """.utf8).write(to: stateURL)
        let signature = Data(repeating: 0, count: 64).base64EncodedString()
        let sidecar = Data("{\"key_id\":\"\(AutotuneStaticInputs.keyID)\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        let olderDemand = Data(AutotuneStaticInputs.bakedDemandRankJSON
            .replacingOccurrences(of: "2026-07-10T19:00:00Z", with: "2026-07-07T12:00:00Z")
            .utf8)
        let explicitProvenanceCatalog = AutotuneStaticInputs.bakedCandidateCatalogJSON
            .replacingOccurrences(
                of: "\"bench_gate\":{\"min_sustained_tps\":",
                with: "\"bench_gate\":{\"provenance\":{\"source\":\"legacy_unverified\",\"notes\":\"freshness fixture\"},\"min_sustained_tps\":"
            )
        let olderCatalog = Data(explicitProvenanceCatalog
            .replacingOccurrences(of: "2026-07-10T19:00:00Z", with: "2026-07-07T12:00:00Z")
            .utf8)
        let staticInputs = AutotuneStaticInputs(
            fetch: { url in
                if url.path.hasSuffix(".sig") { return sidecar }
                if url.path.hasSuffix("/demand-rank") {
                    return olderDemand
                }
                if url.path.hasSuffix("/autotune-candidates") { return olderCatalog }
                throw AutotuneRecommendError.invalidStaticJSON("offline")
            },
            verifySignature: { _, _ in true },
            now: { Self.date("2026-07-15T00:00:00Z") }
        )

        let status = await RecommendationFreshnessChecker(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            providerID: "provider-a",
            hmacSecretURL: secretURL,
            stateURL: stateURL,
            now: Self.date("2026-07-15T00:00:00Z")
        ).status()

        XCTAssertEqual(
            status,
            .trustBlocked(
                Optional(Self.date("2026-07-02T00:00:00Z")),
                [
                    .candidateCatalogFallbackUsed,
                    .candidateCatalogUpdateRequired,
                    .demandRankUpdateRequired,
                ]
            )
        )

        let missingStateStatus = await RecommendationFreshnessChecker(
            staticInputs: staticInputs,
            fingerprint: fingerprint,
            providerID: "provider-a",
            hmacSecretURL: secretURL,
            stateURL: dir.appendingPathComponent("missing-recommendation.json"),
            now: Self.date("2026-07-15T00:00:00Z")
        ).status()

        XCTAssertEqual(
            missingStateStatus,
            .trustBlocked(
                nil,
                [
                    .candidateCatalogFallbackUsed,
                    .candidateCatalogUpdateRequired,
                    .demandRankUpdateRequired,
                ]
            )
        )
    }

    // MARK: - Rate-card recommendation gates + swap tolerance

    func testRecommendationUsesDefaultTierWhenSpecificRateCardRowIsMissing() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.rateCard.rows.removeValue(forKey: modelKey)
        request.rateCard.rows["default"] = RateCardProjection.Row(
            promptRatePerMtok: 500_000,
            completionRatePerMtok: 1_000_000,
            providerShareBPS: 9_000,
            globalMultiplierPPM: 1_000_000
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, modelKey)
        XCTAssertEqual(result.selectedCandidate?.catalogKey, modelKey)
        XCTAssertTrue(result.warnings.contains(.rateCardDefaultTierUsed))
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
        let candidate = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == modelKey })
        XCTAssertTrue(candidate.eligible)
        XCTAssertEqual(candidate.model, modelKey)
        XCTAssertEqual(candidate.confidence, "low")
        XCTAssertEqual(result.selectedCandidate?.confidence, "low")
        XCTAssertEqual(candidate.promptRateUSDPerMillionTokens, 0.5)
        XCTAssertEqual(candidate.completionRateUSDPerMillionTokens, 1.0)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let jsonCandidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        XCTAssertEqual(jsonCandidate["confidence"] as? String, "low")
    }

    func testRecommendationNoDefaultTierWarningWhenSpecificRowPresent() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())
        XCTAssertFalse(result.warnings.contains(.rateCardDefaultTierUsed))
    }

    func testSwapDetectedHardBlocksPaidEligibilityAndEmitsWarning() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        // Flip swap flag on the existing feasible benchmark fixture.
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.swapDetected = true
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        // #742 / SPEC-023 v0.7: swap is a paid-path hard veto.
        XCTAssertNil(result.recommendedModel, "swap_detected must disqualify paid recommendation")
        XCTAssertNotEqual(result.recommendedModel, modelKey)
        XCTAssertTrue(result.warnings.contains(.swapObservedUnderLoad))
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(
            result.allCandidates.contains { $0.catalogKey == modelKey && !$0.eligible && $0.why.localizedCaseInsensitiveContains("swap") }
        )
        XCTAssertTrue(result.humanTranscript().localizedCaseInsensitiveContains("swap"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let jsonCandidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(jsonCandidate["explanation"] as? [String: Any])
        let health = try XCTUnwrap(explanation["local_health"] as? [String: Any])
        XCTAssertEqual(explanation["warning_state"] as? String, "blocked")
        XCTAssertEqual(explanation["lost_reason"] as? String, "swap_observed_under_load")
        XCTAssertEqual(health["warnings"] as? [String], ["swap_observed_under_load"])
    }

    func testUnavailableRateCardInputExplainsNonEarningRecommendation() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.rateCard.rows = [:]

        let result = AutotuneRecommendEngine().recommend(request)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let jsonCandidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(jsonCandidate["explanation"] as? [String: Any])
        let rate = try XCTUnwrap(explanation["rate_signal"] as? [String: Any])

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertEqual(jsonCandidate["model"] as? String, modelKey)
        XCTAssertEqual(explanation["warning_state"] as? String, "blocked")
        XCTAssertEqual(explanation["lost_reason"] as? String, "rate_card_unavailable")
        XCTAssertEqual(rate["provider_share_bps"] as? Int, 0)
        XCTAssertEqual(rate["provider_completion_payout_usd_per_million_tokens"] as? Double, 0)
    }

    func testUnavailableDemandInputExplainsNonEarningRecommendation() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.demandRank.rows = [:]

        let result = AutotuneRecommendEngine().recommend(request)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let jsonCandidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(jsonCandidate["explanation"] as? [String: Any])
        let demand = try XCTUnwrap(explanation["demand_signal"] as? [String: Any])
        let earning = try XCTUnwrap(explanation["earning_potential"] as? [String: Any])

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertEqual(jsonCandidate["model"] as? String, modelKey)
        XCTAssertEqual(explanation["warning_state"] as? String, "blocked")
        XCTAssertEqual(explanation["lost_reason"] as? String, "demand_signal_unavailable")
        XCTAssertEqual(demand["weight"] as? Double, 0)
        XCTAssertEqual(demand["recommendable"] as? Bool, false)
        XCTAssertEqual(demand["supply_deficit_multiplier"] as? Double, 0)
        XCTAssertEqual(earning["score"] as? Double, 0)
    }

    func testMissingBenchmarkExplainsThroughputUnavailable() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        request.benchmarks = [:]

        let result = AutotuneRecommendEngine().recommend(request)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.jsonString().utf8)) as? [String: Any])
        let candidate = try XCTUnwrap((root["candidates"] as? [[String: Any]])?.first)
        let explanation = try XCTUnwrap(candidate["explanation"] as? [String: Any])

        XCTAssertNil(result.recommendedModel)
        XCTAssertEqual(candidate["model"] as? String, modelKey)
        XCTAssertEqual(explanation["warning_state"] as? String, "blocked")
        XCTAssertEqual(explanation["lost_reason"] as? String, "benchmark_unavailable")
        XCTAssertEqual(explanation["throughput_source"] as? String, "unavailable")
        XCTAssertEqual(explanation["measured_tps"] as? Double, 0)
    }

    /// AC-1/AC-2/AC-5 for #742: replay the recorded 2026-07-23 M5/32 GB
    /// production benchmark. The swapping qwen3-coder-30b row must never win.
    func testM5_32GB_2026_07_23FixtureNeverRecommendsSwappingQwenCoder() throws {
        var request = try makeMultiCandidateRequest(modelKeys: [
            "qwen3-coder-30b-a3b-instruct",
            "openai/gpt-oss-20b",
            "qwen3-8b",
            "meta-llama/llama-3.2-3b-instruct",
        ])
        request.hardware = AutotuneRecommendHardware(
            machine: "Mac16,12",
            chip: "Apple M5",
            memoryGB: 32,
            bandwidthTier: .c,
            osVersion: "Version 26.5 (Build 25F71)",
            binaryVersion: "1.8.60",
            diversificationID: "fixture-div-2026-07-23",
            hardwareIdentityHash: "fixture-hw-2026-07-23"
        )
        let generatedAt = Self.date("2026-07-23T12:00:00Z")
        request.generatedAt = generatedAt

        // Recorded production row that selected the live incident model.
        request.benchmarks["qwen3-coder-30b-a3b-instruct"] = try fixtureBenchmark(
            modelKey: "qwen3-coder-30b-a3b-instruct",
            request: request,
            sustainedTPS: 13.452081348183558,
            ttftMS: 10_995,
            swapDetected: true,
            generatedAt: generatedAt
        )
        // Next-best measured row on the same Mac after the hand-switch (no swap).
        request.benchmarks["openai/gpt-oss-20b"] = try fixtureBenchmark(
            modelKey: "openai/gpt-oss-20b",
            request: request,
            sustainedTPS: 30.5,
            ttftMS: 3_423,
            swapDetected: false,
            generatedAt: generatedAt
        )
        // Smaller rows that fit 32 GB and clear swap — present so the engine
        // has non-swapping paid alternatives if gpt-oss is unavailable.
        request.benchmarks["qwen3-8b"] = try fixtureBenchmark(
            modelKey: "qwen3-8b",
            request: request,
            sustainedTPS: 40.0,
            ttftMS: 1_200,
            swapDetected: false,
            generatedAt: generatedAt
        )
        request.benchmarks["meta-llama/llama-3.2-3b-instruct"] = try fixtureBenchmark(
            modelKey: "meta-llama/llama-3.2-3b-instruct",
            request: request,
            sustainedTPS: 60.0,
            ttftMS: 400,
            swapDetected: false,
            generatedAt: generatedAt
        )

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNotEqual(result.recommendedModel, "qwen3-coder-30b-a3b-instruct")
        XCTAssertNotNil(result.recommendedModel, "at least one non-swapping paid row must remain eligible")
        let qwen = try XCTUnwrap(result.allCandidates.first { $0.catalogKey == "qwen3-coder-30b-a3b-instruct" })
        XCTAssertFalse(qwen.eligible)
        XCTAssertTrue(qwen.why.localizedCaseInsensitiveContains("swap"))
    }

    /// AC-4: when every paid row swaps, fall to donor mode with swap named.
    func testAllSwappingPaidRowsFallToDonorWithSwapReason() throws {
        var request = try makeRequest(modelKey: "qwen3-coder-30b-a3b-instruct")
        request.hardware = AutotuneRecommendHardware(
            machine: "Mac-test",
            chip: "Apple M5",
            memoryGB: 32,
            bandwidthTier: .c,
            osVersion: "macOS 15",
            binaryVersion: "test-bin",
            diversificationID: "diversification",
            hardwareIdentityHash: "hardware"
        )
        var benchmark = try XCTUnwrap(request.benchmarks["qwen3-coder-30b-a3b-instruct"])
        benchmark.swapDetected = true
        benchmark.sustainedTPS = 13.452081348183558
        benchmark.ttftMS = 10_995
        request.benchmarks["qwen3-coder-30b-a3b-instruct"] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(result.warnings.contains(.swapObservedUnderLoad))
        XCTAssertTrue(result.humanTranscript().contains("donor mode only"))
        XCTAssertTrue(result.humanTranscript().localizedCaseInsensitiveContains("swap"))
    }

    func testThermalThrottleStillHardBlocksEligibility() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.thermalThrottleDetected = true
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel, "v1.7.6: thermal throttle stays a hard-block (TPS reading unreliable)")
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
    }

    func testDonorModeInheritsSwapRelaxation() throws {
        var request = try makeRequest(modelKey: "qwen3-32b")
        request.donorMode = true
        request.hardware.bandwidthTier = .a
        var benchmark = try XCTUnwrap(request.benchmarks["qwen3-32b"])
        benchmark.swapDetected = true
        request.benchmarks["qwen3-32b"] = benchmark

        XCTAssertTrue(AutotuneRecommendEngine.donorModeAdmitted(
            modelKey: "qwen3-32b",
            candidate: request.candidateCatalog.rows["qwen3-32b"],
            request: request
        ))
    }

    func testDonorModeStillRejectsThermalThrottle() throws {
        var request = try makeRequest(modelKey: "qwen3-32b")
        request.donorMode = true
        request.hardware.bandwidthTier = .a
        var benchmark = try XCTUnwrap(request.benchmarks["qwen3-32b"])
        benchmark.thermalThrottleDetected = true
        request.benchmarks["qwen3-32b"] = benchmark

        XCTAssertFalse(AutotuneRecommendEngine.donorModeAdmitted(
            modelKey: "qwen3-32b",
            candidate: request.candidateCatalog.rows["qwen3-32b"],
            request: request
        ))
    }

    // MARK: - Signed catalog TPS + TTFT advisory parity

    func testTPSBelowSignedCatalogGateWarnsWithoutBlockingRecommendation() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        let minimum = try XCTUnwrap(request.candidateCatalog.rows[modelKey]).benchGate.minSustainedTPS
        benchmark.sustainedTPS = minimum.nextDown
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, modelKey)
        XCTAssertTrue(result.warnings.contains(.tpsBelowGate))
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(
            try XCTUnwrap(result.allCandidates.first { $0.catalogKey == modelKey }).why
                .contains("below advisory catalog target")
        )
    }

    func testTTFTAboveSignedCatalogGateWarnsWithoutBlockingRecommendation() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        let maximum = try XCTUnwrap(request.candidateCatalog.rows[modelKey]).benchGate.max4KTTFTMS
        benchmark.ttftMS = maximum + 1
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, modelKey)
        XCTAssertTrue(result.warnings.contains(.ttftAboveGate))
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(
            try XCTUnwrap(result.allCandidates.first { $0.catalogKey == modelKey }).why
                .contains("exceeds advisory catalog target")
        )
    }

    func testTPSAndTTFTSignedCatalogGateMissesWarnWithoutBlockingRecommendation() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let candidate = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.sustainedTPS = candidate.benchGate.minSustainedTPS.nextDown
        benchmark.ttftMS = candidate.benchGate.max4KTTFTMS + 1
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, modelKey)
        XCTAssertTrue(result.warnings.contains(.tpsBelowGate))
        XCTAssertTrue(result.warnings.contains(.ttftAboveGate))
        XCTAssertEqual(result.selectedCandidate?.tokensPerSecond, (benchmark.sustainedTPS * 1_000_000).rounded() / 1_000_000)
        XCTAssertFalse(result.warnings.contains(.noEligibleModel))
    }

    func testSignedCatalogGateBoundariesAreInclusiveLikeCoordinator() throws {
        var request = try makeRequest()
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let candidate = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        var benchmark = try XCTUnwrap(request.benchmarks[modelKey])
        benchmark.sustainedTPS = candidate.benchGate.minSustainedTPS
        benchmark.ttftMS = candidate.benchGate.max4KTTFTMS
        request.benchmarks[modelKey] = benchmark

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertEqual(result.recommendedModel, modelKey)
    }

    func testDonorModeAlsoTreatsSignedCatalogGateFailuresAsAdvisory() throws {
        var request = try makeRequest(modelKey: "qwen3-32b")
        request.donorMode = true
        request.hardware.bandwidthTier = .a
        var benchmark = try XCTUnwrap(request.benchmarks["qwen3-32b"])
        // Below TPS gate + above TTFT ceiling for qwen3-32b.
        benchmark.sustainedTPS = 1
        benchmark.ttftMS = 100_000
        request.benchmarks["qwen3-32b"] = benchmark

        XCTAssertTrue(AutotuneRecommendEngine.donorModeAdmitted(
            modelKey: "qwen3-32b",
            candidate: request.candidateCatalog.rows["qwen3-32b"],
            request: request
        ))
    }

    // MARK: - Stage1 probe timeout + BenchmarkOutcomes diagnostics (v1.7.5)

    func testStage1ProberDefaultIdleTimeoutIsSafeForLargePrefill() {
        // Regression guard: v1.7.4 shipped with `TimeInterval(maxTokens)` = 64s,
        // which idle-timed-out on M-Base 30B-MoE + 3200-token probes before the
        // first byte arrived. Any value < 200s would re-introduce that bug.
        XCTAssertGreaterThanOrEqual(Stage1Prober.defaultProbeIdleTimeoutSec, 200)
    }

    func testStage1ProberClampsSubSecondTimeoutToOne() {
        // The `max(1, ...)` clamp guards the URLRequest contract (timeoutInterval
        // must be > 0). Cover the boundary explicitly.
        let clamped = Stage1Prober(probeIdleTimeoutSec: 0)
        // Cannot inspect private storage; instead assert Mirror shows the clamp.
        let mirror = Mirror(reflecting: clamped)
        let stored = mirror.children.first(where: { $0.label == "probeIdleTimeoutSec" })?.value as? TimeInterval
        XCTAssertEqual(stored, 1)
    }

    func testBenchmarksReturnsInfeasibleDiagnostics() async throws {
        let modelKey = "qwen3-32b"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.benchmarks = [:]
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let prober = RecordingStage1Prober(results: [
            durablePath: .infeasible(reason: "probe request failed: The request timed out.", nErr: 3),
        ])
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 3,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        XCTAssertEqual(
            outcomes.diagnostics[modelKey],
            "probe request failed: The request timed out. (n_err=3)"
        )
    }

    func testBenchmarksPassesDeadlineToStage1Probe() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = artifactSHA
        request.benchmarks = [:]
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: artifactSHA
        )
        let prober = RecordingStage1Prober(results: [
            durablePath: .feasible(medianTPS: 42, p95TTFTMS: 900),
        ])
        let deadline = Date().addingTimeInterval(10)
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        _ = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18_080,
            deadline: deadline,
            candidateModelIDs: [row.modelID]
        )

        XCTAssertEqual(prober.probedDeadlines.count, 1)
        XCTAssertEqual(prober.probedDeadlines.first!, deadline)
    }

    func testBenchmarksDeadlineExpiresDuringArtifactAcquisitionBeforeProbe() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        request.benchmarks = [:]
        let prober = RecordingStage1Prober(results: [:])
        let capturedTimeouts = TimeoutRecorder()
        let resolver = CachedModelArtifactResolver(
            hubRoot: try tempDir(),
            downloader: HuggingFaceSnapshotDownloader(
                fetch: { request in
                    await capturedTimeouts.record(request.timeoutInterval)
                    try await Task.sleep(nanoseconds: 300_000_000)
                    return (
                        Data(#"{"siblings":[{"rfilename":"weights.bin","size":7}]}"#.utf8),
                        HTTPURLResponse(
                            url: request.url!,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: nil
                        )!
                    )
                },
                download: { _ in
                    throw AutotuneRecommendError.invalidArtifact("download must not start after deadline")
                }
            )
        )
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("probe must not start after artifact deadline") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )
        let deadline = Date().addingTimeInterval(0.1)

        do {
            _ = try await benchmarker.benchmarks(
                request: request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18_080,
                deadline: deadline,
                candidateModelIDs: [row.modelID]
            )
            XCTFail("artifact acquisition deadline must fail before probing")
        } catch {
            XCTAssertEqual(error as? AutotuneContextCalibrationError, .deadlineExceeded)
        }

        let capturedTimeoutSample = await capturedTimeouts.snapshot().first
        let capturedTimeout = try XCTUnwrap(capturedTimeoutSample)
        XCTAssertLessThanOrEqual(capturedTimeout, 0.5)
        XCTAssertTrue(prober.probedModels.isEmpty)
    }

    func testBenchmarksDiagnosesInvalidFeasibleMeasurementsWithoutTrapping() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.benchmarks = [:]
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: RecordingStage1Prober(results: [
                durablePath: .feasible(medianTPS: 0, p95TTFTMS: .infinity),
            ]),
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("invalid feasible throughput"), diagnostic)
    }

    func testBenchmarksDiagnosesInvalidFeasibleTTFTWithoutTrapping() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.benchmarks = [:]
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: try XCTUnwrap(request.candidateCatalog.rows[modelKey]?.modelSHA256)
        )
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: RecordingStage1Prober(results: [
                durablePath: .feasible(medianTPS: 42, p95TTFTMS: .infinity),
            ]),
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("invalid feasible TTFT infinityms"), diagnostic)
    }

    func testReceiptBoundBenchmarkFailsClosedOnInvalidFeasibleMeasurement() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = artifactSHA
        request.benchmarks = [:]
        _ = try resolver.verifiedExistingArtifact(for: try XCTUnwrap(request.candidateCatalog.rows[modelKey]))
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: artifactSHA
        )
        let prefetched = PrefetchedModelArtifact(
            modelKey: modelKey,
            modelID: row.modelID,
            modelRevision: revision,
            candidateRowIdentity: try XCTUnwrap(request.candidateCatalog.rowIdentity(for: modelKey)),
            path: durablePath,
            sha256: artifactSHA
        )
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: RecordingStage1Prober(results: [
                durablePath: .feasible(medianTPS: .nan, p95TTFTMS: 900),
            ]),
            safetySampler: StaticProbeSafetySampler()
        )

        do {
            _ = try await benchmarker.benchmarks(
                request: request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18_080,
                candidateModelIDs: [row.modelID],
                prefetchedArtifacts: [modelKey: prefetched]
            )
            XCTFail("receipt-bound invalid feasible output must fail before state replacement")
        } catch AutotuneRecommendError.candidateProbeFailed(let failedModelKey, let reason) {
            XCTAssertEqual(failedModelKey, modelKey)
            XCTAssertTrue(reason.contains("invalid feasible throughput nan"), reason)
        }
    }

    func testReceiptBoundBenchmarkFailsClosedWhenCandidateIsNotReady() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        let row = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        let revision = try XCTUnwrap(row.modelRevision)
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        request.candidateCatalog.rows[modelKey]?.modelSHA256 = artifactSHA
        request.benchmarks = [:]
        _ = try resolver.verifiedExistingArtifact(for: try XCTUnwrap(request.candidateCatalog.rows[modelKey]))
        let durablePath = try durableArtifactPath(
            hubRoot: hub,
            modelID: row.modelID,
            revision: revision,
            sha256: artifactSHA
        )
        let prefetched = PrefetchedModelArtifact(
            modelKey: modelKey,
            modelID: row.modelID,
            modelRevision: revision,
            candidateRowIdentity: try XCTUnwrap(request.candidateCatalog.rowIdentity(for: modelKey)),
            path: durablePath,
            sha256: artifactSHA
        )
        let readinessFailure = "provider readiness timeout before Stage 1 probe: Could not connect to the server"
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: RecordingStage1Prober(results: [
                durablePath: .infeasible(reason: readinessFailure, nErr: 1),
            ]),
            safetySampler: StaticProbeSafetySampler()
        )

        do {
            _ = try await benchmarker.benchmarks(
                request: request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18_080,
                candidateModelIDs: [row.modelID],
                prefetchedArtifacts: [modelKey: prefetched]
            )
            XCTFail("receipt-bound upgrade probes must fail before recommendation state is replaced")
        } catch AutotuneRecommendError.candidateProbeFailed(let failedModelKey, let reason) {
            XCTAssertEqual(failedModelKey, modelKey)
            XCTAssertEqual(reason, "\(readinessFailure) (n_err=1)")
        }
    }

    func testUpgradeProbeDropsAFailedChallengerAndKeepsProbing() async throws {
        let fixture = try upgradeProbeFixture()
        let loadFailure = #"provider model load failed: unsupportedModelType("qwen2_vl")"#
        let prober = RecordingStage1Prober(results: [
            fixture.challengerPath: .infeasible(reason: loadFailure, nErr: 1),
            fixture.incumbentPath: .feasible(medianTPS: 88, p95TTFTMS: 900),
        ])
        let dropped = DroppedKeys()
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: fixture.resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: fixture.request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18_080,
            candidateModelIDs: fixture.modelIDs,
            prefetchedArtifacts: fixture.prefetched,
            requiredModelKeys: [fixture.incumbentKey],
            onCandidateDropped: { dropped.keys.append($0) }
        )

        // The challenger sorts first and fails; the incumbent is still probed.
        XCTAssertEqual(prober.probedModels, [fixture.challengerPath, fixture.incumbentPath])
        XCTAssertEqual(Set(outcomes.benchmarks.keys), [fixture.incumbentKey])
        XCTAssertEqual(outcomes.diagnostics[fixture.challengerKey], "\(loadFailure) (n_err=1)")
        XCTAssertEqual(dropped.keys, [fixture.challengerKey])
    }

    func testUpgradeProbeStillFailsClosedOnTheIncumbent() async throws {
        let fixture = try upgradeProbeFixture()
        let prober = RecordingStage1Prober(results: [
            fixture.challengerPath: .feasible(medianTPS: 88, p95TTFTMS: 900),
            fixture.incumbentPath: .infeasible(reason: "provider readiness timeout", nErr: 1),
        ])
        let dropped = DroppedKeys()
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: fixture.resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        do {
            _ = try await benchmarker.benchmarks(
                request: fixture.request,
                targetContext: 4_000,
                gateTTFTMS: 3_000,
                replicates: 1,
                port: 18_080,
                candidateModelIDs: fixture.modelIDs,
                prefetchedArtifacts: fixture.prefetched,
                requiredModelKeys: [fixture.incumbentKey],
                onCandidateDropped: { dropped.keys.append($0) }
            )
            XCTFail("an incumbent probe failure must still fail the upgrade run")
        } catch AutotuneRecommendError.candidateProbeFailed(let failedModelKey, _) {
            XCTAssertEqual(failedModelKey, fixture.incumbentKey)
        }
        XCTAssertEqual(dropped.keys, [])
    }

    /// #2494: a multi-row receipt outside an upgrade requires no row, so a
    /// failed row is skipped with its diagnostic and the rest are probed.
    /// Every probe child is bound to its row's catalog model id.
    func testMultiRowReceiptSkipsAFailedRowAndBindsEachRowsCatalogModelID() async throws {
        let fixture = try upgradeProbeFixture()
        let prober = RecordingStage1Prober(results: [
            fixture.challengerPath: .infeasible(reason: "provider exited before Stage 1 probe rc=1", nErr: 1),
            fixture.incumbentPath: .feasible(medianTPS: 88, p95TTFTMS: 900),
        ])
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: fixture.resolver,
            runnerFactory: { try CandidateProviderRunner(providerBinaryPath: "/bin/true") },
            prober: prober,
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: fixture.request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18_080,
            candidateModelIDs: fixture.modelIDs,
            prefetchedArtifacts: fixture.prefetched,
            requiredModelKeys: []
        )

        XCTAssertEqual(Set(outcomes.benchmarks.keys), [fixture.incumbentKey])
        XCTAssertEqual(outcomes.diagnostics[fixture.challengerKey], "provider exited before Stage 1 probe rc=1 (n_err=1)")
        XCTAssertEqual(
            prober.probedArtifactBindings.map { $0?.catalogModelID },
            [
                fixture.request.candidateCatalog.rows[fixture.challengerKey]?.modelID,
                fixture.request.candidateCatalog.rows[fixture.incumbentKey]?.modelID,
            ]
        )
    }

    private struct UpgradeProbeFixture {
        let request: AutotuneRecommendRequest
        let resolver: CachedModelArtifactResolver
        let incumbentKey: String
        let challengerKey: String
        let incumbentPath: String
        let challengerPath: String
        let prefetched: [String: PrefetchedModelArtifact]
        let modelIDs: Set<String>
    }

    /// Two receipt-bound rows with verified durable copies: the incumbent
    /// and a challenger that sorts before it.
    private func upgradeProbeFixture() throws -> UpgradeProbeFixture {
        let incumbentKey = "qwen3-coder-30b-a3b-instruct"
        let challengerKey = "a-challenger"
        var request = try makeRequest(modelKey: incumbentKey)
        request.hardware.memoryGB = 64
        request.hardware.bandwidthTier = .a
        request.benchmarks = [:]
        var challengerRow = try XCTUnwrap(request.candidateCatalog.rows[incumbentKey])
        challengerRow.modelID = "namespace/challenger"
        request.candidateCatalog.rows[challengerKey] = challengerRow
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        var prefetched: [String: PrefetchedModelArtifact] = [:]
        var paths: [String: String] = [:]
        for key in [incumbentKey, challengerKey] {
            let row = try XCTUnwrap(request.candidateCatalog.rows[key])
            let revision = try XCTUnwrap(row.modelRevision)
            let snapshot = resolver.snapshotURL(modelID: row.modelID, revision: revision)
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: snapshot.appendingPathComponent("weights.bin"))
            let sha256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
            request.candidateCatalog.rows[key]?.modelSHA256 = sha256
            _ = try resolver.verifiedExistingArtifact(for: try XCTUnwrap(request.candidateCatalog.rows[key]))
            let path = try durableArtifactPath(hubRoot: hub, modelID: row.modelID, revision: revision, sha256: sha256)
            paths[key] = path
            prefetched[key] = PrefetchedModelArtifact(
                modelKey: key,
                modelID: row.modelID,
                modelRevision: revision,
                candidateRowIdentity: try XCTUnwrap(request.candidateCatalog.rowIdentity(for: key)),
                path: path,
                sha256: sha256
            )
        }
        return UpgradeProbeFixture(
            request: request,
            resolver: resolver,
            incumbentKey: incumbentKey,
            challengerKey: challengerKey,
            incumbentPath: try XCTUnwrap(paths[incumbentKey]),
            challengerPath: try XCTUnwrap(paths[challengerKey]),
            prefetched: prefetched,
            modelIDs: Set(request.candidateCatalog.rows.values.map(\.modelID))
        )
    }

    func testBenchmarksDiagnosesRowsSkippedByRAMGate() async throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.memoryGB = 8   // < row.minRAMGB + safetyMarginGB
        request.benchmarks = [:]
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: try tempDir()),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("must not spawn runner for skipped row") },
            prober: RecordingStage1Prober(results: [:]),
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("min_ram"))
        XCTAssertTrue(diagnostic.contains("safety margin"))
    }

    func testBenchmarksBreaksBetweenCandidatesWhenInterruptFlagIsSet() async throws {
        // ARCH-M-1 regression: once SIGTERM has arrived, the benchmarker must
        // stop spawning fresh CandidateProviderRunner subprocesses so the App
        // (or user) can tear down the autotune subtree cleanly. Pre-set the
        // flag; the loop should exit on its very first iteration, leaving
        // every model diagnosed as "interrupted before probe".
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        var request = try makeRequest(modelKey: modelKey)
        request.benchmarks = [:]
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: try tempDir()),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("must not spawn runner after interrupt") },
            prober: RecordingStage1Prober(results: [:]),
            safetySampler: StaticProbeSafetySampler()
        )
        let flag = AutotuneInterruptFlag()
        flag.set()

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080,
            interruptFlag: flag
        )

        XCTAssertTrue(outcomes.benchmarks.isEmpty)
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertEqual(diagnostic, "interrupted before probe")
    }

    func testAutotuneBecomeProcessGroupLeaderIsIdempotent() {
        // Calling `setpgid(0, 0)` when we already are the process-group
        // leader is a no-op on macOS (rc 0). This just verifies the helper
        // does not crash and returns Bool. Not a substitute for an
        // end-to-end signal-cascade test — those live in the App-side
        // subprocess integration tests — but pins the helper's contract.
        _ = autotuneBecomeProcessGroupLeader()
    }

    func testAutotuneCascadeGateTripsExactlyOnce() {
        // R2 CODE-R2-M-1 / ARCH-R2-M-1 regression: the cascade must fire once
        // per AutotuneSignalSources instance, not once per signal event. Without
        // this gate, `killpg(0, SIGTERM)` from the SIGTERM handler re-enters
        // the same handler, storming SIGTERMs until process death.
        let gate = AutotuneCascadeGate()
        XCTAssertFalse(gate.hasTripped())
        XCTAssertTrue(gate.trip(), "first trip must return true")
        XCTAssertTrue(gate.hasTripped())
        XCTAssertFalse(gate.trip(), "second trip must return false")
        XCTAssertFalse(gate.trip(), "third trip must return false")
        XCTAssertTrue(gate.hasTripped())
    }

    func testAutotuneCascadeGateIsThreadSafeUnderContention() {
        // Under signal-storm contention (multiple dispatch source events
        // firing on the signal queue concurrently), exactly one caller must
        // observe `trip() == true`. NSLock guarantees this; test pins it.
        let gate = AutotuneCascadeGate()
        let group = DispatchGroup()
        let lock = NSLock()
        var trueCount = 0
        for _ in 0..<64 {
            group.enter()
            DispatchQueue.global().async {
                let outcome = gate.trip()
                lock.lock()
                if outcome { trueCount += 1 }
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(trueCount, 1, "exactly one concurrent trip() call must win")
    }

    func testBenchmarksDiagnosesRowsSkippedByBandwidthGate() async throws {
        let modelKey = "qwen3-32b"
        var request = try makeRequest(modelKey: modelKey)
        request.hardware.bandwidthTier = .c  // qwen3-32b needs >= B
        request.benchmarks = [:]
        let benchmarker = AutotuneRecommendationBenchmarker(
            artifactResolver: CachedModelArtifactResolver(hubRoot: try tempDir()),
            runnerFactory: { throw AutotuneRecommendError.invalidStaticJSON("must not spawn runner") },
            prober: RecordingStage1Prober(results: [:]),
            safetySampler: StaticProbeSafetySampler()
        )

        let outcomes = try await benchmarker.benchmarks(
            request: request,
            targetContext: 4_000,
            gateTTFTMS: 3_000,
            replicates: 1,
            port: 18080
        )

        XCTAssertNil(outcomes.benchmarks[modelKey])
        let diagnostic = try XCTUnwrap(outcomes.diagnostics[modelKey])
        XCTAssertTrue(diagnostic.contains("bandwidth tier"))
        XCTAssertTrue(diagnostic.contains("below minimum"))
    }

    func testStoredStateJSONIncludesProbeDiagnostics() throws {
        var result = AutotuneRecommendEngine().recommend(try makeRequest())
        result.probeDiagnostics = [
            "qwen3-32b": "bandwidth tier C below minimum B",
            "gpt-oss-20b": "probe request failed: The request timed out. (n_err=1)",
        ]
        let stored = result.storedStateJSON()
        XCTAssertTrue(stored.contains(#""probe_diagnostics":{"#))
        XCTAssertTrue(stored.contains(#""gpt-oss-20b":"probe request failed: The request timed out. (n_err=1)""#))
        XCTAssertTrue(stored.contains(#""qwen3-32b":"bandwidth tier C below minimum B""#))
        // Deterministic ordering: keys sorted lexicographically.
        let gptIdx = try XCTUnwrap(stored.range(of: #""gpt-oss-20b""#))
        let qwenIdx = try XCTUnwrap(stored.range(of: #""qwen3-32b""#))
        XCTAssertLessThan(gptIdx.lowerBound, qwenIdx.lowerBound)
    }

    func testStoredStateJSONEmitsEmptyDiagnosticsObjectWhenNone() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())
        // Default probeDiagnostics is [:] — JSON must still be valid.
        let stored = result.storedStateJSON()
        XCTAssertTrue(stored.contains(#""probe_diagnostics":{}"#))
        XCTAssertTrue(stored.contains(#""hardware_evidence":null"#))
        let data = try XCTUnwrap(stored.data(using: .utf8))
        _ = try JSONSerialization.jsonObject(with: data)  // round-trip parse must not throw
    }

    func testLastRecommendationStateDecodesProbeDiagnostics() throws {
        let json = """
        {"generated_at":"2026-07-02T18:00:00Z","rate_card_version":"v1","demand_rank_version":"v1","candidate_catalog_version":"v1","candidate_catalog_sha256":"abc","benchmark_id":null,"benchmark_generated_at":null,"binary_version":"1.7.5","hardware_identity_hash":"hw","recommended_model":null,"probe_diagnostics":{"qwen3-32b":"tier below minimum"}}
        """
        let decoded = try JSONDecoder().decode(LastRecommendationState.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.probeDiagnostics, ["qwen3-32b": "tier below minimum"])
        XCTAssertNil(decoded.hardwareEvidence)
    }

    func testLastRecommendationStateDecodesOldJSONWithoutProbeDiagnostics() throws {
        // Backwards-compat: pre-v1.7.5 last-recommendation.json files must still decode.
        let json = """
        {"generated_at":"2026-07-02T18:00:00Z","rate_card_version":"v1","demand_rank_version":"v1","candidate_catalog_version":"v1","candidate_catalog_sha256":"abc","benchmark_id":null,"benchmark_generated_at":null,"binary_version":"1.7.4","hardware_identity_hash":"hw","recommended_model":null}
        """
        let decoded = try JSONDecoder().decode(LastRecommendationState.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.probeDiagnostics, [String: String]())
        XCTAssertNil(decoded.hardwareEvidence)
    }

    // MARK: - v4 pivot: per-token payout

    func testRecommendReturnsHighestScoringEligibleRow() throws {
        let request = try makeRequest()
        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNotNil(result.recommendedModel)
        let top = try XCTUnwrap(result.candidates.first)
        XCTAssertTrue(top.eligible)
        XCTAssertGreaterThan(top.rawScore, 0)
        XCTAssertEqual(top.model, result.recommendedModel)
        for other in result.candidates.dropFirst() where other.eligible {
            XCTAssertGreaterThanOrEqual(top.rawScore, other.rawScore)
        }
    }

    func testRecommendFallsToDonorWhenNoRowFitsRAM() throws {
        var request = try makeRequest()
        request.hardware.memoryGB = 4

        let result = AutotuneRecommendEngine().recommend(request)

        XCTAssertNil(result.recommendedModel)
        XCTAssertTrue(result.warnings.contains(.noEligibleModel))
        XCTAssertTrue(result.humanTranscript().contains("No catalog model currently fits this Mac"))
    }

    func testRecommendResultCarriesPerTokenRates() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())

        XCTAssertNotNil(result.promptRatePerMillionTokens)
        XCTAssertNotNil(result.completionRatePerMillionTokens)
        XCTAssertGreaterThan(try XCTUnwrap(result.promptRatePerMillionTokens), 0)
        XCTAssertGreaterThan(try XCTUnwrap(result.completionRatePerMillionTokens), 0)
        let candidate = try XCTUnwrap(result.candidates.first)
        XCTAssertGreaterThan(candidate.promptRateUSDPerMillionTokens, 0)
        XCTAssertGreaterThan(candidate.completionRateUSDPerMillionTokens, 0)
        XCTAssertGreaterThan(candidate.rawScore, 0)
    }

    func testTranscriptRendersPerTokenRate() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())
        let transcript = result.humanTranscript()

        XCTAssertTrue(transcript.contains("per million prompt tokens"), transcript)
        XCTAssertTrue(transcript.contains("per million completion tokens"), transcript)
        XCTAssertFalse(transcript.contains("/hr"), transcript)
        XCTAssertFalse(transcript.contains("starter"), transcript)
    }

    func testTranscriptCountsBenchmarkedRowsNotRenderedEligibleRows() throws {
        let modelKey = "qwen3-coder-30b-a3b-instruct"
        let diagnosticKey = "diagnostic-benchmarked-row"
        var request = try makeRequest(modelKey: modelKey)
        request.candidateCatalog.rows[diagnosticKey] = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        request.demandRank.rows[diagnosticKey] = DemandRank.Row(
            demandWeight: 0.1,
            rank: 2,
            recommendable: false,
            minProviderTarget: 0
        )
        request.rateCard.rows[diagnosticKey] = try XCTUnwrap(request.rateCard.rows[modelKey])
        request.benchmarks[diagnosticKey] = try fixtureBenchmark(
            modelKey: diagnosticKey,
            request: request,
            sustainedTPS: 80,
            ttftMS: 100,
            swapDetected: false,
            generatedAt: request.generatedAt
        )

        let result = AutotuneRecommendEngine().recommend(request)
        let transcript = result.humanTranscript()

        XCTAssertEqual(result.benchmarkedCount, 2)
        XCTAssertEqual(result.candidates.filter(\.eligible).count, 1)
        XCTAssertTrue(transcript.contains("Benchmarked 2 local benchmark results"), transcript)
    }

    func testTranscriptDoesNotOfferUnreadYPrompt() throws {
        let result = AutotuneRecommendEngine().recommend(try makeRequest())

        XCTAssertFalse(result.humanTranscript().contains("[Y/n]"))
        XCTAssertTrue(result.humanTranscript(configurationApplied: true).contains("macprovider-cli serve"))
    }

    private static let validSpec029ProfilesJSON = """
    {
      "code_completion": {
        "16gb": \(spec029WinnerProfileJSON())
      },
      "short_chat": {
        "8gb": {
          "status": "winner",
          "recommended": {
            "kv_bits": 8,
            "max_context_override": 8192,
            "max_concurrency_override": 1
          },
          "gate_policy": {
            "min_samples": 20,
            "max_p95_ttft_ms": 8000,
            "max_stop_token_leak_rate": 0,
            "min_median_tps": null
          },
          "profile_metrics": {
            "median_tps": null,
            "p95_ttft_ms": 700,
            "stop_token_leak_rate": 0,
            "spec_decode_acceptance_rate": null,
            "sample_count": 20
          },
          "source": "fixture"
        }
      },
      "long_context": {
        "16gb": \(spec029NoWinnerProfileJSON())
      }
    }
    """

    /// Production head geometry (8 KV heads × 128) plus the layout fields
    /// `PagedKVInkling2Layout` requires. The signed-candidate snippet omits
    /// those fields, so it does not build the layout.
    static let inklingPagedLayoutJSON = #"""
    {"model_type": "inkling2_loop",
     "text_config": {"model_type": "inkling2_loop_text", "num_hidden_layers": 24,
      "hidden_size": 2304, "num_attention_heads": 24, "num_key_value_heads": 8, "head_dim": 128,
      "sliding_window_size": 1024,
      "local_layer_ids": [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22],
      "loop_config": {"core_start": 6, "core_end": 18, "num_passes": 3, "is_varloop": false}}}
    """#

    private static func contextConfigJSON(
        maxContext: Int,
        hiddenSize: Int = 128,
        attentionHeads: Int = 4,
        kvHeads: Int = 1,
        layers: Int = 1
    ) -> String {
        """
        {
          "max_position_embeddings": \(maxContext),
          "hidden_size": \(hiddenSize),
          "num_attention_heads": \(attentionHeads),
          "num_key_value_heads": \(kvHeads),
          "num_hidden_layers": \(layers)
        }
        """
    }

    /// Geometry fields of mlx-community/Qwen3.6-27B-4bit@c000ac2c config.json.
    static let qwen36TwentySevenBConfigJSON = """
    {
      "model_type": "qwen3_5",
      "text_config": {
        "full_attention_interval": 4,
        "head_dim": 256,
        "hidden_size": 5120,
        "layer_types": ["linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention", "linear_attention", "linear_attention", "linear_attention", "full_attention"],
        "max_position_embeddings": 262144,
        "num_attention_heads": 24,
        "num_hidden_layers": 64,
        "num_key_value_heads": 4
      }
    }
    """

    /// KV-geometry and context fields of each signed candidate row's pinned
    /// `config.json` (Hugging Face `<model_id>@<model_revision>`), the only
    /// fields `AutotuneModelContextCap` reads. Keyed by catalog key.
    static let signedCandidateConfigGeometry: [String: (revision: String, json: String)] = [
        "cognitivecomputations/dolphin-mistral-24b-venice-edition": (
            revision: "7674b37fe24022cf79e77d204fac5b9582b0dc40",
            json: #"{"max_position_embeddings":32768,"num_hidden_layers":40,"hidden_size":5120,"num_attention_heads":32,"num_key_value_heads":8,"head_dim":128}"#
        ),
        "deepseek/deepseek-v4-flash": (
            revision: "d6be051ae238b2021de56cf098d8f0206328754a",
            json: #"{"max_position_embeddings":1048576,"num_hidden_layers":43,"hidden_size":4096,"num_attention_heads":64,"num_key_value_heads":1,"head_dim":512}"#
        ),
        // The abliterated build keeps the base layout and geometry (#2452).
        "deepseek/deepseek-v4-flash-abliterated": (
            revision: "93580c7832b77d6ed29dece0dfb026ea91ecd3a4",
            json: #"{"max_position_embeddings":1048576,"num_hidden_layers":43,"hidden_size":4096,"num_attention_heads":64,"num_key_value_heads":1,"head_dim":512}"#
        ),
        "google-gemma-4-26b-a4b-it": (
            revision: "0d77464eeb233a2da68ebf9d7dc4edaac7db956d",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":30,"hidden_size":2816,"num_attention_heads":16,"num_key_value_heads":8,"head_dim":256,"layer_types":["sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention"]}}"#
        ),
        // Same glm5_next KV geometry as the zai-org/glm-5.3-flash row (#2466).
        "hygaard/sage-s2.1-flash-oq4e-mtp": (
            revision: "a972e256db2553562bd718e677d100089aca5fce",
            json: #"{"text_config":{"max_position_embeddings":1048576,"num_hidden_layers":45,"hidden_size":4096,"num_attention_heads":64,"num_key_value_heads":64,"head_dim":0,"kv_lora_rank":512,"qk_rope_head_dim":0,"index_head_dim":128,"index_kpool":4,"index_kpool_compress":true,"num_nextn_predict_layers":1,"layer_types":["linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention"],"linear_attn_config":{"num_heads":64,"head_dim":128,"short_conv_kernel_size":4}}}"#
        ),
        // Inkling 2 Mini (#2467): the KV-geometry fields of the pinned
        // text_config (no context field; model_max_length is not read).
        "thinkingmachines/inkling-2-mini": (
            revision: "3eea042751cd296b7266628a8342c1749242e1fe",
            json: #"{"text_config":{"num_hidden_layers":24,"hidden_size":2304,"num_attention_heads":24,"num_key_value_heads":8,"head_dim":128}}"#
        ),
        // Uncensored Inkling 2 Mini (#2467, v301): byte-identical config.json
        // and KV geometry to the base row.
        "openuncensored/inkling-2-mini-uncensored": (
            revision: "28cd6433a062c435599af08d86fa163b5cc566df",
            json: #"{"text_config":{"num_hidden_layers":24,"hidden_size":2304,"num_attention_heads":24,"num_key_value_heads":8,"head_dim":128}}"#
        ),
        "liquidai/lfm3-1.7b": (
            revision: "91f34088d6946482cbcae11b85d4657093618c34",
            json: #"{"max_position_embeddings":262144,"num_hidden_layers":24,"hidden_size":2048,"num_attention_heads":16,"num_key_value_heads":4,"head_dim":128,"layer_types":["conv","conv","full_attention","conv","sliding_attention","conv","full_attention","conv","sliding_attention","conv","full_attention","conv","sliding_attention","conv","full_attention","conv","sliding_attention","conv","full_attention","conv","sliding_attention","conv","full_attention","conv"]}"#
        ),
        "meta-llama/llama-3.1-8b-instruct": (
            revision: "241a666dad6cb93c8ff213d39a7f34a36bf26db4",
            json: #"{"max_position_embeddings":131072,"num_hidden_layers":32,"hidden_size":4096,"num_attention_heads":32,"num_key_value_heads":8}"#
        ),
        "meta-llama/llama-3.2-3b-instruct": (
            revision: "7f0dc925e0d0afb0322d96f9255cfddf2ba5636e",
            json: #"{"max_position_embeddings":131072,"num_hidden_layers":28,"hidden_size":3072,"num_attention_heads":24,"num_key_value_heads":8,"head_dim":128}"#
        ),
        "minimaxai/minimax-m3.1-flash": (
            revision: "b1084ba666329d5eefc9771aa358837305f3d840",
            json: #"{"text_config":{"max_position_embeddings":1048576,"num_hidden_layers":60,"hidden_size":6144,"num_attention_heads":64,"num_key_value_heads":4,"head_dim":128}}"#
        ),
        // The abliterated build keeps the base geometry; refusal_ablation adds no KV (#2376).
        "minimaxai/minimax-m3.1-flash-abliterated": (
            revision: "e45ff82cab94d9ecb46a86b12b891eeba3d1e198",
            json: #"{"text_config":{"max_position_embeddings":1048576,"num_hidden_layers":60,"hidden_size":6144,"num_attention_heads":64,"num_key_value_heads":4,"head_dim":128,"refusal_ablation":{"layers":[16,42],"alpha":1.5,"direction_file":"refusal_direction.safetensors","direction_key":"language_model.refusal_direction"}}}"#
        ),
        "mlx-community/qwen2-vl-2b-instruct-4bit": (
            revision: "01af461cdb9574acc09084a0ef94e216e142b085",
            json: #"{"max_position_embeddings":32768,"num_hidden_layers":28,"hidden_size":1536,"num_attention_heads":12,"num_key_value_heads":2}"#
        ),
        "nvidia/nemotron-3-nano-30b-a3b": (
            revision: "832f602eba5d22436c258c1462bdedc5afddb42b",
            json: #"{"max_position_embeddings":262144,"num_hidden_layers":52,"hidden_size":2688,"num_attention_heads":32,"num_key_value_heads":2,"head_dim":128}"#
        ),
        // No num_hidden_layers: the nemotron_h_puzzle stack is layers_block_type, 8 of 88 attention (#2329).
        "nvidia/nemotron-3.5-bolt-74b-a9b": (
            revision: "cbfda6be4e9ff9e8d3acf0c0a57c54c1a496ef81",
            json: #"{"max_position_embeddings":262144,"hidden_size":4096,"num_attention_heads":32,"num_key_value_heads":2,"head_dim":128,"layers_block_type":["mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","attention","moe","mamba","moe","mamba","moe","mamba","moe","mamba","moe"]}"#
        ),
        "nvidia/nemotron-3.5-lightning-30b-a3b": (
            revision: "55ac8c89261109b36c04371cd3f479a4594208c8",
            json: #"{"max_position_embeddings":262144,"num_hidden_layers":52,"hidden_size":2688,"num_attention_heads":32,"num_key_value_heads":2,"head_dim":128}"#
        ),
        "openai/gpt-oss-120b": (
            revision: "08e7899579b5dd5e0364e4bcd32578134072e22d",
            json: #"{"max_position_embeddings":131072,"num_hidden_layers":36,"hidden_size":2880,"num_attention_heads":64,"num_key_value_heads":8,"head_dim":64,"layer_types":["sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention"]}"#
        ),
        "openai/gpt-oss-20b": (
            revision: "773a7da77e569019bb0fd17a554b263738d669a3",
            json: #"{"max_position_embeddings":131072,"num_hidden_layers":24,"hidden_size":2880,"num_attention_heads":64,"num_key_value_heads":8,"head_dim":64,"layer_types":["sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention","sliding_attention","full_attention"]}"#
        ),
        // Pinned Bonsai config.json SHA-256:
        // f8d80cb7fd148b8841e63051c337d2758b4bc16243c577d35eaab6779534b591.
        "prism-ml/ternary-bonsai-2-2b-mlx-2bit": (
            revision: "1c6cbae21f8c38830ce337972b46fdae7b18eaaa",
            json: #"{"text_config":{"model_type":"qwen3_5_text","max_position_embeddings":262144,"num_hidden_layers":24,"hidden_size":2048,"num_attention_heads":8,"num_key_value_heads":2,"head_dim":256,"full_attention_interval":4,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"],"linear_conv_kernel_dim":4,"linear_key_head_dim":128,"linear_num_key_heads":16,"linear_num_value_heads":16,"linear_value_head_dim":128}}"#
        ),
        "qwen/qwen3-30b-a3b-instruct-2507": (
            revision: "e9675aa3ca5f900ccef55267914466d55ab325fa",
            json: #"{"max_position_embeddings":262144,"num_hidden_layers":48,"hidden_size":2048,"num_attention_heads":32,"num_key_value_heads":4,"head_dim":128}"#
        ),
        "qwen/qwen3.5-27b": (
            revision: "45797d2985a12c55e6473686e9ea91b95e959553",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "qwen/qwen3.5-35b-a3b": (
            revision: "1e20fd8d42056f870933bf98ca6211024744f7ec",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":40,"hidden_size":2048,"num_attention_heads":16,"num_key_value_heads":2,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "qwen/qwen3.6-27b": (
            revision: "c000ac2c2057d94be3fa931000c31723aac53282",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "qwen/qwen3.6-35b-a3b": (
            revision: "38740b847e4cb78f352aba30aa41c76e08e6eb46",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":40,"hidden_size":2048,"num_attention_heads":16,"num_key_value_heads":2,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "qwen/qwen3.8-27b": (
            revision: "10c35caafbb80f7dc6a7a432cdd11af10a6d4818",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "qwen2.5-coder-32b-instruct": (
            revision: "d1e3b690c8e225d7795bccddf971ca6be68b2012",
            json: #"{"max_position_embeddings":32768,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":40,"num_key_value_heads":8}"#
        ),
        "qwen3-32b": (
            revision: "bcaaf7f538adf166c1080a2befdb4f6019f66639",
            json: #"{"max_position_embeddings":40960,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":64,"num_key_value_heads":8,"head_dim":128}"#
        ),
        "qwen3-8b": (
            revision: "545dc4251c05440727734bcd94334791f6ab0192",
            json: #"{"max_position_embeddings":40960,"num_hidden_layers":36,"hidden_size":4096,"num_attention_heads":32,"num_key_value_heads":8,"head_dim":128}"#
        ),
        "qwen3-coder-30b-a3b-instruct": (
            revision: "6e302ea604ad9ab206367e2c501d1571023e7b6d",
            json: #"{"max_position_embeddings":262144,"num_hidden_layers":48,"hidden_size":2048,"num_attention_heads":32,"num_key_value_heads":4,"head_dim":128}"#
        ),
        // Same KV geometry as the Qwen3.8-27B row.
        "qwen/qwen3.8-27b-uncensored": (
            revision: "38be24605816962135f58d9ee8649891b1c78637",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        // Same config as the Qwen3.8-27B row except dtype (#2465).
        "radixark/daisyrose-27b": (
            revision: "895983ea8d4244e855f6fbde2c3fa8261af202ef",
            json: #"{"text_config":{"max_position_embeddings":262144,"num_hidden_layers":64,"hidden_size":5120,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"layer_types":["linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention","linear_attention","linear_attention","linear_attention","full_attention"]}}"#
        ),
        "ricursiveai/ripple-65b-preview": (
            revision: "4a33b33f043f41a51ae7236edd440d64cfa7cc94",
            json: #"{"max_position_embeddings":2097152,"num_hidden_layers":80,"hidden_size":5120,"num_attention_heads":80,"num_key_value_heads":8,"head_dim":128,"layer_types":["sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention"]}"#
        ),
        "z-ai/glm-4.5-air": (
            revision: "60837794f3caafc4682dd1a9188a82c55a9100ef",
            json: #"{"max_position_embeddings":131072,"num_hidden_layers":46,"hidden_size":4096,"num_attention_heads":96,"num_key_value_heads":8,"head_dim":128}"#
        ),
        "zai-org/glm-5.3-flash": (
            revision: "36defc5042d92a992a7948e83d6f110b8df69329",
            json: #"{"text_config":{"max_position_embeddings":1048576,"num_hidden_layers":45,"hidden_size":4096,"num_attention_heads":64,"num_key_value_heads":64,"head_dim":0,"kv_lora_rank":512,"qk_rope_head_dim":0,"index_head_dim":128,"index_kpool":4,"index_kpool_compress":true,"num_nextn_predict_layers":1,"layer_types":["linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention"],"linear_attn_config":{"num_heads":64,"head_dim":128,"short_conv_kernel_size":4}}}"#
        ),
        // Same KV geometry as the base GLM-5.3-Flash row.
        "zai-org/glm-5.3-flash-uncensored": (
            revision: "bff40d24efb689d33e094083ce4a5d6835601730",
            json: #"{"text_config":{"max_position_embeddings":1048576,"num_hidden_layers":45,"hidden_size":4096,"num_attention_heads":64,"num_key_value_heads":64,"head_dim":0,"kv_lora_rank":512,"qk_rope_head_dim":0,"index_head_dim":128,"index_kpool":4,"index_kpool_compress":true,"num_nextn_predict_layers":1,"layer_types":["linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention","linear_attention","linear_attention","deepseek_sparse_attention","linear_attention"],"linear_attn_config":{"num_heads":64,"head_dim":128,"short_conv_kernel_size":4}}}"#
        ),
    ]

    private static func bindContextConfig(_ json: String, to benchmark: inout CandidateBenchmark) {
        let data = Data(json.utf8)
        benchmark.modelConfigJSONData = data
        benchmark.modelConfigSHA256 = sha256Hex(data)
    }

    static func signedCandidateArtifactSizeBytes() throws -> [String: Int] {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("catalog/autotune/autotune-artifacts-source.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sourceURL)) as? [String: Any])
        let models = try XCTUnwrap(root["models"] as? [String: Any])
        var sizes: [String: Int] = [:]
        for (key, rawModel) in models {
            let model = try XCTUnwrap(rawModel as? [String: Any], "bad artifact source model \(key)")
            let artifacts = try XCTUnwrap(model["artifacts"] as? [String: Any], "missing artifacts for \(key)")
            let primary = try XCTUnwrap(
                artifacts.sorted { lhs, rhs in
                    let lhsIsMLX = lhs.key.hasPrefix("mlx")
                    let rhsIsMLX = rhs.key.hasPrefix("mlx")
                    if lhsIsMLX != rhsIsMLX { return lhsIsMLX }
                    return lhs.key < rhs.key
                }.first?.value as? [String: Any],
                "missing primary artifact for \(key)"
            )
            let size = try XCTUnwrap(primary["size_bytes"] as? Int, "missing size_bytes for \(key)")
            sizes[key] = size
        }
        return sizes
    }

    private static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
    }

    private static func policyIdentityCatalogJSON() -> String {
        """
        {"version":"policy-identity-v1","generated_at":"2026-07-10T20:00:00Z","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"fixture":{"model_id":"mlx-community/Fixture-4bit","model_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","model_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","min_ram_gb":8,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":"test fixture"}},"runtime_status":"recommendable","draft_candidates":[{"draft_model":"mlx-community/Fixture-Draft-4bit","draft_model_artifact_sha256":"\(String(repeating: "0", count: 64))"}],"workload_profiles":{"short_chat":{"8gb":{"status":"no_winner","no_winner_reason":"no_cells_evaluated","gate_policy":{"min_samples":20,"max_p95_ttft_ms":8000,"max_stop_token_leak_rate":0,"min_median_tps":null},"profile_metrics":{"median_tps":null,"p95_ttft_ms":null,"stop_token_leak_rate":null,"spec_decode_acceptance_rate":null,"sample_count":0},"source":"shared-schema-corpus"}}}}}}
        """
    }

    private static let spec029DraftCandidatesJSON = """
    [
      {
        "draft_model": "mlx-community/Fixture-Draft-4bit",
        "draft_model_artifact_sha256": "\(String(repeating: "0", count: 64))"
      }
    ]
    """

    private static func spec029CatalogJSON(
        workloadProfilesJSON: String,
        draftCandidatesJSON: String? = nil,
        rowExtraJSON: String? = nil
    ) -> String {
        let draftCandidatesLine = draftCandidatesJSON.map { ",\n              \"draft_candidates\": \($0)" } ?? ""
        let rowExtraLine = rowExtraJSON.map { ",\n              \($0)" } ?? ""
        return """
        {
          "version": "fixture-spec029",
          "generated_at": "2026-07-09T00:00:00Z",
          "source": "operator_curated_autotune_candidate_catalog",
          "policy_version": "autotune-policy-v1",
          "rows": {
            "fixture-model": {
              "model_id": "mlx-community/Fixture-Model-4bit",
              "model_revision": "\(String(repeating: "a", count: 40))",
              "model_sha256": "\(String(repeating: "b", count: 64))",
              "min_ram_gb": 12,
              "min_bandwidth_tier": "C",
              "bench_gate": {
                "min_sustained_tps": 1,
                "max_4k_ttft_ms": 1000,
                "provenance": {
                  "source": "legacy_unverified",
                  "notes": "test fixture"
                }
              },
              "runtime_status": "recommendable"\(draftCandidatesLine),
              "workload_profiles": \(workloadProfilesJSON)\(rowExtraLine)
            }
          }
        }
        """
    }

    private static func spec029WinnerProfileJSON(
        draftHash: String = String(repeating: "0", count: 64),
        numDraftTokens: Int = 4,
        maxContext: Int = 20_000,
        maxConcurrency: Int = 1,
        maxP95TTFTMS: Int = 12_000,
        p95TTFTMS: Int = 2_400,
        stopTokenLeakRate: Double = 0,
        source: String = "spec029-report-fixture",
        candidateSource: String? = "research_fixture:spec029-test"
    ) -> String {
        let candidateSourceLine = candidateSource.map { ",\n          \"candidate_source\": \"\($0)\"" } ?? ""
        return """
        {
          "status": "winner",
          "recommended": {
            "kv_bits": 4,
            "max_context_override": \(maxContext),
            "max_concurrency_override": \(maxConcurrency),
            "draft_model": "mlx-community/Fixture-Draft-4bit",
            "draft_model_artifact_sha256": "\(draftHash)",
            "num_draft_tokens": \(numDraftTokens)
          },
          "gate_policy": {
            "min_samples": 20,
            "max_p95_ttft_ms": \(maxP95TTFTMS),
            "max_stop_token_leak_rate": 0,
            "min_median_tps": null
          },
          "profile_metrics": {
            "median_tps": 8.5,
            "p95_ttft_ms": \(p95TTFTMS),
            "stop_token_leak_rate": \(stopTokenLeakRate),
            "spec_decode_acceptance_rate": 0.42,
            "sample_count": 20
          },
          "source": "\(source)"\(candidateSourceLine)
        }
        """
    }

    private static func spec029NoWinnerProfileJSON(reason: String = "insufficient_samples", sampleCount: Int = 7) -> String {
        """
        {
          "status": "no_winner",
          "no_winner_reason": "\(reason)",
          "gate_policy": {
            "min_samples": 20,
            "max_p95_ttft_ms": 60000,
            "max_stop_token_leak_rate": 0,
            "min_median_tps": null
          },
          "profile_metrics": {
            "median_tps": null,
            "p95_ttft_ms": null,
            "stop_token_leak_rate": null,
            "spec_decode_acceptance_rate": null,
            "sample_count": \(sampleCount)
          },
          "source": "fixture"
        }
        """
    }

    private func makeMultiCandidateRequest(modelKeys: [String]) throws -> AutotuneRecommendRequest {
        var demand = try AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8))
        var catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        var rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))
        let keySet = Set(modelKeys)
        let normalizedKeys = Set(modelKeys.map(AutotuneModelKeyNormalizer.normalize))
        demand.rows = demand.rows.filter { keySet.contains($0.key) }
        catalog.rows = catalog.rows.filter { keySet.contains($0.key) }
        rateCard.rows = rateCard.rows.filter { keySet.contains($0.key) || normalizedKeys.contains($0.key) }

        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let generatedAt = Self.date("2026-07-02T00:00:00Z")
        let hardware = AutotuneRecommendHardware(
            machine: "Mac-test",
            chip: "Apple M4 Pro",
            memoryGB: 64,
            bandwidthTier: .c,
            osVersion: "macOS 15",
            binaryVersion: "test-bin",
            diversificationID: "diversification",
            hardwareIdentityHash: "hardware"
        )
        var benchmarks: [String: CandidateBenchmark] = [:]
        for modelKey in modelKeys {
            let candidate = try XCTUnwrap(catalog.rows[modelKey], "missing catalog row \(modelKey)")
            benchmarks[modelKey] = CandidateBenchmark(
                modelKey: modelKey,
                sustainedTPS: 100,
                ttftMS: max(1, candidate.benchGate.max4KTTFTMS - 1),
                swapDetected: false,
                thermalThrottleDetected: false,
                artifactSHA256: candidate.modelSHA256 ?? String(repeating: "f", count: 64),
                modelArtifactPath: "/tmp/\(modelKey)",
                benchmarkID: "bench-\(modelKey)",
                generatedAt: generatedAt,
                candidateCatalogSHA256: catalogSHA,
                binaryVersion: hardware.binaryVersion,
                modelID: candidate.modelID,
                hardwareIdentityHash: hardware.hardwareIdentityHash
            )
        }
        return AutotuneRecommendRequest(
            hardware: hardware,
            demandRank: demand,
            candidateCatalog: catalog,
            candidateCatalogSHA256: catalogSHA,
            rateCard: rateCard,
            benchmarks: benchmarks,
            warnings: [],
            generatedAt: generatedAt,
            donorMode: false,
            buyerTTFTCeilingMS: 0
        )
    }

    private func fixtureBenchmark(
        modelKey: String,
        request: AutotuneRecommendRequest,
        sustainedTPS: Double,
        ttftMS: Int,
        swapDetected: Bool,
        generatedAt: Date
    ) throws -> CandidateBenchmark {
        let candidate = try XCTUnwrap(request.candidateCatalog.rows[modelKey])
        return CandidateBenchmark(
            modelKey: modelKey,
            sustainedTPS: sustainedTPS,
            ttftMS: ttftMS,
            swapDetected: swapDetected,
            thermalThrottleDetected: false,
            artifactSHA256: candidate.modelSHA256 ?? String(repeating: "f", count: 64),
            modelArtifactPath: "/tmp/\(modelKey)",
            benchmarkID: "bench-2026-07-23-\(modelKey)",
            generatedAt: generatedAt,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            binaryVersion: request.hardware.binaryVersion,
            modelID: candidate.modelID,
            hardwareIdentityHash: request.hardware.hardwareIdentityHash
        )
    }

    private func makeRequest(modelKey: String = "qwen3-coder-30b-a3b-instruct") throws -> AutotuneRecommendRequest {
        var demand = try AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8))
        var catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        var rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))
        let normalizedModelKey = AutotuneModelKeyNormalizer.normalize(modelKey)
        demand.rows = demand.rows.filter { $0.key == modelKey }
        catalog.rows = catalog.rows.filter { $0.key == modelKey }
        rateCard.rows = rateCard.rows.filter { $0.key == modelKey || $0.key == normalizedModelKey }

        if modelKey == "google-gemma-4-26b-a4b-it" {
            catalog.rows[modelKey] = CandidateCatalog.Row(
                modelID: "mlx-community/gemma-4-26b-a4b-it-4bit",
                modelRevision: nil,
                modelSHA256: nil,
                minRAMGB: 32,
                minBandwidthTier: .c,
                benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 30, max4KTTFTMS: 3000),
                runtimeStatus: "blocked",
                notes: "test fixture"
            )
            rateCard.rows[modelKey] = RateCardProjection.Row(
                promptRatePerMtok: 60_000,
                completionRatePerMtok: 120_000,
                providerShareBPS: 9_000,
                globalMultiplierPPM: 1_000_000
            )
        }

        let catalogSHA = AutotuneStaticInputs.candidateCatalogSHA256(bytes: Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let generatedAt = Self.date("2026-07-02T00:00:00Z")
        let hardware = AutotuneRecommendHardware(
            machine: "Mac-test",
            chip: "Apple M4 Pro",
            memoryGB: 64,
            bandwidthTier: .c,
            osVersion: "macOS 15",
            binaryVersion: "test-bin",
            diversificationID: "diversification",
            hardwareIdentityHash: "hardware"
        )
        let candidate = try XCTUnwrap(catalog.rows[modelKey])
        let benchmark = CandidateBenchmark(
            modelKey: modelKey,
            sustainedTPS: 100,
            ttftMS: max(1, candidate.benchGate.max4KTTFTMS - 1),
            swapDetected: false,
            thermalThrottleDetected: false,
            artifactSHA256: candidate.modelSHA256 ?? String(repeating: "f", count: 64),
            modelArtifactPath: "/tmp/\(modelKey)",
            benchmarkID: "bench-\(modelKey)",
            generatedAt: generatedAt,
            candidateCatalogSHA256: catalogSHA,
            binaryVersion: hardware.binaryVersion,
            modelID: candidate.modelID,
            hardwareIdentityHash: hardware.hardwareIdentityHash
        )
        return AutotuneRecommendRequest(
            hardware: hardware,
            demandRank: demand,
            candidateCatalog: catalog,
            candidateCatalogSHA256: catalogSHA,
            rateCard: rateCard,
            benchmarks: [modelKey: benchmark],
            warnings: [],
            generatedAt: generatedAt,
            donorMode: false,
            buyerTTFTCeilingMS: 0
        )
    }

    private static func hardware(
        chip: String,
        memoryGB: Int,
        bandwidthTier: BandwidthTier
    ) -> AutotuneRecommendHardware {
        AutotuneRecommendHardware(
            machine: "Mac-test",
            chip: chip,
            memoryGB: memoryGB,
            bandwidthTier: bandwidthTier,
            osVersion: "macOS 15",
            binaryVersion: "test-bin",
            diversificationID: "diversification",
            hardwareIdentityHash: "hardware"
        )
    }

    private static func date(_ raw: String) -> Date {
        ISO8601DateFormatter.autotuneInternet.date(from: raw)!
    }

    private static func sidecar(_ data: Data, hasKeyID keyID: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(["key_id", "alg", "signature"])
        else {
            return false
        }
        return object["key_id"] as? String == keyID &&
            object["alg"] as? String == "ed25519" &&
            Data(base64Encoded: object["signature"] as? String ?? "") != nil
    }

    private func durableArtifactPath(
        hubRoot: URL,
        modelID: String,
        revision: String,
        sha256: String
    ) throws -> String {
        try CachedModelArtifactResolver(hubRoot: hubRoot).durableStore.artifactURL(
            modelID: modelID,
            revision: revision,
            sha256: sha256
        ).path
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-autotune-recommend-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }
}

private final class RecordingStage1Prober: Stage1Probing {
    private let results: [String: Stage1ProbeResult]
    private(set) var probedModels: [String] = []
    private(set) var probedArtifactBindings: [CandidateArtifactBinding?] = []
    private(set) var probedDeadlines: [Date?] = []

    init(results: [String: Stage1ProbeResult]) {
        self.results = results
    }

    func probe(
        model: String,
        port: Int,
        runner: Stage1ProviderRunning,
        targetContext: Int,
        gateTTFTMS: Int,
        replicates: Int
    ) async throws -> Stage1ProbeResult {
        try await probe(
            model: model,
            port: port,
            runner: runner,
            targetContext: targetContext,
            gateTTFTMS: gateTTFTMS,
            replicates: replicates,
            artifactBinding: nil
        )
    }

    func probe(
        model: String,
        port: Int,
        runner: Stage1ProviderRunning,
        targetContext: Int,
        gateTTFTMS: Int,
        replicates: Int,
        artifactBinding: CandidateArtifactBinding?
    ) async throws -> Stage1ProbeResult {
        try await probe(
            model: model,
            port: port,
            runner: runner,
            targetContext: targetContext,
            gateTTFTMS: gateTTFTMS,
            replicates: replicates,
            artifactBinding: artifactBinding,
            deadline: nil
        )
    }

    func probe(
        model: String,
        port: Int,
        runner: Stage1ProviderRunning,
        targetContext: Int,
        gateTTFTMS: Int,
        replicates: Int,
        artifactBinding: CandidateArtifactBinding?,
        deadline: Date?
    ) async throws -> Stage1ProbeResult {
        probedModels.append(model)
        probedArtifactBindings.append(artifactBinding)
        probedDeadlines.append(deadline)
        return results[model] ?? .infeasible(reason: "missing stub probe result", nErr: 1)
    }
}

/// Returns `results` in order, one per probe, across every model.
private final class SequencedStage1Prober: Stage1Probing {
    private var results: [Stage1ProbeResult]
    private(set) var probeCount = 0

    init(results: [Stage1ProbeResult]) {
        self.results = results
    }

    func probe(
        model: String,
        port: Int,
        runner: Stage1ProviderRunning,
        targetContext: Int,
        gateTTFTMS: Int,
        replicates: Int
    ) async throws -> Stage1ProbeResult {
        probeCount += 1
        guard !results.isEmpty else {
            return .infeasible(reason: "missing stub probe result", nErr: 1)
        }
        return results.removeFirst()
    }
}

private final class DroppedKeys {
    var keys: [String] = []
}

private struct StaticProbeSafetySampler: ProbeSafetySampling {
    func sample() -> ProbeSafetySample {
        ProbeSafetySample(pressureLevel: .normal, thermalState: .nominal)
    }
}

private struct CriticalProbeSafetySampler: ProbeSafetySampling {
    func sample() -> ProbeSafetySample {
        ProbeSafetySample(pressureLevel: .critical, thermalState: .serious)
    }
}
