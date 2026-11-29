import XCTest
@testable import Malibu

/// #2536: the buyer Usage screen reads `GET /v1/usage` and `GET /v1/stake`.
@MainActor
final class BuyerUsageTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-29T21:30:00Z")!

    static let usageJSON = """
    {"account_id":"acct_1","window":"7d","window_start":"2026-11-22T21:30:00Z",
     "quota":{"window_date":"2026-11-29","daily_tokens_used":850000,"daily_tokens_reserved":50000,
              "daily_tokens_remaining":100000,"daily_tokens_limit":1000000,"resets_at":"2026-11-30T00:00:00Z",
              "concurrency_limit":4,"request_rate_per_second":2},
     "capacity":{"tier":0},
     "keys":[{"key_id":"key_1","label":"default","prefix":"mp_abcd","created_at":"2026-11-01T00:00:00Z",
              "last_used_at":"2026-11-29T21:00:00Z","status":"active"}],
     "models":[{"model":"mlx-community/Qwen3.6-35B-A3B-4bit","requests":12,"failed_requests":1,"prompt_tokens":600000,
                "cached_prompt_tokens":400000,"completion_tokens":250000,"total_tokens":850000}],
     "recent_requests":[
       {"created_at":"2026-11-29T21:20:00Z","model":"mlx-community/Qwen3.6-35B-A3B-4bit","stream":true,"prompt_tokens":12000,
        "cached_prompt_tokens":9000,"completion_tokens":800,"result":"success","failure_reason":"","total_latency_ms":4200},
       {"created_at":"2026-11-29T21:10:00Z","model":"glm-5.3-flash","stream":true,"prompt_tokens":0,
        "cached_prompt_tokens":0,"completion_tokens":0,"result":"failure","failure_reason":"no_provider","total_latency_ms":0}
     ],
     "rating":null,"settlement_disclosure":{}}
    """

    func testDecodesUsageQuotaLimitsModelsKeysAndRecentRequests() throws {
        let usage = try BuyerUsage.decode(Data(Self.usageJSON.utf8))
        XCTAssertEqual(usage.window, .sevenDays)
        XCTAssertEqual(usage.quota.limitTokens, 1_000_000)
        XCTAssertEqual(usage.quota.reservedTokens, 50_000)
        XCTAssertEqual(usage.quota.concurrencyLimit, 4)
        XCTAssertEqual(usage.quota.requestRatePerSecond, 2)
        XCTAssertEqual(usage.quota.resetsAt, ISO8601DateFormatter().date(from: "2026-11-30T00:00:00Z"))
        XCTAssertEqual(usage.keys.map(\.prefix), ["mp_abcd"])
        XCTAssertEqual(usage.models.first?.totalTokens, 850_000)
        XCTAssertEqual(usage.recentRequests.map(\.result), ["success", "failure"])

        XCTAssertEqual(BuyerUsagePresentation.quotaFraction(usage.quota), 0.9, accuracy: 0.0001)
        XCTAssertEqual(BuyerUsagePresentation.quotaLine(usage.quota),
                       "850.0k of 1.0M tokens used today (UTC) · 50.0k reserved by running requests")
        XCTAssertEqual(BuyerUsagePresentation.resetLine(usage.quota, now: now),
                       "100.0k left · resets in 2 h 30 min, at 00:00 UTC")
        XCTAssertEqual(BuyerUsagePresentation.nextLimit(usage, now: now),
                       "Daily token quota is 90% used. 100.0k left · resets in 2 h 30 min, at 00:00 UTC.")
        XCTAssertEqual(BuyerUsagePresentation.limitLines(usage), [
            "Tokens: 1.0M a day, input and output together",
            "Requests at once: 4",
            "New requests: 2 a second",
        ])
        let caps = ConnectedModel(id: "mlx-community/Qwen3.6-35B-A3B-4bit", contextWindow: 131_072, maxOutputTokens: 32_768)
        XCTAssertEqual(BuyerUsagePresentation.modelLine(usage.models[0], caps: caps),
                       "12 requests · 600.0k in · 400.0k cached · 250.0k out · 1 failed · context 131.1k, output up to 32.8k")
        XCTAssertEqual(BuyerUsagePresentation.keyLine(usage.keys[0], now: now), "default · mp_abcd… · last used 30 min ago")
        XCTAssertEqual(BuyerUsagePresentation.requestLine(usage.recentRequests[0]),
                       "Qwen3.6-35B-A3B-4bit · 12.0k in (9.0k cached) · 800 out · 4.2 s")
        XCTAssertEqual(BuyerUsagePresentation.outcome(usage.recentRequests[0]).text, "Done")
        XCTAssertEqual(BuyerUsagePresentation.requestLine(usage.recentRequests[1]), "glm-5.3-flash")
        XCTAssertEqual(BuyerUsagePresentation.outcome(usage.recentRequests[1]).text, "No Mac is serving this model right now")
        XCTAssertEqual(BuyerUsagePresentation.footerMeter(usage), "Usage 90% of today's tokens")
    }

    func testLimitHitsSayWhichLimitStoppedTheRequest() {
        func request(_ result: String, _ reason: String) -> BuyerUsage.RecentRequest {
            BuyerUsage.RecentRequest(id: 0, createdAt: nil, model: "m", stream: false, promptTokens: 0,
                                     cachedPromptTokens: 0, completionTokens: 0, result: result,
                                     failureReason: reason, totalLatencyMs: 0)
        }
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "quota_exhausted")).text, "Refused: daily token quota used up")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "tenant_concurrency_limited")).text, "Refused: too many requests at once")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "all_providers_busy")).text, "Every Mac serving this model was busy")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "unsupported_context")).text, "Prompt longer than this model's context")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("timeout", "")).text, "Timed out")
        XCTAssertFalse(BuyerUsagePresentation.outcome(request("cancellation", "buyer_cancelled")).isFailure)
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "something_new")).text, "Failed")

        var usage = try! BuyerUsage.decode(Data(Self.usageJSON.utf8))
        usage = BuyerUsage(window: usage.window, windowStart: nil,
                           quota: .init(limitTokens: 100, usedTokens: 100, reservedTokens: 0, remainingTokens: 0,
                                        resetsAt: nil, concurrencyLimit: nil, requestRatePerSecond: nil),
                           keys: [], models: [], recentRequests: [])
        XCTAssertEqual(BuyerUsagePresentation.nextLimit(usage, now: now),
                       "Daily token quota used up. New requests are refused until the reset.")
        XCTAssertEqual(BuyerUsagePresentation.limitLines(usage), ["Tokens: 100 a day, input and output together"])
    }

    func testRejectsMalformedUsage() {
        for body in [#"{"quota":{}}"#, #"{"error":{"code":"x"}}"#, "[]", #"{"quota":{"daily_tokens_limit":true,"daily_tokens_used":1}}"#,
                     #"{"quota":{"daily_tokens_limit":1,"daily_tokens_used":1},"quota":{}}"#] {
            XCTAssertThrowsError(try BuyerUsage.decode(Data(body.utf8)), body)
        }
    }

    func testStakeAllowanceIsShownInDollarsOnlyWhenGranted() throws {
        let allowance = try BuyerStakeAllowance.decode(Data("""
        {"object":"stake_allowance","allowance_credits":250000,"allowance_spent_credits":50000,
         "allowance_remaining_credits":200000,"next_refresh_at":"2026-11-30T00:00:00Z"}
        """.utf8))
        XCTAssertEqual(BuyerUsagePresentation.allowanceLine(allowance),
                       "Stake allowance: $0.20 of $0.25 left today. It pays for requests before the daily quota and cannot be withdrawn.")
        let none = BuyerStakeAllowance(grantedCredits: 0, spentCredits: 0, remainingCredits: 0, nextRefreshAt: nil)
        XCTAssertNil(BuyerUsagePresentation.allowanceLine(none))
        XCTAssertThrowsError(try BuyerStakeAllowance.decode(Data(#"{"object":"other"}"#.utf8)))
        XCTAssertFalse(BuyerUsagePresentation.freeLine.contains("$"), "no invented balance")
    }

    func testStoreCoversNoKeyLoadedErrorAndWindowStates() async throws {
        let usage = try BuyerUsage.decode(Data(Self.usageJSON.utf8))
        var hasKey = false
        var fail: Error?
        var windows: [BuyerUsageWindow] = []
        let store = BuyerUsageStore(
            hasKey: { hasKey },
            readKey: { "mp_test" },
            fetchUsage: { _, window in
                windows.append(window)
                if let fail { throw fail }
                return usage
            },
            fetchAllowance: { _ in throw ConnectedAppsError.http(404) },
            fetchModels: { _ in [] }
        )
        XCTAssertEqual(store.phase, .loading)

        await store.refresh()
        XCTAssertEqual(store.phase, .noKey)
        XCTAssertNil(store.usage)
        XCTAssertTrue(windows.isEmpty, "no key, no request")

        hasKey = true
        await store.refresh()
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertEqual(store.usage, usage)
        XCTAssertNil(store.allowance, "a missing allowance keeps usage")

        fail = ConnectedAppsError.network
        await store.refresh()
        XCTAssertEqual(store.phase, .failed("Malibu can't reach the network right now. Showing the last usage read."))
        XCTAssertEqual(store.usage, usage, "offline keeps the last read")

        fail = ConnectedAppsError.http(401)
        await store.refresh()
        XCTAssertEqual(store.phase, .failed("The saved API key was refused. Replace it in Terminal."))

        fail = nil
        await store.select(.thirtyDays)
        XCTAssertEqual(store.window, .thirtyDays)
        XCTAssertEqual(windows.last, .thirtyDays)
        XCTAssertEqual(store.phase, .loaded)
    }
}
