import Foundation
import MacProviderCore

/// SPEC-037 FR-KVP11/R014 — persistence requires either a matching, valid
/// authenticated fleet grant on relay/Tier-2 traffic or a reserved synthetic
/// key on the direct-HTTP operator path. Key shape alone cannot grant fleet
/// eligibility. Privacy and unknown provenance never persist, even when a
/// caller supplies a synthetic-shaped key or a grant.
enum KVDiskCacheGate {
    static let syntheticPrefix = "conv:kvs-synth:"

    static func persists(
        conversationKey: String?, provenance: KVIngestProvenance,
        fleetGrant: FleetConversationCacheGrant? = nil
    ) -> Bool {
        guard provenance.mayUseReusableKVCache else { return false }
        if provenance == .relay || provenance == .tier2,
           let grant = fleetGrant,
           grant.isValid,
           grant.conversationKey == conversationKey {
            return true
        }
        guard provenance == .directHTTP else { return false }
        guard let key = conversationKey?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return key.hasPrefix(syntheticPrefix) && key.utf8.count > syntheticPrefix.utf8.count
    }
}

/// SPEC-037 — provider-runtime coordinator around the stage-1/2
/// `KVDiskCacheStore`. Owns the resolved `KVDiskCacheConfig`, the store's
/// lifecycle (activation with dormant-retry semantics, shutdown drain), the
/// enable-time notice + free-space headroom check, and the operator-facing
/// purge/status control plane. The heavier RAM<->disk data path
/// (snapshot-at-commit capture and lazy promotion into the live model) is wired
/// into `ModelRuntime`/`ConversationCache` in stage 5 alongside its AC-1/AC-8
/// fixtures; this coordinator exposes the control-plane primitives those need.
final class KVDiskTier: @unchecked Sendable {
    let store: KVDiskCacheStore
    let config: KVDiskCacheConfig
    let namespaceID: String
    let eligibilityTTLSeconds: Int

    /// Graceful-shutdown drain of queued cold writes (HIGH-5), wired at cold-tier
    /// attach time. Bounded by `config.shutdownDrainSeconds` (M-A). Lock-guarded.
    private let drainLock = NSLock()
    private var drainHook: (@Sendable (Int) async -> Void)?
    func setDrainHook(_ hook: (@Sendable (Int) async -> Void)?) {
        drainLock.lock(); drainHook = hook; drainLock.unlock()
    }

    init(
        config: KVDiskCacheConfig,
        namespaceID: String,
        eligibilityTTLSeconds: Int = 12 * 60 * 60,
        keychain: any KVKeychain = KVSecItemKeychain(),
        keychainServiceRoot: String = KVKeychainNaming.root,
        sink: any KVEventSink = KVStderrEventSink()
    ) {
        self.config = config
        self.namespaceID = namespaceID
        self.eligibilityTTLSeconds = eligibilityTTLSeconds
        var storeConfig = KVDiskCacheStoreConfig(
            root: URL(fileURLWithPath: config.directory, isDirectory: true),
            namespaceID: namespaceID,
            maxBytes: config.maxBytes,
            maxEntries: config.maxEntries,
            maxEntryBytes: config.maxEntryBytes,
            retentionSeconds: config.retentionMinutes * 60,
            stagingMaxBytes: config.stagingMaxBytes,
            writeStagingMaxBytes: config.writeStagingMaxBytes,
            minFreeBytes: config.minFreeBytes,
            promotionMaxSeconds: config.promotionMaxSeconds,
            eligibilityTTLSeconds: eligibilityTTLSeconds)
        storeConfig.adaptiveStaging = config.adaptiveStaging
        storeConfig.adaptiveWriteStaging = config.adaptiveWriteStaging
        storeConfig.keychainServiceRoot = keychainServiceRoot
        // M-12: run a background retention sweep every 5 minutes while active.
        storeConfig.retentionSweepSeconds = 300
        self.store = KVDiskCacheStore(config: storeConfig, keychain: keychain, sink: sink, memoryBudget: .system)
    }

    /// Build a coordinator from resolved app config. Returns nil when the tier
    /// is not enabled AND there is no provider identity to namespace a store
    /// with — i.e. nothing to activate. Purge/status callers that need a store
    /// even while disabled pass an explicit namespaceID via `init`.
    static func make(config: KVDiskCacheConfig, providerID: String?, eligibilityTTLSeconds: Int = 12 * 60 * 60) -> KVDiskTier? {
        guard let providerID, !providerID.isEmpty else { return nil }
        return KVDiskTier(config: config, namespaceID: providerID, eligibilityTTLSeconds: eligibilityTTLSeconds)
    }

    // MARK: - Lifecycle (FR-KVP7)

    /// Serve-start activation outcome (M-13 / FR-KVP7, Item 6 / FR-KVP6).
    enum ServeActivation: Sendable, Equatable {
        case activated        // lock acquired, recovery ran
        case dormantLock      // lock held by another writer — retry with backoff
        case dormantKeychain  // Keychain unavailable pre-unlock — retry with backoff (Item 6)
        case quarantined      // structural failure — do NOT retry
        case disabled         // tier not enabled
    }

