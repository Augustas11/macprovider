import Foundation
import SwiftUI

// #2535: live serving activity on the Earn page.
//
// Every value here comes from this Mac's own provider: `/v1/health`
// (requests in flight, request and output-token counters) and the
// provider's `receipt_issued` / `kv_cache_request_completed` log lines.
// Nothing names a buyer or carries prompt text, and no $/time figure is
// derived (SPEC-044-R004): earnings shown live are the coordinator's own
// credited USDC.

/// One buyer request the provider finished and issued a receipt for.
struct EarnServedRequest: Equatable, Identifiable {
    /// The provider's request id. Used only to join log lines; never shown.
    let id: String
    let finishedAt: Date
    let modelID: String?
    let tokensOut: Int64
    let ttftMs: Int64?
    var promptTokens: Int?
    var cachedPromptTokens: Int?
}

/// Requests and output tokens the provider finished in one minute.
struct EarnActivityBucket: Equatable {
    let start: Date
    var requests: Int
    var outputTokens: Int64
}

struct EarnLiveActivity: Equatable {
    static let recentLimit = 20
    static let historySpan: TimeInterval = 24 * 3_600
    private static let pendingCompletionLimit = 64

    private struct CompletionDetail: Equatable {
        let promptTokens: Int?
        let cachedPromptTokens: Int?
    }

    /// Network requests running now. Nil until the provider answers once.
    private(set) var requestsInFlight: Int?
    /// When the in-flight count last rose from zero.
    private(set) var inFlightSince: Date?
    /// False after the last local health read failed.
    private(set) var healthReachable = true
    private(set) var lastRequestFinishedAt: Date?
    /// Newest first, at most `recentLimit`.
    private(set) var recentRequests: [EarnServedRequest] = []
    /// One bucket per minute with work, oldest first, covering at most 24 h
    /// for the model the provider serves now.
    private(set) var minuteBuckets: [EarnActivityBucket] = []
    private(set) var modelID: String?
    private var lastRequestsTotal: Int?
    private var lastOutputTokensAllTime: Int64?
    private var pendingCompletions: [String: CompletionDetail] = [:]

    var isServingRequest: Bool { healthReachable && (requestsInFlight ?? 0) > 0 }

    /// Applies one `/v1/health` read. Returns true when at least one request
    /// finished since the previous read.
    @discardableResult
    mutating func observe(
        requestsInFlight inFlight: Int?,
        requestsTotal: Int?,
        outputTokensAllTime: Int64?,
        model: String?,
        now: Date
    ) -> Bool {
        healthReachable = true
        if let model, !model.isEmpty, model != modelID {
            if modelID != nil {
                // The history describes the served model; a switch starts it over.
                minuteBuckets = []
            }
            modelID = model
        }
        if let inFlight {
            let running = max(0, inFlight)
            if running > 0, (requestsInFlight ?? 0) == 0 { inFlightSince = now }
            if running == 0 { inFlightSince = nil }
            requestsInFlight = running
        }
        var finishedRequests = 0
        if let requestsTotal {
            if let last = lastRequestsTotal, requestsTotal > last {
                finishedRequests = requestsTotal - last
            }
            // A lower total is a provider restart: take it as the new base.
            lastRequestsTotal = requestsTotal
        }
        var finishedTokens: Int64 = 0
        if let outputTokensAllTime {
            if let last = lastOutputTokensAllTime, outputTokensAllTime > last {
                finishedTokens = outputTokensAllTime - last
            }
            lastOutputTokensAllTime = outputTokensAllTime
        }
        if finishedRequests > 0 || finishedTokens > 0 {
            addToBucket(requests: finishedRequests, outputTokens: finishedTokens, now: now)
        }
        trimHistory(now: now)
        if finishedRequests > 0 {
            lastRequestFinishedAt = now
            return true
        }
        return false
    }

