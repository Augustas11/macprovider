import Foundation

struct LocalServingTotals: Equatable, Codable, Sendable {
    let requests: Int64
    let promptTokens: Int64
    let cachedTokens: Int64
    let outputTokens: Int64
    let totalTokens: Int64
    let cacheEfficiencyPct: Double
    let avgPrefillTokPerSec: Double?
    let avgDecodeTokPerSec: Double?

    static let empty = LocalServingTotals(
        requests: 0,
        promptTokens: 0,
        cachedTokens: 0,
        outputTokens: 0,
        totalTokens: 0,
        cacheEfficiencyPct: 0,
        avgPrefillTokPerSec: nil,
        avgDecodeTokPerSec: nil
    )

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

struct LocalServingModelRow: Equatable, Codable, Sendable, Identifiable {
    var id: String { model }
    let model: String
    let requests: Int64
    let promptTokens: Int64
    let outputTokens: Int64
    let cachedTokens: Int64
    let totalTokens: Int64
    let outputTokPerSec: Double?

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

struct LocalServingDayHeatmap: Equatable, Codable, Sendable, Identifiable {
    var id: String { day }
    let day: String
    let hours: [Int64]
}

struct LocalServingSnapshot: Equatable, Codable, Sendable {
    let session: LocalServingTotals
    let allTime: LocalServingTotals
    let history: LocalServingTotals
    let models: [LocalServingModelRow]
    let availableModels: [String]
    let hourlyTrend: [Int64]
    let heatmap: [LocalServingDayHeatmap]
    let windowDays: Int
    let retentionDays: Int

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

    init(
        session: LocalServingTotals,
        allTime: LocalServingTotals,
        history: LocalServingTotals,
        models: [LocalServingModelRow],
        availableModels: [String],
        hourlyTrend: [Int64],
        heatmap: [LocalServingDayHeatmap],
        windowDays: Int,
        retentionDays: Int
    ) {
        self.session = session
        self.allTime = allTime
        self.history = history
        self.models = models
        self.availableModels = availableModels
        self.hourlyTrend = hourlyTrend
        self.heatmap = heatmap
        self.windowDays = windowDays
        self.retentionDays = retentionDays
    }

    init(usageSnapshot: LocalUsageSnapshot) {
        self.session = LocalServingTotals(usageTotals: usageSnapshot.session)
        self.allTime = LocalServingTotals(usageTotals: usageSnapshot.allTime)
        self.history = LocalServingTotals(usageTotals: usageSnapshot.history)
        self.models = usageSnapshot.models.map {
            LocalServingModelRow(
                model: $0.model,
                requests: $0.requests,
                promptTokens: $0.promptTokens,
                outputTokens: $0.outputTokens,
                cachedTokens: $0.cachedTokens,
                totalTokens: $0.totalTokens,
                outputTokPerSec: $0.outputTokPerSec
            )
        }
        self.availableModels = usageSnapshot.availableModels
        self.hourlyTrend = usageSnapshot.hourlyTrend
        self.heatmap = usageSnapshot.heatmap.map { LocalServingDayHeatmap(day: $0.day, hours: $0.hours) }
        self.windowDays = usageSnapshot.windowDays
        self.retentionDays = usageSnapshot.retentionDays
    }
}

private extension LocalServingTotals {
    init(usageTotals: LocalUsageTotals) {
        self.init(
            requests: usageTotals.requests,
            promptTokens: usageTotals.promptTokens,
            cachedTokens: usageTotals.cachedTokens,
            outputTokens: usageTotals.outputTokens,
            totalTokens: usageTotals.totalTokens,
            cacheEfficiencyPct: usageTotals.cacheEfficiencyPct,
            avgPrefillTokPerSec: usageTotals.avgPrefillTokPerSec,
            avgDecodeTokPerSec: usageTotals.avgDecodeTokPerSec
        )
    }
}

enum EngineUsageLiveState: Equatable, Sendable {
    case live
    case loading
    case paused
    case stopped

