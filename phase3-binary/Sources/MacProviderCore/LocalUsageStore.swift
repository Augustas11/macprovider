import Darwin
import Foundation
import SQLite3

public enum LocalUsageScope: String, Sendable, Codable {
    case local = "local"
    case networkServed = "network_served"
}

public struct LocalUsageTotals: Equatable, Sendable, Codable {
    public let requests: Int64
    public let promptTokens: Int64
    public let cachedTokens: Int64
    public let outputTokens: Int64
    public let totalTokens: Int64
    public let cacheEfficiencyPct: Double
    public let avgPrefillTokPerSec: Double?
    public let avgDecodeTokPerSec: Double?

    public static let empty = LocalUsageTotals(
        requests: 0,
        promptTokens: 0,
        cachedTokens: 0,
        outputTokens: 0,
        totalTokens: 0,
        cacheEfficiencyPct: 0,
        avgPrefillTokPerSec: nil,
        avgDecodeTokPerSec: nil
    )

    public init(
        requests: Int64,
        promptTokens: Int64,
        cachedTokens: Int64,
        outputTokens: Int64,
        totalTokens: Int64,
        cacheEfficiencyPct: Double,
        avgPrefillTokPerSec: Double?,
        avgDecodeTokPerSec: Double?
    ) {
        self.requests = requests
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cacheEfficiencyPct = cacheEfficiencyPct
        self.avgPrefillTokPerSec = avgPrefillTokPerSec
        self.avgDecodeTokPerSec = avgDecodeTokPerSec
    }

    enum CodingKeys: String, CodingKey {
        case requests
        case promptTokens = "prompt_tokens"
        case cachedTokens = "cached_tokens"
        case outputTokens = "output_tokens"
        case totalTokens = "total_tokens"
        case cacheEfficiencyPct = "cache_efficiency_pct"
        case avgPrefillTokPerSec = "avg_prefill_tok_per_sec"
        case avgDecodeTokPerSec = "avg_decode_tok_per_sec"
    }
}

public struct LocalModelUsageRow: Equatable, Sendable, Codable, Identifiable {
    public var id: String { model }
    public let model: String
    public let requests: Int64
    public let promptTokens: Int64
    public let outputTokens: Int64
    public let cachedTokens: Int64
    public let totalTokens: Int64
    public let outputTokPerSec: Double?

    enum CodingKeys: String, CodingKey {
        case model
        case requests
        case promptTokens = "prompt_tokens"
        case outputTokens = "output_tokens"
        case cachedTokens = "cached_tokens"
        case totalTokens = "total_tokens"
        case outputTokPerSec = "output_tok_per_sec"
    }
}

public struct LocalDayHeatmapRow: Equatable, Sendable, Codable, Identifiable {
    public var id: String { day }
    public let day: String
    public let hours: [Int64]

    public init(day: String, hours: [Int64]) {
        self.day = day
        self.hours = hours
    }
}

public struct LocalUsageSnapshot: Equatable, Sendable, Codable {
    public let session: LocalUsageTotals
    public let allTime: LocalUsageTotals
    public let history: LocalUsageTotals
    public let models: [LocalModelUsageRow]
    public let availableModels: [String]
    public let hourlyTrend: [Int64]
    public let heatmap: [LocalDayHeatmapRow]
    public let windowDays: Int
    public let retentionDays: Int

    enum CodingKeys: String, CodingKey {
        case session
        case allTime = "all_time"
        case history
        case models
        case availableModels = "available_models"
        case hourlyTrend = "hourly_trend"
        case heatmap
        case windowDays = "window_days"
        case retentionDays = "retention_days"
    }
}

/// Zero-dependency SQLite hourly usage store (`~/.config/macprovider/usage.sqlite`)
/// with 400-day retention, session counters, per-model breakdown, and 24-hour
/// day-by-hour heatmap aggregates for the oMLX-style dashboard.
public final class LocalUsageStore: @unchecked Sendable {
    public static let defaultPath = "~/.config/macprovider/usage.sqlite"
    public static let retentionDays = 400

    private struct Accumulator {
        var requests: Int64 = 0
        var promptTokens: Int64 = 0
        var cachedTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var timedOutputTokens: Int64 = 0
        var uncachedPromptTokens: Int64 = 0
        var prefillMS: Int64 = 0
        var decodeMS: Int64 = 0

