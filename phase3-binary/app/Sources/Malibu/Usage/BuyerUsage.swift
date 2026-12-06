import Foundation

// #2536: the buyer's own consumption of Malibu models served by other Macs.
//
// Every figure comes from the gateway: `GET /v1/usage` (quota, limits, keys,
// per-model usage and recent requests, SPEC-006 §5.5) and `GET /v1/stake`
// (the MALIBU stake allowance, SPEC-050-R011). Public buyers are
// donation-only (SPEC-005 D1): there is no balance, no charge and no top-up
// to show, and the screen says so instead of inventing one. Wholesale
// accounts (D1a) are billed by monthly statement, which the app does not show.

enum BuyerUsageWindow: String, CaseIterable, Identifiable, Hashable {
    case today
    case sevenDays = "7d"
    case thirtyDays = "30d"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "Today"
        case .sevenDays: return "7 days"
        case .thirtyDays: return "30 days"
        }
    }
}

struct BuyerUsage: Equatable {
    struct Quota: Equatable {
        let limitTokens: Int64
        let usedTokens: Int64
        let reservedTokens: Int64
        let remainingTokens: Int64
        let resetsAt: Date?
        let concurrencyLimit: Int?
        let requestRatePerSecond: Int?
    }

    struct Key: Equatable, Identifiable {
        let id: String
        let prefix: String
        let status: String
        let createdAt: Date?
    }

    struct ModelUsage: Equatable, Identifiable {
        var id: String { model }
        let model: String
        let requests: Int64
        let failedRequests: Int64
        let promptTokens: Int64
        let cachedPromptTokens: Int64
        let completionTokens: Int64
        var totalTokens: Int64 { BuyerUsage.sum(promptTokens, completionTokens) }
    }

    struct RecentRequest: Equatable, Identifiable {
        let id: Int
        let createdAt: Date?
        let model: String
        let stream: Bool
        let promptTokens: Int64
        let cachedPromptTokens: Int64
        let completionTokens: Int64
        let result: String
        let failureReason: String
        let totalLatencyMs: Int64
    }

    /// The window the gateway says it read; nil from a gateway that does not
    /// echo it, and then taken as the window asked for.
    var window: BuyerUsageWindow?
    let windowStart: Date?
    /// True for a wholesale (D1a) account; false for donation and for a
    /// gateway that does not send `billing_class`.
    var isWholesale: Bool = false
    let quota: Quota
    let keys: [Key]
    let models: [ModelUsage]
    let recentRequests: [RecentRequest]

    static let maximumBytes = 262_144

    static func decode(_ data: Data) throws -> BuyerUsage {
        guard data.count <= maximumBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil,
              let quota = root["quota"] as? [String: Any],
              let limit = int64(quota["daily_tokens_limit"]),
              let used = int64(quota["daily_tokens_used"]) else { throw ConnectedAppsError.invalidResponse }
        let keys = (root["keys"] as? [[String: Any]] ?? []).prefix(100).compactMap { row -> Key? in
            guard let id = text(row["key_id"]) else { return nil }
            return Key(
                id: id,
                prefix: text(row["prefix"]) ?? "",
                status: text(row["status"]) ?? "",
                createdAt: date(row["created_at"])
            )
        }
        let models = (root["models"] as? [[String: Any]] ?? []).prefix(100).compactMap { row -> ModelUsage? in
            guard let model = text(row["model"]) else { return nil }
            return ModelUsage(
                model: model,
                requests: max(0, int64(row["requests"]) ?? 0),
                failedRequests: max(0, int64(row["failed_requests"]) ?? 0),
                promptTokens: max(0, int64(row["prompt_tokens"]) ?? 0),
                cachedPromptTokens: max(0, int64(row["cached_prompt_tokens"]) ?? 0),
                completionTokens: max(0, int64(row["completion_tokens"]) ?? 0)
            )
        }
        let recent = (root["recent_requests"] as? [[String: Any]] ?? []).prefix(50).enumerated().compactMap { index, row -> RecentRequest? in
            guard let model = text(row["model"]), let result = text(row["result"]) else { return nil }
            return RecentRequest(
                id: index,
                createdAt: date(row["created_at"]),
                model: model,
                stream: row["stream"] as? Bool ?? false,
                promptTokens: max(0, int64(row["prompt_tokens"]) ?? 0),
                cachedPromptTokens: max(0, int64(row["cached_prompt_tokens"]) ?? 0),
                completionTokens: max(0, int64(row["completion_tokens"]) ?? 0),
                result: result,
                failureReason: text(row["failure_reason"]) ?? "",
                totalLatencyMs: max(0, int64(row["total_latency_ms"]) ?? 0)
            )
        }
        return BuyerUsage(
            window: (root["window"] as? String).flatMap(BuyerUsageWindow.init(rawValue:)),
            windowStart: date(root["window_start"]),
            isWholesale: root["billing_class"] as? String == "wholesale_postpaid",
            quota: Quota(
                limitTokens: max(0, limit),
                usedTokens: max(0, used),
                reservedTokens: max(0, int64(quota["daily_tokens_reserved"]) ?? 0),
                remainingTokens: max(0, int64(quota["daily_tokens_remaining"]) ?? max(0, max(0, limit) - max(0, used))),
                resetsAt: date(quota["resets_at"]),
                concurrencyLimit: int64(quota["concurrency_limit"]).map { Int(clamping: $0) },
                requestRatePerSecond: int64(quota["request_rate_per_second"]).map { Int(clamping: $0) }
            ),
            keys: Array(keys),
            models: Array(models),
            recentRequests: Array(recent)
        )
    }