    @discardableResult
    mutating func observe(health: InstalledProviderMonitor.HealthSnapshot, now: Date) -> Bool {
        observe(
            requestsInFlight: health.requestsInFlight,
            requestsTotal: health.requestsTotal,
            outputTokensAllTime: health.outputTokensAllTime,
            model: health.model,
            now: now
        )
    }

    /// The provider did not answer a local health read.
    mutating func markUnreachable() {
        healthReachable = false
        inFlightSince = nil
    }

    /// Reads finished requests from provider log lines. Lines repeat across
    /// tail updates, so a request is added once.
    mutating func ingest(logLines: [String]) {
        for line in logLines {
            guard line.contains("receipt_issued") || line.contains("kv_cache_request_completed"),
                  let object = Self.jsonObject(line),
                  let event = object["event"] as? String,
                  let requestID = object["request_id"] as? String,
                  !requestID.isEmpty else { continue }
            switch event {
            case "receipt_issued":
                addReceipt(object, requestID: requestID)
            case "kv_cache_request_completed":
                addCompletion(object, requestID: requestID)
            default:
                continue
            }
        }
    }

    /// Output tokens of requests that finished in the last `seconds`.
    func outputTokens(inLast seconds: TimeInterval, now: Date) -> Int64 {
        recentRequests
            .filter { now.timeIntervalSince($0.finishedAt) <= seconds && $0.finishedAt <= now.addingTimeInterval(5) }
            .reduce(0) { $0 + $1.tokensOut }
    }

    enum HistorySpan: Hashable {
        case lastHour
        case lastDay
    }

    /// Requests and output tokens per slot, oldest first: 60 one-minute
    /// slots for the last hour, 24 one-hour slots for the last day.
    func history(_ span: HistorySpan, now: Date) -> [EarnActivityBucket] {
        let slot: TimeInterval = span == .lastHour ? 60 : 3_600
        let count = span == .lastHour ? 60 : 24
        let end = Self.floor(now, to: slot) + slot
        let start = end - slot * Double(count)
        var slots = (0..<count).map { EarnActivityBucket(start: start + slot * Double($0), requests: 0, outputTokens: 0) }
        for bucket in minuteBuckets where bucket.start >= start && bucket.start < end {
            let index = Int(bucket.start.timeIntervalSince(start) / slot)
            guard slots.indices.contains(index) else { continue }
            slots[index].requests += bucket.requests
            slots[index].outputTokens += bucket.outputTokens
        }
        return slots
    }

    // MARK: - private

    private mutating func addToBucket(requests: Int, outputTokens: Int64, now: Date) {
        let start = Self.floor(now, to: 60)
        if let lastIndex = minuteBuckets.indices.last, minuteBuckets[lastIndex].start == start {
            minuteBuckets[lastIndex].requests += requests
            minuteBuckets[lastIndex].outputTokens += outputTokens
        } else {
            minuteBuckets.append(EarnActivityBucket(start: start, requests: requests, outputTokens: outputTokens))
        }
    }

    private mutating func trimHistory(now: Date) {
        let cutoff = now - Self.historySpan
        if let first = minuteBuckets.first, first.start < cutoff {
            minuteBuckets.removeAll { $0.start < cutoff }
        }
    }