    static func resolve(snapshot: AgentSnapshot?, liveFetchSucceeded: Bool) -> Self {
        if liveFetchSucceeded { return .live }
        guard let snapshot else { return .stopped }
        if AgentSnapshotPresenter.isStartingOrLoadingModel(snapshot) {
            return .loading
        }
        switch snapshot.state {
        case .paused:
            return .paused
        case .serving, .reconnecting, .starting:
            return snapshot.currentModelLoaded == true ? .stopped : .loading
        case .idle, .error:
            return .stopped
        }
    }

    var label: String {
        switch self {
        case .live: return "Live"
        case .loading: return "Model loading…"
        case .paused: return "Serving paused"
        case .stopped: return "Engine not running"
        }
    }

    var liveHint: String {
        switch self {
        case .live:
            return ""
        case .loading:
            return "Model is loading on this Mac. Live session counters resume once ready; saved history below stays available."
        case .paused:
            return "Provider is paused. Live session counters are idle; saved history below stays available."
        case .stopped:
            return "Local engine is not running on this Mac. Start a model in Chat or Models for live session stats; saved history below stays available."
        }
    }
}

enum LocalServingStatsFormatter {
    static func compactCount(_ value: Int64) -> String {
        let absVal = Double(value).magnitude
        let sign = value < 0 ? "-" : ""
        if absVal >= 1_000_000_000 {
            return String(format: "%@%.1fB", sign, absVal / 1_000_000_000)
        }
        if absVal >= 1_000_000 {
            return String(format: "%@%.1fM", sign, absVal / 1_000_000)
        }
        if absVal >= 10_000 {
            return String(format: "%@%.1fK", sign, absVal / 1_000)
        }
        if absVal >= 1_000 {
            return String(format: "%@%.1fK", sign, absVal / 1_000)
        }
        return "\(value)"
    }

    static func integerWithCommas(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.1f%%", min(100, max(0, value)))
    }

    static func tokPerSec(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return String(format: "%.1f tok/s", value)
    }

    static func shortRate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return String(format: "%.1f", value)
    }
}

@MainActor
final class LocalServingStatsStore: ObservableObject {
    enum StatsRange: String, CaseIterable, Identifiable {
        case session = "Session"
        case allTime = "All-Time"
        var id: String { rawValue }
    }

    enum ScopeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case local = "Local"
        case networkServed = "Earned Served"

        var id: String { rawValue }
        var queryValue: String? {
            switch self {
            case .all: return nil
            case .local: return "local"
            case .networkServed: return "network_served"
            }
        }
    }

    @Published var statsRange: StatsRange = .session
    @Published var windowDays: Int = 7
    @Published var selectedModel: String = ""
    @Published var scopeFilter: ScopeFilter = .all
    @Published private(set) var snapshot: LocalServingSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLiveSource = false
    @Published private(set) var showingPersistedFallback = false

    private var refreshGeneration: UInt64 = 0
    private var didAutoSelectAllTimeOffline = false
    private let fetcher: @Sendable (Int, String?, String?) async throws -> LocalServingSnapshot
    private let clearer: @Sendable () async throws -> Void
    private let diskFallback: @Sendable (Int, String?, String?) async -> LocalServingSnapshot?

