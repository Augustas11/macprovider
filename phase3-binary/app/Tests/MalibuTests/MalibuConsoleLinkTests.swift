import XCTest
@testable import Malibu

/// 2-Surface Product Boundary: buyer account screens are Console deep links.
/// These URLs are a contract with `MalibuAI/malibu` (`test/console-deep-links.test.mjs`).
final class MalibuConsoleLinkTests: XCTestCase {
    func testTabDeepLinks() {
        XCTAssertEqual(MalibuConsoleLink.balance.url.absoluteString, "https://malibu.tech/console/balance")
        XCTAssertEqual(MalibuConsoleLink.keys.url.absoluteString, "https://malibu.tech/console/keys")
        XCTAssertEqual(MalibuConsoleLink.activity.url.absoluteString, "https://malibu.tech/console/activity")
        XCTAssertEqual(MalibuConsoleLink.models.url.absoluteString, "https://malibu.tech/console/models")
    }

    func testEveryTabHasATitleAndIsListedOnce() {
        XCTAssertEqual(MalibuConsoleLink.allCases.map(\.rawValue), ["balance", "keys", "activity", "models"])
        XCTAssertTrue(MalibuConsoleLink.allCases.allSatisfy { !$0.title.isEmpty })
        XCTAssertEqual(MalibuConsoleLink.openInConsole, "Open in Malibu Console")
    }

    func testChatDeepLinkEncodesModelID() {
        XCTAssertEqual(MalibuConsoleLink.chat(model: "glm-5.3-flash").absoluteString,
                       "https://malibu.tech/console/?model=glm-5.3-flash")
        XCTAssertEqual(MalibuConsoleLink.chat(model: "mlx-community/Qwen3.6 35B&x").absoluteString,
                       "https://malibu.tech/console/?model=mlx-community/Qwen3.6%2035B%26x")
    }

    func testPiKeysLinkUsesConsoleKeysTab() {
        XCTAssertEqual(ConnectedAppConfiguration.piConsoleKeysURL, MalibuConsoleLink.keys.url)
    }
}
