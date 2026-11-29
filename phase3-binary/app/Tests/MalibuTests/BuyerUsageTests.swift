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
     "billing_class":"donation",
     "keys":[{"key_id":"key_1","prefix":"mp_abcd1234","status":"active","created_at":"2026-11-27T21:30:00Z"}],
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
        XCTAssertFalse(usage.isWholesale)
        XCTAssertEqual(usage.keys.map(\.prefix), ["mp_abcd1234"])
        XCTAssertEqual(usage.models.first?.totalTokens, 850_000)
        XCTAssertEqual(usage.recentRequests.map(\.result), ["success", "failure"])

        XCTAssertEqual(BuyerUsagePresentation.quotaFraction(usage.quota), 0.9, accuracy: 0.0001)
        XCTAssertEqual(BuyerUsagePresentation.quotaFraction(usage) ?? 0, 0.9, accuracy: 0.0001)
        XCTAssertEqual(BuyerUsagePresentation.quotaLine(usage),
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
        XCTAssertEqual(BuyerUsagePresentation.keyLine(usage.keys[0], now: now), "mp_abcd1234… · active · created 2 d ago")
        XCTAssertEqual(BuyerUsagePresentation.costLine(usage), BuyerUsagePresentation.freeLine)
        XCTAssertEqual(BuyerUsagePresentation.requestLine(usage.recentRequests[0]),
                       "Qwen3.6-35B-A3B-4bit · 12.0k in (9.0k cached) · 800 out · 4.2 s")
        XCTAssertEqual(BuyerUsagePresentation.outcome(usage.recentRequests[0]).text, "Done")
        XCTAssertEqual(BuyerUsagePresentation.requestLine(usage.recentRequests[1]), "glm-5.3-flash")
        XCTAssertEqual(BuyerUsagePresentation.outcome(usage.recentRequests[1]).text, "Model not found on the network")
        XCTAssertEqual(BuyerUsagePresentation.footerMeter(usage), "Usage 90% of today's tokens")
    }

    func testLimitHitsSayWhichLimitStoppedTheRequest() {
        func request(_ result: String, _ reason: String) -> BuyerUsage.RecentRequest {
            BuyerUsage.RecentRequest(id: 0, createdAt: nil, model: "m", stream: false, promptTokens: 0,
                                     cachedPromptTokens: 0, completionTokens: 0, result: result,
                                     failureReason: reason, totalLatencyMs: 0)
        }
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "quota_exhausted")).text, "Refused: daily token quota or stake allowance used up")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "tenant_concurrency_limited")).text, "Refused: request limit reached (at once or per second)")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "all_providers_busy")).text, "No Mac could take it: none serving this model, all busy, or refused by the network")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "unsupported_context")).text, "Too long for this model: the prompt or the output asked for")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("timeout", "")).text, "Timed out")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "unsupported_tools")).text,
                       "This model does not support the tools or structured output sent")
        XCTAssertEqual(BuyerUsagePresentation.outcome(request("failure", "upstream_provider_failure")).text,
                       "The network failed to serve it (coordinator or serving Mac)")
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
        let allowance = BuyerStakeAllowance(grantedCredits: 250_000, spentCredits: 50_000, remainingCredits: 200_000, nextRefreshAt: nil)
        XCTAssertEqual(BuyerUsagePresentation.nextLimit(usage, allowance: allowance, now: now),
                       "Daily token quota used up. New requests draw on your stake allowance.",
                       "a stake allowance keeps paying past the quota")

        let unknown = BuyerUsage.RecentRequest(id: 1, createdAt: nil, model: "unknown_model_id", stream: false, promptTokens: 1,
                                             cachedPromptTokens: 0, completionTokens: 1, result: "success",
                                             failureReason: "", totalLatencyMs: 0)
        XCTAssertEqual(BuyerUsagePresentation.requestLine(unknown), "Unrecognised model · 1 in · 1 out")
        XCTAssertNil(BuyerUsagePresentation.staleWindowLine(shown: .today, picked: .today))
        XCTAssertNil(BuyerUsagePresentation.staleWindowLine(shown: nil, picked: .sevenDays), "an older gateway echoes no window")
        XCTAssertEqual(BuyerUsagePresentation.staleWindowLine(shown: .today, picked: .thirtyDays),
                       "Showing today: 30 days could not be read yet.")
    }

    func testWholesaleAccountsSeeNoCapAndNoFreeClaim() throws {
        let body = Self.usageJSON
            .replacingOccurrences(of: #""billing_class":"donation""#, with: #""billing_class":"wholesale_postpaid""#)
            .replacingOccurrences(of: #""daily_tokens_limit":1000000"#, with: #""daily_tokens_limit":4611686018427387904"#)
        let usage = try BuyerUsage.decode(Data(body.utf8))
        XCTAssertTrue(usage.isWholesale)
        XCTAssertNil(BuyerUsagePresentation.quotaFraction(usage))
        XCTAssertNil(BuyerUsagePresentation.nextLimit(usage, now: now))
        XCTAssertNil(BuyerUsagePresentation.resetLine(usage, now: now))
        XCTAssertEqual(BuyerUsagePresentation.quotaLine(usage),
                       "850.0k tokens used today (UTC) · no daily cap · 50.0k reserved by running requests")
        XCTAssertEqual(BuyerUsagePresentation.limitLines(usage).first, "Tokens: no daily cap")
        XCTAssertEqual(BuyerUsagePresentation.costLine(usage), BuyerUsagePresentation.wholesaleLine)
        XCTAssertFalse(BuyerUsagePresentation.costLine(usage).contains("free"))
        XCTAssertEqual(BuyerUsagePresentation.footerMeter(usage), "Usage 850.0k tokens today")
    }

    func testGatewayNumbersNearInt64MaxDoNotTrap() throws {
        let body = #"{"quota":{"daily_tokens_limit":9223372036854775807,"daily_tokens_used":9223372036854775807,"daily_tokens_reserved":9223372036854775807},"models":[{"model":"m","prompt_tokens":9223372036854775807,"completion_tokens":9223372036854775807}]}"#
        let usage = try BuyerUsage.decode(Data(body.utf8))
        XCTAssertEqual(usage.models[0].totalTokens, .max)
        XCTAssertEqual(BuyerUsagePresentation.quotaFraction(usage.quota), 1)
    }

    func testRejectsMalformedUsage() {
        for body in [#"{"quota":{}}"#, #"{"error":{"code":"x"}}"#, "[]", #"{"quota":{"daily_tokens_limit":true,"daily_tokens_used":1}}"#,
                     #"{"quota":{"daily_tokens_limit":1,"daily_tokens_used":1},"quota":{}}"#] {
            XCTAssertThrowsError(try BuyerUsage.decode(Data(body.utf8)), body)
        }
    }

    /// SPEC-050-R012, copied from phase4-coordinator/internal/stakeallowance.
    static let r012 = "Staked MALIBU stays locked while staked and during the unlock cooldown. The daily allowance is inference credit on this network only. It cannot be withdrawn, transferred, or sold, and unused allowance expires at 00:00 UTC. Its size depends on the operator's daily network budget and can change."

    func testStakeAllowanceIsShownInDollarsOnlyWhenGranted() throws {
        let allowance = try BuyerStakeAllowance.decode(Data("""
        {"object":"stake_allowance","allowance_credits":250000,"allowance_spent_credits":50000,
         "allowance_remaining_credits":200000,"next_refresh_at":"2026-11-30T00:00:00Z"}
        """.utf8))
        XCTAssertEqual(BuyerUsagePresentation.allowanceLine(allowance),
                       "Stake allowance: $0.20 of $0.25 left today. It pays for requests before the daily quota.")
        XCTAssertEqual(allowance.disclosure, Self.r012, "a response without the disclosure still shows R012 unchanged")
        let sent = try BuyerStakeAllowance.decode(Data("""
        {"object":"stake_allowance","allowance_credits":1,"disclosure":"\(Self.r012)"}
        """.utf8))
        XCTAssertEqual(sent.disclosure, Self.r012, "the coordinator's SPEC-050-R012 text is shown unchanged")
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

    func testAWindowChangeDuringAReadIsReadAfterIt() async throws {
        let usage = try BuyerUsage.decode(Data(Self.usageJSON.utf8))
        var windows: [BuyerUsageWindow] = []
        var release: CheckedContinuation<Void, Never>?
        let store = BuyerUsageStore(
            hasKey: { true },
            readKey: { "mp_test" },
            fetchUsage: { _, window in
                windows.append(window)
                if windows.count == 1 { await withCheckedContinuation { release = $0 } }
                return usage
            },
            fetchAllowance: { _ in throw ConnectedAppsError.http(404) },
            fetchModels: { _ in [] }
        )
        let first = Task { await store.refresh() }
        while release == nil { await Task.yield() }
        await store.select(.thirtyDays)
        release?.resume()
        await first.value
        XCTAssertEqual(windows, [.today, .thirtyDays], "the stale read is dropped and the new window read once")
        XCTAssertEqual(store.window, .thirtyDays)
    }

    func testABurstOfAgentsRequestsReadsOnce() async throws {
        let usage = try BuyerUsage.decode(Data(Self.usageJSON.utf8))
        var reads = 0
        let store = BuyerUsageStore(
            hasKey: { true },
            readKey: { "mp_test" },
            fetchUsage: { _, _ in reads += 1; return usage },
            fetchAllowance: { _ in throw ConnectedAppsError.http(404) },
            fetchModels: { _ in [] }
        )
        for _ in 0..<5 { store.scheduleRequestRefresh(delayNanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(reads, 1)
        // The next request soon after waits out the minimum gap.
        store.scheduleRequestRefresh(delayNanoseconds: 50_000_000)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(reads, 1, "request reads keep a \(Int(BuyerUsageStore.requestRefreshMinimumGap)) s gap")
    }
}
