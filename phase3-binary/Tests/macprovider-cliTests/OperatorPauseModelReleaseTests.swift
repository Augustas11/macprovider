import Foundation
import XCTest
@testable import MacProviderCLILib

/// #2772: a paused provider returns its model memory, still serves its own
/// local requests, and reloads before resume reopens routing.
final class OperatorPauseModelReleaseTests: XCTestCase {
    func testPauseReleasesModelAndResumeRestoresIt() async throws {
        let fixture = await Fixture()

        await fixture.controller.operatorPaused()
        var released = await fixture.runtime.isReleasedForOperatorPause
        var loaded = await fixture.runtime.isLoaded
        XCTAssertTrue(released)
        XCTAssertFalse(loaded)
        XCTAssertEqual(fixture.events.names, ["operator_pause_model_released"])

        await fixture.controller.operatorResuming()
        released = await fixture.runtime.isReleasedForOperatorPause
        loaded = await fixture.runtime.isLoaded
        XCTAssertFalse(released)
        XCTAssertTrue(loaded)
        XCTAssertEqual(fixture.events.names, ["operator_pause_model_released", "operator_pause_model_restored"])
    }

    func testRepeatedPauseReleasesOnce() async throws {
        let fixture = await Fixture()
        await fixture.controller.operatorPaused()
        await fixture.controller.operatorPaused()
        await fixture.controller.idleReleaseTickForTest()
        let releases = await fixture.runtime.releaseCount
        XCTAssertEqual(releases, 1)
    }

    func testResumeWithoutPauseDoesNothing() async throws {
        let fixture = await Fixture()
        await fixture.controller.operatorResuming()
        let restores = await fixture.runtime.restoreCount
        XCTAssertEqual(restores, 0)
        XCTAssertEqual(fixture.events.names, [])
    }

    func testPauseNeverUnloadsUnderLocalWorkAndReleasesOnceItEnds() async throws {
        let fixture = await Fixture(idleReleaseSeconds: 3_600)
        let lease = LocalPreemptionLease()
        guard case .admitted = await fixture.status.beginLocalRequest(lease) else {
            return XCTFail("a paused provider must admit local work")
        }

        await fixture.controller.operatorPaused()
        var releases = await fixture.runtime.releaseCount
        XCTAssertEqual(releases, 0, "local work keeps running through a pause")

        await fixture.status.finishLocalRequest(lease, completion: nil, failed: false)
        // The pending release does not wait out the idle threshold.
        await fixture.controller.idleReleaseTickForTest()
        releases = await fixture.runtime.releaseCount
        let released = await fixture.runtime.isReleasedForOperatorPause
        XCTAssertEqual(releases, 1)
        XCTAssertTrue(released)
        XCTAssertEqual(fixture.events.last?["trigger"] as? String, "operator_pause_idle")
    }

    func testLocalRequestWhilePausedReloadsAndIdleReleasesAgain() async throws {
        let fixture = await Fixture(idleReleaseSeconds: 0)
        await fixture.controller.operatorPaused()

        await fixture.controller.reloadForLocalUse()
        var loaded = await fixture.runtime.isLoaded
        XCTAssertTrue(loaded)
        XCTAssertEqual(fixture.events.last?["trigger"] as? String, "local_request_while_paused")

        await fixture.controller.idleReleaseTickForTest()
        loaded = await fixture.runtime.isLoaded
        let releases = await fixture.runtime.releaseCount
        XCTAssertFalse(loaded)
        XCTAssertEqual(releases, 2)
    }

    func testIdleTickKeepsAReloadedModelUntilTheIdleThreshold() async throws {
        let fixture = await Fixture(idleReleaseSeconds: 3_600)
        await fixture.controller.operatorPaused()
        await fixture.controller.reloadForLocalUse()
        // Local use counts as activity, so the model stays for the threshold.
        let lease = LocalPreemptionLease()
        guard case .admitted = await fixture.status.beginLocalRequest(lease) else {
            return XCTFail("local work must be admitted after the reload")
        }
        await fixture.status.finishLocalRequest(lease, completion: nil, failed: false)

        await fixture.controller.idleReleaseTickForTest()
        let loaded = await fixture.runtime.isLoaded
        XCTAssertTrue(loaded)
    }

    func testReloadForLocalUseIsANoOpWhenNotPaused() async throws {
        let fixture = await Fixture()
        await fixture.controller.reloadForLocalUse()
        let restores = await fixture.runtime.restoreCount
        XCTAssertEqual(restores, 0)
    }

    func testRestoreRetriesBoundedTimes() async throws {
        let fixture = await Fixture(restoreFailures: 2)
        await fixture.controller.operatorPaused()
        await fixture.controller.operatorResuming()
        let restores = await fixture.runtime.restoreCount
        let loaded = await fixture.runtime.isLoaded
        XCTAssertEqual(restores, 3)
        XCTAssertTrue(loaded)
        XCTAssertEqual(fixture.events.names.filter { $0 == "operator_pause_model_restore_failed" }.count, 2)
    }

