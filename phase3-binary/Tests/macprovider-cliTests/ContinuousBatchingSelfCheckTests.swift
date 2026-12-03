import Foundation
import MacProviderCore
import XCTest
@testable import macprovider_cli

/// SPEC-038 v0.3.15 on-device continuous-batching self-check.
final class ContinuousBatchingSelfCheckTests: XCTestCase {
    func testShutdownWaitsForCancelledSelfCheckCleanup() async {
        actor Journal {
            var cancelled = false
            func finish() { cancelled = true }
        }
        let journal = Journal()
        let task = Task<Void, Never> {
            do {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            } catch {
                // The real driver clears its in-progress crash marker only
                // after its blocking inference work has unwound.
                await Task.yield()
                await journal.finish()
            }
        }
        await ContinuousBatchingSelfCheckDriver.cancelAndWait(task)
        let cancelled = await journal.cancelled
        XCTAssertTrue(cancelled, "process exit must follow cancellation cleanup")
        await ContinuousBatchingSelfCheckDriver.cancelAndWait(nil)
    }

    private func m(_ slots: Int, exact: Bool = true, tps: Double) -> ContinuousBatchingSelfCheckMeasurement {
        .init(slots: slots, conformant: exact, aggregateTPS: tps)
    }

    // MARK: - Decision