    /// Activate the store on serve start when the tier is enabled. Fail-closed: a
    /// config error, missing purge primitive, lock unavailability, OR Keychain
    /// unavailability leaves the tier dormant (never fails the serve loop). Both
    /// `.dormantLock` and `.dormantKeychain` are transient — the caller starts a
    /// bounded-backoff retry that runs FULL recovery once the condition clears
    /// (FR-KVP7 lock; FR-KVP6 pre-unlock Keychain).
    func activateForServeDetailed() async -> ServeActivation {
        guard config.effectiveEnabled else {
            for error in config.errors { log("event=kv_disk_cache action=config_error detail=\"\(error)\"") }
            return .disabled
        }
        logEnableNotice()
        do {
            if try await store.activate() {
                log("event=kv_disk_cache action=activated")
                return .activated
            }
            switch await store.activationDormancy {
            case .keychain:
                log("event=kv_disk_cache action=dormant reason=keychain_unavailable retry=backoff")
                return .dormantKeychain
            case .lock, .none:
                log("event=kv_disk_cache action=dormant reason=lock_unavailable retry=backoff")
                return .dormantLock
            }
        } catch {
            log("event=kv_disk_cache action=dormant reason=quarantined")
            return .quarantined
        }
    }

    /// Back-compat bool wrapper.
    @discardableResult
    func activateForServe() async -> Bool {
        if case .activated = await activateForServeDetailed() { return true }
        return false
    }

    /// Bounded-backoff retry after `.dormantLock` (M-13 / FR-KVP7): the namespace
    /// lock is held by another writer; take it over when it releases. `store.activate`
    /// runs the FULL activation recovery once the lock is acquired. Stops on
    /// quarantine. `onActivated` is invoked exactly once, on success.
    func retryActivationUntilAcquired(_ onActivated: @Sendable @escaping () async -> Void) async {
        var backoffSeconds = 1.0
        let maxBackoffSeconds = 30.0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
            do {
                if try await store.activate() {
                    log("event=kv_disk_cache action=activated reason=lock_acquired_after_retry")
                    await onActivated()
                    return
                }
            } catch {
                log("event=kv_disk_cache action=dormant reason=quarantined_on_retry")
                return
            }
            backoffSeconds = min(maxBackoffSeconds, backoffSeconds * 2)
        }
    }

    /// Ensure the store is active for a control-plane op (purge/status), even
    /// while `enabled=false`. Acquires the free lock standalone (FR-KVP7).
    @discardableResult
    func activateForControlPlane() async -> Bool {
        (try? await store.activate()) ?? false
    }

    /// Graceful shutdown drain (FR-KVP3 / HIGH-5): flush queued cold writes (bounded
    /// by `shutdownDrainSeconds`) BEFORE releasing the namespace lock.
    func shutdown() async {
        drainLock.lock(); let hook = drainHook; drainLock.unlock()
        // M-A: bound the drain by the RESOLVED config duration, not the hardcoded 5s.
        if let hook { await hook(config.shutdownDrainSeconds) }
        await store.deactivate()
    }

    // MARK: - Control plane (FR-KVP8/KVP12) — functional while enabled=false

    func purge(rawKey: String) async -> KVPurgeResult {
        guard await activateForControlPlane() else { return .failed(.ioError) }
        return (try? await store.purge(rawKey: rawKey)) ?? .failed(.ioError)
    }

    func purgeAll() async -> KVPurgeResult {
        guard await activateForControlPlane() else { return .failed(.ioError) }
        return (try? await store.purgeAll()) ?? .failed(.ioError)
    }

    func purgeAllAndForget() async -> KVPurgeResult {
        guard await activateForControlPlane() else { return .failed(.ioError) }
        return (try? await store.purgeAllAndForget()) ?? .failed(.ioError)
    }

    func status() async -> KVInspection? {
        guard await activateForControlPlane() else { return nil }
        return await store.inspect()
    }

    // MARK: - Enable-time notice + headroom (FR-KVP11 / FR-KVP7)

    func logEnableNotice() {
        let freeBytes = KVDiskTier.freeSpaceBytes(atPath: config.directory)
        let headroom: String
        if let freeBytes {
            headroom = freeBytes >= config.minFreeBytes
                ? "ok(free=\(freeBytes) floor=\(config.minFreeBytes))"
                : "LOW(free=\(freeBytes) floor=\(config.minFreeBytes))"
        } else {
            headroom = "unknown"
        }
        log("event=kv_disk_cache action=enabled"
            + " directory=\(config.directory)"
            + " max_bytes=\(config.maxBytes) max_entries=\(config.maxEntries) max_entry_bytes=\(config.maxEntryBytes)"
            + " staging_max_bytes=\(config.stagingMaxBytes) write_staging_max_bytes=\(config.writeStagingMaxBytes)"
            + " adaptive_staging=\(config.adaptiveStaging) adaptive_write_staging=\(config.adaptiveWriteStaging)"
            + " reuse_eligibility_ttl_seconds=\(eligibilityTTLSeconds)"
            + " retention_minutes=\(config.retentionMinutes)(cleanup_only)"
            + " synthetic_gate=conv:kvs-synth:+direct_http"
            + " purge_command=\"malibu-cli kv-cache purge\""
            + " status_command=\"malibu-cli kv-cache status\""
            + " forget_command=\"malibu-cli kv-cache purge --all --forget\""
            + " free_space=\(headroom)")
        if let freeBytes, freeBytes < config.minFreeBytes {
            log("event=kv_disk_cache action=warn reason=insufficient_free_space free=\(freeBytes) floor=\(config.minFreeBytes)")
        }
    }

    static func freeSpaceBytes(atPath path: String) -> Int? {
        var stat = statvfs()
        // Walk up to the nearest existing ancestor (the dir may not exist yet).
        var probe = path
        let fm = FileManager.default
        while !probe.isEmpty, probe != "/", !fm.fileExists(atPath: probe) {
            probe = (probe as NSString).deletingLastPathComponent
        }
        guard statvfs(probe.isEmpty ? "/" : probe, &stat) == 0 else { return nil }
        let free = UInt64(stat.f_bavail) * UInt64(stat.f_frsize)
        return free > UInt64(Int.max) ? Int.max : Int(free)
    }

    private nonisolated func log(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
