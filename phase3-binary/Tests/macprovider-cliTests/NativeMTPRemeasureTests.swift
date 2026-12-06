import Foundation
import XCTest
@testable import MacProviderCLILib

/// #2530 item 2.4 (Related: #2530): one noisy load-time self-check no longer
/// turns native MTP off for the life of the process. A speed-only miss is
/// measured again with bounded backoff; an exactness failure is not.
final class NativeMTPRemeasureTests: XCTestCase {
    private typealias Remeasure = NativeMTPOnDeviceSelfCheck.Remeasure

    func testOnlyASpeedOnlyMissIsRetried() {
        XCTAssertTrue(Remeasure.isRetryable(rejection: "selftest_no_net_gain"))
        XCTAssertTrue(Remeasure.isRetryable(rejection: "selftest_backpressure"))
        for reason in [
            "selftest_token_mismatch", "selftest_empty_output", "selftest_no_probe_points",
            "selftest_execution_failed", "selftest_scheduler_unavailable", "selftest_passed", "",
        ] {
            XCTAssertFalse(Remeasure.isRetryable(rejection: reason), reason)
        }
    }

    /// The verdict a re-measure acts on is the same full admission: a point
    /// that misses the 3% bar still fails, so a retry serves only on a
    /// measured gain.
    func testTheRetriedVerdictIsTheLoadTimeVerdict() {
        let tokens = [1, 2, 3, 4]
        let noisy = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: tokens, mtpSeconds: 1.0, ordinaryTokens: tokens, ordinarySeconds: 1.02)
        XCTAssertFalse(noisy.passed)
        XCTAssertTrue(Remeasure.isRetryable(rejection: "selftest_\(noisy.reason)"))
        let mismatch = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: [1, 2, 3, 5], mtpSeconds: 0.5, ordinaryTokens: tokens, ordinarySeconds: 1.0)
        XCTAssertFalse(mismatch.passed)
        XCTAssertFalse(Remeasure.isRetryable(rejection: "selftest_\(mismatch.reason)"))
        let gain = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: tokens, mtpSeconds: 1.0, ordinaryTokens: tokens, ordinarySeconds: 1.2)
        XCTAssertTrue(gain.passed)
    }

    func testBackoffDoublesAndIsCapped() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var schedule = Remeasure(attempt: 0, failedAt: start, requestsAtFailure: 0)
        XCTAssertEqual(schedule.waitSeconds, 600)
        XCTAssertEqual(schedule.requestThreshold, 64)
        var waits: [Double] = []
        var thresholds: [Int] = []
        for _ in 0 ..< 12 {
            waits.append(schedule.waitSeconds)
            thresholds.append(schedule.requestThreshold)
            schedule = schedule.afterMiss(at: start, requestsTotal: 0)
        }
        XCTAssertEqual(Array(waits.prefix(6)), [600, 1_200, 2_400, 4_800, 9_600, 14_400])
        XCTAssertEqual(waits.max(), Remeasure.maxSeconds)
        XCTAssertEqual(Array(thresholds.prefix(8)), [64, 128, 256, 512, 1_024, 2_048, 4_096, 4_096])
        XCTAssertEqual(thresholds.max(), Remeasure.maxRequests)
        XCTAssertEqual(schedule.attempt, 12)
        let far = Remeasure(attempt: Int.max - 1, failedAt: start, requestsAtFailure: 0)
        XCTAssertEqual(far.waitSeconds, Remeasure.maxSeconds)
        XCTAssertEqual(far.requestThreshold, Remeasure.maxRequests)
    }

    func testDueAfterTimeOrServedRequestsWhicheverFirst() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let schedule = Remeasure(attempt: 1, failedAt: start, requestsAtFailure: 500)
        XCTAssertFalse(schedule.isDue(now: start.addingTimeInterval(1_199), requestsTotal: 627))
        XCTAssertTrue(schedule.isDue(now: start.addingTimeInterval(1_200), requestsTotal: 500))
        XCTAssertTrue(schedule.isDue(now: start.addingTimeInterval(1), requestsTotal: 628))
        let next = schedule.afterMiss(at: start.addingTimeInterval(1_200), requestsTotal: 640)
        XCTAssertEqual(next.attempt, 2)
        XCTAssertEqual(next.requestsAtFailure, 640)
        XCTAssertFalse(next.isDue(now: start.addingTimeInterval(1_201), requestsTotal: 641))
    }

    private actor Calls {
        var remeasures = 0
        func record() { remeasures += 1 }
    }

    func testDriverRunsOnlyWhenDueAndIdle() async {
        let calls = Calls()
        func driver(due: Bool, idle: Bool, turn: ContinuousBatchingSelfCheckTurn? = nil) -> NativeMTPRemeasureDriver {
            NativeMTPRemeasureDriver(
                turn: turn,
                idle: { idle },
                due: { _ in due },
                remeasure: { await calls.record() }
            )
        }
        let notDue = await driver(due: false, idle: true).step(now: Date())
        XCTAssertFalse(notDue)
        let busy = await driver(due: true, idle: false).step(now: Date())
        XCTAssertFalse(busy)
        var remeasures = await calls.remeasures
        XCTAssertEqual(remeasures, 0)
        let turn = ContinuousBatchingSelfCheckTurn()
        let ran = await driver(due: true, idle: true, turn: turn).step(now: Date())
        XCTAssertTrue(ran)
        remeasures = await calls.remeasures
        XCTAssertEqual(remeasures, 1)
        // The turn was released: the next holder gets it at once.
        let acquired = await turn.acquire()
        XCTAssertTrue(acquired)
        await turn.release()
    }

    /// #2586: every remeasure attempt and depth step-down probe mints a fresh
    /// request/idempotency key across both native and ordinary legs so retries
    /// never replay cached 0.000s timings or expire with idempotencyWindowExpired.
    func testFreshIdempotencyKeysAcrossRemeasureAttemptsAndDepths() {
        var seen: Set<String> = []
        let challengeID = "inkling-challenge-1"
        for remeasure in 0 ..< 4 {
            let nativeNonce = "remeasure-\(remeasure)-native"
            let ordinaryNonce = "remeasure-\(remeasure)-ordinary"
            for depth in NativeMTPOnDeviceSelfCheck.candidateProposalDepths(startingAt: 6) {
                for attempt in 0 ..< NativeMTPOnDeviceSelfCheck.repetitions {
                    let challengeKey = NativeMTPOnDeviceSelfCheck.nativeChallengeRequestID(
                        challengeID: challengeID, runNonce: nativeNonce, depth: depth, attempt: attempt
                    )
                    XCTAssertTrue(seen.insert(challengeKey).inserted, "duplicate challenge key: \(challengeKey)")

                    let workloadKey = NativeMTPOnDeviceSelfCheck.nativeWorkloadRequestID(
                        label: "ctx200_out128", runNonce: nativeNonce, depth: depth, attempt: attempt
                    )
                    XCTAssertTrue(seen.insert(workloadKey).inserted, "duplicate workload key: \(workloadKey)")
                }
            }
            for attempt in 0 ..< NativeMTPOnDeviceSelfCheck.repetitions {
                let ordinaryKey = NativeMTPOnDeviceSelfCheck.ordinaryReferenceRequestID(
                    challengeID: "\(challengeID)-speed", runNonce: ordinaryNonce, attempt: attempt
                )
                XCTAssertTrue(seen.insert(ordinaryKey).inserted, "duplicate ordinary key: \(ordinaryKey)")
            }
        }
        // 4 remeasures * (4 depths * 2 repetitions * 2 native legs + 2 ordinary attempts) = 72 unique keys.
        XCTAssertEqual(seen.count, 72)
    }
}
