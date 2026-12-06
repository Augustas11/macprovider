import Foundation
import NIOHTTP1
import XCTest
@testable import MacProviderCLILib

final class LocalOnlyHTTPServerTests: XCTestCase {
    private let validKey = "mlbu_local_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    func testBearerAndAnthropicHeaderClassifyLoopbackAsLocal() {
        var bearerHeaders = HTTPHeaders()
        bearerHeaders.add(name: "Authorization", value: "Bearer \(validKey)")
        XCTAssertEqual(
            RouterHandler.requestOrigin(
                headers: bearerHeaders,
                settlementMetadata: nil,
                peerIsLoopback: true,
                localAPIKey: validKey
            ),
            .local
        )

        var anthropicHeaders = HTTPHeaders()
        anthropicHeaders.add(name: "x-api-key", value: validKey)
        XCTAssertEqual(
            RouterHandler.requestOrigin(
                headers: anthropicHeaders,
                settlementMetadata: nil,
                peerIsLoopback: true,
                localAPIKey: validKey
            ),
            .local
        )
    }

    func testInvalidKeyOrNonLoopbackOrCoordinatorMarkerStaysNetwork() {
        var wrongKeyHeaders = HTTPHeaders()
        wrongKeyHeaders.add(name: "Authorization", value: "Bearer wrong_key")
        XCTAssertEqual(
            RouterHandler.requestOrigin(
                headers: wrongKeyHeaders,
                settlementMetadata: nil,
                peerIsLoopback: true,
                localAPIKey: validKey
            ),
            .network
        )

        var remoteHeaders = HTTPHeaders()
        remoteHeaders.add(name: "Authorization", value: "Bearer \(validKey)")
        XCTAssertEqual(
            RouterHandler.requestOrigin(
                headers: remoteHeaders,
                settlementMetadata: nil,
                peerIsLoopback: false,
                localAPIKey: validKey
            ),
            .network
        )

        var coordinatorHeaders = HTTPHeaders()
        coordinatorHeaders.add(name: "Authorization", value: "Bearer \(validKey)")
        coordinatorHeaders.add(name: "X-MacProvider-Origin", value: "coordinator")
        XCTAssertEqual(
            RouterHandler.requestOrigin(
                headers: coordinatorHeaders,
                settlementMetadata: nil,
                peerIsLoopback: true,
                localAPIKey: validKey
            ),
            .network
        )
    }

    func testDNSRebindingHostHeaderGuard() {
        for allowed in ["localhost", "localhost:8080", "127.0.0.1", "127.0.0.1:8080", "127.0.1.1:11434", "[::1]", "[::1]:8080"] {
            var headers = HTTPHeaders()
            headers.add(name: "Host", value: allowed)
            XCTAssertNoThrow(try RouterHandler.validateLoopbackHostHeader(headers), "Expected \(allowed) to pass")
        }

        for blocked in [
            "", " ", "evil.com", "evil.com:8080", "127.0.0.1.evil.com", "localhost.evil.com",
            "192.168.1.5:8080", "[::1", "[::1]evil.com", "[::1]:bad", "localhost:evil",
            "127.0.0.1:8080@evil.com", "127.999.0.1", "127.0.0.1:0", "127.0.0.1:70000"
        ] {
            var headers = HTTPHeaders()
            headers.add(name: "Host", value: blocked)
            XCTAssertThrowsError(try RouterHandler.validateLoopbackHostHeader(headers), "Expected \(blocked) to be rejected")
        }

        // Missing Host header is rejected when required (HTTP/1.1 local-only), and duplicate Host headers are always rejected.
        XCTAssertThrowsError(try RouterHandler.validateLoopbackHostHeader(HTTPHeaders(), requireHostHeader: true))
        var dup = HTTPHeaders()
        dup.add(name: "Host", value: "127.0.0.1:8080")
        dup.add(name: "Host", value: "evil.com:8080")
        XCTAssertThrowsError(try RouterHandler.validateLoopbackHostHeader(dup))
    }

    func testEmbeddingsAccessAllowsBearerKeyAndBlocksDNSRebinding() {
        var goodHeaders = HTTPHeaders()
        goodHeaders.add(name: "Authorization", value: "Bearer \(validKey)")
        goodHeaders.add(name: "Host", value: "127.0.0.1:8080")
        XCTAssertNoThrow(try RouterHandler.validateEmbeddingsAccess(headers: goodHeaders, peerIsLoopback: true, localAPIKey: validKey))

        var rebindHeaders = HTTPHeaders()
        rebindHeaders.add(name: "Authorization", value: "Bearer \(validKey)")
        rebindHeaders.add(name: "Host", value: "attacker.example:8080")
        XCTAssertThrowsError(try RouterHandler.validateEmbeddingsAccess(headers: rebindHeaders, peerIsLoopback: true, localAPIKey: validKey))
    }
}
