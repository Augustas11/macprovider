import XCTest
@testable import MacProviderCLILib

final class StreamingIdleTimeoutTests: XCTestCase {
    func testStructuredStreamingIdleTimeoutUsesDeferredSixtySecondDefault() {
        XCTAssertEqual(ModelRuntime.structuredStreamingIdleTimeoutSeconds, 60)
    }
}