    private mutating func addReceipt(_ object: [String: Any], requestID: String) {
        guard !recentRequests.contains(where: { $0.id == requestID }),
              let unixTs = Self.int64(object["unix_ts"]) else { return }
        let finishedAt = Date(timeIntervalSince1970: TimeInterval(unixTs))
        // Older than everything kept: it was already shown and dropped.
        if recentRequests.count >= Self.recentLimit,
           let oldest = recentRequests.last,
           finishedAt <= oldest.finishedAt {
            return
        }
        let detail = pendingCompletions.removeValue(forKey: requestID)
        let request = EarnServedRequest(
            id: requestID,
            finishedAt: finishedAt,
            modelID: (object["model_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            tokensOut: max(0, Self.int64(object["tokens_out"]) ?? 0),
            ttftMs: Self.int64(object["ttft_ms"]).map { max(0, $0) },
            promptTokens: detail?.promptTokens,
            cachedPromptTokens: detail?.cachedPromptTokens
        )
        recentRequests.append(request)
        recentRequests.sort { $0.finishedAt > $1.finishedAt }
        if recentRequests.count > Self.recentLimit {
            recentRequests.removeLast(recentRequests.count - Self.recentLimit)
        }
    }

    private mutating func addCompletion(_ object: [String: Any], requestID: String) {
        let detail = CompletionDetail(
            promptTokens: Self.int64(object["prompt_tokens"]).map { Int(max(0, $0)) },
            cachedPromptTokens: Self.int64(object["cached_prompt_tokens"]).map { Int(max(0, $0)) }
        )
        if let index = recentRequests.firstIndex(where: { $0.id == requestID }) {
            if recentRequests[index].promptTokens == nil {
                recentRequests[index].promptTokens = detail.promptTokens
                recentRequests[index].cachedPromptTokens = detail.cachedPromptTokens
            }
            return
        }
        if pendingCompletions[requestID] == nil, pendingCompletions.count >= Self.pendingCompletionLimit {
            pendingCompletions.removeAll()
        }
        pendingCompletions[requestID] = detail
    }

    private static func jsonObject(_ line: String) -> [String: Any]? {
        guard let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}"), open < close,
              let data = String(line[open...close]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let string as String: return Int64(string)
        default: return nil
        }
    }

    private static func floor(_ date: Date, to slot: TimeInterval) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / slot).rounded(.down) * slot)
    }
}

/// Copy for the live strip, the earnings ticker and the recent requests list.
enum EarnLivePresentation {
    enum Phase: Equatable {
        case checking
        case serving(count: Int)
        case idle
        case paused
        case notServing
        case unavailable
    }

    struct Strip: Equatable {
        let phase: Phase
        let headline: String
        let detail: String?
    }

    static func phase(_ s: AgentSnapshot, activity: EarnLiveActivity) -> Phase {
        if s.state == .paused { return .paused }
        if s.state == .serving, activity.isServingRequest { return .serving(count: activity.requestsInFlight ?? 1) }
        guard s.state == .serving, AgentSnapshotPresenter.statusPill(s).label == "Serving" else { return .notServing }
        if !activity.healthReachable { return .unavailable }
        guard activity.requestsInFlight != nil else { return .checking }
        return .idle
    }

    static func strip(_ s: AgentSnapshot, activity: EarnLiveActivity, now: Date = Date()) -> Strip {
        let phase = phase(s, activity: activity)
        switch phase {
        case .serving(let count):
            var parts: [String] = []
            if let since = activity.inFlightSince {
                parts.append("running \(AgentSnapshotPresenter.formatDuration(max(0, Int(now.timeIntervalSince(since)))))")
            }
            let tokens = activity.outputTokens(inLast: 60, now: now)
            if tokens > 0 {
                parts.append("\(AgentSnapshotPresenter.formatTokens(tokens)) tokens out in the last minute")
            }
            return Strip(
                phase: phase,
                headline: count == 1 ? "Serving a request" : "Serving \(count) requests",
                detail: parts.isEmpty ? nil : parts.joined(separator: " · ")
            )
        case .idle:
            let detail: String
            if let last = activity.lastRequestFinishedAt ?? activity.recentRequests.first?.finishedAt {
                detail = "Last request finished \(AgentSnapshotPresenter.relativeTime(last, now: now))."
            } else {
                detail = "No requests since Malibu opened."
            }
            return Strip(phase: phase, headline: "Idle · waiting for buyers", detail: detail)
        case .paused:
            return Strip(phase: phase, headline: "Paused · not taking buyer requests", detail: "Resume to serve buyers again.")
        case .notServing:
            return Strip(phase: phase, headline: "Not serving buyers right now", detail: "Live activity appears while this Mac serves.")
        case .checking:
            return Strip(phase: phase, headline: "Checking live activity…", detail: nil)
        case .unavailable:
            return Strip(
                phase: phase,
                headline: "Live activity is unavailable",
                detail: "The provider on this Mac is not answering. Earnings below stay recorded."
            )
        }
    }