        mutating func add(
            requests: Int64 = 1,
            promptTokens: Int64,
            cachedTokens: Int64,
            outputTokens: Int64,
            timedOutputTokens: Int64,
            uncachedPromptTokens: Int64,
            prefillMS: Int64,
            decodeMS: Int64
        ) {
            self.requests += requests
            self.promptTokens += promptTokens
            self.cachedTokens += cachedTokens
            self.outputTokens += outputTokens
            self.timedOutputTokens += timedOutputTokens
            self.uncachedPromptTokens += uncachedPromptTokens
            self.prefillMS += prefillMS
            self.decodeMS += decodeMS
        }

        func totals() -> LocalUsageTotals {
            let total = promptTokens + outputTokens
            let cacheEff: Double = promptTokens > 0
                ? min(100.0, max(0.0, (Double(cachedTokens) / Double(promptTokens)) * 100.0))
                : 0.0
            let prefillRate: Double? = (uncachedPromptTokens > 0 && prefillMS > 0)
                ? Double(uncachedPromptTokens) / (Double(prefillMS) / 1000.0)
                : nil
            let decodeRate: Double? = (timedOutputTokens > 0 && decodeMS > 0)
                ? Double(timedOutputTokens) / (Double(decodeMS) / 1000.0)
                : nil
            return LocalUsageTotals(
                requests: requests,
                promptTokens: promptTokens,
                cachedTokens: cachedTokens,
                outputTokens: outputTokens,
                totalTokens: total,
                cacheEfficiencyPct: cacheEff,
                avgPrefillTokPerSec: prefillRate,
                avgDecodeTokPerSec: decodeRate
            )
        }
    }

    private let lock = NSLock()
    private var db: OpaquePointer?
    private let calendar: Calendar
    private let isReadOnly: Bool
    private var sessionByModelScope: [String: [String: Accumulator]] = [:]
    private var lastPrunedDay: String?