    /// Plain text from the gateway: bounded, one line, no control characters.
    static func text(_ value: Any?) -> String? {
        guard let raw = value as? String, !raw.isEmpty, raw.utf8.count <= 512 else { return nil }
        return ShellText.display(raw, maxLength: 160)
    }

    /// Sum that saturates instead of trapping on gateway numbers.
    static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : value
    }

    static func int64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.int64Value
    }

    static func date(_ value: Any?) -> Date? {
        guard let raw = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw)
    }
}

/// The account's daily MALIBU stake allowance. Credits are micro-USD
/// (SPEC-050 §2, SPEC-005).
struct BuyerStakeAllowance: Equatable {
    let grantedCredits: Int64
    let spentCredits: Int64
    let remainingCredits: Int64
    let nextRefreshAt: Date?
    /// The SPEC-050-R012 text, shown unchanged.
    var disclosure: String = BuyerStakeAllowance.r012Disclosure

    /// SPEC-050-R012, as the coordinator sends it; used when a response
    /// carries none.
    static let r012Disclosure = "Staked MALIBU stays locked while staked and during the unlock cooldown. The daily allowance is inference credit on this network only. It cannot be withdrawn, transferred, or sold, and unused allowance expires at 00:00 UTC. Its size depends on the operator's daily network budget and can change."

    static func decode(_ data: Data) throws -> BuyerStakeAllowance {
        guard data.count <= 65_536 else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["object"] as? String == "stake_allowance" else { throw ConnectedAppsError.invalidResponse }
        return BuyerStakeAllowance(
            grantedCredits: max(0, BuyerUsage.int64(root["allowance_credits"]) ?? 0),
            spentCredits: max(0, BuyerUsage.int64(root["allowance_spent_credits"]) ?? 0),
            remainingCredits: max(0, BuyerUsage.int64(root["allowance_remaining_credits"]) ?? 0),
            nextRefreshAt: BuyerUsage.date(root["next_refresh_at"]),
            disclosure: (root["disclosure"] as? String).flatMap { raw -> String? in
                guard !raw.isEmpty, raw.utf8.count <= 2_048 else { return nil }
                return ShellText.display(raw, maxLength: 2_048)
            } ?? r012Disclosure
        )
    }
}

/// Copy for the Usage screen and the sidebar meter.
enum BuyerUsagePresentation {
    static let title = "Usage"
    static let subtitle = "Your requests to Malibu models served by other Macs on the network."
    static let noKeyTitle = "Add your Malibu API key to see usage"
    static let noKeyDetail = "Usage belongs to the API key you use for coding tools. Add it in Apps; Malibu keeps it in your Keychain."
    static let openTerminal = "Open Apps"
    static let refresh = "Refresh"
    static let quotaTitle = "Daily token quota"
    static let limitsTitle = "Limits"
    static let modelsTitle = "By model"
    static let keysTitle = "API keys"
    static let costTitle = "Cost and balance"
    static let recentTitle = "Recent requests"
    static let recentEmpty = "No requests in the last 14 days."
    static let modelsEmpty = "No requests in this window."
    static let freeLine = "Public Malibu use is free: there is no balance to top up and nothing is charged. Your limit is the daily token quota above."
    static let wholesaleLine = "This is a wholesale account: it has no daily token cap and is billed by monthly statement. Malibu does not show the statement."
    static let unrecognisedModel = "Unrecognised model"

