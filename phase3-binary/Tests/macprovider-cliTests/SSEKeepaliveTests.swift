import XCTest
@testable import MacProviderCLILib

final class SSEKeepaliveTests: XCTestCase {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return lines.count }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    func testCommentIsAnSSECommentClientsIgnore() {
        XCTAssertEqual(SSEKeepalive.comment, ": keepalive\n\n")
        XCTAssertFalse(SSEKeepalive.comment.hasPrefix("data:"))
    }

    func testQuietStreamGetsACommentEveryIntervalAndOutputResetsTheClock() {
        let sink = Sink()
        let keepalive = SSEKeepalive(interval: .seconds(10)) { sink.append(SSEKeepalive.comment) }
        let start = ContinuousClock.now
        keepalive.noteOutput(at: start)
        XCTAssertFalse(keepalive.tick(now: start.advanced(by: .seconds(5))))
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(11))))
        XCTAssertFalse(keepalive.tick(now: start.advanced(by: .seconds(15))))
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(22))))
        XCTAssertEqual(sink.all, [SSEKeepalive.comment, SSEKeepalive.comment])
        keepalive.stop()
        XCTAssertFalse(keepalive.tick(now: start.advanced(by: .seconds(60))), "Nothing may follow the end of the stream")
        XCTAssertEqual(sink.count, 2)
    }

    func testKeepalivesStopAfterTheQuietLimitWithoutData() {
        let sink = Sink()
        let keepalive = SSEKeepalive(interval: .seconds(10), quietLimit: .seconds(300)) { sink.append(SSEKeepalive.comment) }
        let start = ContinuousClock.now
        keepalive.noteOutput(at: start)
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(290))))
        XCTAssertFalse(keepalive.tick(now: start.advanced(by: .seconds(301))), "A wedged runtime is not kept open")
        keepalive.noteOutput(at: start.advanced(by: .seconds(302)))
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(313))), "New data re-arms the keepalive")
        XCTAssertEqual(sink.count, 2)
    }

    func testAReplyWaitingForABuyerIsKeptOpenPastTheQuietLimit() {
        let sink = Sink()
        let lease = LocalPreemptionLease()
        let keepalive = SSEKeepalive(interval: .seconds(10), quietLimit: .seconds(300), emit: {
            sink.append(SSEKeepalive.comment)
        }, isWaiting: { lease.isWaitingForBuyer })
        let start = ContinuousClock.now
        keepalive.noteOutput(at: start)
        lease.setWaitingForBuyer(true, progress: 1)
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(900))))
        lease.setWaitingForBuyer(false, progress: 1)
        XCTAssertTrue(keepalive.tick(now: start.advanced(by: .seconds(1_190))), "The quiet clock starts when the wait ends")
        XCTAssertFalse(keepalive.tick(now: start.advanced(by: .seconds(1_201))))
        XCTAssertEqual(sink.count, 2)
    }

    func testAWaitWithoutSchedulerProgressStopsCountingAsAWait() {
        let lease = LocalPreemptionLease()
        lease.setWaitingForBuyer(true, progress: 1)
        let start = ContinuousClock.now
        XCTAssertTrue(lease.isWaitingForBuyer(at: start.advanced(by: .seconds(60))))
        XCTAssertFalse(lease.isWaitingForBuyer(at: start.advanced(by: .seconds(121))))
    }

    func testHeartbeatRunsOnlyWhileTheStreamIsOpen() async throws {
        let sink = Sink()
        let keepalive = SSEKeepalive(interval: .milliseconds(50)) { sink.append(SSEKeepalive.comment) }
        // A tool call being buffered: the runtime writes nothing for a while.
        // Generous waits keep this stable on a loaded CI runner.
        try await keepalive.during { try await Task.sleep(for: .seconds(1)) }
        let emitted = sink.count
        XCTAssertGreaterThanOrEqual(emitted, 1)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(sink.count, emitted, "No keepalive after the stream ends")
    }

    func testThrowingStreamStillStopsTheHeartbeat() async {
        let sink = Sink()
        let keepalive = SSEKeepalive(interval: .milliseconds(50)) { sink.append(SSEKeepalive.comment) }
        struct Failure: Error {}
        do {
            _ = try await keepalive.during { () async throws -> Int in throw Failure() }
            XCTFail("expected the stream error")
        } catch {}
        XCTAssertFalse(keepalive.tick(now: ContinuousClock.now.advanced(by: .seconds(1))))
    }
}