    func testResumeIsRefusedWhileTheModelCannotBeReloaded() async throws {
        let fixture = await Fixture(restoreFailures: 5)
        await fixture.controller.operatorPaused()

        let resumed = await fixture.controller.operatorResuming()
        XCTAssertFalse(resumed, "routing must not reopen on an unloaded model")
        let paused = await fixture.controller.isPausedForTest()
        let released = await fixture.runtime.isReleasedForOperatorPause
        XCTAssertTrue(paused)
        XCTAssertTrue(released, "the release is kept so a later resume retries")

        let retried = await fixture.controller.operatorResuming()
        let loaded = await fixture.runtime.isLoaded
        XCTAssertTrue(retried)
        XCTAssertTrue(loaded)
    }

    func testResumeWithNothingReleasedSucceeds() async throws {
        let fixture = await Fixture()
        let resumed = await fixture.controller.operatorResuming()
        XCTAssertTrue(resumed)
    }

    func testFailedReleaseRetriesAtMostThreeTimes() async throws {
        let fixture = await Fixture(idleReleaseSeconds: 0, releaseFailures: 10)
        await fixture.controller.operatorPaused()
        for _ in 0..<6 {
            await fixture.controller.idleReleaseTickForTest()
        }
        let releases = await fixture.runtime.releaseCount
        XCTAssertEqual(releases, 3, "an unreleasable model must not be retried every poll")
    }

    func testRestoreTargetTakenOverElsewhereIsForgotten() async throws {
        let fixture = await Fixture(idleReleaseSeconds: 0)
        await fixture.controller.operatorPaused()
        // A creative hold or a model switch reloaded the weights itself.
        await fixture.runtime.reloadOutsideController()

        await fixture.controller.idleReleaseTickForTest()
        let releases = await fixture.runtime.releaseCount
        XCTAssertEqual(releases, 2, "the controller releases the reloaded model again")
    }

    // MARK: - ProviderStatus hooks

    func testPausedLocalRequestOnUnloadedModelRunsReloadHook() async throws {
        let status = makeStatus()
        await status.setOperatorPauseFence(true)
        await status.markLanguageUnloadedForCreativeHold(reason: "operator_paused_model_released")
        let calls = Counter()
        await status.setOperatorPauseLocalReloadHandler { calls.increment() }

        _ = await status.beginLocalRequest(LocalPreemptionLease())

        XCTAssertEqual(calls.value, 1)
    }

    func testReloadHookIsNotUsedWhenUnpausedOrLoaded() async throws {
        let status = makeStatus()
        let calls = Counter()
        await status.setOperatorPauseLocalReloadHandler { calls.increment() }

        let lease = LocalPreemptionLease()
        _ = await status.beginLocalRequest(lease)
        await status.finishLocalRequest(lease, completion: nil, failed: false)
        await status.setOperatorPauseFence(true)
        let paused = LocalPreemptionLease()
        _ = await status.beginLocalRequest(paused)
        await status.finishLocalRequest(paused, completion: nil, failed: false)

        await status.setOperatorPauseFence(false)
        await status.markLanguageUnloadedForCreativeHold(reason: "test")
        _ = await status.beginLocalRequest(LocalPreemptionLease())

        XCTAssertEqual(calls.value, 0)
    }

    func testLocalModelInterestStartsReloadOnlyWhilePausedAndReleased() async throws {
        let status = makeStatus()
        let calls = Counter()
        await status.setOperatorPauseLocalReloadHandler { calls.increment() }

        await status.noteLocalModelInterest()
        await status.setOperatorPauseFence(true)
        await status.noteLocalModelInterest()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.value, 0, "a loaded model needs no reload")