    static func costLine(_ usage: BuyerUsage) -> String {
        usage.isWholesale ? wholesaleLine : freeLine
    }

    /// A model id for display. The gateway groups ids it does not know.
    static func modelName(_ id: String) -> String {
        switch id {
        case "unknown_model_id", "invalid_model_id": return unrecognisedModel
        default: return ShellSidebarPresentation.shortModelName(id)
        }
    }

    /// Said when the per-model rows on screen are from another window than
    /// the one picked, because the new read failed.
    static func staleWindowLine(shown: BuyerUsageWindow?, picked: BuyerUsageWindow) -> String? {
        guard let shown, shown != picked else { return nil }
        return "Showing \(shown.title.lowercased()): \(picked.title.lowercased()) could not be read yet."
    }
    static let retentionNote = "Per-model usage and recent requests cover the last 14 days. Private (relay-blind) requests are not listed."

    static func quotaFraction(_ quota: BuyerUsage.Quota) -> Double {
        guard quota.limitTokens > 0 else { return 0 }
        return min(1, (Double(quota.usedTokens) + Double(quota.reservedTokens)) / Double(quota.limitTokens))
    }

    /// Fraction of the daily cap in use; nil when the account has no cap.
    static func quotaFraction(_ usage: BuyerUsage) -> Double? {
        usage.isWholesale ? nil : quotaFraction(usage.quota)
    }

    static func quotaLine(_ usage: BuyerUsage) -> String {
        let quota = usage.quota
        var line = usage.isWholesale
            ? "\(tokens(quota.usedTokens)) tokens used today (UTC) · no daily cap"
            : "\(tokens(quota.usedTokens)) of \(tokens(quota.limitTokens)) tokens used today (UTC)"
        if quota.reservedTokens > 0 { line += " · \(tokens(quota.reservedTokens)) reserved by running requests" }
        return line
    }

    static func resetLine(_ usage: BuyerUsage, now: Date) -> String? {
        guard !usage.isWholesale else { return nil }
        return resetLine(usage.quota, now: now)
    }

    static func resetLine(_ quota: BuyerUsage.Quota, now: Date) -> String? {
        guard let reset = quota.resetsAt else { return nil }
        let seconds = max(0, Int(reset.timeIntervalSince(now)))
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let left = hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min"
        return "\(tokens(quota.remainingTokens)) left · resets in \(left), at 00:00 UTC"
    }

    static func limitLines(_ usage: BuyerUsage) -> [String] {
        var lines = [usage.isWholesale
            ? "Tokens: no daily cap"
            : "Tokens: \(tokens(usage.quota.limitTokens)) a day, input and output together"]
        if let concurrency = usage.quota.concurrencyLimit, concurrency > 0 {
            lines.append("Requests at once: \(concurrency)")
        }
        if let rate = usage.quota.requestRatePerSecond, rate > 0 {
            lines.append("New requests: \(rate) a second")
        }
        return lines
    }

    /// The limit that stops this buyer first, when one is close. A stake
    /// allowance with credit left keeps paying past the quota (SPEC-050-R007).
    static func nextLimit(_ usage: BuyerUsage, allowance: BuyerStakeAllowance? = nil, now: Date) -> String? {
        guard let fraction = quotaFraction(usage), fraction >= 0.8 else { return nil }
        let reset = resetLine(usage.quota, now: now).map { " " + $0 + "." } ?? ""
        guard fraction >= 1 else {
            return "Daily token quota is \(Int((fraction * 100).rounded(.down)))% used." + reset
        }
        if let allowance, allowance.remainingCredits > 0 {
            return "Daily token quota used up. New requests draw on your stake allowance." + reset
        }
        return "Daily token quota used up. New requests are refused until the reset." + reset
    }

    static func modelLine(_ model: BuyerUsage.ModelUsage, caps: ConnectedModel?) -> String {
        var parts = [
            "\(AgentSnapshotPresenter.formatCount(Int(clamping: model.requests))) request\(model.requests == 1 ? "" : "s")",
            "\(tokens(model.promptTokens)) in",
            "\(tokens(model.completionTokens)) out",
        ]
        if model.cachedPromptTokens > 0 { parts.insert("\(tokens(model.cachedPromptTokens)) cached", at: 2) }
        if model.failedRequests > 0 { parts.append("\(AgentSnapshotPresenter.formatCount(Int(clamping: model.failedRequests))) failed") }
        if let caps {
            var limits: [String] = []
            if let context = caps.contextWindow { limits.append("context \(tokens(Int64(context)))") }
            if let output = caps.maxOutputTokens { limits.append("output up to \(tokens(Int64(output)))") }
            if !limits.isEmpty { parts.append(limits.joined(separator: ", ")) }
        }
        return parts.joined(separator: " · ")
    }