    /// The Activity panel appears once this Mac serves or has served; before
    /// that the strip alone explains the state.
    static func showsActivityPanel(_ s: AgentSnapshot, activity: EarnLiveActivity) -> Bool {
        switch phase(s, activity: activity) {
        case .serving, .idle, .unavailable: return true
        case .checking, .paused, .notServing:
            return !activity.recentRequests.isEmpty || !activity.minuteBuckets.isEmpty
        }
    }

    /// Today's credited USDC at micro-USDC precision, so one cheap request
    /// visibly moves it. Nil whenever the Earnings card hides USDC.
    static func todayTicker(_ s: AgentSnapshot) -> String? {
        guard AgentSnapshotPresenter.canShowLastKnownUSDC(s), let today = s.earningsUsdcToday else { return nil }
        return "\(microUSDC(today)) \(AgentSnapshotPresenter.todayLabel(s))"
    }

    static func microUSDC(_ amount: Double) -> String {
        String(format: "$%.6f", amount)
    }

    /// The "+amount" flash after a credit raises today's total.
    static func creditFlash(previous: Double?, current: Double?) -> String? {
        guard let previous, let current else { return nil }
        let delta = current - previous
        guard delta >= 0.000_000_5 else { return nil }
        return "+\(microUSDC(delta))"
    }

    static func requestLine(_ request: EarnServedRequest) -> String {
        var parts: [String] = []
        if let prompt = request.promptTokens {
            var input = "\(AgentSnapshotPresenter.formatTokens(Int64(prompt))) in"
            if let cached = request.cachedPromptTokens, cached > 0 {
                input += " (\(AgentSnapshotPresenter.formatTokens(Int64(cached))) cached)"
            }
            parts.append(input)
        }
        parts.append("\(AgentSnapshotPresenter.formatTokens(request.tokensOut)) out")
        if let ttft = request.ttftMs {
            parts.append("first token \(AgentSnapshotPresenter.formatCount(Int(ttft))) ms")
        }
        return parts.joined(separator: " · ")
    }

    static func historyCaption(_ span: EarnLiveActivity.HistorySpan, buckets: [EarnActivityBucket]) -> String {
        let requests = buckets.reduce(0) { $0 + $1.requests }
        let tokens = buckets.reduce(Int64(0)) { $0 + $1.outputTokens }
        let window = span == .lastHour ? "last hour" : "last 24 h"
        let requestWord = requests == 1 ? "request" : "requests"
        return "\(AgentSnapshotPresenter.formatCount(requests)) \(requestWord) · \(AgentSnapshotPresenter.formatTokens(tokens)) tokens out · \(window)"
    }

    static let historyFootnote = "Counted while Malibu is open, for the model served now."
    static let recentEmpty = "Finished requests appear here as this Mac serves them."
    static let recentTitle = "Recent requests"
    static let activityTitle = "Activity"
}

/// A small dot that pulses while a request runs. Still under Reduce Motion.
struct LivePulseDot: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(active ? Color.green : Color.secondary.opacity(0.5))
            .frame(width: 8, height: 8)
            .scaleEffect(active && pulsing && !reduceMotion ? 1.35 : 1)
            .opacity(active && pulsing && !reduceMotion ? 0.55 : 1)
            .animation(
                active && !reduceMotion ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : .default,
                value: pulsing
            )
            .onAppear { pulsing = active }
            .onChange(of: active) { _, isActive in pulsing = isActive }
            .accessibilityHidden(true)
    }
}