    public static func resolvedURL(path: String? = nil) -> URL {
        let raw = (path?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? defaultPath
        if raw == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        }
        if raw.hasPrefix("~/") {
            let relative = String(raw.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(relative)
                .standardizedFileURL
        }
        return URL(fileURLWithPath: raw).standardizedFileURL
    }

    private static func ensureOwnerOnlyRegularFile(at url: URL) throws {
        let fd = url.path.withCString {
            Darwin.open($0, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw NSError(domain: "Malibu.LocalUsageStore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Refusing unsafe or unreadable usage DB at \(url.path) (errno \(errno))"])
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid() else {
            throw NSError(domain: "Malibu.LocalUsageStore", code: 4, userInfo: [NSLocalizedDescriptionKey: "Refusing non-regular or foreign-owned usage DB at \(url.path)"])
        }
        _ = Darwin.fchmod(fd, 0o600)
    }

    private static func tightenSidecarPermissions(at path: String) {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        if Darwin.fstat(fd, &info) == 0,
           (info.st_mode & S_IFMT) == S_IFREG,
           info.st_uid == getuid() {
            _ = Darwin.fchmod(fd, 0o600)
        }
    }

    public init(path: String? = nil, calendar: Calendar = .current) throws {
        self.calendar = calendar
        self.isReadOnly = false
        let url = Self.resolvedURL(path: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(dir.path, 0o700)
        try Self.ensureOwnerOnlyRegularFile(at: url)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "Malibu.LocalUsageStore", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = opened
        try exec("PRAGMA busy_timeout=5000;")
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
        Self.tightenSidecarPermissions(at: url.path + "-wal")
        Self.tightenSidecarPermissions(at: url.path + "-shm")
        try exec("""
        CREATE TABLE IF NOT EXISTS usage_hourly (
            day TEXT NOT NULL,
            hour INTEGER NOT NULL,
            model TEXT NOT NULL,
            scope TEXT NOT NULL,
            requests INTEGER NOT NULL DEFAULT 0,
            prompt_tokens INTEGER NOT NULL DEFAULT 0,
            cached_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            timed_output_tokens INTEGER NOT NULL DEFAULT 0,
            uncached_prompt_tokens INTEGER NOT NULL DEFAULT 0,
            prefill_ms_sum INTEGER NOT NULL DEFAULT 0,
            decode_ms_sum INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, hour, model, scope)
        );
        """)
        // Upgrade older tables created before timed_output_tokens existed.
        _ = try? exec("ALTER TABLE usage_hourly ADD COLUMN timed_output_tokens INTEGER NOT NULL DEFAULT 0;")
        try exec("CREATE INDEX IF NOT EXISTS idx_usage_hourly_day ON usage_hourly(day);")
        pruneLocked(now: Date())
    }

    /// Read-only opener for Malibu.app (#2669) when the local inference HTTP
    /// server is not running yet. Verifies an owner-only regular file without
    /// following symlinks and never creates, migrates, or prunes the database.
    public init?(readOnlyPath: String? = nil, calendar: Calendar = .current) {
        self.calendar = calendar
        self.isReadOnly = true
        let url = Self.resolvedURL(path: readOnlyPath)
        let parentDir = url.deletingLastPathComponent()
        var parentInfo = stat()
        guard Darwin.lstat(parentDir.path, &parentInfo) == 0,
              (parentInfo.st_mode & S_IFMT) == S_IFDIR,
              parentInfo.st_uid == getuid(),
              (parentInfo.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            return nil
        }

        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              info.st_nlink == 1,
              Self.hasNoExtendedACL(fd) else {
            return nil
        }

        let sidecarPaths = [url.path + "-wal", url.path + "-shm", url.path + "-journal"]
        var heldSidecars: [(path: String, fd: Int32, dev: dev_t, ino: ino_t)] = []
        defer {
            for sidecar in heldSidecars where sidecar.fd >= 0 {
                _ = Darwin.close(sidecar.fd)
            }
        }
        for sidecarPath in sidecarPaths {
            guard let openedSidecar = Self.openAndValidateReadOnlySidecar(at: sidecarPath) else {
                return nil
            }
            heldSidecars.append(openedSidecar)
        }

        var handle: OpaquePointer?
        let allSidecarsAbsent = heldSidecars.allSatisfy { $0.fd < 0 }
        let openTarget: String
        let flags: Int32
        if allSidecarsAbsent {
            let uriPath = url.path
                .replacingOccurrences(of: "%", with: "%25")
                .replacingOccurrences(of: "?", with: "%3F")
                .replacingOccurrences(of: "#", with: "%23")
            openTarget = "file:\(uriPath)?immutable=1"
            flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        } else {
            openTarget = url.path
            flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        }
        guard sqlite3_open_v2(openTarget, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        self.db = opened
        do {
            try exec("PRAGMA trusted_schema=OFF;")
            try exec("PRAGMA query_only=ON;")
            try exec("PRAGMA busy_timeout=1000;")
            var tableStmt: OpaquePointer?
            let tableCheckSQL = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='usage_hourly' LIMIT 1;"
            guard sqlite3_prepare_v2(opened, tableCheckSQL, -1, &tableStmt, nil) == SQLITE_OK, let tableStmt else {
                throw NSError(domain: "Malibu.LocalUsageStore", code: 3, userInfo: nil)
            }
            defer { sqlite3_finalize(tableStmt) }
            guard sqlite3_step(tableStmt) == SQLITE_ROW else {
                throw NSError(domain: "Malibu.LocalUsageStore", code: 4, userInfo: nil)
            }
            var pathInfo = stat()
            guard Darwin.lstat(url.path, &pathInfo) == 0,
                  pathInfo.st_dev == info.st_dev,
                  pathInfo.st_ino == info.st_ino else {
                throw NSError(domain: "Malibu.LocalUsageStore", code: 5, userInfo: nil)
            }
            for sidecar in heldSidecars {
                var sideInfo = stat()
                if sidecar.fd >= 0 {
                    guard Darwin.lstat(sidecar.path, &sideInfo) == 0,
                          sideInfo.st_dev == sidecar.dev,
                          sideInfo.st_ino == sidecar.ino else {
                        throw NSError(domain: "Malibu.LocalUsageStore", code: 6, userInfo: nil)
                    }
                } else if !allSidecarsAbsent && sidecar.path.hasSuffix("-shm"),
                          Darwin.lstat(sidecar.path, &sideInfo) == 0 {
                    // SQLite in non-immutable WAL mode may create -shm on read-only open
                    // when -wal exists without an existing -shm. Validate it strictly.
                    let shmFD = sidecar.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
                    guard shmFD >= 0 else {
                        throw NSError(domain: "Malibu.LocalUsageStore", code: 6, userInfo: nil)
                    }
                    defer { _ = Darwin.close(shmFD) }
                    var shmInfo = stat()
                    guard Darwin.fstat(shmFD, &shmInfo) == 0,
                          (shmInfo.st_mode & S_IFMT) == S_IFREG,
                          shmInfo.st_uid == getuid(),
                          (shmInfo.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                          shmInfo.st_nlink == 1,
                          Self.hasNoExtendedACL(shmFD) else {
                        throw NSError(domain: "Malibu.LocalUsageStore", code: 6, userInfo: nil)
                    }
                    _ = Darwin.fchmod(shmFD, 0o600)
                } else if Darwin.lstat(sidecar.path, &sideInfo) == 0 || errno != ENOENT {
                    throw NSError(domain: "Malibu.LocalUsageStore", code: 6, userInfo: nil)
                }
            }
        } catch {
            sqlite3_close(opened)
            self.db = nil
            return nil
        }
    }

    private static func openAndValidateReadOnlySidecar(at path: String) -> (path: String, fd: Int32, dev: dev_t, ino: ino_t)? {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if fd < 0 {
            return errno == ENOENT ? (path, -1, 0, 0) : nil
        }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              info.st_nlink == 1,
              hasNoExtendedACL(fd) else {
            _ = Darwin.close(fd)
            return nil
        }
        return (path, fd, info.st_dev, info.st_ino)
    }

    private static func hasNoExtendedACL(_ fd: Int32) -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno == 0 || errno == ENOENT
        }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func record(
        model: String,
        scope: LocalUsageScope,
        promptTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        prefillMS: Int?,
        decodeMS: Int?,
        at date: Date = Date()
    ) {
        guard !isReadOnly else { return }
        let safePrompt = Int64(max(0, promptTokens))
        let safeCached = Int64(min(max(0, cachedTokens), max(0, promptTokens)))
        let safeOutput = Int64(max(0, outputTokens))
        let uncached = max(0, safePrompt - safeCached)
        let safePrefillMS: Int64 = (uncached > 0 && (prefillMS ?? 0) > 0) ? Int64(prefillMS!) : 0
        let safeDecodeMS: Int64 = (safeOutput > 0 && (decodeMS ?? 0) > 0) ? Int64(decodeMS!) : 0
        let timedOutput: Int64 = safeDecodeMS > 0 ? safeOutput : 0
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { return }

        let (day, hour) = dayAndHour(for: date)

        lock.lock()
        defer { lock.unlock() }

        if lastPrunedDay != day {
            pruneLocked(now: date)
            lastPrunedDay = day
        }

        guard let db else { return }
        let sql = """
        INSERT INTO usage_hourly (
            day, hour, model, scope, requests, prompt_tokens, cached_tokens,
            output_tokens, timed_output_tokens, uncached_prompt_tokens, prefill_ms_sum, decode_ms_sum
        ) VALUES (?1, ?2, ?3, ?4, 1, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
        ON CONFLICT(day, hour, model, scope) DO UPDATE SET
            requests = requests + 1,
            prompt_tokens = prompt_tokens + excluded.prompt_tokens,
            cached_tokens = cached_tokens + excluded.cached_tokens,
            output_tokens = output_tokens + excluded.output_tokens,
            timed_output_tokens = timed_output_tokens + excluded.timed_output_tokens,
            uncached_prompt_tokens = uncached_prompt_tokens + excluded.uncached_prompt_tokens,
            prefill_ms_sum = prefill_ms_sum + excluded.prefill_ms_sum,
            decode_ms_sum = decode_ms_sum + excluded.decode_ms_sum;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        sqlite3_bind_int64(stmt, 2, Int64(hour))
        bindText(stmt, 3, cleanModel)
        bindText(stmt, 4, scope.rawValue)
        sqlite3_bind_int64(stmt, 5, safePrompt)
        sqlite3_bind_int64(stmt, 6, safeCached)
        sqlite3_bind_int64(stmt, 7, safeOutput)
        sqlite3_bind_int64(stmt, 8, timedOutput)
        sqlite3_bind_int64(stmt, 9, safePrefillMS > 0 ? uncached : 0)
        sqlite3_bind_int64(stmt, 10, safePrefillMS)
        sqlite3_bind_int64(stmt, 11, safeDecodeMS)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return }

        var byScope = sessionByModelScope[cleanModel] ?? [:]
        var acc = byScope[scope.rawValue] ?? Accumulator()
        acc.add(
            promptTokens: safePrompt,
            cachedTokens: safeCached,
            outputTokens: safeOutput,
            timedOutputTokens: timedOutput,
            uncachedPromptTokens: safePrefillMS > 0 ? uncached : 0,
            prefillMS: safePrefillMS,
            decodeMS: safeDecodeMS
        )
        byScope[scope.rawValue] = acc
        sessionByModelScope[cleanModel] = byScope
    }

    public func clearSession() {
        guard !isReadOnly else { return }
        lock.lock()
        sessionByModelScope.removeAll()
        lock.unlock()
    }

    public func snapshot(
        days: Int = 7,
        model: String? = nil,
        scope: LocalUsageScope? = nil,
        now: Date = Date()
    ) -> LocalUsageSnapshot {
        let clampedDays = max(1, min(Self.retentionDays, days))
        let filterModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        lock.lock()
        defer { lock.unlock() }

        var sessionAcc = Accumulator()
        for (m, scopes) in sessionByModelScope {
            if let filterModel, m != filterModel { continue }
            for (s, acc) in scopes {
                if let scope, s != scope.rawValue { continue }
                sessionAcc.add(
                    requests: acc.requests,
                    promptTokens: acc.promptTokens,
                    cachedTokens: acc.cachedTokens,
                    outputTokens: acc.outputTokens,
                    timedOutputTokens: acc.timedOutputTokens,
                    uncachedPromptTokens: acc.uncachedPromptTokens,
                    prefillMS: acc.prefillMS,
                    decodeMS: acc.decodeMS
                )
            }
        }

        let allTimeTotals = queryTotalsLocked(sinceDay: nil, model: filterModel, scope: scope)
        let windowDaysList = recentDayStrings(count: clampedDays, now: now)
        let oldestDay = windowDaysList.last
        let historyTotals = queryTotalsLocked(sinceDay: oldestDay, model: filterModel, scope: scope)
        let models = queryModelsLocked(sinceDay: oldestDay, scope: scope)
        let availableModels = queryAvailableModelsLocked(scope: scope)
        let (trend, heatmap) = queryHeatmapLocked(daysList: windowDaysList, model: filterModel, scope: scope)

        return LocalUsageSnapshot(
            session: sessionAcc.totals(),
            allTime: allTimeTotals,
            history: historyTotals,
            models: models,
            availableModels: availableModels,
            hourlyTrend: trend,
            heatmap: heatmap,
            windowDays: clampedDays,
            retentionDays: Self.retentionDays
        )
    }

    private func queryTotalsLocked(
        sinceDay: String?,
        model: String?,
        scope: LocalUsageScope?
    ) -> LocalUsageTotals {
        guard let db else { return .empty }
        var clauses: [String] = []
        if sinceDay != nil { clauses.append("day >= ?") }
        if model != nil { clauses.append("model = ?") }
        if scope != nil { clauses.append("scope = ?") }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT COALESCE(SUM(requests), 0),
               COALESCE(SUM(prompt_tokens), 0),
               COALESCE(SUM(cached_tokens), 0),
               COALESCE(SUM(output_tokens), 0),
               COALESCE(SUM(timed_output_tokens), 0),
               COALESCE(SUM(uncached_prompt_tokens), 0),
               COALESCE(SUM(prefill_ms_sum), 0),
               COALESCE(SUM(decode_ms_sum), 0)
        FROM usage_hourly\(whereSQL);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return .empty }
        defer { sqlite3_finalize(stmt) }
        var idx: Int32 = 1
        if let sinceDay { bindText(stmt, idx, sinceDay); idx += 1 }
        if let model { bindText(stmt, idx, model); idx += 1 }
        if let scope { bindText(stmt, idx, scope.rawValue); idx += 1 }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return .empty }
        var acc = Accumulator()
        acc.add(
            requests: sqlite3_column_int64(stmt, 0),
            promptTokens: sqlite3_column_int64(stmt, 1),
            cachedTokens: sqlite3_column_int64(stmt, 2),
            outputTokens: sqlite3_column_int64(stmt, 3),
            timedOutputTokens: sqlite3_column_int64(stmt, 4),
            uncachedPromptTokens: sqlite3_column_int64(stmt, 5),
            prefillMS: sqlite3_column_int64(stmt, 6),
            decodeMS: sqlite3_column_int64(stmt, 7)
        )
        return acc.totals()
    }

    private func queryModelsLocked(
        sinceDay: String?,
        scope: LocalUsageScope?
    ) -> [LocalModelUsageRow] {
        guard let db else { return [] }
        var clauses: [String] = []
        if sinceDay != nil { clauses.append("day >= ?") }
        if scope != nil { clauses.append("scope = ?") }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT model,
               COALESCE(SUM(requests), 0),
               COALESCE(SUM(prompt_tokens), 0),
               COALESCE(SUM(output_tokens), 0),
               COALESCE(SUM(timed_output_tokens), 0),
               COALESCE(SUM(cached_tokens), 0),
               COALESCE(SUM(decode_ms_sum), 0)
        FROM usage_hourly\(whereSQL)
        GROUP BY model
        ORDER BY (COALESCE(SUM(prompt_tokens), 0) + COALESCE(SUM(output_tokens), 0)) DESC, model ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var idx: Int32 = 1
        if let sinceDay { bindText(stmt, idx, sinceDay); idx += 1 }
        if let scope { bindText(stmt, idx, scope.rawValue); idx += 1 }
        var rows: [LocalModelUsageRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            let model = String(cString: cStr)
            let requests = sqlite3_column_int64(stmt, 1)
            let prompt = sqlite3_column_int64(stmt, 2)
            let output = sqlite3_column_int64(stmt, 3)
            let timedOutput = sqlite3_column_int64(stmt, 4)
            let cached = sqlite3_column_int64(stmt, 5)
            let decodeMS = sqlite3_column_int64(stmt, 6)
            let rate: Double? = (timedOutput > 0 && decodeMS > 0) ? Double(timedOutput) / (Double(decodeMS) / 1000.0) : nil
            rows.append(LocalModelUsageRow(
                model: model,
                requests: requests,
                promptTokens: prompt,
                outputTokens: output,
                cachedTokens: cached,
                totalTokens: prompt + output,
                outputTokPerSec: rate
            ))
        }
        return rows
    }

    private func queryAvailableModelsLocked(scope: LocalUsageScope?) -> [String] {
        guard let db else { return [] }
        let sql = scope == nil
            ? "SELECT DISTINCT model FROM usage_hourly ORDER BY model ASC;"
            : "SELECT DISTINCT model FROM usage_hourly WHERE scope = ? ORDER BY model ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let scope { bindText(stmt, 1, scope.rawValue) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: cStr))
            }
        }
        return out
    }

    private func queryHeatmapLocked(
        daysList: [String],
        model: String?,
        scope: LocalUsageScope?
    ) -> ([Int64], [LocalDayHeatmapRow]) {
        var trend = [Int64](repeating: 0, count: 24)
        var grid: [String: [Int64]] = [:]
        for day in daysList {
            grid[day] = [Int64](repeating: 0, count: 24)
        }
        guard let db, let oldestDay = daysList.last else {
            return (trend, daysList.map { LocalDayHeatmapRow(day: $0, hours: [Int64](repeating: 0, count: 24)) })
        }
        var clauses = ["day >= ?"]
        if model != nil { clauses.append("model = ?") }
        if scope != nil { clauses.append("scope = ?") }
        let sql = """
        SELECT day, hour, COALESCE(SUM(prompt_tokens + output_tokens), 0)
        FROM usage_hourly
        WHERE \(clauses.joined(separator: " AND "))
        GROUP BY day, hour;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return (trend, daysList.map { LocalDayHeatmapRow(day: $0, hours: grid[$0] ?? [Int64](repeating: 0, count: 24)) })
        }
        defer { sqlite3_finalize(stmt) }
        var idx: Int32 = 1
        bindText(stmt, idx, oldestDay); idx += 1
        if let model { bindText(stmt, idx, model); idx += 1 }
        if let scope { bindText(stmt, idx, scope.rawValue); idx += 1 }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            let day = String(cString: cStr)
            let hour = Int(sqlite3_column_int64(stmt, 1))
            let tokens = sqlite3_column_int64(stmt, 2)
            guard (0..<24).contains(hour) else { continue }
            if grid[day] != nil {
                grid[day]![hour] += tokens
                trend[hour] += tokens
            }
        }
        let heatmapRows = daysList.map { LocalDayHeatmapRow(day: $0, hours: grid[$0] ?? [Int64](repeating: 0, count: 24)) }
        return (trend, heatmapRows)
    }

    private func pruneLocked(now: Date) {
        guard !isReadOnly, let db,
              let cutoffDate = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) else {
            return
        }
        let cutoffDay = dayAndHour(for: cutoffDate).0
        let sql = "DELETE FROM usage_hourly WHERE day < ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, cutoffDay)
        _ = sqlite3_step(stmt)
    }

    private func dayAndHour(for date: Date) -> (String, Int) {
        let comps = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let h = max(0, min(23, comps.hour ?? 0))
        return (String(format: "%04d-%02d-%02d", y, m, d), h)
    }

    private func recentDayStrings(count: Int, now: Date) -> [String] {
        (0..<count).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { return nil }
            return dayAndHour(for: date).0
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "sqlite3_exec failed"
            sqlite3_free(errMsg)
            throw NSError(domain: "Malibu.LocalUsageStore", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, value, -1, transient)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