        await status.markLanguageUnloadedForCreativeHold(reason: "operator_paused_model_released")
        await status.noteLocalModelInterest()
        let deadline = Date().addingTimeInterval(2)
        while calls.value == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(calls.value, 1)
    }

    func testLocalModelInterestCoalescesReloads() async throws {
        let status = makeStatus()
        await status.setOperatorPauseFence(true)
        await status.markLanguageUnloadedForCreativeHold(reason: "operator_paused_model_released")
        let calls = Counter()
        let gate = Gate()
        await status.setOperatorPauseLocalReloadHandler {
            calls.increment()
            await gate.wait()
        }
        for _ in 0..<5 { await status.noteLocalModelInterest() }
        let deadline = Date().addingTimeInterval(2)
        while calls.value == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.value, 1, "polling must not stack reloads")
        await gate.open()
    }

    func testLocalModelInterestCountsAsActivityWhilePaused() async throws {
        let status = makeStatus()
        await status.setOperatorPauseFence(true)
        let future = Date().addingTimeInterval(600)
        let before = await status.secondsSinceLastActivityOrPrewarm(now: future)
        try await Task.sleep(nanoseconds: 20_000_000)
        await status.noteLocalModelInterest()
        let after = await status.secondsSinceLastActivityOrPrewarm(now: future)
        XCTAssertLessThan(after, before)
    }

    func testPauseReleaseFenceRequiresIdleAndClosesLocalAdmission() async throws {
        let status = makeStatus()
        let unpaused = await status.beginOperatorPauseModelRelease()
        XCTAssertFalse(unpaused, "only a paused provider releases its model")

        await status.setOperatorPauseFence(true)
        let lease = LocalPreemptionLease()
        guard case .admitted = await status.beginLocalRequest(lease) else { return XCTFail("local not admitted") }
        let busy = await status.beginOperatorPauseModelRelease()
        XCTAssertFalse(busy, "never release under local work")
        await status.finishLocalRequest(lease, completion: nil, failed: false)

        let fenced = await status.beginOperatorPauseModelRelease()
        XCTAssertTrue(fenced)
        let again = await status.beginOperatorPauseModelRelease()
        XCTAssertFalse(again)

        await status.endOperatorPauseModelRelease()
        let reopened = await status.beginLocalRequest(LocalPreemptionLease())
        guard case .admitted = reopened else { return XCTFail("local admission must reopen: \(reopened)") }
    }

    func testMemoryPressureIsReadFromTheProvider() {
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1),
            memoryPressureProvider: FixedPressure(pressure: .critical)
        )
        XCTAssertEqual(status.currentMemoryPressure(), .critical)
        XCTAssertTrue(IdlePrewarmer.memoryPressureBlocksPrewarm(.warning))
        XCTAssertTrue(IdlePrewarmer.memoryPressureBlocksPrewarm(.critical))
        XCTAssertFalse(IdlePrewarmer.memoryPressureBlocksPrewarm(.normal))
    }
}

private func makeStatus() -> ProviderStatus {
    ProviderStatus(
        modelID: "fixture-model",
        modelLoaded: true,
        capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 2)
    )
}

private struct Fixture {
    let runtime: FakePauseRuntime
    let status: ProviderStatus
    let controller: OperatorPauseModelRelease
    let events: PauseEventCapture

    init(idleReleaseSeconds: Double = 300, restoreFailures: Int = 0, releaseFailures: Int = 0) async {
        let runtime = FakePauseRuntime(restoreFailures: restoreFailures, releaseFailures: releaseFailures)
        let status = makeStatus()
        await status.setOperatorPauseFence(true)
        let events = PauseEventCapture()
        self.runtime = runtime
        self.status = status
        self.events = events
        self.controller = OperatorPauseModelRelease(
            runtime: { runtime },
            providerStatus: status,
            idleReleaseSeconds: idleReleaseSeconds,
            pollSeconds: 3_600,
            restoreAttempts: 3,
            retrySeconds: 0,
            log: { events.append($0) }
        )
    }
}

private enum FakeRuntimeError: Error { case failed }

private actor FakePauseRuntime: OperatorPauseReleasableRuntime {
    private var loaded = true
    private var released = false
    private var restoreFailures: Int
    private var releaseFailures: Int
    private(set) var releaseCount = 0
    private(set) var restoreCount = 0

    init(restoreFailures: Int, releaseFailures: Int) {
        self.restoreFailures = restoreFailures
        self.releaseFailures = releaseFailures
    }

    var isReleasedForOperatorPause: Bool { released }
    var isLoaded: Bool { loaded }

    func releaseForOperatorPause() async throws -> Bool {
        guard loaded, !released else { return false }
        releaseCount += 1
        if releaseFailures > 0 {
            releaseFailures -= 1
            throw FakeRuntimeError.failed
        }
        loaded = false
        released = true
        return true
    }

    @discardableResult
    func restoreAfterOperatorPause() async throws -> Bool {
        guard released else { return false }
        restoreCount += 1
        if restoreFailures > 0 {
            restoreFailures -= 1
            throw FakeRuntimeError.failed
        }
        released = false
        loaded = true
        return true
    }

    func reloadOutsideController() {
        released = false
        loaded = true
    }
}

private final class PauseEventCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String: Any]] = []

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values.compactMap { $0["event"] as? String }
    }

    var last: [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }

    func append(_ event: [String: Any]) {
        lock.lock()
        values.append(event)
        lock.unlock()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private struct FixedPressure: MemoryPressureProviding {
    let pressure: ProviderMemoryPressure
    func currentMemoryPressure() -> ProviderMemoryPressure { pressure }
}
