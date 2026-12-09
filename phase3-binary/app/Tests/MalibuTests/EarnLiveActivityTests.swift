import XCTest
@testable import Malibu

/// #2535: the Earn page follows requests as they start and finish.
@MainActor
final class EarnLiveActivityTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-29T10:00:30Z")!

    private func servingSnapshot() -> AgentSnapshot {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.currentModelID = "inkling-2-mini"
        return snapshot
    }

    private func receipt(_ id: String, at date: Date, tokensOut: Int = 120, ttft: Int = 420) -> String {
        #"{"event":"receipt_issued","model_id":"inkling-2-mini","provider_id":"p","request_id":"\#(id)","tokens_out":\#(tokensOut),"ttft_ms":\#(ttft),"unix_ts":\#(Int(date.timeIntervalSince1970))}"#
    }

    private func completion(_ id: String, prompt: Int = 900, cached: Int = 600) -> String {
        #"{"cached_prompt_tokens":\#(cached),"completion_tokens":120,"event":"kv_cache_request_completed","finish_reason":"stop","model_id":"inkling-2-mini","prompt_tokens":\#(prompt),"request_id":"\#(id)","stream":true}"#
    }

    func testStripStatesAreDistinctForCheckingIdleServingPausedAndOffline() {
        var activity = EarnLiveActivity()
        let snapshot = servingSnapshot()
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Serving")
        XCTAssertEqual(EarnLivePresentation.strip(snapshot, activity: activity, now: now).phase, .checking)

        activity.observe(requestsInFlight: 0, requestsTotal: 10, outputTokensAllTime: 1_000, model: "inkling-2-mini", now: now)
        let idle = EarnLivePresentation.strip(snapshot, activity: activity, now: now)
        XCTAssertEqual(idle.headline, "Idle · waiting for buyers")
        XCTAssertEqual(idle.detail, "No requests since Malibu opened.")

        activity.observe(requestsInFlight: 1, requestsTotal: 10, outputTokensAllTime: 1_000, model: "inkling-2-mini", now: now)
        let serving = EarnLivePresentation.strip(snapshot, activity: activity, now: now.addingTimeInterval(12))
        XCTAssertEqual(serving.phase, .serving(count: 1))
        XCTAssertEqual(serving.headline, "Serving a request")
        XCTAssertEqual(serving.detail, "running 12s")
        XCTAssertEqual(ShellSidebarPresentation.footerLive(snapshot, activity: activity), "Serving a request")

        activity.observe(requestsInFlight: 3, requestsTotal: 10, outputTokensAllTime: 1_000, model: "inkling-2-mini", now: now)
        XCTAssertEqual(EarnLivePresentation.strip(snapshot, activity: activity, now: now).headline, "Serving 3 requests")

        var paused = snapshot
        paused.state = .paused
        XCTAssertEqual(EarnLivePresentation.strip(paused, activity: activity, now: now).headline, "Paused · not taking buyer requests")
        XCTAssertNil(ShellSidebarPresentation.footerLive(paused, activity: activity))

        var stopped = snapshot
        stopped.state = .idle
        XCTAssertEqual(EarnLivePresentation.strip(stopped, activity: activity, now: now).phase, .notServing)

        activity.markUnreachable()
        let offline = EarnLivePresentation.strip(snapshot, activity: activity, now: now)
        XCTAssertEqual(offline.phase, .unavailable)
        XCTAssertEqual(offline.headline, "Live activity is unavailable")
        XCTAssertNil(ShellSidebarPresentation.footerLive(snapshot, activity: activity))
    }

    func testFinishedRequestsFillTheHistoryAndReportCompletion() {
        var activity = EarnLiveActivity()
        XCTAssertFalse(activity.observe(requestsInFlight: 0, requestsTotal: 5, outputTokensAllTime: 500, model: "m", now: now),
                       "the first read is the base, not finished work")
        XCTAssertTrue(activity.observe(requestsInFlight: 0, requestsTotal: 7, outputTokensAllTime: 800, model: "m", now: now.addingTimeInterval(1)))
        XCTAssertFalse(activity.observe(requestsInFlight: 0, requestsTotal: 7, outputTokensAllTime: 800, model: "m", now: now.addingTimeInterval(2)))
        XCTAssertEqual(activity.lastRequestFinishedAt, now.addingTimeInterval(1))

        let hour = activity.history(.lastHour, now: now.addingTimeInterval(2))
        XCTAssertEqual(hour.count, 60)
        XCTAssertEqual(hour.last?.requests, 2)
        XCTAssertEqual(hour.last?.outputTokens, 300)
        XCTAssertEqual(EarnLivePresentation.historyCaption(.lastHour, buckets: hour), "2 requests · 300 tokens out · last hour")
        let day = activity.history(.lastDay, now: now.addingTimeInterval(2))
        XCTAssertEqual(day.count, 24)
        XCTAssertEqual(day.reduce(0) { $0 + $1.requests }, 2)

        // A provider restart resets its counters; that is not negative work.
        XCTAssertFalse(activity.observe(requestsInFlight: 0, requestsTotal: 1, outputTokensAllTime: 10, model: "m", now: now.addingTimeInterval(3)))
        XCTAssertTrue(activity.observe(requestsInFlight: 0, requestsTotal: 2, outputTokensAllTime: 30, model: "m", now: now.addingTimeInterval(4)))
        XCTAssertEqual(activity.history(.lastHour, now: now.addingTimeInterval(4)).last?.requests, 3)

        // Switching models starts the history over for the new model.
        activity.observe(requestsInFlight: 0, requestsTotal: 2, outputTokensAllTime: 30, model: "other", now: now.addingTimeInterval(5))
        XCTAssertEqual(activity.history(.lastHour, now: now.addingTimeInterval(5)).reduce(0) { $0 + $1.requests }, 0)

        // History older than a day is dropped.
        var old = EarnLiveActivity()
        old.observe(requestsInFlight: 0, requestsTotal: 0, outputTokensAllTime: 0, model: "m", now: now)
        old.observe(requestsInFlight: 0, requestsTotal: 1, outputTokensAllTime: 5, model: "m", now: now)
        old.observe(requestsInFlight: 0, requestsTotal: 1, outputTokensAllTime: 5, model: "m", now: now.addingTimeInterval(25 * 3_600))
        XCTAssertTrue(old.minuteBuckets.isEmpty)
    }

    func testRecentRequestsComeFromReceiptLinesWithoutBuyerIdentity() {
        var activity = EarnLiveActivity()
        let lines = [
            "provider started",
            completion("r1"),
            receipt("r1", at: now.addingTimeInterval(-20)),
            receipt("r2", at: now.addingTimeInterval(-5), tokensOut: 1_500, ttft: 1_250),
            #"{"event":"receipt_omitted","provider_id":"p","reason":"write_failed","request_id":"r3"}"#,
            "not json {",
        ]
        activity.ingest(logLines: lines)
        // The tail republishes the same lines; nothing doubles.
        activity.ingest(logLines: lines + [completion("r2", prompt: 12_000, cached: 0)])

        XCTAssertEqual(activity.recentRequests.map(\.id), ["r2", "r1"])
        XCTAssertEqual(EarnLivePresentation.requestLine(activity.recentRequests[1]), "900 in (600 cached) · 120 out · first token 420 ms")
        XCTAssertEqual(EarnLivePresentation.requestLine(activity.recentRequests[0]), "12.0k in · 1.5k out · first token 1,250 ms")
        XCTAssertEqual(activity.outputTokens(inLast: 60, now: now), 1_620)
        XCTAssertEqual(activity.outputTokens(inLast: 10, now: now), 1_500)

        let snapshot = servingSnapshot()
        activity.observe(requestsInFlight: 0, requestsTotal: 3, outputTokensAllTime: 10, model: "inkling-2-mini", now: now)
        XCTAssertEqual(EarnLivePresentation.strip(snapshot, activity: activity, now: now).detail, "Last request finished just now.")
        for request in activity.recentRequests {
            let line = EarnLivePresentation.requestLine(request)
            XCTAssertFalse(line.contains(request.id), "the request id is never shown")
        }
    }

    func testRecentRequestsKeepTheNewestTwenty() {
        var activity = EarnLiveActivity()
        let lines = (0..<30).map { receipt("r\($0)", at: now.addingTimeInterval(Double($0))) }
        activity.ingest(logLines: lines)
        XCTAssertEqual(activity.recentRequests.count, EarnLiveActivity.recentLimit)
        XCTAssertEqual(activity.recentRequests.first?.id, "r29")
        XCTAssertEqual(activity.recentRequests.last?.id, "r10")
        activity.ingest(logLines: lines)
        XCTAssertEqual(activity.recentRequests.map(\.id), (10..<30).reversed().map { "r\($0)" })
    }

    func testTickerShowsMicroUSDCAndFlashesEachCredit() {
        var snapshot = servingSnapshot()
        snapshot.updateRewardInputs(providerEarningsFresh: true)
        snapshot.earningsUsdcToday = 0.000_123
        snapshot.localStatusCapabilities = ["metrics_request_rate_v1"]
        XCTAssertEqual(EarnLivePresentation.todayTicker(snapshot), "$0.000123 today (UTC)")
        XCTAssertEqual(EarnLivePresentation.creditFlash(previous: 0.000_123, current: 0.000_171), "+$0.000048")
        XCTAssertNil(EarnLivePresentation.creditFlash(previous: 0.000_171, current: 0.000_171))
        XCTAssertNil(EarnLivePresentation.creditFlash(previous: 0.000_171, current: 0.000_100), "a correction is not a credit")
        XCTAssertNil(EarnLivePresentation.creditFlash(previous: nil, current: 0.000_171))
        XCTAssertNil(EarnLivePresentation.todayTicker(.empty), "unreported earnings are absent, not $0")
    }

    func testAgentAppliesFastHealthReadsAndPublishesOnlyChanges() {
        let agent = MalibuAgent(initialSnapshot: servingSnapshot())
        func health(inFlight: Int, total: Int) -> InstalledProviderMonitor.HealthSnapshot {
            var snapshot = InstalledProviderMonitor.HealthSnapshot(
                ready: true, model: "inkling-2-mini", requestsTotal: total, requestsToday: total,
                inputTokensToday: 0, outputTokensToday: 0, inputTokensAllTime: 0, outputTokensAllTime: 0,
                uptimeSeconds: 10, restartCount: 0
            )
            snapshot.requestsInFlight = inFlight
            return snapshot
        }
        agent.applyLiveHealth(health(inFlight: 1, total: 4), now: now)
        XCTAssertTrue(agent.liveActivity.isServingRequest)
        let before = agent.liveActivity
        agent.applyLiveHealth(health(inFlight: 1, total: 4), now: now.addingTimeInterval(1))
        XCTAssertEqual(agent.liveActivity, before, "an unchanged read does not change the activity")
        agent.applyLiveHealth(health(inFlight: 0, total: 5), now: now.addingTimeInterval(2))
        XCTAssertFalse(agent.liveActivity.isServingRequest)
        XCTAssertEqual(agent.liveActivity.lastRequestFinishedAt, now.addingTimeInterval(2))
        agent.applyLiveHealth(nil, now: now.addingTimeInterval(3))
        XCTAssertFalse(agent.liveActivity.healthReachable)
    }

    func testLiveHealthPollDebouncesTransientFailureBeforeMarkingUnavailable() {
        let agent = MalibuAgent(initialSnapshot: servingSnapshot())
        func health(inFlight: Int, total: Int) -> InstalledProviderMonitor.HealthSnapshot {
            var snapshot = InstalledProviderMonitor.HealthSnapshot(
                ready: true, model: "m", requestsTotal: total, requestsToday: total,
                inputTokensToday: 0, outputTokensToday: 0, inputTokensAllTime: 0, outputTokensAllTime: 0,
                uptimeSeconds: 10, restartCount: 0
            )
            snapshot.requestsInFlight = inFlight
            return snapshot
        }

        var failures = agent.applyLiveHealthPollResult(health(inFlight: 0, total: 1), consecutiveFailures: 0, now: now)
        XCTAssertEqual(failures, 0)
        XCTAssertTrue(agent.liveActivity.healthReachable)

        failures = agent.applyLiveHealthPollResult(nil, consecutiveFailures: failures, failureThreshold: 2, now: now.addingTimeInterval(1))
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(agent.liveActivity.healthReachable, "single transient timeout must not flash Live activity is unavailable")

        failures = agent.applyLiveHealthPollResult(nil, consecutiveFailures: failures, failureThreshold: 2, now: now.addingTimeInterval(2))
        XCTAssertEqual(failures, 2)
        XCTAssertFalse(agent.liveActivity.healthReachable, "consecutive failures must mark live activity unavailable")

        failures = agent.applyLiveHealthPollResult(health(inFlight: 0, total: 1), consecutiveFailures: failures, failureThreshold: 2, now: now.addingTimeInterval(3))
        XCTAssertEqual(failures, 0)
        XCTAssertTrue(agent.liveActivity.healthReachable)
    }

    func testActivityPanelWaitsForServingOrHistory() {
        var activity = EarnLiveActivity()
        var stopped = servingSnapshot()
        stopped.state = .idle
        XCTAssertFalse(EarnLivePresentation.showsActivityPanel(stopped, activity: activity))
        activity.observe(requestsInFlight: 0, requestsTotal: 1, outputTokensAllTime: 1, model: "m", now: now)
        XCTAssertTrue(EarnLivePresentation.showsActivityPanel(servingSnapshot(), activity: activity))
        activity.ingest(logLines: [receipt("r1", at: now)])
        XCTAssertTrue(EarnLivePresentation.showsActivityPanel(stopped, activity: activity))
    }
}