/// The live strip at the top of Earn: what the Mac is doing now and today's
/// credited USDC with a flash per credit.
struct EarnLiveStrip: View {
    @ObservedObject var agent: MalibuAgent
    @State private var flash: String?
    @State private var flashTask: Task<Void, Never>?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let strip = EarnLivePresentation.strip(agent.snapshot, activity: agent.liveActivity, now: context.date)
            HStack(alignment: .center, spacing: 12) {
                LivePulseDot(active: isServing(strip.phase))
                VStack(alignment: .leading, spacing: 2) {
                    Text(strip.headline)
                        .font(.callout.weight(.semibold))
                    if let detail = strip.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("malibu.earn.live.status")
                Spacer(minLength: 8)
                if let ticker = EarnLivePresentation.todayTicker(agent.snapshot) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ticker)
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .contentTransition(.numericText())
                            .textSelection(.enabled)
                        if let flash {
                            Text(flash)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.green)
                                .transition(.opacity)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("malibu.earn.live.today")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.gray.opacity(0.18), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("malibu.earn.live")
        .onChange(of: agent.snapshot.earningsUsdcToday) { previous, current in
            guard let text = EarnLivePresentation.creditFlash(previous: previous, current: current) else { return }
            flashTask?.cancel()
            withAnimation { flash = text }
            flashTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation { flash = nil }
            }
        }
        .onDisappear { flashTask?.cancel() }
    }

    private func isServing(_ phase: EarnLivePresentation.Phase) -> Bool {
        if case .serving = phase { return true }
        return false
    }
}

/// Requests over the last hour or day, and the last finished requests.
struct EarnActivityPanel: View {
    @ObservedObject var agent: MalibuAgent
    @State private var span: EarnLiveActivity.HistorySpan = .lastHour

    var body: some View {
        ShellPanel(EarnLivePresentation.activityTitle) {
            Picker("Span", selection: $span) {
                Text("Hour").tag(EarnLiveActivity.HistorySpan.lastHour)
                Text("24 h").tag(EarnLiveActivity.HistorySpan.lastDay)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 180)
            .accessibilityIdentifier("malibu.earn.activity.span")

            TimelineView(.periodic(from: .now, by: 30)) { context in
                let buckets = agent.liveActivity.history(span, now: context.date)
                VStack(alignment: .leading, spacing: 6) {
                    ActivityBars(values: buckets.map(\.requests))
                        .frame(height: 36)
                        .accessibilityHidden(true)
                    Text(EarnLivePresentation.historyCaption(span, buckets: buckets))
                        .font(.caption)
                        .accessibilityIdentifier("malibu.earn.activity.caption")
                    Text(EarnLivePresentation.historyFootnote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()
            Text(EarnLivePresentation.recentTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if agent.liveActivity.recentRequests.isEmpty {
                Text(EarnLivePresentation.recentEmpty)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("malibu.earn.recent.empty")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(agent.liveActivity.recentRequests) { request in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(request.finishedAt.formatted(date: .omitted, time: .standard))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(EarnLivePresentation.requestLine(request))
                                .font(.caption.monospacedDigit())
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .accessibilityIdentifier("malibu.earn.recent")
            }
        }
        .accessibilityIdentifier("malibu.earn.activity")
    }
}

/// Plain bars scaled to the busiest slot; an idle span draws flat ticks.
private struct ActivityBars: View {
    let values: [Int]

    var body: some View {
        GeometryReader { geometry in
            let peak = max(1, values.max() ?? 0)
            let gap: CGFloat = 1
            let width = values.isEmpty ? 0 : max(1, (geometry.size.width - gap * CGFloat(values.count - 1)) / CGFloat(values.count))
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(value > 0 ? Color.green.opacity(0.75) : Color.gray.opacity(0.25))
                        .frame(width: width, height: value > 0 ? max(3, geometry.size.height * CGFloat(value) / CGFloat(peak)) : 1)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}
