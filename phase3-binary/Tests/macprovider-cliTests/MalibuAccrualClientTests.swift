import Foundation
import XCTest
@testable import MacProviderCLILib

final class MalibuAccrualClientTests: XCTestCase {
    func testAccrualURLFromWSSCoordinator() {
        let url = MalibuAccrualClient.accrualURL(from: "wss://coordinator.malibu.tech/v2/provider")
        XCTAssertEqual(url?.absoluteString, "https://coordinator.malibu.tech/v1/provider/malibu-accrual")
    }

    func testAccrualURLFromHTTPSCoordinator() {
        let url = MalibuAccrualClient.accrualURL(from: "https://coordinator.malibu.tech")
        XCTAssertEqual(url?.absoluteString, "https://coordinator.malibu.tech/v1/provider/malibu-accrual")
    }

    func testDecodeAccrualSummaryStringDecimals() throws {
        let json = """
        {
          "accrued_malibu": "12.5",
          "withdrawable_malibu": "0",
          "held_malibu": "12.5",
          "trust_tier": "provisional",
          "trust_criteria_met": 2,
          "trust_criteria_required": 4,
          "economic_criteria": ["E2"],
          "additional_criteria": [],
          "wallet_bound": true,
          "daily_cap_malibu": "25",
          "wallet_daily_cap_malibu": 100,
          "withdrawal_hold_reasons": ["trust_tier_provisional"],
          "reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v1",
            "earning_state": "held",
            "withdrawal_state": "held",
            "primary_reason": "held_provisional_trust_tier",
            "reasons": ["held_provisional_trust_tier"]
          }
        }
        """.data(using: .utf8)!
        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: json)
        XCTAssertEqual(summary.accruedMALIBU, 12.5)
        XCTAssertEqual(summary.withdrawableMALIBU, 0)
        XCTAssertEqual(summary.heldMALIBU, 12.5)
        XCTAssertEqual(summary.trustTier, "provisional")
        XCTAssertEqual(summary.trustCriteriaMet, 2)
        XCTAssertEqual(summary.trustCriteriaRequired, 4)
        XCTAssertEqual(summary.economicCriteria, ["E2"])
        XCTAssertEqual(summary.additionalCriteria, [])
        XCTAssertEqual(summary.walletBound, true)
        XCTAssertEqual(summary.dailyCapMALIBU, 25)
        XCTAssertEqual(summary.walletDailyCapMALIBU, 100)
        XCTAssertEqual(summary.withdrawalHoldReasons, ["trust_tier_provisional"])
        XCTAssertEqual(summary.rewardEligibility?.schemaVersion, "malibu_reward_eligibility.v1")
        XCTAssertEqual(summary.rewardEligibility?.primaryReason, "held_provisional_trust_tier")
    }

    func testRewardEligibilityUnknownSchemaNormalizesUnavailable() throws {
        let json = """
        {
          "accrued_malibu": "0",
          "withdrawable_malibu": "0",
          "held_malibu": "0",
          "trust_tier": "trusted",
          "reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v2",
            "earning_state": "earning",
            "withdrawal_state": "withdrawable",
            "primary_reason": "future_reason",
            "reasons": ["future_reason"]
          }
        }
        """.data(using: .utf8)!

        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: json)
        XCTAssertEqual(summary.rewardEligibility?.schemaVersion, "malibu_reward_eligibility.v2")
        XCTAssertEqual(summary.rewardEligibility?.earningState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.withdrawalState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.primaryReason, "telemetry_unavailable")
        XCTAssertEqual(summary.rewardEligibility?.reasons, ["telemetry_unavailable"])
    }

    func testRewardEligibilityUnknownV1ReasonNormalizesUnavailable() throws {
        let json = """
        {
          "accrued_malibu": "0",
          "withdrawable_malibu": "0",
          "held_malibu": "0",
          "trust_tier": "trusted",
          "reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v1",
            "earning_state": "earning",
            "withdrawal_state": "withdrawable",
            "primary_reason": "future_reason",
            "reasons": ["future_reason"]
          }
        }
        """.data(using: .utf8)!

        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: json)
        XCTAssertEqual(summary.rewardEligibility?.schemaVersion, "malibu_reward_eligibility.v1")
        XCTAssertEqual(summary.rewardEligibility?.earningState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.withdrawalState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.primaryReason, "telemetry_unavailable")
        XCTAssertEqual(summary.rewardEligibility?.reasons, ["telemetry_unavailable"])
    }

    func testExistingEpochDispositionReasonsRemainInClosedVocabulary() throws {
        for reason in [
            "held_epoch_disposition",
            "excluded_epoch_disposition",
            "burned_or_retired_epoch_disposition",
        ] {
            let data = Data("""
            {
              "accrued_malibu": "8",
              "withdrawable_malibu": "0",
              "held_malibu": "8",
              "trust_tier": "trusted",
              "reward_eligibility": {
                "schema_version": "malibu_reward_eligibility.v1",
                "earning_state": "held",
                "withdrawal_state": "held",
                "primary_reason": "\(reason)",
                "reasons": ["\(reason)"]
              }
            }
            """.utf8)
            let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: data)
            XCTAssertEqual(summary.rewardEligibility?.primaryReason, reason)
        }
    }

    func testProjectionFreshnessAcceptsBoundaryAndExpiresAfterIt() throws {
        let data = Data("""
        {
          "accrued_malibu": "8",
          "withdrawable_malibu": "8",
          "held_malibu": "0",
          "trust_tier": "trusted",
          "reward_projection_generated_at": "2026-09-10T00:00:00.123Z",
          "reward_projection_stale_after": "2026-09-10T00:01:00.123Z"
        }
        """.utf8)
        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: data)
        let boundary = try XCTUnwrap(ISO8601DateFormatter.withFractionalSeconds.date(from: "2026-09-10T00:01:00.123Z"))
        XCTAssertTrue(summary.isFresh(at: boundary))
        XCTAssertFalse(summary.isFresh(at: boundary.addingTimeInterval(0.001)))
    }

    func testPartialProjectionFreshnessFailsClosed() {
        let data = Data(#"{"accrued_malibu":"8","withdrawable_malibu":"8","held_malibu":"0","trust_tier":"trusted","reward_projection_generated_at":"2026-09-10T00:00:00Z"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: data))
    }

    func testProjectionFreshnessRejectsOverlongValidityWindow() {
        let data = Data(#"{"accrued_malibu":"8","withdrawable_malibu":"8","held_malibu":"0","trust_tier":"trusted","reward_projection_generated_at":"2026-09-10T00:00:00Z","reward_projection_stale_after":"2026-09-10T00:01:01Z"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: data))
    }

    func testProjectionFreshnessRejectsGenerationBeyondClockSkew() throws {
        let data = Data(#"{"accrued_malibu":"8","withdrawable_malibu":"8","held_malibu":"0","trust_tier":"trusted","reward_projection_generated_at":"2026-09-10T00:00:06Z","reward_projection_stale_after":"2026-09-10T00:01:06Z"}"#.utf8)
        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: data)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-10T00:00:00Z"))
        XCTAssertFalse(summary.isFresh(at: now))
        XCTAssertTrue(summary.isFresh(at: now.addingTimeInterval(1)))
    }

    func testMissingRewardEligibilityNormalizesUnavailable() throws {
        let json = """
        {
          "accrued_malibu": "8",
          "withdrawable_malibu": "8",
          "held_malibu": "0",
          "trust_tier": "trusted",
          "wallet_bound": false
        }
        """.data(using: .utf8)!

        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: json)
        XCTAssertEqual(summary.rewardEligibility?.schemaVersion, "malibu_reward_eligibility.v1")
        XCTAssertEqual(summary.rewardEligibility?.earningState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.withdrawalState, "unavailable")
        XCTAssertEqual(summary.rewardEligibility?.primaryReason, "telemetry_unavailable")
        XCTAssertEqual(summary.rewardEligibility?.reasons, ["telemetry_unavailable"])
    }

    func testMissingRequiredAmountFailsClosed() {
        let json = Data(#"{"accrued_malibu":1.25,"withdrawable_malibu":0,"trust_tier":"provisional"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: json))
    }

    func testMissingTrustTierFailsClosed() {
        let json = Data(#"{"accrued_malibu":1.25,"withdrawable_malibu":0,"held_malibu":1.25}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: json))
    }

    func testNonFiniteAmountFailsClosed() {
        let json = Data(#"{"accrued_malibu":1.25,"withdrawable_malibu":0,"held_malibu":"NaN","trust_tier":"provisional"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: json))
    }

    func testNegativeAndIncoherentAmountsFailClosed() {
        for json in [
            #"{"accrued_malibu":1.25,"withdrawable_malibu":0,"held_malibu":-1,"trust_tier":"trusted"}"#,
            #"{"accrued_malibu":1.25,"withdrawable_malibu":1,"held_malibu":1,"trust_tier":"trusted"}"#,
            #"{"accrued_malibu":1.25,"withdrawable_malibu":0,"held_malibu":1.25,"trust_tier":"trusted","daily_cap_malibu":-1}"#,
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(MalibuAccrualSummary.self, from: Data(json.utf8)))
        }
    }

    func testNonFiniteOptionalCapFailsClosed() throws {
        let json = Data(#"{"accrued_malibu":1.25,"withdrawable_malibu":0,"held_malibu":1.25,"trust_tier":"provisional","daily_cap_malibu":"NaN"}"#.utf8)
        let summary = try JSONDecoder().decode(MalibuAccrualSummary.self, from: json)
        XCTAssertNil(summary.dailyCapMALIBU)
    }

    func testFetchUsesBearerToken() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            let body = """
            {
              "accrued_malibu":1.25,
              "withdrawable_malibu":0,
              "held_malibu":1.25,
              "trust_tier":"provisional",
              "reward_eligibility": {
                "schema_version": "malibu_reward_eligibility.v1",
                "earning_state": "held",
                "withdrawal_state": "held",
                "primary_reason": "held_provisional_trust_tier",
                "reasons": ["held_provisional_trust_tier"]
              }
            }
            """.data(using: .utf8)!
            return (response, body)
        }
        defer { MockURLProtocol.requestHandler = nil }

        let client = MalibuAccrualClient(
            accrualURL: URL(string: "https://coordinator.malibu.tech/v1/provider/malibu-accrual")!,
            session: session
        )
        let summary = try await client.fetch(bearerToken: "test-token")
        XCTAssertEqual(summary.accruedMALIBU, 1.25)
    }
}

private extension ISO8601DateFormatter {
    static var withFractionalSeconds: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