    static func keyLine(_ key: BuyerUsage.Key, now: Date) -> String {
        var parts = [key.prefix.isEmpty ? "Key" : "\(key.prefix)…"]
        parts.append(key.status.isEmpty ? "unknown" : key.status)
        if let created = key.createdAt { parts.append("created \(AgentSnapshotPresenter.relativeTime(created, now: now))") }
        return parts.joined(separator: " · ")
    }

    /// The allowance figure; the R012 disclosure is shown beside it unchanged.
    static func allowanceLine(_ allowance: BuyerStakeAllowance) -> String? {
        guard allowance.grantedCredits > 0 else { return nil }
        return "Stake allowance: \(usd(allowance.remainingCredits)) of \(usd(allowance.grantedCredits)) left today. It pays for requests before the daily quota."
    }

    static func requestLine(_ request: BuyerUsage.RecentRequest) -> String {
        var parts = [modelName(request.model)]
        if request.result == "success" {
            var input = "\(tokens(request.promptTokens)) in"
            if request.cachedPromptTokens > 0 { input += " (\(tokens(request.cachedPromptTokens)) cached)" }
            parts.append(input)
            parts.append("\(tokens(request.completionTokens)) out")
        }
        if request.totalLatencyMs > 0 { parts.append(String(format: "%.1f s", Double(request.totalLatencyMs) / 1_000)) }
        return parts.joined(separator: " · ")
    }

    /// Why a request did not complete, in the buyer's words.
    static func outcome(_ request: BuyerUsage.RecentRequest) -> (text: String, isFailure: Bool) {
        switch request.result {
        case "success": return ("Done", false)
        case "cancellation": return ("Cancelled", false)
        case "timeout": return ("Timed out", true)
        default: break
        }
        switch request.failureReason {
        // The gateway's reasons are coarse (SPEC-006 §5.5): each line names
        // every cause its reason covers.
        case "quota_exhausted": return ("Refused: daily token quota or stake allowance used up", true)
        case "tenant_concurrency_limited": return ("Refused: request limit reached (at once or per second)", true)
        case "no_provider": return ("Model not found on the network", true)
        case "all_providers_busy": return ("No Mac could take it: none serving this model, all busy, or refused by the network", true)
        case "unsupported_context": return ("Too long for this model: the prompt or the output asked for", true)
        case "unsupported_tools": return ("This model does not support the tools or structured output sent", true)
        case "buyer_cancelled": return ("Cancelled", false)
        case "upstream_provider_failure": return ("The network failed to serve it (coordinator or serving Mac)", true)
        case "gateway_rejection", "trust_routing_rejection": return ("Refused by the gateway", true)
        default: return ("Failed", true)
        }
    }

    /// The compact sidebar meter.
    static func footerMeter(_ usage: BuyerUsage) -> String {
        guard let fraction = quotaFraction(usage) else { return "Usage \(tokens(usage.quota.usedTokens)) tokens today" }
        return "Usage \(Int((fraction * 100).rounded(.down)))% of today's tokens"
    }

    static func errorText(_ error: Error) -> String {
        switch error {
        case ConnectedAppsError.http(401), ConnectedAppsError.http(403):
            return "The saved API key was refused. Replace it in Apps."
        case ConnectedAppsError.http(429):
            return "Usage is refreshing too often. It retries shortly."
        case ConnectedAppsError.network:
            return "Malibu can't reach the network right now. Showing the last usage read."
        default:
            return "Usage is unavailable right now."
        }
    }

    static func tokens(_ value: Int64) -> String {
        AgentSnapshotPresenter.formatTokens(value)
    }

    static func usd(_ credits: Int64) -> String {
        String(format: "$%.2f", Double(credits) / 1_000_000)
    }
}

extension Notification.Name {
    /// Posted after each gateway completion the app makes (Agents), so Usage
    /// refreshes without waiting for its 30 s read.
    static let malibuBuyerRequestFinished = Notification.Name("MalibuBuyerRequestFinished")
}

/// Loads usage for the saved buyer key, every 30 s while a window shows it
/// and soon after each Agents request.
@MainActor
final class BuyerUsageStore: ObservableObject {
    static let refreshIntervalNanoseconds: UInt64 = 30_000_000_000

