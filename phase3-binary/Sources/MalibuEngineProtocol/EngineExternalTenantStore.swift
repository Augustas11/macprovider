import CryptoKit
import Darwin
import Foundation

public enum EngineExternalTenantError: Error, CustomStringConvertible, Equatable {
    case unsafeFile(String)
    case malformed(String)

    public var description: String {
        switch self {
        case .unsafeFile(let reason): return "Unsafe external-tenants file: \(reason)"
        case .malformed(let reason): return "Malformed external-tenants file: \(reason)"
        }
    }
}

public enum EngineExternalRejectReason: String, Sendable, Equatable {
    case unauthorized
    case tenantDisabled = "tenant_disabled"
    case slotLimitReached = "tenant_slot_limit_reached"
    case rateLimitRPM = "tenant_rpm_limit_exceeded"
    case rateLimitTPM = "tenant_tpm_limit_exceeded"
    case capacityBusy = "engine_capacity_busy"
}

private struct ExternalTenantsFile: Codable {
    let tenants: [EngineTenantSpec]
}

/// Manages scoped Tier-1 external marketplace tenants (`Antseed`, `Surplus`, `Routstr`, etc.)
/// loaded from a `0600` owner-only JSON file.
public final class EngineExternalTenantStore: @unchecked Sendable {
    private let lock = NSLock()
    private var specsByID: [String: EngineTenantSpec] = [:]
    private var usageByID: [String: EngineTenantUsageSnapshot] = [:]
    private var requestTimestampsByID: [String: [Date]] = [:]
    private var tokenEventsByID: [String: [(at: Date, tokens: Int)]] = [:]

    public init(specs: [EngineTenantSpec] = []) {
        replaceSpecs(specs)
    }

    public static func defaultFileURL(
        configDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/macprovider", isDirectory: true)
    ) -> URL {
        configDirectory.appendingPathComponent("external-tenants.json", isDirectory: false)
    }

