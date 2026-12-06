import Darwin
import Foundation
@testable import MacProviderCLILib
import XCTest

final class InferenceRelayQueuePressureTests: XCTestCase {
    func testPreAdmissionQueuePressureReachesTheCoordinatorAsReroutableQueueFull() throws {
        for schedulerError in [ContinuousBatchSchedulerError.backpressure, .queueWaitTimedOut] {
            let error = try XCTUnwrap(schedulerError.asAPIError())
            let frame = InferenceRelay.errorEndFrame(requestID: "req-1", error: error, chunksSent: 0)
            XCTAssertEqual(frame["status"] as? String, "error_queue_full", "\(error.code)")
            XCTAssertNil(frame["retryable"], "error_queue_full carries no provider retryable override")
        }
    }

    func testPostTokenDeliveryBackpressureIsNotReroutable() throws {
        let error = try XCTUnwrap(ContinuousBatchSchedulerError.deliveryBackpressure.asAPIError())
        let frame = InferenceRelay.errorEndFrame(requestID: "req-1", error: error, chunksSent: 3)
        XCTAssertEqual(
            frame["status"] as? String,
            "error_internal",
            "tokens may already have reached the buyer; re-routing would re-run work that partly happened"
        )
    }

    func testBatchedContextRejectionReachesTheCoordinatorAsContextExceeded() throws {
        let error = try XCTUnwrap(ContinuousBatchSchedulerError.contextLengthExceeded(
            promptTokens: 40,
            maxOutputTokens: 199_960,
            contextTokens: 131_072
        ).asAPIError())
        let frame = InferenceRelay.errorEndFrame(requestID: "req-1", error: error, chunksSent: 0)
        XCTAssertEqual(
            frame["status"] as? String,
            "error_context_exceeded",
            "a request over the batched context cap is the buyer's 413, not a retryable provider 502"
        )
    }

    func testPrivacyQueuePressureOmitsRequestIDFromStderr() throws {
        let error = try XCTUnwrap(ContinuousBatchSchedulerError.backpressure.asAPIError())
        let privacyRequestID = "req-privacy-stderr-canary-\(UUID().uuidString)"
        let ordinaryRequestID = "req-ordinary-stderr-canary-\(UUID().uuidString)"

        let privacyStderr = try captureStderr {
            let frame = InferenceRelay.errorEndFrame(
                requestID: privacyRequestID,
                error: error,
                chunksSent: 0,
                privacyClass: true
            )
            XCTAssertEqual(frame["status"] as? String, "error_queue_full")
        }
        XCTAssertFalse(privacyStderr.contains(privacyRequestID))
        XCTAssertFalse(privacyStderr.contains("request_id="))
        XCTAssertTrue(privacyStderr.contains("event=batching_relay_queue_pressure"))

        let ordinaryStderr = try captureStderr {
            let frame = InferenceRelay.errorEndFrame(
                requestID: ordinaryRequestID,
                error: error,
                chunksSent: 0,
                privacyClass: false
            )
            XCTAssertEqual(frame["status"] as? String, "error_queue_full")
        }
        XCTAssertTrue(ordinaryStderr.contains("request_id=\(ordinaryRequestID)"))
    }

    private func captureStderr(_ body: () throws -> Void) throws -> String {
        let saved = dup(STDERR_FILENO)
        XCTAssertGreaterThanOrEqual(saved, 0)
        var pipeFDs: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&pipeFDs), 0)
        XCTAssertGreaterThanOrEqual(dup2(pipeFDs[1], STDERR_FILENO), 0)
        close(pipeFDs[1])
        var restored = false
        defer {
            if !restored {
                _ = dup2(saved, STDERR_FILENO)
                close(saved)
                close(pipeFDs[0])
            }
        }
        try body()
        _ = dup2(saved, STDERR_FILENO)
        close(saved)
        restored = true
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(pipeFDs[0], &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else {
                break
            }
        }
        close(pipeFDs[0])
        return String(decoding: data, as: UTF8.self)
    }
}
