import Foundation
import XCTest
@testable import MacProviderCore

final class LocalUsageStoreTests: XCTestCase {
    func testRecordsAggregatesPersistsAndComputesRatesAndHeatmap() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-usage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("usage.sqlite")

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 14, minute: 30))!
        let earlier = utc.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 9, minute: 15))!

        let store = try LocalUsageStore(path: dbURL.path, calendar: utc)
        // Request 1: 1000 prompt (800 cached -> 200 uncached in 250ms = 800 tok/s), 100 output in 2000ms = 50 tok/s
        store.record(
            model: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
            scope: .local,
            promptTokens: 1000,
            cachedTokens: 800,
            outputTokens: 100,
            prefillMS: 250,
            decodeMS: 2000,
            at: now
        )
        // Request 2 (previous day, network served): 500 prompt (0 cached -> 500 uncached in 500ms = 1000 tok/s), 200 output in 2000ms = 100 tok/s
        store.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .networkServed,
            promptTokens: 500,
            cachedTokens: 0,
            outputTokens: 200,
            prefillMS: 500,
            decodeMS: 2000,
            at: earlier
        )

        let snap = store.snapshot(days: 7, now: now)
        XCTAssertEqual(snap.session.requests, 2)
        XCTAssertEqual(snap.allTime.requests, 2)
        XCTAssertEqual(snap.allTime.promptTokens, 1500)
        XCTAssertEqual(snap.allTime.cachedTokens, 800)
        XCTAssertEqual(snap.allTime.outputTokens, 300)
        XCTAssertEqual(snap.allTime.totalTokens, 1800)
        // Uncached = 700 in 750ms -> 933.33 tok/s
        XCTAssertEqual(snap.allTime.avgPrefillTokPerSec ?? 0, 700.0 / 0.75, accuracy: 0.1)
        // Output = 300 in 4000ms -> 75.0 tok/s
        XCTAssertEqual(snap.allTime.avgDecodeTokPerSec ?? 0, 75.0, accuracy: 0.1)
        XCTAssertEqual(snap.models.count, 2)
        XCTAssertEqual(snap.hourlyTrend.count, 24)
        XCTAssertEqual(snap.hourlyTrend[14], 1100)
        XCTAssertEqual(snap.hourlyTrend[9], 700)
        XCTAssertEqual(snap.heatmap.count, 7)
        XCTAssertEqual(snap.heatmap[0].day, "2026-12-01")
        XCTAssertEqual(snap.heatmap[0].hours[14], 1100)
        XCTAssertEqual(snap.heatmap[1].day, "2026-11-30")
        XCTAssertEqual(snap.heatmap[1].hours[9], 700)

        // Scope filter: local only
        let localOnly = store.snapshot(days: 7, scope: .local, now: now)
        XCTAssertEqual(localOnly.allTime.requests, 1)
        XCTAssertEqual(localOnly.allTime.promptTokens, 1000)

        // Clear session resets session counters without touching persisted all-time data
        store.clearSession()
        let afterClear = store.snapshot(days: 7, now: now)
        XCTAssertEqual(afterClear.session.requests, 0)
        XCTAssertEqual(afterClear.allTime.requests, 2)

        // Reopen from disk and verify persistence
        let reopened = try LocalUsageStore(path: dbURL.path, calendar: utc)
        let persisted = reopened.snapshot(days: 7, now: now)
        XCTAssertEqual(persisted.session.requests, 0)
        XCTAssertEqual(persisted.allTime.requests, 2)
        XCTAssertEqual(persisted.allTime.totalTokens, 1800)

        // Untimed completion (decodeMS == nil) must not inflate avgDecodeTokPerSec
        reopened.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .local,
            promptTokens: 100,
            cachedTokens: 0,
            outputTokens: 1000,
            prefillMS: nil,
            decodeMS: nil,
            at: now
        )
        let afterUntimed = reopened.snapshot(days: 7, now: now)
        XCTAssertEqual(afterUntimed.allTime.avgDecodeTokPerSec ?? 0, 75.0, accuracy: 0.1)
    }

    func testDefaultNoArgInitializerResolvesToThrowingReadWriteStore() throws {
        // Regression for #2703: LocalUsageStore() with no arguments must resolve
        // unambiguously to the throwing read-write init(path:calendar:), never
        // the non-throwing init?(readOnlyPath:calendar:).
        let readWriteFactory: () throws -> LocalUsageStore = { try LocalUsageStore() }
        let cliCallSiteFactory: () -> LocalUsageStore? = { try? LocalUsageStore() }
        let readOnlyFactory: (String?) -> LocalUsageStore? = { LocalUsageStore(readOnlyPath: $0) }
        XCTAssertNotNil(readWriteFactory)
        XCTAssertNotNil(cliCallSiteFactory)
        XCTAssertNotNil(readOnlyFactory)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-usage-rw-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("usage.sqlite")

        let store = try LocalUsageStore(path: dbURL.path)
        store.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .local,
            promptTokens: 64,
            cachedTokens: 0,
            outputTokens: 32,
            prefillMS: 40,
            decodeMS: 400
        )
        let snap = store.snapshot(days: 7)
        XCTAssertEqual(snap.session.requests, 1)
        XCTAssertEqual(snap.allTime.requests, 1)

        let readOnly = try XCTUnwrap(readOnlyFactory(dbURL.path))
        readOnly.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .local,
            promptTokens: 64,
            cachedTokens: 0,
            outputTokens: 32,
            prefillMS: 40,
            decodeMS: 400
        )
        let afterReadOnly = readOnly.snapshot(days: 7)
        XCTAssertEqual(afterReadOnly.session.requests, 0)
        XCTAssertEqual(afterReadOnly.allTime.requests, 1)
    }
}
