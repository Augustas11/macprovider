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
            clearer: { cleared = true }
        )

        await store.refresh()
        XCTAssertEqual(store.activeTotals.requests, 12)
        store.statsRange = .allTime
        XCTAssertEqual(store.activeTotals.requests, 120)

        await store.clearSession()
        XCTAssertTrue(cleared)
    }
}
