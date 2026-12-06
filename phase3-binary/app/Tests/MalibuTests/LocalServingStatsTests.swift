import Foundation
import XCTest
@testable import Malibu

@MainActor
final class LocalServingStatsTests: XCTestCase {
    func testFormattersMatchOMLXDisplayStyle() {
        XCTAssertEqual(LocalServingStatsFormatter.compactCount(410_200_000), "410.2M")
        XCTAssertEqual(LocalServingStatsFormatter.compactCount(3_301), "3.3K")
        XCTAssertEqual(LocalServingStatsFormatter.compactCount(950), "950")
        XCTAssertEqual(LocalServingStatsFormatter.percent(98.4), "98.4%")
        XCTAssertEqual(LocalServingStatsFormatter.tokPerSec(866.0), "866.0 tok/s")
        XCTAssertEqual(LocalServingStatsFormatter.tokPerSec(nil), "—")
    }

    func testStoreRefreshesSwitchesRangeAndClearsSession() async {
        let sessionTotals = LocalServingTotals(
            requests: 12, promptTokens: 10_000, cachedTokens: 9_000, outputTokens: 500,
            totalTokens: 10_500, cacheEfficiencyPct: 90.0, avgPrefillTokPerSec: 850.0, avgDecodeTokPerSec: 70.0
        )
        let allTimeTotals = LocalServingTotals(
            requests: 120, promptTokens: 100_000, cachedTokens: 95_000, outputTokens: 5_000,
            totalTokens: 105_000, cacheEfficiencyPct: 95.0, avgPrefillTokPerSec: 866.0, avgDecodeTokPerSec: 70.4
        )
        let sample = LocalServingSnapshot(
            session: sessionTotals,
            allTime: allTimeTotals,
            history: allTimeTotals,
            models: [
                LocalServingModelRow(
                    model: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
                    requests: 120, promptTokens: 100_000, outputTokens: 5_000,
                    cachedTokens: 95_000, totalTokens: 105_000, outputTokPerSec: 70.4
                )
            ],
            availableModels: ["Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2"],
            hourlyTrend: [Int64](repeating: 0, count: 24),
            heatmap: [LocalServingDayHeatmap(day: "2026-12-01", hours: [Int64](repeating: 0, count: 24))],
            windowDays: 7,
            retentionDays: 400
        )

        var cleared = false
        let store = LocalServingStatsStore(
            fetcher: { _, _, _ in sample },
            clearer: { cleared = true },
            diskFallback: { _, _, _ in nil }
        )

        await store.refresh()
        XCTAssertEqual(store.activeTotals.requests, 12)
        store.statsRange = .allTime
        XCTAssertEqual(store.activeTotals.requests, 120)

        await store.clearSession()
        XCTAssertTrue(cleared)
    }

    func testPersistedUsageDBRendersAllTimeAndModelRowsWhenFetcherFails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-app-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("usage.sqlite")
        let writer = try LocalUsageStore(path: dbURL.path)
        writer.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .local,
            promptTokens: 500,
            cachedTokens: 200,
            outputTokens: 100,
            prefillMS: 250,
            decodeMS: 1000
        )

        let store = LocalServingStatsStore(
            fetcher: { _, _, _ in throw URLError(.cannotConnectToHost) },
            clearer: {},
            diskFallback: { days, model, scope in
                LocalServingStatsStore.readPersistedSnapshot(path: dbURL.path, days: days, model: model, scope: scope)
            }
        )

        await store.refresh()

        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isLiveSource)
        XCTAssertTrue(store.showingPersistedFallback)
        let snapshot = try XCTUnwrap(store.snapshot)
        XCTAssertEqual(snapshot.allTime.requests, 1)
        XCTAssertEqual(snapshot.allTime.promptTokens, 500)
        XCTAssertEqual(snapshot.allTime.cachedTokens, 200)
        XCTAssertEqual(snapshot.allTime.outputTokens, 100)
        XCTAssertEqual(snapshot.allTime.totalTokens, 600)
        XCTAssertEqual(snapshot.models.map(\.model), ["mlx-community/Qwen3-8B-4bit"])
        XCTAssertEqual(snapshot.models.first?.requests, 1)
    }

    func testEngineUsageLiveStateReflectsExactEngineStateWhenOffline() {
        XCTAssertEqual(EngineUsageLiveState.resolve(snapshot: nil, liveFetchSucceeded: true), .live)
        XCTAssertEqual(EngineUsageLiveState.resolve(snapshot: nil, liveFetchSucceeded: false), .stopped)

        var loading = AgentSnapshot.empty
        loading.state = .serving
        loading.currentModelID = "mlx-community/Qwen3-8B-4bit"
        loading.currentModelLoaded = false
        XCTAssertEqual(EngineUsageLiveState.resolve(snapshot: loading, liveFetchSucceeded: false), .loading)

        var paused = AgentSnapshot.empty
        paused.state = .paused
        XCTAssertEqual(EngineUsageLiveState.resolve(snapshot: paused, liveFetchSucceeded: false), .paused)

        var stopped = AgentSnapshot.empty
        stopped.state = .idle
        XCTAssertEqual(EngineUsageLiveState.resolve(snapshot: stopped, liveFetchSucceeded: false), .stopped)
    }
}
