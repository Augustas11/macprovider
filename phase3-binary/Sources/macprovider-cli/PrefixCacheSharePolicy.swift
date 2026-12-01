import Foundation

/// Threshold-based prefix cache sharing policy for SPEC-024 provider-local
/// prefix caches (Related: #2560 Track 3).
///
/// Hard security invariant:
/// - `SPEC-041` relay-blind and `SPEC-049` privacy-class requests are NEVER
///   eligible for cross-buyer prefix sharing and are NEVER recorded in the
///   distinct-buyer promotion table.
struct PrefixCacheShareConfig: Equatable, Sendable {
    let shareAfterDistinctBuyers: Int
    let sharedPoolIDs: Set<String>
    let maxTrackedPrefixes: Int

    init(
        shareAfterDistinctBuyers: Int = 5,
        sharedPoolIDs: Set<String> = [],
        maxTrackedPrefixes: Int = 4096
    ) {
        self.shareAfterDistinctBuyers = max(2, shareAfterDistinctBuyers)
        self.sharedPoolIDs = Set(
            sharedPoolIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        self.maxTrackedPrefixes = max(64, maxTrackedPrefixes)
    }
}

/// Thread-safe tracker deciding whether a prompt prefix hash may be promoted
/// from per-buyer isolated KV cache into the shared read-only prefix cache tier.
final class PrefixCacheShareTracker: @unchecked Sendable {
    private let config: PrefixCacheShareConfig
    private let lock = NSLock()
    private var buyersByPrefix: [String: Set<String>] = [:]
    private var insertionOrder: [String] = []

    init(config: PrefixCacheShareConfig = PrefixCacheShareConfig()) {
        self.config = config
    }

    /// Returns `true` iff `prefixHash` may be served from or promoted to the
    /// shared read-only prefix cache tier for this request.
    func canSharePrefix(
        prefixHash: String,
        buyerKeyHash: String,
        isPrivacyClass: Bool,
        isRelayBlind: Bool,
        poolID: String? = nil
    ) -> Bool {
        // Hard security invariant: privacy-class and relay-blind traffic must
        // remain strictly isolated per buyer (no timing/existence side channel).
        if isPrivacyClass || isRelayBlind {
            return false
        }
        let normalizedPrefix = prefixHash.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBuyer = buyerKeyHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPrefix.isEmpty, !normalizedBuyer.isEmpty else {
            return false
        }
        if let poolID = poolID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !poolID.isEmpty,
           config.sharedPoolIDs.contains(poolID) {
            return true
        }

        lock.lock()
        defer { lock.unlock() }

        if var buyers = buyersByPrefix[normalizedPrefix] {
            // Once promoted, stop inserting new buyer hashes so popular
            // prefixes never accumulate unbounded per-prefix memory.
            if buyers.count >= config.shareAfterDistinctBuyers {
                return true
            }
            buyers.insert(normalizedBuyer)
            buyersByPrefix[normalizedPrefix] = buyers
            return buyers.count >= config.shareAfterDistinctBuyers
        }

        if buyersByPrefix.count >= config.maxTrackedPrefixes, let evicted = insertionOrder.first {
            insertionOrder.removeFirst()
            buyersByPrefix.removeValue(forKey: evicted)
        }
        buyersByPrefix[normalizedPrefix] = [normalizedBuyer]
        insertionOrder.append(normalizedPrefix)
        return 1 >= config.shareAfterDistinctBuyers
    }
}