    public static func sha256Hex(token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Strict KV conversation key prefix for Tier-1 tenants so prompts/KV never collide across tenants or Malibu.
    /// Uses `conv:` prefix so `ChatCompletionRequest.validConversationKey` accepts it, while `ext-<16hex>-`
    /// prevents collisions across tenants (`a:b` vs `a_b`) and never matches `conv:kvs-synth:`.
    public static func namespacedConversationKey(_ rawKey: String?, tenantID: String) -> String? {
        guard let trimmed = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let trimmedTenant = tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
        let tenantHash = sha256Hex(token: trimmedTenant).prefix(16)
        return "conv:ext-\(tenantHash):\(trimmed)"
    }

    public static func loadIfPresent(at url: URL) throws -> EngineExternalTenantStore {
        let fd = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        if fd < 0 {
            if errno == ENOENT {
                return EngineExternalTenantStore()
            }
            if errno == ELOOP {
                throw EngineExternalTenantError.unsafeFile("symlink at \(url.path)")
            }
            throw EngineExternalTenantError.unsafeFile("open failed at \(url.path) (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw EngineExternalTenantError.unsafeFile("fstat failed at \(url.path)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw EngineExternalTenantError.unsafeFile("not a regular file at \(url.path)")
        }
        guard st.st_uid == geteuid() else {
            throw EngineExternalTenantError.unsafeFile("wrong owner at \(url.path)")
        }
        guard (st.st_mode & (S_IRWXG | S_IRWXO)) == 0 else {
            throw EngineExternalTenantError.unsafeFile("permissions too broad on \(url.path); expected 0600")
        }
        guard st.st_size >= 0, st.st_size <= 1024 * 1024 else {
            throw EngineExternalTenantError.unsafeFile("unexpected file size at \(url.path)")
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < Int(st.st_size) {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        if data.isEmpty {
            return EngineExternalTenantStore()
        }
        let specs: [EngineTenantSpec]
        if let wrapped = try? JSONDecoder().decode(ExternalTenantsFile.self, from: data) {
            specs = wrapped.tenants
        } else if let array = try? JSONDecoder().decode([EngineTenantSpec].self, from: data) {
            specs = array
        } else {
            throw EngineExternalTenantError.malformed("expected {\"tenants\": [...]} or [...] at \(url.path)")
        }
        return EngineExternalTenantStore(specs: specs)
    }

    public func replaceSpecs(_ specs: [EngineTenantSpec]) {
        lock.lock()
        defer { lock.unlock() }
        var nextSpecs: [String: EngineTenantSpec] = [:]
        for spec in specs {
            let trimmedID = spec.tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, spec.tokenSHA256.count == 64 else { continue }
            let normalized = EngineTenantSpec(
                tenantID: trimmedID,
                tokenSHA256: spec.tokenSHA256,
                maxSlots: spec.maxSlots,
                rpmCap: spec.rpmCap,
                tpmCap: spec.tpmCap,
                enabled: spec.enabled
            )
            nextSpecs[trimmedID] = normalized
            if usageByID[trimmedID] == nil {
                usageByID[trimmedID] = EngineTenantUsageSnapshot(tenantID: trimmedID)
            }
        }
        specsByID = nextSpecs
    }

    public func authenticate(bearerToken: String?) -> EngineTenantSpec? {
        guard let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        let presentedHash = Self.sha256Hex(token: token)
        lock.lock()
        defer { lock.unlock() }
        for spec in specsByID.values {
            if spec.enabled, EnginePeerAuthenticator.constantTimeEqual(presentedHash, spec.tokenSHA256) {
                return spec
            }
        }
        return nil
    }

    /// Checks per-tenant rate/slot caps and reserves one slot on success.
    public func tryReserveSlot(for spec: EngineTenantSpec, now: Date = Date()) -> EngineExternalRejectReason? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = specsByID[spec.tenantID], current.enabled else {
            return .tenantDisabled
        }
        var usage = usageByID[spec.tenantID] ?? EngineTenantUsageSnapshot(tenantID: spec.tenantID)
        let cutoff = now.addingTimeInterval(-60)

        if let rpmCap = current.rpmCap {
            let recent = (requestTimestampsByID[spec.tenantID] ?? []).filter { $0 > cutoff }
            requestTimestampsByID[spec.tenantID] = recent
            if recent.count >= rpmCap {
                usage.requestsRejectedRateLimit += 1
                usageByID[spec.tenantID] = usage
                return .rateLimitRPM
            }
        } else if var timestamps = requestTimestampsByID[spec.tenantID] {
            timestamps.removeAll { $0 <= cutoff }
            requestTimestampsByID[spec.tenantID] = timestamps
        }
        if let tpmCap = current.tpmCap {
            let recentTokens = (tokenEventsByID[spec.tenantID] ?? []).filter { $0.at > cutoff }
            tokenEventsByID[spec.tenantID] = recentTokens
            let sum = recentTokens.reduce(0) { $0 + $1.tokens }
            if sum >= tpmCap {
                usage.requestsRejectedRateLimit += 1
                usageByID[spec.tenantID] = usage
                return .rateLimitTPM
            }
        }
        if usage.activeSlots >= current.maxSlots {
            usage.requestsRejectedBusy += 1
            usageByID[spec.tenantID] = usage
            return .slotLimitReached
        }

        usage.activeSlots += 1
        usage.requestsTotal += 1
        usageByID[spec.tenantID] = usage
        var stamps = requestTimestampsByID[spec.tenantID] ?? []
        stamps.append(now)
        requestTimestampsByID[spec.tenantID] = stamps
        return nil
    }

    public func releaseSlot(
        tenantID: String,
        completed: Bool,
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        now: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        var usage = usageByID[tenantID] ?? EngineTenantUsageSnapshot(tenantID: tenantID)
        usage.activeSlots = max(0, usage.activeSlots - 1)
        let safePromptTokens = max(0, promptTokens)
        let safeCompletionTokens = max(0, completionTokens)
        let total = safePromptTokens + safeCompletionTokens
        if total > 0 {
            // F-9: Charge processed tokens against TPM cap on every release, including cancelled/failed streams.
            usage.promptTokensTotal += Int64(safePromptTokens)
            usage.completionTokensTotal += Int64(safeCompletionTokens)
            let cutoff = now.addingTimeInterval(-60)
            var events = (tokenEventsByID[tenantID] ?? []).filter { $0.at > cutoff }
            events.append((at: now, tokens: total))
            tokenEventsByID[tenantID] = events
        }
        if completed {
            usage.requestsCompleted += 1
        } else {
            usage.requestsFailed += 1
        }
        usageByID[tenantID] = usage
    }

    public func noteRejectedBusy(tenantID: String) {
        lock.lock()
        defer { lock.unlock() }
        var usage = usageByID[tenantID] ?? EngineTenantUsageSnapshot(tenantID: tenantID)
        usage.requestsRejectedBusy += 1
        usageByID[tenantID] = usage
    }

    /// Rolls back a provisional `tryReserveSlot` when global GPU capacity forces a busy
    /// rejection, so busy refusals increment only `requestsRejectedBusy` without burning
    /// an RPM slot or inflating `requestsTotal` / `requestsFailed`.
    public func rollbackReservationAndNoteBusy(tenantID: String, reservedAt: Date) {
        lock.lock()
        defer { lock.unlock() }
        var usage = usageByID[tenantID] ?? EngineTenantUsageSnapshot(tenantID: tenantID)
        usage.activeSlots = max(0, usage.activeSlots - 1)
        usage.requestsTotal = max(0, usage.requestsTotal - 1)
        usage.requestsRejectedBusy += 1
        usageByID[tenantID] = usage
        if var stamps = requestTimestampsByID[tenantID],
           let idx = stamps.lastIndex(of: reservedAt) {
            stamps.remove(at: idx)
            requestTimestampsByID[tenantID] = stamps
        }
    }

    public var totalActiveSlots: Int {
        lock.lock()
        defer { lock.unlock() }
        return usageByID.values.reduce(0) { $0 + $1.activeSlots }
    }

    public func usageSnapshot(for tenantID: String) -> EngineTenantUsageSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return usageByID[tenantID]
    }

    public func allUsageSnapshots() -> [EngineTenantUsageSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return usageByID.values.sorted { $0.tenantID < $1.tenantID }
    }
}