    enum Phase: Equatable {
        case noKey
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var usage: BuyerUsage?
    @Published private(set) var allowance: BuyerStakeAllowance?
    @Published private(set) var modelCaps: [String: ConnectedModel] = [:]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var window: BuyerUsageWindow = .today

    private let hasKey: () -> Bool
    private let readKey: () throws -> String
    private let fetchUsage: (String, BuyerUsageWindow) async throws -> BuyerUsage
    private let fetchAllowance: (String) async throws -> BuyerStakeAllowance
    private let fetchModels: (String) async throws -> [ConnectedModel]
    private var refreshing = false
    private var refreshAgain = false
    private var requestFinishedObserver: NSObjectProtocol?
    private var pendingRequestRefresh: Task<Void, Never>?
    private var lastRequestRefreshAt: Date?
    /// Request-triggered reads keep at least this gap, so a tool loop stays
    /// well inside the gateway's 30 reads a minute.
    static let requestRefreshMinimumGap: TimeInterval = 10

    var hasSavedKey: Bool { hasKey() }

    init(
        hasKey: @escaping () -> Bool = { ConnectedBuyerKeychain.exists() },
        readKey: @escaping () throws -> String = { try ConnectedBuyerKeychain.read() },
        fetchUsage: @escaping (String, BuyerUsageWindow) async throws -> BuyerUsage = { try await ConnectedGatewayClient().usage(key: $0, window: $1) },
        fetchAllowance: @escaping (String) async throws -> BuyerStakeAllowance = { try await ConnectedGatewayClient().stakeAllowance(key: $0) },
        fetchModels: @escaping (String) async throws -> [ConnectedModel] = { try await ConnectedGatewayClient().chatModels(key: $0) }
    ) {
        self.hasKey = hasKey
        self.readKey = readKey
        self.fetchUsage = fetchUsage
        self.fetchAllowance = fetchAllowance
        self.fetchModels = fetchModels
    }

    /// Reads usage now. A call during a read runs one more read after it,
    /// so a window change is never lost.
    func refresh() async {
        if refreshing {
            refreshAgain = true
            return
        }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            await load()
        } while refreshAgain
    }

    func select(_ window: BuyerUsageWindow) async {
        guard window != self.window else { return }
        self.window = window
        await refresh()
    }

    /// Runs until cancelled: a read now, then every 30 s, and one second
    /// after each Agents request finishes.
    func runRefreshLoop() async {
        if requestFinishedObserver == nil {
            requestFinishedObserver = NotificationCenter.default.addObserver(
                forName: .malibuBuyerRequestFinished, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleRequestRefresh() }
            }
        }
        defer {
            if let requestFinishedObserver { NotificationCenter.default.removeObserver(requestFinishedObserver) }
            requestFinishedObserver = nil
            pendingRequestRefresh?.cancel()
            pendingRequestRefresh = nil
        }
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(nanoseconds: Self.refreshIntervalNanoseconds)
        }
    }

    /// One read a second after the last of a burst of Agents requests: a
    /// tool loop finishing every few hundred ms reads once, not per step.
    func scheduleRequestRefresh(delayNanoseconds: UInt64 = 1_000_000_000, now: Date = Date()) {
        pendingRequestRefresh?.cancel()
        var delay = delayNanoseconds
        if let last = lastRequestRefreshAt {
            let wait = Self.requestRefreshMinimumGap - now.timeIntervalSince(last)
            if wait > 0 { delay = max(delay, UInt64(wait * 1_000_000_000)) }
        }
        pendingRequestRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.lastRequestRefreshAt = Date()
            await self.refresh()
        }
    }

    private func load() async {
        guard hasKey(), let key = try? readKey() else {
            phase = .noKey
            usage = nil
            allowance = nil
            return
        }
        if usage?.window != window { phase = .loading }
        let requested = window
        do {
            var fetched = try await fetchUsage(key, requested)
            guard requested == window else { return }
            if fetched.window == nil { fetched.window = requested }
            usage = fetched
            lastUpdated = Date()
            phase = .loaded
        } catch {
            phase = .failed(BuyerUsagePresentation.errorText(error))
            return
        }
        // The allowance and model caps are extras: their failure keeps usage.
        // A failed allowance read keeps the last good one.
        if let fetchedAllowance = try? await fetchAllowance(key) { allowance = fetchedAllowance }
        if modelCaps.isEmpty, let models = try? await fetchModels(key) {
            modelCaps = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
}