    func testIdenticalRowsWithAGainEnableBatching() {
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50,
            measurements: [m(2, tps: 90), m(3, tps: 125), m(4, tps: 160)]
        )
        XCTAssertEqual(decision, .init(slots: 4, reason: "granted", verifiedSlots: 4))
        XCTAssertEqual(decision.state, .granted(slots: 4))
    }

    func testWidthSelectionUsesATightNoiseBandNotTheCalibratorTieBand() {
        // serial 100: gains 1.349/1.513/1.660 at 2/3/4 differ by >3% per step.
        let gains = [m(2, tps: 134.9), m(3, tps: 151.3), m(4, tps: 166.0)]
        XCTAssertEqual(ContinuousBatchingSelfCheck.decide(serialTPS: 100, measurements: gains).slots, 4)
        // Within 3% of the best: the smaller width wins.
        let tied = [m(2, tps: 160), m(3, tps: 162)]
        XCTAssertEqual(ContinuousBatchingSelfCheck.decide(serialTPS: 100, measurements: tied).slots, 2)
        // A prior grant never exceeds what the isolation check verified.
        let result = ContinuousBatchingSelfCheck.reconcile(
            fresh: ContinuousBatchingSelfCheck.decide(serialTPS: 100, measurements: gains),
            priorGrant: 8, serialTPS: 100, measurements: gains, previousStreak: 0
        )
        XCTAssertLessThanOrEqual(result.decision.slots, 4)
    }

    func testASingleVerifiedWidthIsGrantedWhenItClearsTheGainBar() {
        let decision = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: [m(2, tps: 70)])
        XCTAssertEqual(decision, .init(slots: 2, reason: "granted", verifiedSlots: 2))
    }

    func testRowDivergenceAtTwoServesSerially() {
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50,
            measurements: [m(2, exact: false, tps: 95)]
        )
        XCTAssertEqual(decision, .init(slots: 1, reason: "row_divergence_at_2", verifiedSlots: 1))
        XCTAssertEqual(decision.state, .refused(reason: "row_divergence_at_2"))
    }

    func testDivergenceAboveAKernelSwitchCapsTheGrantBelowIt() {
        // M1/M2: MLX switches quantized matmul kernels at 6 rows.
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 40,
            measurements: [m(2, tps: 70), m(3, tps: 95), m(4, tps: 120), m(5, tps: 140), m(6, exact: false, tps: 170)]
        )
        XCTAssertEqual(decision.slots, 5)
    }

    /// Review: an owner pin may lower the served count, never raise it past
    /// the highest slot count the isolation check verified.
    func testOwnerPinIsClampedToTheVerifiedSlots() {
        // M1: rows 6+ diverge; verified up to 5, granted 5.
        let m1 = ContinuousBatchingSelfCheck.decide(
            serialTPS: 40,
            measurements: [m(2, tps: 70), m(3, tps: 95), m(4, tps: 120), m(5, tps: 140), m(6, exact: false, tps: 170)]
        )
        XCTAssertEqual(m1.verifiedSlots, 5)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: m1, ownerPinned: 8, maxRows: 8), 5)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: m1, ownerPinned: 3, maxRows: 8), 3)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: m1, ownerPinned: nil, maxRows: 8), 5)
        let refused = ContinuousBatchingSelfCheck.decide(serialTPS: 40, measurements: [m(2, exact: false, tps: 70)])
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: refused, ownerPinned: 8, maxRows: 8), 1)
    }

    /// Review: a step that crashed the process (e.g. Metal OOM) keeps what
    /// passed below it and is never measured again.
    func testCrashedStepKeepsTheVerifiedPrefix() {
        let partial = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50, measurements: [m(2, tps: 90), m(3, tps: 125)], crashedAt: 4
        )
        XCTAssertEqual(partial, .init(slots: 3, reason: "granted", verifiedSlots: 3))
        let none = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: [], crashedAt: 2)
        XCTAssertEqual(none, .init(slots: 1, reason: "crashed_at_2", verifiedSlots: 1))
    }

    /// #2548 item 12: a width's first crash bounds the ladder below it only
    /// until the retry backoff ends; then the ladder may try it once more.
    func testFirstCrashRetriesTheWidthAfterTheBackoff() {
        let first = ContinuousBatchingSelfCheck.crashRecord(at: 8, crashedSlots: nil, firstCrashSlots: nil)
        XCTAssertNil(first.crashedSlots, "a first crash bans nothing")
        XCTAssertEqual(first.firstCrashSlots, 8)
        XCTAssertEqual(first.retryAfterSeconds, ContinuousBatchingSelfCheck.crashRetryBackoffSeconds)
        XCTAssertEqual(ContinuousBatchingSelfCheck.crashRetryBackoffSeconds, 3_600)
        let crashedAt = Date(timeIntervalSince1970: 1_000_000)
        let retryAt = crashedAt.addingTimeInterval(first.retryAfterSeconds ?? 0)
        let during = ContinuousBatchingSelfCheck.crashLadderBound(
            crashedSlots: first.crashedSlots, firstCrashSlots: first.firstCrashSlots,
            retryAfter: retryAt, now: crashedAt.addingTimeInterval(60)
        )
        XCTAssertEqual(during, 8)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 16, ownerPinned: nil, crashedSlots: during, queueLimit: 16), 7,
            "during the backoff the ladder stays at the crashed width minus one"
        )
        let after = ContinuousBatchingSelfCheck.crashLadderBound(
            crashedSlots: first.crashedSlots, firstCrashSlots: first.firstCrashSlots,
            retryAfter: retryAt, now: retryAt
        )
        XCTAssertNil(after)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 16, ownerPinned: nil, crashedSlots: after, queueLimit: 16), 16,
            "after the backoff the ladder may try the crashed width again"
        )
        // A first crash keeps the widths verified below it, so a prior grant
        // is kept down to the crashed width minus one meanwhile.
        let fresh = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50, measurements: (2...7).map { m($0, tps: 50 * 1.3) }, crashedAt: 8
        )
        let kept = ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: 12, serialTPS: 50, measurements: (2...7).map { m($0, tps: 50 * 1.3) }, previousStreak: 0
        )
        XCTAssertEqual(kept.decision.slots, 7)
        // A retry that verifies the width clears the pending first crash.
        XCTAssertTrue(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 8, measurements: (2...8).map { m($0, tps: 60) }
        ))
        XCTAssertFalse(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 8, measurements: (2...7).map { m($0, tps: 60) }
        ))
        // A width at or above the first crash that ran without a crash spent
        // the retry, conformant or not.
        XCTAssertTrue(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 8, measurements: [m(2, tps: 60), m(3, exact: false, tps: 60), m(8, tps: 60)]
        ))
        XCTAssertTrue(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 8, measurements: (2...7).map { m($0, tps: 60) } + [m(8, exact: false, tps: 60)]
        ))
        // A ladder that broke below the first-crashed width never retried
        // it, even when its bound would have let it: the retry stays pending.
        XCTAssertFalse(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 8, measurements: [m(2, tps: 60), m(3, exact: false, tps: 60)]
        ))
        XCTAssertFalse(ContinuousBatchingSelfCheck.firstCrashCleared(
            firstCrashSlots: 6, measurements: [m(2, tps: 60), m(3, exact: false, tps: 60)]
        ))
        // A record with a pending first crash and an unreadable retry time is due.
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: .init(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"),
            decision: nil, serialTPS: 0, measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: nil
        )
        record.firstCrashSlots = 8
        record.crashRetryAfter = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        XCTAssertEqual(record.crashLadderBound(), 8)
        XCTAssertNil(record.crashLadderBound(now: Date().addingTimeInterval(7_200)))
        record.crashRetryAfter = "not-a-date"
        XCTAssertNil(record.crashLadderBound())
    }

    /// #2548 item 12: a repeat crash at exactly the first-crashed width bans
    /// it on the key; a crash at any other width is a new first crash there.
    func testSecondCrashAtTheSameWidthBansIt() {
        let repeatSame = ContinuousBatchingSelfCheck.crashRecord(at: 8, crashedSlots: nil, firstCrashSlots: 8)
        XCTAssertEqual(repeatSame.crashedSlots, 8)
        XCTAssertNil(repeatSame.firstCrashSlots)
        XCTAssertNil(repeatSame.retryAfterSeconds)
        let farFuture = Date().addingTimeInterval(1_000_000)
        XCTAssertEqual(ContinuousBatchingSelfCheck.crashLadderBound(
            crashedSlots: repeatSame.crashedSlots, firstCrashSlots: repeatSame.firstCrashSlots,
            retryAfter: nil, now: farFuture
        ), 8, "a ban never expires")
        let lower = ContinuousBatchingSelfCheck.crashRecord(at: 5, crashedSlots: nil, firstCrashSlots: 8)
        XCTAssertNil(lower.crashedSlots, "a lower crash is a new first crash, not a repeat")
        XCTAssertEqual(lower.firstCrashSlots, 5)
        XCTAssertEqual(lower.retryAfterSeconds, ContinuousBatchingSelfCheck.crashRetryBackoffSeconds)
        // The lowest ban is kept.
        XCTAssertEqual(ContinuousBatchingSelfCheck.crashRecord(at: 6, crashedSlots: 4, firstCrashSlots: 6).crashedSlots, 4)
        // A crash wider than the first-crashed width (which passed its retry)
        // is a new first crash and keeps any stored ban.
        let wider = ContinuousBatchingSelfCheck.crashRecord(at: 12, crashedSlots: 14, firstCrashSlots: 8)
        XCTAssertEqual(wider.crashedSlots, 14)
        XCTAssertEqual(wider.firstCrashSlots, 12)
        XCTAssertEqual(wider.retryAfterSeconds, ContinuousBatchingSelfCheck.crashRetryBackoffSeconds)
    }

    /// #2548 item 12: a record stored before the retry fields carries only
    /// `crashed_slots`; it decodes with no pending first crash, so the width
    /// stays banned.
    func testOldRecordWithCrashedSlotsStaysBanned() throws {
        let json = """
        {
          "key": {
            "model_sha256": "m", "metallib_sha256": "x", "kernel_identifier": "k",
            "hardware_class": "h", "os_build": "o", "runtime_build": "r", "decode_window": 16
          },
          "decision": {"slots": 3, "reason": "granted", "verified_slots": 3},
          "serial_tps": 40,
          "measurements": [],
          "alone_outputs": [],
          "no_gain_streak": 0,
          "crashed_slots": 4
        }
        """
        let record = try JSONDecoder().decode(ContinuousBatchingSelfCheckStore.Record.self, from: Data(json.utf8))
        XCTAssertEqual(record.crashedSlots, 4)
        XCTAssertNil(record.firstCrashSlots)
        XCTAssertNil(record.crashRetryAfter)
        XCTAssertEqual(record.crashLadderBound(now: Date().addingTimeInterval(1_000_000)), 4)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(
                maxRows: 16, ownerPinned: nil, crashedSlots: record.crashLadderBound(), queueLimit: 16
            ),
            3
        )
        // The new fields round-trip under their snake_case keys.
        var updated = record
        updated.firstCrashSlots = 8
        updated.crashRetryAfter = "2026-12-01T00:00:00Z"
        let encoded = try JSONEncoder().encode(updated)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["first_crash_slots"] as? Int, 8)
        XCTAssertEqual(object["crash_retry_after"] as? String, "2026-12-01T00:00:00Z")
        XCTAssertEqual(try JSONDecoder().decode(ContinuousBatchingSelfCheckStore.Record.self, from: encoded), updated)
    }

    // MARK: - Throughput noise never switches a batching Mac off

    func testProvisionalEightWithNoisyNoGainKeepsEight() {
        // Exact rows, gain 1.1x: below 1.2 but not a clear loss.
        let measurements = [m(2, tps: 50), m(4, tps: 55), m(8, tps: 55)]
        let fresh = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: measurements)
        XCTAssertEqual(fresh.reason, "no_net_gain")
        let kept = ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: 8, serialTPS: 50, measurements: measurements, previousStreak: 0
        )
        XCTAssertEqual(kept.decision.slots, 8)
        XCTAssertEqual(kept.decision.state, .granted(slots: 8))
        XCTAssertEqual(kept.streak, 0, "noise is not a clear loss")
        XCTAssertNotNil(kept.remeasureAfterSeconds)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: kept.decision, ownerPinned: nil, maxRows: 16), 8)
    }

    func testRepeatedClearLossesNeverLowerOrRemoveAPriorGrant() {
        let losing = [m(2, tps: 30), m(4, tps: 35)]
        let fresh = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: losing)
        var streak = 0
        var intervals: [Double] = []
        for round in 1...(ContinuousBatchingSelfCheck.confirmedNoGainStreak + 2) {
            let result = ContinuousBatchingSelfCheck.reconcile(
                fresh: fresh, priorGrant: 4, serialTPS: 50, measurements: losing, previousStreak: streak
            )
            streak = result.streak
            XCTAssertEqual(result.decision.slots, 4, "round \(round): throughput alone never lowers a grant")
            XCTAssertEqual(result.decision.state, .granted(slots: 4))
            intervals.append(try! XCTUnwrap(result.remeasureAfterSeconds))
        }
        XCTAssertEqual(streak, ContinuousBatchingSelfCheck.confirmedNoGainStreak + 2)
        XCTAssertEqual(intervals, intervals.sorted(), "re-measure interval stretches with the streak")
    }

    /// Isolation-only widths between rungs verify rows but are not picked.
    func testIsolationOnlyWidthsVerifyButAreNotGranted() {
        var nine = m(9, tps: 400)
        nine.throughputMeasured = false
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50,
            measurements: [m(2, tps: 90), m(8, tps: 150), nine, m(10, exact: false, tps: 50)]
        )
        XCTAssertEqual(decision.verifiedSlots, 9)
        XCTAssertEqual(decision.slots, 8)
    }

    func testCorrectnessStillRevokesOrLowersAPriorGrant() {
        let divergent = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: [m(2, exact: false, tps: 90)])
        XCTAssertEqual(ContinuousBatchingSelfCheck.reconcile(
            fresh: divergent, priorGrant: 8, serialTPS: 50, measurements: [m(2, exact: false, tps: 90)], previousStreak: 0
        ).decision.slots, 1)
        // Verified only to 5: a prior 8 is lowered to 5, not kept at 8.
        let capped = [m(2, tps: 90), m(3, tps: 100), m(4, tps: 110), m(5, tps: 120), m(6, exact: false, tps: 130)]
        let fresh = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: capped)
        let result = ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: 8, serialTPS: 50, measurements: capped, previousStreak: 0
        )
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: result.decision, ownerPinned: nil, maxRows: 16), 5)
    }

    func testThroughputCannotLowerAPriorGrantBelowWhatWasVerified() {
        // Fresh pick is 2 by the tie band, prior grant 8, verified to 8: keep 8.
        let flat = [m(2, tps: 100), m(4, tps: 101), m(8, tps: 102)]
        let fresh = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: flat)
        XCTAssertEqual(fresh.slots, 2)
        let result = ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: 8, serialTPS: 50, measurements: flat, previousStreak: 0
        )
        XCTAssertEqual(result.decision.slots, 8)
        // A fresh Mac with no prior grant keeps the 1.2x rule.
        XCTAssertEqual(ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: nil, serialTPS: 50, measurements: flat, previousStreak: 0
        ).decision, fresh)
    }

    /// Issue 2530 item 3.4: a fresh Mac's first no-gain result is re-measured
    /// with bounded backoff; only consecutive no-gain results settle it.
    func testFirstNoNetGainIsRemeasuredWithBoundedBackoff() {
        // Gain 1.18x: just under the 1.2x bar.
        let nearBar = [m(2, tps: 59), m(4, tps: 59)]
        let fresh = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: nearBar)
        XCTAssertEqual(fresh.reason, "no_net_gain")
        var streak = 0
        var intervals: [Double] = []
        for round in 1..<ContinuousBatchingSelfCheck.confirmedNoGainStreak {
            let result = ContinuousBatchingSelfCheck.reconcile(
                fresh: fresh, priorGrant: nil, serialTPS: 50, measurements: nearBar, previousStreak: streak
            )
            XCTAssertEqual(result.decision, fresh, "round \(round): a fresh Mac still serves serially meanwhile")
            XCTAssertEqual(result.streak, round)
            intervals.append(try! XCTUnwrap(result.remeasureAfterSeconds, "round \(round) must re-measure"))
            streak = result.streak
        }
        XCTAssertEqual(intervals.first, ContinuousBatchingSelfCheck.remeasureBaseSeconds)
        XCTAssertEqual(intervals, intervals.sorted(), "the re-measure interval grows")
        let settled = ContinuousBatchingSelfCheck.reconcile(
            fresh: fresh, priorGrant: nil, serialTPS: 50, measurements: nearBar, previousStreak: streak
        )
        XCTAssertEqual(settled.decision, fresh)
        XCTAssertNil(settled.remeasureAfterSeconds, "consecutive no-gain results settle the key")
        // A later gain grants and resets the streak; a divergence is never re-timed.
        let gained = [m(2, tps: 90)]
        let grant = ContinuousBatchingSelfCheck.reconcile(
            fresh: ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: gained),
            priorGrant: nil, serialTPS: 50, measurements: gained, previousStreak: 2
        )
        XCTAssertEqual(grant.decision.state, .granted(slots: 2))
        XCTAssertEqual(grant.streak, 0)
        XCTAssertNil(grant.remeasureAfterSeconds)
        let diverged = [m(2, exact: false, tps: 90)]
        XCTAssertNil(ContinuousBatchingSelfCheck.reconcile(
            fresh: ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: diverged),
            priorGrant: nil, serialTPS: 50, measurements: diverged, previousStreak: 0
        ).remeasureAfterSeconds)
    }

    func testPriorGrantComesFromAnOlderRuntimeIdentity() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-prior-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let old = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "old", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o")
        let new = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "new", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o")
        let otherMac = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "new", kernelIdentifier: "k", hardwareClass: "x", osBuild: "o")
        try store.store(.init(
            key: old, decision: .init(slots: 8, reason: "granted", verifiedSlots: 8), serialTPS: 50,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertEqual(store.priorGrant(for: new), 8)
        XCTAssertNil(store.priorGrant(for: otherMac))
        XCTAssertNil(store.priorGrant(for: old))
    }

    /// #2548 M2: a ban stored under an older key (a probe-version move) is
    /// carried to a new key as a first crash: the ladder stays below it until
    /// the retry is due, and a repeat crash there bans it on the new key.
    func testCrashBanCarriesToANewProbeVersionAsAFirstCrash() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-crash-carry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let v3 = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r+cb-probe-v3/route4096")
        let v2 = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r+cb-probe-v2/route4096")
        let v4 = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r+cb-probe-v4/route4096")
        let otherMac = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "z", osBuild: "o", runtimeBuild: "r+cb-probe-v4/route4096")
        for (key, banned) in [(v3, 6), (v2, 4)] {
            var record = ContinuousBatchingSelfCheckStore.Record(
                key: key, decision: .init(slots: banned - 1, reason: "granted", verifiedSlots: banned - 1), serialTPS: 50,
                measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
            )
            record.crashedSlots = banned
            try store.store(record)
        }
        XCTAssertEqual(store.priorCrashedSlots(for: v4), 4, "the lowest ban is carried")
        XCTAssertNil(store.priorCrashedSlots(for: otherMac))
        let now = Date(timeIntervalSince1970: 2_000_000)
        let seeded = store.recordOrSeeded(for: v4, now: now)
        XCTAssertNil(seeded.crashedSlots)
        XCTAssertEqual(seeded.firstCrashSlots, 4)
        XCTAssertEqual(seeded.crashLadderBound(now: now.addingTimeInterval(60)), 4)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(
                maxRows: 8, ownerPinned: nil, crashedSlots: seeded.crashLadderBound(now: now.addingTimeInterval(60)), queueLimit: 8),
            3)
        let repeatCrash = ContinuousBatchingSelfCheck.crashRecord(
            at: 4, crashedSlots: seeded.crashedSlots, firstCrashSlots: seeded.firstCrashSlots)
        XCTAssertEqual(repeatCrash.crashedSlots, 4, "a repeat at the carried width bans it on the new key")
        // A stored record for the key is returned as stored.
        var stored = seeded
        stored.firstCrashSlots = nil
        stored.crashRetryAfter = nil
        try store.store(stored)
        XCTAssertNil(store.recordOrSeeded(for: v4, now: now).firstCrashSlots)
        XCTAssertNil(store.recordOrSeeded(for: otherMac, now: now).firstCrashSlots)
    }

    /// #2548 L3: a first crash still pending under an older key is carried
    /// too, with its stored retry time (a fresh backoff when it has none),
    /// and the lower of a carried ban and a carried first crash wins.
    func testPendingFirstCrashCarriesToANewKey() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-first-crash-carry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        func key(_ probe: String, hardware: String = "h") -> ContinuousBatchingSelfCheckKey {
            .init(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: hardware, osBuild: "o",
                  runtimeBuild: "r+\(probe)/route4096")
        }
        let now = Date(timeIntervalSince1970: 2_000_000)
        let storedRetry = ISO8601DateFormatter().string(from: now.addingTimeInterval(600))
        var old = ContinuousBatchingSelfCheckStore.Record(
            key: key("cb-probe-v3"), decision: .init(slots: 5, reason: "granted", verifiedSlots: 5), serialTPS: 50,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        )
        old.firstCrashSlots = 6
        old.crashRetryAfter = storedRetry
        try store.store(old)
        let seeded = store.recordOrSeeded(for: key("cb-probe-v4"), now: now)
        XCTAssertNil(seeded.crashedSlots)
        XCTAssertEqual(seeded.firstCrashSlots, 6)
        XCTAssertEqual(seeded.crashRetryAfter, storedRetry, "the stored retry time is kept")
        XCTAssertNil(store.recordOrSeeded(for: key("cb-probe-v4", hardware: "z"), now: now).firstCrashSlots)

        // Without a stored retry time the carried first crash gets a fresh backoff.
        old.crashRetryAfter = nil
        try store.store(old)
        XCTAssertEqual(
            store.recordOrSeeded(for: key("cb-probe-v4"), now: now).crashRetryAfter,
            ISO8601DateFormatter().string(from: now.addingTimeInterval(ContinuousBatchingSelfCheck.crashRetryBackoffSeconds))
        )

        // A lower ban under another key wins over the pending first crash.
        var banned = ContinuousBatchingSelfCheckStore.Record(
            key: key("cb-probe-v2"), decision: .init(slots: 3, reason: "granted", verifiedSlots: 3), serialTPS: 50,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        )
        banned.crashedSlots = 4
        try store.store(banned)
        XCTAssertEqual(store.recordOrSeeded(for: key("cb-probe-v4"), now: now).firstCrashSlots, 4)
    }

    /// SPEC-038 FR-CB11 (v0.3.22): a signed `max_served_slots` bounds the
    /// ladder and every grant served on the target, the owner pin included,
    /// and never raises a lower bound.
    func testPolicyCeilingCapsTheLadderAndEveryGrant() throws {
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"
        )
        var target = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 16)
        let unbounded = target
        target.policyCeiling = 4
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: unbounded, ownerPinned: nil, crashedSlots: nil), 16)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: nil), 4)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: 8, crashedSlots: nil), 4)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: 2, crashedSlots: nil), 2)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: 3), 2)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 16, ownerPinned: nil, crashedSlots: nil, queueLimit: 16, policyCeiling: 4), 4
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 3, ownerPinned: nil, crashedSlots: nil, queueLimit: 16, policyCeiling: 4), 3
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 16, ownerPinned: nil, crashedSlots: nil, queueLimit: 16),
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 16, ownerPinned: nil, crashedSlots: nil, queueLimit: 16, policyCeiling: nil)
        )
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladder(maxRows: ContinuousBatchingSelfCheck.ladderUpperBound(
            target: target, ownerPinned: nil, crashedSlots: nil
        )).max(), 4)
        XCTAssertEqual(unbounded.grantableRows, 16)
        XCTAssertEqual(target.grantableRows, 4)
        var tightQueue = target
        tightQueue.queueLimit = 2
        XCTAssertEqual(tightQueue.grantableRows, 2, "the ceiling never raises another cap")
        var single = target
        single.policyCeiling = 1
        XCTAssertEqual(single.grantableRows, 1)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladder(maxRows: single.grantableRows), [])

        let wide = ContinuousBatchingSelfCheckDecision(slots: 16, reason: "granted", verifiedSlots: 16)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: wide, ownerPinned: nil, maxRows: target.grantableRows), 4)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: wide, ownerPinned: 8, maxRows: target.grantableRows), 4)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: wide, ownerPinned: 3, maxRows: target.grantableRows), 3)
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: wide, ownerPinned: nil, maxRows: unbounded.grantableRows), 16)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-policy-ceiling-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        // A provisional grant and a stored wider grant are both served only up to it.
        XCTAssertEqual(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: .init(modelSHA256: "m", slots: 16)
        )?.servedSlots, 4)
        XCTAssertEqual(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: 8, provisional: .init(modelSHA256: "m", slots: 16)
        )?.servedSlots, 4)
        try store.store(.init(
            key: key, decision: wide, serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-19T00:00:00Z"
        ))
        XCTAssertEqual(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: nil
        )?.servedSlots, 4)
        XCTAssertEqual(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: unbounded, ownerPinned: nil, provisional: nil
        )?.servedSlots, 16)

        // A warm swap rebuilds the scheduler with rows under the new model's ceiling.
        XCTAssertEqual(ModelRuntime.rowsUnderPolicyCeiling(rows: 16, ceiling: 4), 4)
        XCTAssertEqual(ModelRuntime.rowsUnderPolicyCeiling(rows: 2, ceiling: 4), 2)
        XCTAssertEqual(ModelRuntime.rowsUnderPolicyCeiling(rows: 16, ceiling: nil), 16)
        XCTAssertEqual(ModelRuntime.rowsUnderPolicyCeiling(rows: 16, ceiling: 1), 1)
    }

    /// Startup and every swap: a stored decision, else an older-runtime or
    /// signed provisional grant for the same model, else nothing.
    func testResolutionPrefersStoredThenPriorAndBindsProvisionalToItsModel() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-resolve-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let key = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "new", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o")
        let target = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 16)
        XCTAssertNil(ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil))
        // Provisional grant for another model does not apply.
        XCTAssertNil(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: .init(modelSHA256: "other", slots: 8)
        ))
        let provisional = try XCTUnwrap(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: .init(modelSHA256: "m", slots: 8)
        ))
        XCTAssertEqual(provisional.servedSlots, 8)
        XCTAssertEqual(provisional.state, .granted(slots: 8))
        // An older-runtime grant for the same model keeps batching.
        var older = key
        older.runtimeBuild = "old-pin"
        try store.store(.init(
            key: older, decision: .init(slots: 6, reason: "granted", verifiedSlots: 6), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertEqual(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: nil
        )?.servedSlots, 6)
        // This key's own decision wins, clamped to verified and rows.
        try store.store(.init(
            key: key, decision: .init(slots: 1, reason: "row_divergence_at_2", verifiedSlots: 1), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        let stored = try XCTUnwrap(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: target, ownerPinned: nil, provisional: .init(modelSHA256: "m", slots: 8)
        ))
        XCTAssertEqual(stored.servedSlots, 1)
        XCTAssertEqual(stored.state, .refused(reason: "row_divergence_at_2"))
    }

    /// An owner-pinned provider with a signed positive entry keeps its pin
    /// while its self-check runs (never off from noise).
    func testOwnerPinnedProviderKeepsItsProvisionalGrant() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-owner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let key = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o")
        let resolution = try XCTUnwrap(ContinuousBatchingSelfCheckResolution.resolve(
            store: store,
            target: .init(key: key, maxRows: 16),
            ownerPinned: 6,
            provisional: .init(modelSHA256: "m", slots: 6)
        ))
        XCTAssertEqual(resolution.servedSlots, 6)
        XCTAssertEqual(resolution.state, .granted(slots: 6))
    }

    /// An owner pin above an older-runtime grant never widens it before the
    /// new runtime is verified.
    func testOwnerPinDoesNotWidenAnOlderRuntimeGrant() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-pin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let key = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "new", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o")
        var older = key
        older.runtimeBuild = "old-pin"
        try store.store(.init(
            key: older, decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        let resolution = try XCTUnwrap(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: .init(key: key, maxRows: 8), ownerPinned: 8, provisional: nil
        ))
        XCTAssertEqual(resolution.servedSlots, 4)
    }

    /// Records from the earlier v5 candidate still load, crash marker included.
    func testV5StoreRecordsStillLoad() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-v5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ContinuousBatchingSelfCheckStore.fileName)
        let v5 = """
        {"records":[{"alone_outputs":[[1]],"decided_at":null,"decision":{"reason":"granted","slots":4,"verified_slots":4},"in_progress_slots":5,"key":{"hardware_class":"h","kernel_identifier":"k","metallib_sha256":"x","model_sha256":"m","os_build":"o","runtime_build":"r"},"measurements":[],"no_gain_streak":0,"remeasure_after":null,"serial_tps":1}],"schema_version":"macprovider.cb-self-check.v5"}
        """
        FileManager.default.createFile(atPath: url.path, contents: Data(v5.utf8), attributes: [.posixPermissions: 0o600])
        let store = ContinuousBatchingSelfCheckStore(url: url)
        // A record from before the decode window was keyed reads as window 0.
        let legacy = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r", decodeWindow: 0)
        let record = try XCTUnwrap(store.record(for: legacy))
        XCTAssertEqual(record.inProgressSlots, 5)
        XCTAssertEqual(record.decision?.slots, 4)
    }

    /// SPEC-038 v0.3.16: a result measured at another decode window (or before
    /// the window was keyed) never qualifies the live window. The check re-runs
    /// for it, and the older grant only carries the Mac through the re-run.
    func testResultFromAnotherDecodeWindowDoesNotQualifyThisOne() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-window-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ContinuousBatchingSelfCheckStore.fileName)
        let v6 = """
        {"records":[{"alone_outputs":[],"decided_at":"2026-10-10T00:00:00Z","decision":{"reason":"granted","slots":6,"verified_slots":6},"in_progress_slots":null,"key":{"hardware_class":"h","kernel_identifier":"k","metallib_sha256":"x","model_sha256":"m","os_build":"o","runtime_build":"r"},"measurements":[],"no_gain_streak":0,"remeasure_after":null,"serial_tps":1}],"schema_version":"macprovider.cb-self-check.v6"}
        """
        FileManager.default.createFile(atPath: url.path, contents: Data(v6.utf8), attributes: [.posixPermissions: 0o600])
        let store = ContinuousBatchingSelfCheckStore(url: url)
        let key = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r", decodeWindow: 16)
        XCTAssertNil(store.record(for: key))
        XCTAssertNil(store.decision(for: key))
        XCTAssertEqual(store.priorGrant(for: key), 6)

        var windowOne = key
        windowOne.decodeWindow = 1
        try store.store(.init(
            key: windowOne, decision: .init(slots: 8, reason: "granted", verifiedSlots: 8), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertNil(store.record(for: key))
        XCTAssertEqual(store.record(for: windowOne)?.decision?.slots, 8)
        let resolution = try XCTUnwrap(ContinuousBatchingSelfCheckResolution.resolve(
            store: store, target: .init(key: key, maxRows: 16), ownerPinned: nil, provisional: nil
        ))
        XCTAssertEqual(resolution.servedSlots, 8)

        // A stored record round-trips its window.
        try store.store(.init(
            key: key, decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertEqual(store.record(for: key)?.key.decodeWindow, 16)
        XCTAssertEqual(store.decision(for: key)?.slots, 4)
    }

    /// SPEC-038 v0.3.44: the AC-26 leg (a) result is stored with the
    /// decision; a record written before it existed reads as not yet run.
    func testCachedTurnsParityIsStoredWithTheDecision() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-ac26-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(url: directory.appendingPathComponent(ContinuousBatchingSelfCheckStore.fileName))
        let key = ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", runtimeBuild: "r", decodeWindow: 16)
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: key, decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-11-10T00:00:00Z"
        )
        try store.store(record)
        XCTAssertNil(store.record(for: key)?.cachedTurnsParity)
        record.cachedTurnsParity = false
        try store.store(record)
        XCTAssertEqual(store.record(for: key)?.cachedTurnsParity, false)
        // v0.3.76: a failure an older leg (a) stored is measured again.
        XCTAssertNil(try XCTUnwrap(store.record(for: key)).currentCachedTurnsParity)
        record.cachedTurnsProbeRevision = ContinuousBatchingSelfCheck.cachedTurnsProbeRevision
        try store.store(record)
        XCTAssertEqual(store.record(for: key)?.currentCachedTurnsParity, false)
        record.cachedTurnsParity = true
        record.cachedTurnsProbeRevision = nil
        try store.store(record)
        XCTAssertEqual(store.record(for: key)?.cachedTurnsParity, true)
        XCTAssertEqual(store.record(for: key)?.currentCachedTurnsParity, true)
        XCTAssertEqual(store.decision(for: key)?.slots, 4)
    }

    func testDeferralsBackOffToAtMostFifteenMinutes() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.deferralBackoffSeconds(deferrals: 0, base: 5), 0)
        XCTAssertEqual(ContinuousBatchingSelfCheck.deferralBackoffSeconds(deferrals: 1, base: 5), 10)
        XCTAssertEqual(ContinuousBatchingSelfCheck.deferralBackoffSeconds(deferrals: 3, base: 5), 40)
        XCTAssertEqual(ContinuousBatchingSelfCheck.deferralBackoffSeconds(deferrals: 40, base: 5), 900)
    }

    func testReportCarriesDecisionVerifiedKAndRuntimeIdentity() {
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "a", metallibSHA256: "b", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"
        )
        let json = ContinuousBatchingSelfCheckReport(
            decision: "granted", servedSlots: 5, verifiedSlots: 6, deferrals: 2, key: key
        ).jsonObject
        XCTAssertEqual(json["decision"] as? String, "granted")
        XCTAssertEqual(json["served_slots"] as? Int, 5)
        XCTAssertEqual(json["verified_k"] as? Int, 6)
        XCTAssertEqual(json["deferrals"] as? Int, 2)
        XCTAssertEqual(json["metallib_sha256"] as? String, "b")
        XCTAssertEqual(json["os_build"] as? String, "o")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(json))
    }

    func testNoClearGainServesSerially() {
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 100,
            measurements: [m(2, tps: 105), m(3, tps: 110), m(4, tps: 118)]
        )
        XCTAssertEqual(decision, .init(slots: 1, reason: "no_net_gain", verifiedSlots: 4))
    }

    func testTiesGoToTheLowerSlotCount() {
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 50,
            measurements: [m(2, tps: 90), m(3, tps: 126), m(4, tps: 129)]
        )
        XCTAssertEqual(decision.slots, 3)
    }

    func testMissingSerialBaselineServesSerially() {
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.decide(serialTPS: 0, measurements: [m(2, tps: 90)]).reason,
            "serial_baseline_unavailable"
        )
    }

    func testLadderMeasuresEveryCountUpToTheRows() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladder(maxRows: 5), [2, 3, 4, 5])
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladder(maxRows: 16), [2, 3, 4, 5, 6, 7, 8, 12, 16])
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladder(maxRows: 1), [])
        let prompts = ContinuousBatchingSelfCheck.promptTexts(count: 32)
        XCTAssertEqual(Set(prompts).count, 32)
        // Unequal prompt lengths in every ladder step from k=4 up.
        let lengths = Set(prompts.prefix(4).map(\.count))
        XCTAssertEqual(lengths.count, 4)
        XCTAssertGreaterThan(prompts[3].count, prompts[0].count * 20)
    }

    /// #1958: a probe submits all k rows at once, so the ladder stops at the
    /// scheduler queue limit instead of probing widths the scheduler refuses
    /// with backpressure (which used to back off for minutes and never grant
    /// above the limit).
    func testQueueLimitBelowThePlannedRowsGrantsUpToTheQueueLimit() {
        let bound = ContinuousBatchingSelfCheck.ladderUpperBound(
            maxRows: 32, ownerPinned: nil, crashedSlots: nil, queueLimit: 16
        )
        XCTAssertEqual(bound, 16)
        let ladder = ContinuousBatchingSelfCheck.ladder(maxRows: bound)
        XCTAssertEqual(ladder.last, 16)
        let measurements = (2...bound).map { m($0, tps: 40 * Double($0)) }
        let decision = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: measurements)
        XCTAssertEqual(decision.reason, "granted")
        XCTAssertEqual(decision.verifiedSlots, 16)
        XCTAssertGreaterThan(decision.slots, 8)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.servedSlots(decision: decision, ownerPinned: nil, maxRows: 32), decision.slots
        )
        // An owner pin above the queue limit is clamped to what was verified.
        XCTAssertEqual(ContinuousBatchingSelfCheck.servedSlots(decision: decision, ownerPinned: 32, maxRows: 32), 16)

        // The default queue limit (2 x rows) never narrows the ladder.
        let defaultLimit = ContinuousBatchingPolicy.queueLimit(configured: nil, maxActiveRows: 32)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 32, ownerPinned: nil, crashedSlots: nil, queueLimit: defaultLimit),
            32
        )
        // The other bounds still apply: owner pin, rows, and the crashed width.
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 32, ownerPinned: 8, crashedSlots: nil, queueLimit: 16), 8
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 12, ownerPinned: 32, crashedSlots: nil, queueLimit: 16), 12
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.ladderUpperBound(maxRows: 32, ownerPinned: nil, crashedSlots: 10, queueLimit: 16), 9
        )
    }

    /// #1958: a backpressure refusal of the check's own probe stops the
    /// ladder at that width after one quick retry, without a correctness
    /// result: it never lowers a prior grant and never grows the deferral
    /// backoff once a width is verified.
    func testBackpressureRefusalEndsTheLadderAtThatWidth() {
        typealias Outcome = ContinuousBatchingSelfCheck.BackpressureOutcome
        func outcome(_ prefix: Int, _ slots: Int, _ previous: Int?, prior: Int? = nil) -> Outcome {
            ContinuousBatchingSelfCheck.backpressureOutcome(
                verifiedPrefix: prefix, slots: slots, previousRefusalAt: previous, priorGrant: prior
            )
        }
        XCTAssertEqual(outcome(12, 13, nil), .retrySoon)
        XCTAssertEqual(outcome(12, 13, 13), .endLadder)
        // A refusal at another width is a fresh one.
        XCTAssertEqual(outcome(13, 14, 13), .retrySoon)
        // Nothing verified yet: never a decision, an ordinary deferral.
        XCTAssertEqual(outcome(1, 2, 2), .deferStep)
        // A Mac already serving a wider grant keeps it and resumes later.
        XCTAssertEqual(outcome(12, 13, 13, prior: 16), .pause)
        XCTAssertEqual(outcome(12, 13, nil, prior: 16), .retrySoon)
        XCTAssertEqual(outcome(12, 13, 13, prior: 12), .endLadder)
        // The current served count counts as a prior grant: an owner pin of 32
        // served under a decision of 8 slots verified to 32 is kept.
        XCTAssertEqual(outcome(12, 13, 13, prior: max(32, 8)), .pause)
        XCTAssertEqual(ContinuousBatchingSelfCheck.backpressureResumeSeconds, 3_600)

        // A ladder ended at 13 decides on 2...12, which all passed: neither a
        // divergence nor a crash.
        let measurements = (2...12).map { m($0, tps: 40 * Double($0)) }
        let decision = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: measurements)
        XCTAssertEqual(decision.reason, "granted")
        XCTAssertEqual(decision.verifiedSlots, 12)
    }

    /// #1958: a decision stores the ladder bound it was measured under and
    /// re-runs when the bound grows, unless the ladder stopped below it.
    func testDecisionReachingItsLadderBoundRerunsWhenTheBoundGrows() throws {
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: .init(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"),
            decision: .init(slots: 12, reason: "granted", verifiedSlots: 16), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: nil
        )
        // Legacy records carry no bound: unchanged behaviour.
        XCTAssertFalse(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 32))
        record.ladderBound = 16
        XCTAssertTrue(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 32))
        XCTAssertFalse(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 16))
        XCTAssertFalse(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 8))
        // Stopped by divergence, crash or backpressure below the bound: no re-run.
        record.decision = .init(slots: 8, reason: "granted", verifiedSlots: 12)
        XCTAssertFalse(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 32))
        // A single-row decision under a queue limit of 1 re-runs once it is raised.
        record.decision = .init(slots: 1, reason: "single_row", verifiedSlots: 1)
        record.ladderBound = 1
        XCTAssertTrue(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 32))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-bound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(url: directory.appendingPathComponent(ContinuousBatchingSelfCheckStore.fileName))
        try store.store(record)
        XCTAssertEqual(store.record(for: record.key)?.ladderBound, 1)
    }

    // MARK: - Exactness probe (#1971, SPEC-038 v0.3.19)

    /// The Studio near-ties main's self-check accepted (k=8 and k=14, margin
    /// 0.125) were real qmv-to-qmm divergences. The old 1.0-logit rule
    /// excuses them; the v0.3.19 rule excuses only an exact tie.
    func testNearTieToleranceExcusesOnlyAnExactTie() {
        func reference(gap: Float) -> PagedKVRuntimeParityProbe.SerialReference {
            var logits = [Float](repeating: 0, count: 16)
            logits[3] = 24
            logits[7] = 24 - gap
            return .init(top1: 3, top2: 7, logits: logits)
        }
        let studio = reference(gap: 0.125)
        let old = ContinuousBatchingSelfCheck.divergenceVerdict(
            reference: studio, aloneToken: 3, batchedToken: 7, otherRowsAloneTokens: [],
            tolerance: PagedKVRuntimeParityProbe.batchedArgmaxLogitTolerance
        )
        XCTAssertTrue(old.nearTie, "the old rule accepted the Studio flip")
        let new = ContinuousBatchingSelfCheck.divergenceVerdict(
            reference: studio, aloneToken: 3, batchedToken: 7, otherRowsAloneTokens: []
        )
        XCTAssertFalse(new.nearTie)
        XCTAssertEqual(new.margin, 0.125)
        XCTAssertEqual(new.reason, "batched_outside_serial_top2")
        // Smallest bfloat16 step at a logit of 2-4 (1/64) is still a divergence.
        XCTAssertFalse(ContinuousBatchingSelfCheck.divergenceVerdict(
            reference: reference(gap: 1.0 / 64), aloneToken: 3, batchedToken: 7, otherRowsAloneTokens: []
        ).nearTie)
        let tie = ContinuousBatchingSelfCheck.divergenceVerdict(
            reference: reference(gap: 0), aloneToken: 3, batchedToken: 7, otherRowsAloneTokens: []
        )
        XCTAssertTrue(tie.nearTie, "an exact tie may break either way")
        XCTAssertEqual(tie.reason, "near_tie")
        // An exact tie on another row's token is still a leak.
        XCTAssertEqual(ContinuousBatchingSelfCheck.divergenceVerdict(
            reference: reference(gap: 0), aloneToken: 3, batchedToken: 7, otherRowsAloneTokens: [7]
        ).reason, "other_row_token")
        XCTAssertLessThan(ContinuousBatchingSelfCheck.nearTieLogitTolerance, 1.0 / 512)
    }

    /// The route boundary the probe straddles comes from the FR-CB2 vector
    /// attention route table for the device.
    func testProbeStraddlesTheDevicesVectorAttentionRouteBoundary() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.routeKeyBoundary(architecture: "applegpu_g15d"), 1024) // M3 Ultra
        XCTAssertEqual(ContinuousBatchingSelfCheck.routeKeyBoundary(architecture: "applegpu_g16s"), 1024) // M4 Pro/Max
        XCTAssertEqual(ContinuousBatchingSelfCheck.routeKeyBoundary(architecture: "applegpu_g13g"), 4096) // M1
        XCTAssertEqual(ContinuousBatchingSelfCheck.routeKeyBoundary(architecture: "applegpu_g15g"), 4096) // M3
    }

    /// Every width from 2 has rows on both sides of the route boundary, a
    /// row that crosses it mid-completion from 3, unequal lengths, and at
    /// least a serve window of decode tokens per row.
    func testProbeShapeCrossesTheBoundaryWithUnequalRowsAtEveryWidth() {
        for window in [1, 16, 32] {
            let output = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: window)
            let required = ContinuousBatchingSelfCheck.requiredCohortDecodeTokens(decodeWindow: window)
            XCTAssertGreaterThanOrEqual(required, 16)
            XCTAssertGreaterThanOrEqual(required, window)
            XCTAssertGreaterThan(output, required, "the first token comes from prefill")
            for boundary in [1024, 4096] {
                for k in 2 ... 32 {
                    let lengths = ContinuousBatchingSelfCheck.exactnessPromptLengths(
                        count: k, keyBoundary: boundary, outputTokens: output
                    )
                    XCTAssertEqual(Set(lengths).count, k, "unequal rows: \(lengths)")
                    XCTAssertTrue(lengths.contains { $0 + output < boundary }, "a row stays below \(boundary)")
                    XCTAssertTrue(lengths.contains { $0 >= boundary }, "a row starts past \(boundary)")
                    if k >= 3 {
                        XCTAssertTrue(
                            lengths.contains { $0 < boundary && $0 + output > boundary },
                            "a row crosses \(boundary) while decoding: \(lengths)"
                        )
                    }
                    XCTAssertTrue(lengths.allSatisfy { $0 < 16_384 })
                }
            }
        }
    }

    /// Issue 2530 item 3.7: a served context below the full 4096-boundary
    /// shape no longer makes the probe impossible. A context no row can take
    /// past the device boundary probes across the 1024 boundary; a context
    /// that can reach it shortens the first long row, which still starts past
    /// it. The probe keeps rows on both sides of its boundary.
    func testProbeShapeFitsAServedContextBelowTheFullShape() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 4096, maxRequestTokens: 4096), 1024)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 4096, maxRequestTokens: 2048), 1024)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 4096, maxRequestTokens: 4097), 4096)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 4096, maxRequestTokens: 131_072), 4096)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 1024, maxRequestTokens: 512), 1024)
        // The boundary is part of the key, so the two shapes never share a result.
        XCTAssertNotEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 8, routeKeyBoundary: 1024),
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 8, routeKeyBoundary: 4096)
        )

        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", decodeWindow: 16
        )
        let output = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16)
        func probe(context: Int, boundary: Int) -> (bound: Int, lengths: [Int]) {
            var target = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 8)
            target.maxRequestTokens = context
            target.probeKeyBoundary = boundary
            let bound = ContinuousBatchingSelfCheck.exactnessProbeBound(target: target, maxCount: 8)
            return (bound, ContinuousBatchingSelfCheck.exactnessPromptLengths(
                count: bound, keyBoundary: boundary, outputTokens: output, maxRequestTokens: context
            ))
        }
        func assertShape(_ lengths: [Int], boundary: Int, context: Int) {
            XCTAssertEqual(Set(lengths).count, lengths.count, "unequal rows: \(lengths)")
            XCTAssertTrue(lengths.allSatisfy { $0 + output <= context }, "every row fits \(context): \(lengths)")
            XCTAssertTrue(lengths.contains { $0 + output < boundary }, "a row stays below \(boundary)")
            XCTAssertTrue(lengths.contains { $0 >= boundary }, "a row starts past \(boundary): \(lengths)")
            if lengths.count >= 3 {
                XCTAssertTrue(lengths.contains { $0 < boundary && $0 + output > boundary }, "a row crosses \(boundary)")
            }
        }
        // Context 4096 on a 4096-boundary GPU: the old shape fits no width.
        XCTAssertEqual(probe(context: 4096, boundary: 4096).bound, 1)
        let lowered = probe(
            context: 4096,
            boundary: ContinuousBatchingSelfCheck.exactnessProbeKeyBoundary(deviceBoundary: 4096, maxRequestTokens: 4096)
        )
        XCTAssertEqual(lowered.bound, 8)
        assertShape(lowered.lengths, boundary: 1024, context: 4096)
        // Context 4500 reaches the 4096 boundary: the long row is shortened
        // to fit and still starts past it.
        let shortened = probe(context: 4500, boundary: 4096)
        XCTAssertEqual(shortened.bound, 8)
        XCTAssertEqual(shortened.lengths[1], 4500 - output)
        assertShape(shortened.lengths, boundary: 4096, context: 4500)
        // A context too short for a row past the boundary still fails closed.
        XCTAssertEqual(probe(context: 4096 + output - 1, boundary: 4096).bound, 1)
        // A context that holds the full shape keeps it unchanged.
        for context in [4096 + 4096 / 8 + 8 + output, 8192, 131_072] {
            XCTAssertEqual(
                ContinuousBatchingSelfCheck.exactnessPromptLengths(
                    count: 8, keyBoundary: 4096, outputTokens: output, maxRequestTokens: context
                ),
                ContinuousBatchingSelfCheck.exactnessPromptLengths(count: 8, keyBoundary: 4096, outputTokens: output)
            )
        }
    }

    /// Fail closed: the ladder never goes past the widest probe shape the
    /// Mac's pool and per-request cap hold, so no wider width is verified.
    func testProbeShapeBoundCapsTheLadderOnSmallPools() throws {
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", decodeWindow: 16
        )
        var target = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 16)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: nil), 16)
        // Studio class, 16k-token pool: all 16 rows fit.
        target.poolTokens = 16_384
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: nil), 16)
        // An 8 GB Mac with the 4096 boundary and a 16k pool stops below 16.
        target.probeKeyBoundary = 4096
        let small = ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: nil)
        XCTAssertGreaterThanOrEqual(small, 5, "an M1/M2 8 GB Mac still probes its 5-row bound")
        XCTAssertLessThan(small, 16)
        let output = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16)
        let cost = ContinuousBatchingSelfCheck.exactnessPromptLengths(count: small + 1, keyBoundary: 4096, outputTokens: output)
            .compactMap { ContinuousBatchingSelfCheck.exactnessRowCost(promptTokens: $0, outputTokens: output) }
        XCTAssertLessThanOrEqual(cost.prefix(small).reduce(0, +), 16_384)
        XCTAssertGreaterThan(cost.reduce(0, +), 16_384)
        // Rows reserve whole blocks: a larger block size fits fewer rows.
        var coarse = target
        coarse.blockSizeTokens = 1024
        XCTAssertLessThan(ContinuousBatchingSelfCheck.ladderUpperBound(target: coarse, ownerPinned: nil, crashedSlots: nil), small)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessRowCost(promptTokens: 1000, outputTokens: 48, blockSizeTokens: 16), 1184)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessRowCost(promptTokens: 1000, outputTokens: 48, blockSizeTokens: 1024), 2048)
        XCTAssertNil(ContinuousBatchingSelfCheck.exactnessRowCost(promptTokens: .max, outputTokens: 48))
        // A stored grant wider than the shape the Mac holds now is served only
        // up to it, like one above the scheduler rows.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-probe-shape-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        try store.store(.init(
            key: key, decision: .init(slots: 16, reason: "granted", verifiedSlots: 16), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-13T00:00:00Z"
        ))
        XCTAssertEqual(target.grantableRows, small)
        var queued = target
        queued.queueLimit = 4
        XCTAssertEqual(queued.grantableRows, 4, "a grant never serves above the queue limit either")
        XCTAssertEqual(
            ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil)?
                .servedSlots,
            small
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheckResolution.resolve(
                store: store, target: target, ownerPinned: nil,
                provisional: .init(modelSHA256: "other", slots: 16)
            )?.servedSlots,
            small
        )
        // A served context too short for a row past the boundary verifies nothing.
        target.maxRequestTokens = 4096
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: nil, crashedSlots: nil), 1)
        XCTAssertEqual(target.grantableRows, 1)
        // The configured bounds still apply below the shape bound.
        target.maxRequestTokens = .max
        target.poolTokens = .max
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: target, ownerPinned: 8, crashedSlots: nil), 8)
    }

    /// A width whose probe rows never all decoded together is not verified:
    /// the decision uses the widths below it, and a prior grant above them is
    /// lowered to them.
    func testUnmetProbeShapeGrantsNoWidthItDidNotVerify() {
        let none = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: [], probeShapeUnmetAt: 2)
        XCTAssertEqual(none, .init(slots: 1, reason: "probe_shape_unmet_at_2", verifiedSlots: 1))
        let reconciledNone = ContinuousBatchingSelfCheck.reconcile(
            fresh: none, priorGrant: 8, serialTPS: 50, measurements: [], previousStreak: 0
        )
        XCTAssertEqual(reconciledNone.decision.slots, 1, "a prior grant is not kept above what was verified")

        let measurements = (2...11).map { m($0, tps: 40 * Double($0)) }
        let partial = ContinuousBatchingSelfCheck.decide(serialTPS: 50, measurements: measurements, probeShapeUnmetAt: 12)
        XCTAssertEqual(partial.reason, "granted")
        XCTAssertEqual(partial.verifiedSlots, 11)
        let reconciled = ContinuousBatchingSelfCheck.reconcile(
            fresh: partial, priorGrant: 16, serialTPS: 50, measurements: measurements, previousStreak: 0
        )
        XCTAssertLessThanOrEqual(reconciled.decision.slots, 11)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.servedSlots(decision: reconciled.decision, ownerPinned: 16, maxRows: 16), 11
        )
    }

    /// Probe prompts are cut to exact token lengths and keep the chat
    /// template's closing tokens.
    func testProbePromptsAreCutToExactLengthsKeepingTheTemplateClose() {
        let close = [900, 901, 902]
        let a = [1, 2] + Array(10 ..< 2_000) + close
        let b = [1, 2] + Array(5_000 ..< 5_100) + close
        let tail = ContinuousBatchingSelfCheck.commonSuffixLength(a, b)
        XCTAssertEqual(tail, 3)
        let fitted = ContinuousBatchingSelfCheck.fitPrompt(a, tail: tail, length: 1_030)
        XCTAssertEqual(fitted?.count, 1_030)
        XCTAssertEqual(Array(fitted?.suffix(3) ?? []), close)
        XCTAssertEqual(Array(fitted?.prefix(4) ?? []), [1, 2, 10, 11])
        XCTAssertNil(ContinuousBatchingSelfCheck.fitPrompt(b, tail: tail, length: 1_030), "too short to cut")
        XCTAssertNil(ContinuousBatchingSelfCheck.fitPrompt(a, tail: 5, length: 5))
        let lengths = ContinuousBatchingSelfCheck.exactnessPromptLengths(count: 8, keyBoundary: 4096, outputTokens: 48)
        let texts = ContinuousBatchingSelfCheck.exactnessTexts(lengths: lengths)
        XCTAssertEqual(texts.count, 8)
        XCTAssertEqual(Set(texts).count, 8)
        for (text, length) in zip(texts, lengths) {
            XCTAssertTrue(text.hasPrefix("Answer this: "))
            // Generous: each note paragraph is far more than 50 tokens' text.
            XCTAssertGreaterThan(text.count, length * 3)
        }
    }

    /// SPEC-038 FR-CB10 v0.3.21: the batched rate is the cohort's decode
    /// tokens over the common span (the longest row's), never a sum of
    /// per-row spans; no decode beside the whole cohort is no rate.
    func testCohortDecodeRateIsTotalTokensOverTheCommonSpan() {
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [47, 47, 47, 47], seconds: [1.0, 1.0, 0.98, 0.99]),
            188, accuracy: 1e-9
        )
        XCTAssertEqual(ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [0, 0], seconds: [0, 0]), 0)
        XCTAssertEqual(ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [16, 16], seconds: [0, 0]), 0)
        XCTAssertEqual(ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [16, 16], seconds: []), 0)
        XCTAssertEqual(ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [16, 16], seconds: [.nan, 0.5]), 64, accuracy: 1e-9)
    }

    /// #2548 item 1: every family moves to the one decode-only probe
    /// version, so a key stored by cb-probe-v2 (every family but glm5_next)
    /// or cb-probe-v3 (glm5_next) matches no live key and re-measures, while
    /// its grant carries the Mac through the re-run (`priorGrant`).
    func testEveryFamilyMovesToTheDecodeOnlyProbeVersion() {
        let base = ContinuousBatchingSelfCheckKey.currentRuntimeBuild
        XCTAssertEqual(ContinuousBatchingSelfCheck.probeVersion, "cb-probe-v4")
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024),
            "\(base)+cb-isolation-v1/decode11/verify11+cb-probe-v4/route1024"
        )
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 4096),
            "\(base)+cb-isolation-v1/decode11/verify11+cb-probe-v4/route4096"
        )
        XCTAssertTrue(ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(
            forwardBound: 11, routeKeyBoundary: 1024, forwardTokenCap: 8
        ).hasSuffix("+cb-probe-v4/route1024+flat8"))
        let qwen = ContinuousBatchingSelfCheckKey(
            modelSHA256: "3fed776d41b6883888541d19f71a3866acc3bc6e628402066b67e5ac0a676ff1",
            metallibSHA256: "16f1000b756e66caaee9ed0340f617e232aab36aa820e014012f0002c183214e",
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            hardwareClass: "apple-silicon:Apple M3 Ultra:ram-256gb",
            osBuild: "26.0 (25A354)",
            runtimeBuild: ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024),
            decodeWindow: 16
        )
        for old in ["cb-probe-v2/route1024", "cb-probe-v3/route1024"] {
            let stored = ContinuousBatchingSelfCheckKey(
                modelSHA256: qwen.modelSHA256, metallibSHA256: qwen.metallibSHA256,
                kernelIdentifier: qwen.kernelIdentifier, hardwareClass: qwen.hardwareClass, osBuild: qwen.osBuild,
                runtimeBuild: "\(base)+cb-isolation-v1/decode11/verify11+\(old)", decodeWindow: 16
            )
            XCTAssertNotEqual(qwen, stored, "a key stored by \(old) re-measures")
        }
    }

    /// #2548 item 1: the throughput rows decode a 256-token window after the
    /// first (prefill) token, as msb-throughput times its rows; the
    /// exactness probe keeps its own completion length unchanged.
    func testThroughputPassesDecodeAWindowOf256Tokens() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.throughputDecodeTokens, 256)
        XCTAssertEqual(ContinuousBatchingSelfCheck.throughputOutputTokens, 257)
        XCTAssertGreaterThanOrEqual(
            ContinuousBatchingSelfCheck.throughputOutputTokens,
            ContinuousBatchingSelfCheck.throughputDecodeTokens + 1
        )
        // The exactness probe is unchanged: max(48, required cohort tokens + 1).
        XCTAssertEqual(ContinuousBatchingSelfCheck.maxOutputTokens, 48)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 1), 48)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16), 48)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 64), 65)
        XCTAssertEqual(ContinuousBatchingSelfCheck.minimumAggregateGain, 1.2)
        // 256 decode tokens per row over a 2 s common span is 256 tok/s for
        // two rows: the rate counts decode tokens only, not the wall time
        // that included prefill.
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.cohortDecodeTPS(tokens: [256, 256], seconds: [2.0, 1.9]), 256, accuracy: 1e-9
        )
    }

    /// #2402 (SPEC-038 v0.3.59): a hybrid Qwen MoE scheduler prefilling above
    /// the 512-token default keys its grant on the chunk, so a grant measured
    /// at 512 re-runs the probes; with no chunk every key, glm5_next's
    /// included, is byte for byte the one stored before.
    func testHybridQwenMoEChunkKeysTheSelfCheckAndLeavesEveryOtherKeyUnchanged() throws {
        let base = ContinuousBatchingSelfCheckKey.currentRuntimeBuild
        let plain = ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024)
        XCTAssertEqual(plain, "\(base)+cb-isolation-v1/decode11/verify11+cb-probe-v4/route1024")
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024, promptChunkTokens: 2_048),
            plain + "+chunk2048"
        )
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(
                forwardBound: 11, routeKeyBoundary: 1024, smallMRoute: .stockOrder, promptChunkTokens: 2_048
            ),
            plain + "+small_m_stock_order+chunk2048"
        )
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024, forwardTokenCap: 8),
            "\(base)+cb-isolation-v1/decode8/verify8+cb-probe-v4/route1024+flat8"
        )
        let runtime = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ModelRuntime.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(runtime.contains("promptChunkTokens: scheduler.selfCheckPromptChunkTokens"))
        let scheduler = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ContinuousBatchScheduler.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(scheduler.contains(
            "guard (backend as? PagedKVSharedForwardBackend)?.isHybridQwenMoE == true,\n"
                + "              chunk > ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens"
        ))
    }

    /// #2548 item 1: the throughput passes time decode only on both sides
    /// for every family: the batch always runs as a cohort and its rate
    /// comes from the cohort span, the serial side from the stock decode
    /// rate; `decodeOnlyGain` no longer selects the measurement. The lone
    /// and same-order references use the throughput completion length.
    func testThroughputPassesCompareDecodeRatesOnly() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ContinuousBatchingSelfCheck.swift"),
            encoding: .utf8
        )
        // Check the cohort argument independently of nesting/indentation.
        let normalizedSource = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(normalizedSource.contains("idPrefix: \"cb-self-check-\\(attempt)-k\\(slots)-p\\(pass)\", cohort: true"))
        XCTAssertTrue(normalizedSource.contains("let serial = serialRate.decodeTPS"))
        XCTAssertTrue(normalizedSource.contains(
            "let aggregate = ContinuousBatchingSelfCheck.cohortDecodeTPS( tokens: batch.cohortDecodeTokens, seconds: batch.cohortDecodeSeconds )"
        ))
        XCTAssertTrue(normalizedSource.contains("let tokens = ContinuousBatchingSelfCheck.throughputOutputTokens"))
        XCTAssertTrue(normalizedSource.contains(
            "record.aloneOutputs = ContinuousBatchingSelfCheck.reusableAloneOutputs( record.aloneOutputs, storedTokens: record.aloneOutputTokens, tokens: tokens )"
        ))
        XCTAssertTrue(normalizedSource.contains(
            "if !ContinuousBatchingSelfCheck.cohortRanFullThroughputWindow(batch.cohortDecodeTokens) {"
        ))
        XCTAssertFalse(source.contains("target.decodeOnlyGain"))
        XCTAssertFalse(source.contains("serialRate.endToEndTPS :"))
        // The serial baseline runs its iterator to the max-token bound, not
        // through `generate`, which stops on the model stop set.
        let runtime = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ModelRuntime.swift"),
            encoding: .utf8
        )
        let serialStart = try XCTUnwrap(runtime.range(of: "func continuousBatchingSelfCheckSerialTPS("))
        let serialEnd = try XCTUnwrap(runtime.range(of: "func measureStartupThroughput(", range: serialStart.upperBound..<runtime.endIndex))
        let serialBody = String(runtime[serialStart.upperBound..<serialEnd.lowerBound])
        XCTAssertTrue(serialBody.contains("ContinuousBatchingSelfCheck.drainSerialDecode(&iterator"))
        XCTAssertFalse(serialBody.contains("generate(input:"))
    }

    /// #2548 M1: the serial baseline decodes exactly `throughputDecodeTokens`
    /// after its first token per prompt, past any stop token, as a batched
    /// throughput row does; a buyer request still ends it at once.
    func testSerialBaselineDecodesTheWholeThroughputWindowPastStopTokens() {
        let eos = 2
        var tokens = (0..<ContinuousBatchingSelfCheck.throughputOutputTokens)
            .map { $0 % 30 == 29 ? eos : 100 + $0 }.makeIterator()
        var ticks = 0.0
        let run = ContinuousBatchingSelfCheck.drainSerialDecode(&tokens, clock: {
            ticks += 1
            return Date(timeIntervalSince1970: ticks)
        }, shouldContinue: { true })
        XCTAssertEqual(run.count, ContinuousBatchingSelfCheck.throughputOutputTokens)
        XCTAssertEqual(run.count - 1, ContinuousBatchingSelfCheck.throughputDecodeTokens)
        XCTAssertEqual(run.firstTokenAt, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(run.endedAt, Date(timeIntervalSince1970: 2))

        var yielded = Array(repeating: eos, count: 300).makeIterator()
        var calls = 0
        let stopped = ContinuousBatchingSelfCheck.drainSerialDecode(&yielded, shouldContinue: {
            calls += 1
            return calls < 3
        })
        XCTAssertEqual(stopped.count, 3)
    }

    /// #2548 L2: throughput passes are checked for exactness over the probe
    /// length only, so a late flip past it in a 257-token row does not
    /// revoke a width the 48-token passes granted.
    func testThroughputExactnessComparesTheProbeLengthOnly() {
        let probe = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16)
        XCTAssertEqual(probe, ContinuousBatchingSelfCheck.maxOutputTokens)
        let reference = Array(0..<ContinuousBatchingSelfCheck.throughputOutputTokens)
        var lateFlip = reference
        lateFlip[200] = -1
        var earlyFlip = reference
        earlyFlip[10] = -1
        let cut = ContinuousBatchingSelfCheck.exactnessPrefix([reference, lateFlip, earlyFlip], tokens: probe)
        XCTAssertEqual(cut.map(\.count), [probe, probe, probe])
        XCTAssertEqual(cut[0], cut[1], "a flip past the probe length is not compared")
        XCTAssertNotEqual(cut[0], cut[2], "a flip within it still is")
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessPrefix([[1, 2]], tokens: probe), [[1, 2]])
        let source = (try? String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ContinuousBatchingSelfCheck.swift"),
            encoding: .utf8
        )) ?? ""
        let normalized = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(normalized.contains(
            "passes: passes.map { ContinuousBatchingSelfCheck.exactnessPrefix($0, tokens: probeTokens) }, alone: ContinuousBatchingSelfCheck.exactnessPrefix(batchReferences, tokens: probeTokens), prompts: prompts, label: \"batch\","
        ))
    }

    /// #2548: a throughput pass counts only when every row decoded the whole
    /// window beside the full cohort.
    func testThroughputPassNeedsEveryRowToDecodeTheWholeWindow() {
        let window = ContinuousBatchingSelfCheck.throughputDecodeTokens
        XCTAssertTrue(ContinuousBatchingSelfCheck.cohortRanFullThroughputWindow([window, window, window]))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRanFullThroughputWindow([window, 20, window]))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRanFullThroughputWindow([0, 0]))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRanFullThroughputWindow([]))
    }

    /// #2548: stored lone outputs are discarded only when the length they
    /// were requested at differs, not because a row ended early.
    func testStoredLoneOutputsAreKeptWhenARowEndedEarlyAtTheSameLength() {
        let tokens = ContinuousBatchingSelfCheck.throughputOutputTokens
        let early = [Array(repeating: 1, count: tokens), Array(repeating: 2, count: 30)]
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableAloneOutputs(early, storedTokens: tokens, tokens: tokens), early)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableAloneOutputs(early, storedTokens: 48, tokens: tokens), [])
        // Records written before the stored length keep the earlier rule.
        XCTAssertEqual(ContinuousBatchingSelfCheck.reusableAloneOutputs(early, storedTokens: nil, tokens: tokens), [])
        let full = [Array(repeating: 1, count: tokens)]
        XCTAssertEqual(ContinuousBatchingSelfCheck.reusableAloneOutputs(full, storedTokens: nil, tokens: tokens), full)
    }

    /// Changing the probe changes what a stored result means: the key moves,
    /// a stored refusal re-runs, and a stored grant keeps the Mac serving
    /// through the re-run.
    func testProbeVersionBumpRerunsTheCheckAndKeepsAStoredGrantMeanwhile() throws {
        let live = ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024)
        XCTAssertTrue(live.hasSuffix("+\(ContinuousBatchingSelfCheck.probeVersion)/route1024"), live)
        XCTAssertNotEqual(live, ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 4096))
        XCTAssertEqual(ContinuousBatchingSelfCheck.probeVersion, "cb-probe-v4")
        let v1 = "\(ContinuousBatchingSelfCheckKey.currentRuntimeBuild)+cb-isolation-v1/decode11/verify11"
        XCTAssertNotEqual(live, v1)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-probe-v4-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        var before = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", decodeWindow: 16
        )
        before.runtimeBuild = v1
        var after = before
        after.runtimeBuild = live
        let target = ContinuousBatchingSelfCheckTarget(key: after, maxRows: 16)
        try store.store(.init(
            key: before, decision: .init(slots: 1, reason: "row_divergence_at_12", verifiedSlots: 11), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-12T00:00:00Z"
        ))
        XCTAssertNil(store.decision(for: after))
        XCTAssertNil(ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil))
        try store.store(.init(
            key: before, decision: .init(slots: 16, reason: "granted", verifiedSlots: 16), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-12T00:00:00Z"
        ))
        XCTAssertNil(store.decision(for: after))
        let resolution = ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil)
        XCTAssertEqual(resolution?.servedSlots, 16)
        XCTAssertEqual(resolution?.report.decision, "prior_grant_pending_recheck")
        // The probe's lone outputs persist with the record (a deferred ladder resumes).
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: after, decision: nil, serialTPS: 0, measurements: [], aloneOutputs: [], inProgressSlots: 3, decidedAt: nil
        )
        record.probeAloneOutputs = [[1, 2], [3, 4]]
        try store.store(record)
        XCTAssertEqual(store.record(for: after)?.probeAloneOutputs, [[1, 2], [3, 4]])
    }

    /// A crash before any width or serial baseline exists (the first probe,
    /// or a re-measure that reset the baseline) is a correctness result, so
    /// it does not keep a prior grant as a throughput result would.
    func testCrashBeforeAnySerialBaselineRevokesAPriorGrant() {
        let crashed = ContinuousBatchingSelfCheck.decide(serialTPS: 0, measurements: [], crashedAt: 2)
        XCTAssertEqual(crashed, .init(slots: 1, reason: "crashed_at_2", verifiedSlots: 1))
        let reconciled = ContinuousBatchingSelfCheck.reconcile(
            fresh: crashed, priorGrant: 16, serialTPS: 0, measurements: [], previousStreak: 0
        )
        XCTAssertEqual(reconciled.decision.slots, 1)
        let unmet = ContinuousBatchingSelfCheck.decide(serialTPS: 0, measurements: [], probeShapeUnmetAt: 2)
        XCTAssertEqual(unmet.reason, "probe_shape_unmet_at_2")
        // A first-width probe divergence leaves no serial baseline either.
        let diverged = ContinuousBatchingSelfCheck.decide(serialTPS: 0, measurements: [m(2, exact: false, tps: 0)])
        XCTAssertEqual(diverged, .init(slots: 1, reason: "row_divergence_at_2", verifiedSlots: 1))
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reconcile(
                fresh: diverged, priorGrant: 16, serialTPS: 0, measurements: [m(2, exact: false, tps: 0)], previousStreak: 0
            ).decision.reason,
            "row_divergence_at_2"
        )
    }

    /// Stored lone outputs are reused only for the prompt they were generated
    /// from, at the probe's completion length.
    func testStoredProbeLoneOutputsAreReusedOnlyForTheirOwnPrompts() {
        let prompts = [[1, 2, 3], [4, 5, 6], [7, 8, 9]]
        let digests = prompts.map(ContinuousBatchingSelfCheck.promptSHA256)
        XCTAssertEqual(Set(digests).count, 3)
        let outputs = [[10, 11], [12, 13], [14, 15]]
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableLoneOutputs(outputs, digests: digests, prompts: prompts, outputTokens: 2),
            outputs
        )
        var changed = prompts
        changed[1] = [4, 5, 7]
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableLoneOutputs(outputs, digests: digests, prompts: changed, outputTokens: 2),
            [[10, 11]]
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableLoneOutputs(outputs, digests: digests, prompts: prompts, outputTokens: 3), []
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableLoneOutputs(outputs, digests: [], prompts: prompts, outputTokens: 2), []
        )
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.reusableLoneOutputs([[10, -1]], digests: digests, prompts: prompts, outputTokens: 2), []
        )
    }

    /// SPEC-038 FR-CB10 (stock order): a lone row and a two-row forward share
    /// one reduction order, so a two-row width is still compared with each
    /// prompt's lone run.
    func testStockOrderTwoRowWidthComparesWithLoneRuns() {
        XCTAssertFalse(ContinuousBatchingSelfCheck.usesSameOrderReference(route: .stockOrder, slots: 2))
        let lone = [[1, 2, 3], [4, 5, 6], [7, 8, 9]]
        let sameOrder = [[1, 2, 0], [4, 5, 0], [7, 8, 0]]
        let references = ContinuousBatchingSelfCheck.rowReferences(
            route: .stockOrder, slots: 2, lone: lone, sameOrder: sameOrder
        )
        XCTAssertEqual(references, [[1, 2, 3], [4, 5, 6]])
        let exact = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 5, 6]]], references: references
        )
        XCTAssertTrue(exact.rows.isEmpty)
        XCTAssertFalse(exact.countMismatch)
        // A row that matches only the same-order run is a divergence at two rows.
        let off = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 5, 0]]], references: references
        )
        XCTAssertEqual(off.rows.map { $0.row }, [1])
        XCTAssertEqual(off.rows.first?.pair.1, [4, 5, 6])
    }

    /// From three rows each row is compared with its prompt's same-order
    /// reference (the prompt run three times together, row 0). A row equal
    /// to its lone run also passes: the decode row bound can leave it in a
    /// forward of one or two rows. A row equal to neither is judged.
    func testStockOrderWidthsFromThreeCompareWithTheSameOrderReference() {
        for slots in [3, 4, 8, 16] {
            XCTAssertTrue(ContinuousBatchingSelfCheck.usesSameOrderReference(route: .stockOrder, slots: slots), "\(slots)")
        }
        let lone = [[1, 2, 3], [4, 5, 6], [7, 8, 9], [10, 11, 12]]
        let sameOrder = [[1, 2, 3], [4, 5, 0], [7, 0, 0], [10, 11, 12]]
        let references = ContinuousBatchingSelfCheck.rowReferences(
            route: .stockOrder, slots: 3, lone: lone, sameOrder: sameOrder
        )
        XCTAssertEqual(references, [[1, 2, 3], [4, 5, 0], [7, 0, 0]])
        let alternates = Array(lone.prefix(3))
        let sameOrderRows = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 5, 0], [7, 0, 0]]], references: references, exactAlternates: alternates
        )
        XCTAssertTrue(sameOrderRows.rows.isEmpty)
        let splitRow = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 5, 0], [7, 8, 9]]], references: references, exactAlternates: alternates
        )
        XCTAssertTrue(splitRow.rows.isEmpty, "a row equal to its lone run passes")
        let neither = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 9, 9], [7, 0, 0]], [[1, 2, 3], [4, 9, 9], [7, 0, 0]]],
            references: references, exactAlternates: alternates
        )
        XCTAssertEqual(neither.rows.map { $0.row }, [1], "each distinct row output is judged once")
        XCTAssertEqual(neither.rows.first?.pair.1, [4, 5, 0], "judged against the same-order reference")
        let short = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2, 3], [4, 5, 0]]], references: references, exactAlternates: alternates
        )
        XCTAssertTrue(short.countMismatch)
    }

    /// Stock order from three rows: a cohort run is judged only when every
    /// row decoded each token beside the whole cohort, so its forward (and
    /// kernel order) was fixed for its whole run. A row-bound split (bound 5,
    /// width 7: forwards of 5 and 2) keeps each row in one forward when every
    /// step is full width, so each row equals its same-order reference or
    /// its lone run. A row that also decoded in a narrower step may mix the
    /// two orders mid-run and is never judged: the width is a shape not met.
    func testStockOrderJudgesOnlyCohortRunsWhoseRowsKeptOneOrder() throws {
        // 8 tokens per row: 1 from prefill, 7 decoded.
        let rows = (0..<7).map { row in (0..<8).map { row * 100 + $0 } }
        XCTAssertTrue(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(
            outputs: rows, cohortDecodeTokens: Array(repeating: 7, count: 7)
        ))
        // One row's first decode ran before the cohort was whole.
        var mixed = Array(repeating: 7, count: 7)
        mixed[5] = 6
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(outputs: rows, cohortDecodeTokens: mixed))
        // Early rows decoded narrow, then the cohort decoded full width.
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(
            outputs: rows, cohortDecodeTokens: [3, 3, 7, 7, 7, 7, 7]
        ))
        // No cohort step at all, a missing count, or an empty row.
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(
            outputs: rows, cohortDecodeTokens: Array(repeating: 0, count: 7)
        ))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(
            outputs: rows, cohortDecodeTokens: Array(repeating: 7, count: 6)
        ))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(outputs: [], cohortDecodeTokens: []))
        XCTAssertFalse(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(outputs: [[]], cohortDecodeTokens: [-1]))
        // Each row is counted against its own length (self-check rows carry
        // no stop tokens, so in practice every row has the full length).
        XCTAssertTrue(ContinuousBatchingSelfCheck.cohortRowsRanInOneOrder(
            outputs: [[1, 2, 3], [4, 5]], cohortDecodeTokens: [2, 1]
        ))

        // The split case with every step full width: rows 0-4 in the
        // five-row forward equal their same-order reference, rows 5-6 in the
        // two-row forward equal their lone runs; both pass. The comparison
        // is not loosened: a row equal to neither is judged.
        let lone = (0..<7).map { row in (0..<8).map { row * 100 + $0 } }
        let sameOrder = lone.map { Array($0.dropLast()) + [-1] }
        let references = ContinuousBatchingSelfCheck.rowReferences(
            route: .stockOrder, slots: 7, lone: lone, sameOrder: sameOrder
        )
        let split = Array(sameOrder.prefix(5)) + Array(lone.suffix(2))
        XCTAssertTrue(ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [split], references: references, exactAlternates: lone
        ).rows.isEmpty)
        var wrong = split
        wrong[6][7] = 999
        XCTAssertEqual(ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [wrong], references: references, exactAlternates: lone
        ).rows.map { $0.row }, [6])

        // The measure loop checks the shape before any row is judged and
        // runs every stock order pass from three rows as a cohort.
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/ContinuousBatchingSelfCheck.swift"),
            encoding: .utf8
        )
        let normalized = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let shape = try XCTUnwrap(normalized.range(of: "reason=probe_mixed_order"))
        let probeJudged = try XCTUnwrap(normalized.range(of: "let probeCheck = try await checkRows("))
        XCTAssertLessThan(shape.lowerBound, probeJudged.lowerBound)
        let referenceShape = try XCTUnwrap(normalized.range(of: "reason=same_order_reference_mixed_order"))
        let referenceJudged = try XCTUnwrap(normalized.range(of: "guard let reference = ContinuousBatchingSelfCheck.sameOrderReference(run.outputs)"))
        XCTAssertLessThan(referenceShape.lowerBound, referenceJudged.lowerBound)
        let passShape = try XCTUnwrap(normalized.range(of: "reason=pass_mixed_order"))
        let passesJudged = try XCTUnwrap(normalized.range(of: "let passCheck = try await checkRows("))
        XCTAssertLessThan(passShape.lowerBound, passesJudged.lowerBound)
        XCTAssertTrue(normalized.contains("cohort: true"))
        XCTAssertFalse(normalized.contains("cohort: false"))
    }

    /// The three rows of a same-order reference run decode in the same
    /// batch-kernel forwards, so they must be identical; if they differ the
    /// reference is refused and the width fails.
    func testSameOrderReferenceWhoseRowsDisagreeFails() {
        XCTAssertEqual(ContinuousBatchingSelfCheck.sameOrderReferenceRows, 3)
        XCTAssertEqual(ContinuousBatchingSelfCheck.sameOrderReference([[5, 6], [5, 6], [5, 6]]), [5, 6])
        XCTAssertNil(ContinuousBatchingSelfCheck.sameOrderReference([[5, 6], [5, 6], [5, 7]]))
        XCTAssertNil(ContinuousBatchingSelfCheck.sameOrderReference([[5, 6], [5, 7], [5, 6]]))
        XCTAssertNil(ContinuousBatchingSelfCheck.sameOrderReference([[5, 6], [5, 6]]))
        XCTAssertNil(ContinuousBatchingSelfCheck.sameOrderReference([[5, 6], [5, 6], [5, 6], [5, 6]]))
        XCTAssertNil(ContinuousBatchingSelfCheck.sameOrderReference([]))
        // A width failed on its reference is a row divergence at that width:
        // the grant stays at or below the widths verified under it.
        let decision = ContinuousBatchingSelfCheck.decide(serialTPS: 10, measurements: [
            .init(slots: 2, conformant: true, aggregateTPS: 30),
            .init(slots: 3, conformant: false, aggregateTPS: 0, throughputMeasured: false),
        ])
        XCTAssertEqual(decision.verifiedSlots, 2)
        XCTAssertLessThanOrEqual(decision.slots, 2)
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.decide(serialTPS: 10, measurements: [
                .init(slots: 2, conformant: false, aggregateTPS: 0, throughputMeasured: false),
            ]).reason,
            "row_divergence_at_2"
        )
    }

    /// The row-invariant route keeps one reduction order for 1-16 rows: every
    /// width still compares with lone runs, with no alternate, and its
    /// self-check key is unchanged. Stock order keys apart from it.
    func testRowInvariantRouteKeepsLoneReferencesAndItsKey() {
        let lone = [[1, 2], [3, 4], [5, 6], [7, 8]]
        let sameOrder = [[1, 0], [3, 0], [5, 0], [7, 0]]
        for slots in 2...16 {
            XCTAssertFalse(ContinuousBatchingSelfCheck.usesSameOrderReference(route: .rowInvariant, slots: slots))
            XCTAssertFalse(ContinuousBatchingSelfCheck.usesSameOrderReference(route: .serialOnly, slots: slots))
        }
        XCTAssertEqual(
            ContinuousBatchingSelfCheck.rowReferences(route: .rowInvariant, slots: 4, lone: lone, sameOrder: sameOrder),
            lone
        )
        let flipped = ContinuousBatchingSelfCheck.rowsDifferingFromReference(
            passes: [[[1, 2], [3, 0], [5, 6], [7, 8]]], references: lone
        )
        XCTAssertEqual(flipped.rows.map { $0.row }, [1])
        XCTAssertEqual(ContinuousBatchingSelfCheckTarget(key: ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"), maxRows: 4).smallMRoute, .rowInvariant)
        let invariant = ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024)
        XCTAssertEqual(
            invariant,
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024, smallMRoute: .rowInvariant)
        )
        XCTAssertEqual(
            ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11, routeKeyBoundary: 1024, smallMRoute: .stockOrder),
            invariant + "+small_m_stock_order"
        )
    }

    /// Stored same-order references load from a record written before the
    /// fields existed, and round-trip.
    func testSameOrderReferencesRoundTripInTheStore() throws {
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: ContinuousBatchingSelfCheckKey(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"), decision: nil, serialTPS: 0, measurements: [], aloneOutputs: [],
            inProgressSlots: nil, decidedAt: nil
        )
        let old = try JSONEncoder().encode(record)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("same_order"))
        XCTAssertNil(try JSONDecoder().decode(ContinuousBatchingSelfCheckStore.Record.self, from: old).sameOrderOutputs)
        record.sameOrderOutputs = [[1, 2]]
        record.sameOrderPromptSHA256s = [ContinuousBatchingSelfCheck.promptSHA256([9])]
        record.probeSameOrderOutputs = [[3, 4]]
        record.probeSameOrderPromptSHA256s = [ContinuousBatchingSelfCheck.promptSHA256([8])]
        let decoded = try JSONDecoder().decode(
            ContinuousBatchingSelfCheckStore.Record.self, from: try JSONEncoder().encode(record)
        )
        XCTAssertEqual(decoded, record)
    }

    /// A Mac that could not hold two probe rows re-runs once its bound grows.
    func testProbeShapeUnavailableRerunsWhenTheShapeFits() {
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: .init(modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"),
            decision: .init(slots: 1, reason: "probe_shape_unavailable", verifiedSlots: 1), serialTPS: 0,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: nil
        )
        record.ladderBound = 1
        XCTAssertFalse(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 1))
        XCTAssertTrue(ContinuousBatchingSelfCheck.ladderBoundGrew(record: record, currentBound: 2))
    }

    /// #2325: a short served context or a small paged-KV pool caps the ladder
    /// at 1 with two configured rows, the bound that records
    /// `probe_shape_unavailable`. Both inputs are in the startup identity.
    func testShortContextOrSmallPoolLeavesNoProbeShape() throws {
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"
        )
        let fits = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 2)
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: fits, ownerPinned: nil, crashedSlots: nil), 2)
        let outputTokens = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: key.decodeWindow)
        let lengths = ContinuousBatchingSelfCheck.exactnessPromptLengths(
            count: 2, keyBoundary: fits.probeKeyBoundary, outputTokens: outputTokens
        )
        XCTAssertEqual(lengths.count, 2)
        var shortContext = fits
        // v0.3.71: a context just under the full shape shortens the long row
        // instead; only one with no room for a row past the boundary fails.
        shortContext.maxRequestTokens = lengths.max()! + outputTokens - 1
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: shortContext, ownerPinned: nil, crashedSlots: nil), 2)
        shortContext.maxRequestTokens = fits.probeKeyBoundary + outputTokens - 1
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: shortContext, ownerPinned: nil, crashedSlots: nil), 1)
        var smallPool = fits
        smallPool.poolTokens = try XCTUnwrap(ContinuousBatchingSelfCheck.exactnessRowCost(
            promptTokens: lengths[0], outputTokens: outputTokens, blockSizeTokens: fits.blockSizeTokens
        ))
        XCTAssertEqual(ContinuousBatchingSelfCheck.ladderUpperBound(target: smallPool, ownerPinned: nil, crashedSlots: nil), 1)
    }

    /// The store is owner-only: a file other users can read is ignored.
    func testStoreIgnoresAFileReadableByOtherUsers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ContinuousBatchingSelfCheckStore.fileName)
        let store = ContinuousBatchingSelfCheckStore(url: url)
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"
        )
        try store.store(.init(
            key: key, decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: nil
        ))
        XCTAssertNotNil(store.record(for: key))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertNil(store.record(for: key))
    }

    // MARK: - Revocation

    func testRevokedTupleIsNeitherCoveredNorSelfChecked() {
        let tuple = Self.studioTuple(metallib: Self.studioMetallib)
        let coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: [
            ContinuousBatchingRevocation(
                modelKey: "qwen/qwen3.6-35b-a3b",
                modelSHA256: tuple.modelSHA256,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            ),
        ])
        XCTAssertTrue(coverage.isRevoked(tuple))
        XCTAssertFalse(coverage.covers(tuple))
    }

    // MARK: - Store

    func testInterruptedWidthResumesItsPersistedInferenceUnits() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-width-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o"
        )
        let prompts = [[1, 2], [3, 4]]
        let probePrompts = [[5, 6], [7, 8]]
        let batch = ContinuousBatchingSelfCheckBatchRun(
            outputs: [[11, 12], [13, 14]], seconds: 2, cohortDecodeTokens: [1, 1], cohortDecodeSeconds: [1, 1]
        )
        let serial = ContinuousBatchingSelfCheckSerialRate(decodeTPS: 2, endToEndTPS: 1)
        var record = ContinuousBatchingSelfCheckStore.Record(
            key: key, decision: nil, serialTPS: 0, measurements: [], aloneOutputs: [],
            inProgressSlots: 2, decidedAt: nil
        )
        record.prepareWidth(slots: 2, prompts: prompts, probePrompts: probePrompts)
        record.widthProgress?.probe = batch
        record.widthProgress?.passes = [.init(serial: serial, batch: batch)]
        // A graceful yield clears the crash journal but keeps completed units.
        record.inProgressSlots = nil
        try store.store(record)

        let reopened = ContinuousBatchingSelfCheckStore(url: store.url)
        var resumed = try XCTUnwrap(reopened.record(for: key))
        resumed.prepareWidth(slots: 2, prompts: prompts, probePrompts: probePrompts)
        XCTAssertEqual(resumed.widthProgress, record.widthProgress)
        XCTAssertEqual(resumed.widthProgress?.passes.count, 1, "resume at pass 1, not pass 0")
        XCTAssertNil(resumed.inProgressSlots, "a bounded yield must not be recovered as a crash")
        XCTAssertNil(resumed.decision, "partial progress never authorizes a width")
        XCTAssertTrue(resumed.measurements.isEmpty)

        resumed.prepareWidth(slots: 2, prompts: prompts, probePrompts: [[99], [7, 8]])
        XCTAssertNil(resumed.widthProgress?.probe, "changed prompts invalidate the checkpoint")
        XCTAssertEqual(resumed.widthProgress?.passes.count, 0)
    }

    func testSelfCheckRejectsCancelledAndFailedSchedulerTerminals() {
        for status in [ContinuousBatchSchedulerTerminalStatus.stop, .length] {
            XCTAssertNoThrow(try ModelRuntime.validateContinuousBatchingSelfCheckTerminal(status))
        }
        XCTAssertThrowsError(try ModelRuntime.validateContinuousBatchingSelfCheckTerminal(.cancelled)) {
            XCTAssertTrue($0 is CancellationError)
        }
        for status in [ContinuousBatchSchedulerTerminalStatus.requestFailed, .batchFailed, .rejected] {
            XCTAssertThrowsError(try ModelRuntime.validateContinuousBatchingSelfCheckTerminal(status)) {
                XCTAssertEqual($0 as? ContinuousBatchSchedulerError, .requestFailed("self_check_\(status.rawValue)"))
            }
        }
    }

    func testCancelledSelfCheckDiscardsEvenASuccessfulSchedulerTerminal() async {
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try ModelRuntime.validateContinuousBatchingSelfCheckTerminal(.length)
                return false
            } catch {
                return error is CancellationError
            }
        }.value
        XCTAssertTrue(cancelled)
    }

    func testStoredDecisionIsKeyedOnModelRuntimeAndHardware() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-self-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "a", metallibSHA256: "b", kernelIdentifier: "k", hardwareClass: "h", osBuild: "26.5 (25F71)"
        )
        XCTAssertNil(store.decision(for: key))
        // A step in progress is stored without a decision; on reload that
        // marks a crash at that slot count.
        try store.store(.init(
            key: key, decision: nil, serialTPS: 50, measurements: [m(2, tps: 90)],
            aloneOutputs: [[1, 2], [3, 4]], inProgressSlots: 3, decidedAt: nil
        ))
        XCTAssertNil(store.decision(for: key))
        XCTAssertEqual(store.record(for: key)?.inProgressSlots, 3)
        XCTAssertEqual(store.record(for: key)?.aloneOutputs, [[1, 2], [3, 4]])
        try store.store(.init(
            key: key, decision: .init(slots: 4, reason: "granted", verifiedSlots: 4), serialTPS: 50,
            measurements: [m(2, tps: 90)], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertEqual(store.decision(for: key), .init(slots: 4, reason: "granted", verifiedSlots: 4))
        let newRuntime = ContinuousBatchingSelfCheckKey(
            modelSHA256: "a", metallibSHA256: "c", kernelIdentifier: "k", hardwareClass: "h", osBuild: "26.5 (25F71)"
        )
        XCTAssertNil(store.decision(for: newRuntime))
        let newOS = ContinuousBatchingSelfCheckKey(
            modelSHA256: "a", metallibSHA256: "b", kernelIdentifier: "k", hardwareClass: "h", osBuild: "26.6 (25G5)"
        )
        XCTAssertNil(store.decision(for: newOS), "evidence from before an OS upgrade is not reused")
        var newRuntime2 = key
        newRuntime2.runtimeBuild = "other-fork-revision/0.32.3+other"
        XCTAssertNil(store.decision(for: newRuntime2), "evidence from an older MLX fork pin is not reused")
        XCTAssertEqual(key.runtimeBuild, ContinuousBatchingSelfCheckKey.currentRuntimeBuild)
        var st = stat()
        XCTAssertEqual(lstat(store.url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    // MARK: - Studio Qwen3.6 regression: batching never goes off

    static let studioMetallib = "84e487182336648a826132e50e7a4cd2cae0bc77ac6eafa89cc72f3a964fdbaf"

    static func studioTuple(metallib: String) -> ContinuousBatchingRequestedTuple {
        ContinuousBatchingRequestedTuple(
            modelID: "qwen/qwen3.6-35b-a3b",
            modelSHA256: "3fed776d41b6883888541d19f71a3866acc3bc6e628402066b67e5ac0a676ff1",
            tokenizerSHA256: "eec97aac7c5f9ba9159d4784222300eccf5ff2e6b4aeb193c8c939c912633510",
            chatTemplateSHA256: "9cf4f46deaa06769f3240ada331ac0f348694db48ec2e8b51068935f77bb18f9",
            cacheClass: "mixed",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: "apple-silicon:Apple M3 Ultra:ram-256gb",
            metallibSHA256: metallib,
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            parityLabel: "",
            poolEpoch: 1
        )
    }

    func testShippedPolicyKeepsTheStudioQwenTupleBatching() throws {
        let data = try XCTUnwrap(Data(base64Encoded: AutotuneStaticInputs.bakedContinuousBatchingPolicyBase64))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(root["entries"] as? [[String: Any]])
        let studio = try XCTUnwrap(entries.first { $0["model_key"] as? String == "qwen/qwen3.6-35b-a3b" })
        XCTAssertNotEqual(studio["rollout"] as? String, "off", "the shipped policy must not revoke the live Studio tuple")

        // No revocation in the shipped policy, so default-on coverage holds on
        // the current runtime and on the next build's Metal library alike.
        let coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: [])
        XCTAssertTrue(coverage.covers(Self.studioTuple(metallib: Self.studioMetallib)))
        XCTAssertTrue(coverage.covers(Self.studioTuple(metallib: String(repeating: "f", count: 64))))

        // Before its self-check decides, the Studio keeps its configured slots
        // (provisional grant), so a restart on a new build never drops it to one.
        let plan = AutoServedSlots.plan(
            configuredSlots: 8, source: nil, draftConfigured: false, emergencyOff: false,
            provisionalPolicyEntry: true, recommendedSlots: { 16 },
            physicalMemoryBytes: 256 * 1_073_741_824
        )
        XCTAssertEqual(plan.initialServed, 8)
        XCTAssertGreaterThanOrEqual(plan.rows, 8)

        // Studio-shaped measurements (exact rows, aggregate gain) grant batching.
        let decision = ContinuousBatchingSelfCheck.decide(
            serialTPS: 95,
            measurements: [m(2, tps: 150), m(3, tps: 190), m(4, tps: 225), m(5, tps: 250),
                           m(6, tps: 270), m(7, tps: 285), m(8, tps: 300)]
        )
        XCTAssertEqual(decision.state, .granted(slots: decision.slots))
        XCTAssertGreaterThan(decision.slots, 1)
    }
}

/// SPEC-048-R016 (v0.1.32) on-device native-MTP qualification.
final class NativeMTPOnDeviceSelfCheckTests: XCTestCase {
    func testIdenticalOutputWithAGainPasses() {
        let verdict = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: [1, 2, 3], mtpSeconds: 0.5, ordinaryTokens: [1, 2, 3], ordinarySeconds: 0.8
        )
        XCTAssertTrue(verdict.passed)
        XCTAssertEqual(verdict.reason, "passed")
    }

    func testTokenMismatchKeepsNativeMTPOff() {
        let verdict = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: [1, 2, 4], mtpSeconds: 0.3, ordinaryTokens: [1, 2, 3], ordinarySeconds: 0.8
        )
        XCTAssertEqual(verdict, .init(passed: false, reason: "token_mismatch", speedup: 0))
    }

    func testAnyStrictGainPasses() {
        // SPEC-048 0.1.71: a 1.07x gain passes (it failed the old 1.15x bar).
        let verdict = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: [1, 2, 3], mtpSeconds: 0.75, ordinaryTokens: [1, 2, 3], ordinarySeconds: 0.8
        )
        XCTAssertTrue(verdict.passed)
        XCTAssertEqual(verdict.reason, "passed")
    }

    func testNoNetGainKeepsNativeMTPOff() {
        for mtpSeconds in [0.8, 0.9] {
            let verdict = NativeMTPOnDeviceSelfCheck.decide(
                mtpTokens: [1, 2, 3], mtpSeconds: mtpSeconds, ordinaryTokens: [1, 2, 3], ordinarySeconds: 0.8
            )
            XCTAssertFalse(verdict.passed)
            XCTAssertEqual(verdict.reason, "no_net_gain")
        }
    }

    func testEmptyReferenceKeepsNativeMTPOff() {
        XCTAssertEqual(
            NativeMTPOnDeviceSelfCheck.decide(mtpTokens: [], mtpSeconds: 0.1, ordinaryTokens: [], ordinarySeconds: 1).reason,
            "empty_output"
        )
    }

    /// The ordinary reference is claimed in the durable replay store and never
    /// released, so a restarted process must not reuse the previous run's
    /// request ids: a replayed id throws and keeps native MTP unadmitted.
    func testOrdinaryReferenceIDsDoNotReplayAcrossProcessRestart() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-mtp-selfcheck-\(UUID().uuidString)")
            .appendingPathComponent("claims", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let fingerprint = Data(repeating: 0x07, count: 32)
        func claimRun(_ authority: ContinuousBatchRuntimeReplayAuthority, nonce: String) throws -> [ContinuousBatchSchedulerReplayClaim] {
            try (0..<NativeMTPOnDeviceSelfCheck.repetitions).map { attempt in
                try authority.claim(ContinuousBatchSchedulerReplayKey(
                    requestID: NativeMTPOnDeviceSelfCheck.ordinaryReferenceRequestID(
                        challengeID: "native-mtp-selftest-journey-0001",
                        runNonce: nonce,
                        attempt: attempt
                    ),
                    fingerprintSHA256: fingerprint
                ))
            }
        }
        let firstProcess = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        XCTAssertTrue(firstProcess.durableAvailable)
        XCTAssertEqual(try claimRun(firstProcess, nonce: "aaaaaaaa"), [.claimed, .claimed])

        let restarted = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        // The 1.8.238 failure: same ids after a restart are a durable replay.
        XCTAssertEqual(try claimRun(restarted, nonce: "aaaaaaaa"), [.duplicateSameRequest, .duplicateSameRequest])
        XCTAssertEqual(try claimRun(restarted, nonce: "bbbbbbbb"), [.claimed, .claimed])
        XCTAssertNotEqual(
            NativeMTPOnDeviceSelfCheck.ordinaryReferenceRequestID(challengeID: "c", runNonce: "aaaaaaaa", attempt: 0),
            NativeMTPOnDeviceSelfCheck.ordinaryReferenceRequestID(challengeID: "c", runNonce: "aaaaaaaa", attempt: 1)
        )
    }
}

