import Foundation

/// Tokens per second now, from the provider's progress counter in
/// `/v1/status`. The counter covers every request on this Mac, chats included.
struct LiveDecodeSpeed: Equatable {
    private struct Sample: Equatable {
        let serviceInstanceID: String?
        let tokens: Int64
        let at: Date
    }

    private var last: Sample?
    /// nil until two reads of one provider run, and while nothing is generated.
    private(set) var tokensPerSecond: Double?

    /// A missed read, an older CLI or a restarted provider starts over.
    mutating func observe(tokens: Int64?, serviceInstanceID: String?, at now: Date) {
        guard let tokens else {
            last = nil
            tokensPerSecond = nil
            return
        }
        defer { last = Sample(serviceInstanceID: serviceInstanceID, tokens: tokens, at: now) }
        guard let last, last.serviceInstanceID == serviceInstanceID,
              tokens > last.tokens, now > last.at else {
            tokensPerSecond = nil
            return
        }
        tokensPerSecond = Double(tokens - last.tokens) / now.timeIntervalSince(last.at)
    }

    /// The live speed while tokens are generated, else the session average.
    func line(average: Double?) -> String? {
        if let tokensPerSecond {
            return String(localized: "\(LocalServingStatsFormatter.tokPerSec(tokensPerSecond)) now", comment: "Menu bar live decode speed")
        }
        return average.map {
            String(localized: "\(LocalServingStatsFormatter.tokPerSec($0)) average", comment: "Menu bar average decode speed")
        }
    }
}