    init(
        portProvider: @escaping @Sendable () -> Int = { ProviderConfig.readHTTPPort() ?? 8080 },
        fetcher: (@Sendable (Int, String?, String?) async throws -> LocalServingSnapshot)? = nil,
        clearer: (@Sendable () async throws -> Void)? = nil,
        diskFallback: (@Sendable (Int, String?, String?) async -> LocalServingSnapshot?)? = nil
    ) {
        self.fetcher = fetcher ?? { days, model, scope in
            let port = portProvider()
            var comps = URLComponents(string: "http://127.0.0.1:\(port)/v1/local/usage")!
            var items = [URLQueryItem(name: "days", value: "\(days)")]
            if let model, !model.isEmpty { items.append(URLQueryItem(name: "model", value: model)) }
            if let scope, !scope.isEmpty { items.append(URLQueryItem(name: "scope", value: scope)) }
            comps.queryItems = items
            let config = LocalChatTransport.sessionConfiguration()
            config.timeoutIntervalForRequest = 5
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: comps.url!)
            request.timeoutInterval = 5
            if let localKey = LocalAPIKeyReader.readLocalKey() {
                request.setValue("Bearer \(localKey)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            return try JSONDecoder().decode(LocalServingSnapshot.self, from: data)
        }
        self.clearer = clearer ?? {
            let port = portProvider()
            let config = LocalChatTransport.sessionConfiguration()
            config.timeoutIntervalForRequest = 5
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/local/usage/clear-session")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            if let localKey = LocalAPIKeyReader.readLocalKey() {
                request.setValue("Bearer \(localKey)", forHTTPHeaderField: "Authorization")
            }
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
        }
        self.diskFallback = diskFallback ?? { days, model, scope in
            await Task.detached(priority: .utility) {
                Self.readPersistedSnapshot(path: nil, days: days, model: model, scope: scope)
            }.value
        }
    }

    nonisolated static func readPersistedSnapshot(
        path: String?,
        days: Int,
        model: String?,
        scope: String?,
        now: Date = Date()
    ) -> LocalServingSnapshot? {
        guard let store = LocalUsageStore(readOnlyPath: path) else { return nil }
        let parsedScope = scope.flatMap(LocalUsageScope.init(rawValue:))
        return LocalServingSnapshot(usageSnapshot: store.snapshot(days: days, model: model, scope: parsedScope, now: now))
    }

    var activeTotals: LocalServingTotals {
        guard let snapshot else { return .empty }
        return statsRange == .session ? snapshot.session : snapshot.allTime
    }

    func refresh() async {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        isLoading = true
        defer {
            if gen == refreshGeneration {
                isLoading = false
            }
        }
        let modelArg = selectedModel.isEmpty ? nil : selectedModel
        let scopeArg = scopeFilter.queryValue
        var preSeededFallback: LocalServingSnapshot?
        if snapshot == nil, let persisted = await diskFallback(windowDays, modelArg, scopeArg) {
            guard gen == refreshGeneration else { return }
            preSeededFallback = persisted
            snapshot = persisted
            isLiveSource = false
            showingPersistedFallback = true
            errorMessage = nil
        }
        do {
            let next = try await fetcher(windowDays, modelArg, scopeArg)
            guard gen == refreshGeneration else { return }
            snapshot = next
            isLiveSource = true
            showingPersistedFallback = false
            didAutoSelectAllTimeOffline = false
            lastUpdated = Date()
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            let persisted: LocalServingSnapshot?
            if let preSeededFallback {
                persisted = preSeededFallback
            } else {
                persisted = await diskFallback(windowDays, modelArg, scopeArg)
            }
            if let persisted {
                guard gen == refreshGeneration else { return }
                snapshot = persisted
                isLiveSource = false
                showingPersistedFallback = true
                lastUpdated = Date()
                errorMessage = nil
                if !didAutoSelectAllTimeOffline, statsRange == .session, persisted.allTime.requests > 0 {
                    statsRange = .allTime
                    didAutoSelectAllTimeOffline = true
                }
            } else {
                guard gen == refreshGeneration else { return }
                snapshot = nil
                isLiveSource = false
                showingPersistedFallback = false
                didAutoSelectAllTimeOffline = false
                errorMessage = "Local engine is not running on this Mac. Start a model in Chat or Models to view live serving stats."
            }
        }
    }

    func clearSession() async {
        do {
            try await clearer()
            await refresh()
        } catch {
            errorMessage = "Could not clear session stats."
        }
    }
}