/// SPEC-038 FR-CB10 (v0.3.56, Related: #2389): on stock order a width from
/// three rows needs three copies of each probe prompt in the pool at once.
extension ContinuousBatchingSelfCheckTests {
    func testStockOrderReferenceBoundCoversThreeCopiesOfEachProbePrompt() {
        let key = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", decodeWindow: 16
        )
        var target = ContinuousBatchingSelfCheckTarget(key: key, maxRows: 16)
        // A pool with room for every probe row holds every reference too.
        XCTAssertEqual(ContinuousBatchingSelfCheck.stockOrderReferenceBound(target: target, maxCount: 16), 16)
        let output = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16)
        let costs = ContinuousBatchingSelfCheck.exactnessPromptLengths(count: 5, keyBoundary: target.probeKeyBoundary, outputTokens: output)
            .compactMap { ContinuousBatchingSelfCheck.exactnessRowCost(promptTokens: $0, outputTokens: output) }
        XCTAssertEqual(costs.count, 5)
        // Exactly the first four probe rows fit together, but not three
        // copies of the long second prompt.
        target.poolTokens = costs.prefix(4).reduce(0, +)
        XCTAssertEqual(ContinuousBatchingSelfCheck.exactnessProbeBound(target: target, maxCount: 16), 4)
        XCTAssertGreaterThan(3 * costs[1], target.poolTokens)
        let reference = ContinuousBatchingSelfCheck.stockOrderReferenceBound(target: target, maxCount: 16)
        XCTAssertEqual(reference, 2, "widths 1 and 2 need no reference")
        XCTAssertLessThan(reference, ContinuousBatchingSelfCheck.exactnessProbeBound(target: target, maxCount: 16))
        // The grant bound does not change: an unfit reference never lowers it.
        XCTAssertEqual(target.grantableRows, 4)
        // A pool that holds three copies of each of the first three prompts
        // gives at least three.
        target.poolTokens = 3 * costs.prefix(3).max()! + costs.prefix(4).reduce(0, +)
        XCTAssertGreaterThanOrEqual(ContinuousBatchingSelfCheck.stockOrderReferenceBound(target: target, maxCount: 16), 3)
        // A bound below three needs no reference.
        target.poolTokens = costs.prefix(2).reduce(0, +)
        XCTAssertEqual(ContinuousBatchingSelfCheck.stockOrderReferenceBound(target: target, maxCount: 16), 2)
    }
}
