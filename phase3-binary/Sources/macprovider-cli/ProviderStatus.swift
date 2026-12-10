import Darwin
import CryptoKit
import Dispatch
import Foundation
import IOKit
import MacProviderCore

enum ProviderHealthState: String, Sendable {
    case ready
    case busy
    case degraded
    case draining
    case unavailable
}

/// Why `ProviderStatus.admitRequest` admitted or refused a request.
enum ProviderRequestAdmission: Sendable, Equatable {
    case admitted(Date)
    case pausedOrDraining
    /// SPEC-038 FR-CB10 item 3 (v0.3.22): retryable; no inference ran.
    case selfCheckAdmissionHold
}

/// SPEC-038 FR-CB10 item 3 (v0.3.22): the self-check admission hold, as
/// `/v1/status` `continuous_batching.self_check_admission_hold` reports it.
struct ContinuousBatchingAdmissionHoldStatus: Sendable, Equatable {
    var active = false
    var startedAt: Date?
    /// The hold's outer bound (drain plus check), for the retry hint.
    var expectedEndAt: Date?
    var holdsTotal = 0
    var lastOutcome: String?
    var lastEndedAt: Date?
    var lastSkipReason: String?
    var lastSkippedAt: Date?

    var jsonObject: [String: Any] {
        let formatter = ISO8601DateFormatter()
        func date(_ value: Date?) -> Any { value.map { formatter.string(from: $0) as Any } ?? NSNull() }
        return [
            "active": active,
            "started_at": date(startedAt),
            "expected_end_at": date(expectedEndAt),
            "holds_total": holdsTotal,
            "last_outcome": lastOutcome.map { $0 as Any } ?? NSNull(),
            "last_ended_at": date(lastEndedAt),
            "last_skip_reason": lastSkipReason.map { $0 as Any } ?? NSNull(),
            "last_skipped_at": date(lastSkippedAt),
        ]
    }
}

enum ProviderMemoryPressure: String, Sendable {
    case normal
    case warning
    case critical
}

protocol MemoryPressureProviding: Sendable {
    func currentMemoryPressure() -> ProviderMemoryPressure
}

struct ProviderWorkloadTelemetry: Sendable, Equatable {
    let cpuUtilizationPercent: Double?
    let gpuUtilizationPercent: Double?
    let gpuUtilizationScope: String
    let powerSource: PowerSourceState
}

protocol ProviderWorkloadTelemetryProviding: Sendable {
    func currentWorkloadTelemetry() -> ProviderWorkloadTelemetry
}

final class SystemProviderWorkloadTelemetryMonitor: ProviderWorkloadTelemetryProviding, @unchecked Sendable {
    static let shared = SystemProviderWorkloadTelemetryMonitor()

    private let lock = NSLock()
    private let powerSource: PowerSourceReporting
    private let gpuSampler: DispatchSourceTimer
    private var priorCPUSeconds: Double?
    private var priorWallTime: TimeInterval?
    private var cachedGPU: (sampledAt: TimeInterval, value: Double?)?

    init(powerSource: PowerSourceReporting = SystemPowerSourceReporter()) {
        self.powerSource = powerSource
        self.gpuSampler = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "live.malibu.provider.gpu-telemetry", qos: .utility)
        )
        self.priorCPUSeconds = Self.processCPUSeconds()
        self.priorWallTime = ProcessInfo.processInfo.systemUptime
        gpuSampler.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(200))
        gpuSampler.setEventHandler { [weak self] in
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let value = Self.readGPUUtilizationPercent()
            self?.lock.withLock { self?.cachedGPU = (sampledAt, value) }
        }
        gpuSampler.resume()
    }

    deinit {
        gpuSampler.cancel()
    }

    func currentWorkloadTelemetry() -> ProviderWorkloadTelemetry {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            let cpu = Self.processCPUSeconds().flatMap { total -> Double? in
                defer {
                    priorCPUSeconds = total
                    priorWallTime = now
                }
                guard let previousCPU = priorCPUSeconds,
                      let previousWall = priorWallTime,
                      now > previousWall,
                      total >= previousCPU else {
                    return nil
                }
                let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
                return Self.clampPercent(((total - previousCPU) / (now - previousWall)) * 100.0 / cores)
            }
            let gpu = cachedGPU.flatMap { now - $0.sampledAt <= 3.0 ? $0.value : nil }
            return ProviderWorkloadTelemetry(
                cpuUtilizationPercent: cpu,
                gpuUtilizationPercent: gpu,
                // Apple exposes AGX utilization for the host device, not a
                // process counter. The canary treats this conservatively and
                // permits exactly one provider per host.
                gpuUtilizationScope: "host",
                powerSource: powerSource.currentPowerSourceState()
            )
        }
    }

    private static func processCPUSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + system
    }

    private static func readGPUUtilizationPercent() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(
            service,
            "PerformanceStatistics" as CFString,
            kCFAllocatorDefault,
            0
        ), let statistics = raw.takeRetainedValue() as? [String: Any],
              let value = statistics["Device Utilization %"] as? NSNumber else {
            return nil
        }
        return clampPercent(value.doubleValue)
    }

    private static func clampPercent(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(100.0, max(0.0, value))
    }
}

final class SystemMemoryPressureMonitor: MemoryPressureProviding, @unchecked Sendable {
    static let shared = SystemMemoryPressureMonitor()

    private let lock = NSLock()
    private var current: ProviderMemoryPressure = .normal
    private let source: DispatchSourceMemoryPressure

    private init() {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue(label: "live.malibu.provider.memory-pressure")
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            let next: ProviderMemoryPressure
            if event.contains(.critical) {
                next = .critical
            } else if event.contains(.warning) {
                next = .warning
            } else {
                next = .normal
            }
            self.lock.withLock { self.current = next }
        }
        source.resume()
    }

    func currentMemoryPressure() -> ProviderMemoryPressure {
        lock.withLock { current }
    }
}

/// The serve-time startup probe that produced `throughputTPSEstimate` (#1689).
struct StartupThroughputProbe: Sendable, Equatable {
    let maxTokens: Int
    let modelID: String?
}

/// Why the draft model serve would use cannot be determined; capacity writers
/// refuse to write rather than write a value without the draft term.
enum ServedDraftModelError: Error, CustomStringConvertible {
    case unreadableConfig(path: String, reason: String)
    case blankDraftModel(path: String)

    var description: String {
        switch self {
        case .unreadableConfig(let path, let reason):
            return "cannot read the draft_model serve would use from \(path) (serve cannot load it either): \(reason)"
        case .blankDraftModel(let path):
            return "draft_model in \(path) is blank; serve refuses it (--draft-model must be non-empty). Remove the key or name a draft model"
        }
    }
}

struct ProviderCapacity: Sendable {
    /// Absolute served-depth bound (SPEC-023-R009). Tier defaults and the
    /// autotune recommendation stay at or below 8; only a measured
    /// per-class depth (concurrency calibration) or an explicit operator
    /// override goes above it, and the coordinator clamps advertised slots
    /// to its own ceiling independently.
    static let maxConcurrencyOverrideLimit = 32

    /// The qualified 8 GiB memory tier supports at most three serving rows.
    /// Zero is unknown; larger tiers retain the ordinary serving bounds.
    static func memoryTierRowCap(physicalMemoryBytes: UInt64) -> Int? {
        physicalMemoryBytes > 0 && physicalMemoryBytes <= 8 * 1_073_741_824 ? 3 : nil
    }

    static func boundedServingRows(
        _ requested: Int,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        min(max(1, requested), maxConcurrencyOverrideLimit,
            memoryTierRowCap(physicalMemoryBytes: physicalMemoryBytes) ?? maxConcurrencyOverrideLimit)
    }

    let ramGB: Int
    let ramTier: String
    let maxContextTokens: Int
    let maxConcurrency: Int
    let throughputTPSEstimate: Double
    let maxContextSource: MaxContextSource
    let throughputProbe: StartupThroughputProbe?

    /// Without an override the source is always `ram_tier_default`. With one,
    /// production callers pass the source recorded where the override was
    /// resolved; the `operator_config` fallback only serves test fixtures.
    init(
        maxContextOverride: Int?,
        maxConcurrencyOverride: Int?,
        throughputTPSEstimate: Double = 0.0,
        maxContextSource: MaxContextSource? = nil,
        throughputProbe: StartupThroughputProbe? = nil
    ) {
        let physicalMemoryGB = Self.systemMemoryGB()
        self.ramGB = physicalMemoryGB

        let defaults = Self.defaults(forPhysicalMemoryGB: physicalMemoryGB)

        self.ramTier = defaults.tier
        self.maxContextTokens = maxContextOverride ?? defaults.context
        self.maxConcurrency = maxConcurrencyOverride ?? defaults.concurrency
        self.throughputTPSEstimate = throughputTPSEstimate
        self.maxContextSource = maxContextOverride == nil
            ? .ramTierDefault
            : (maxContextSource ?? .operatorConfig)
        self.throughputProbe = throughputProbe
    }

    func withThroughputEstimate(_ value: Double, probe: StartupThroughputProbe? = nil) -> ProviderCapacity {
        ProviderCapacity(
            maxContextOverride: maxContextTokens,
            maxConcurrencyOverride: maxConcurrency,
            throughputTPSEstimate: value,
            maxContextSource: maxContextSource,
            throughputProbe: probe
        )
    }

    func modelParamsB(modelID: String?) -> Double {
        guard let modelID else { return 0.0 }
        let pattern = #"(?i)(\d+(?:\.\d+)?)\s*b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: modelID, range: NSRange(modelID.startIndex..., in: modelID)),
              let range = Range(match.range(at: 1), in: modelID)
        else {
            return 0.0
        }
        return Double(modelID[range]) ?? 0.0
    }

    private static func systemMemoryGB() -> Int {
        var memsize: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.memsize", &memsize, &size, nil, 0) == 0, memsize > 0 {
            return max(1, Int((memsize + 1_073_741_823) / 1_073_741_824))
        }
        return max(1, Int((ProcessInfo.processInfo.physicalMemory + 1_073_741_823) / 1_073_741_824))
    }

    static func defaults(forPhysicalMemoryGB physicalMemoryGB: Int) -> (tier: String, context: Int, concurrency: Int) {
        switch physicalMemoryGB {
        case ...12:
            return ("8GB", 20_000, 1)
        case ...24:
            return ("16GB", 50_000, 2)
        case ...48:
            return ("32GB", 120_000, 4)
        default:
            return ("64GB+", 200_000, 8)
        }
    }

    /// The slot count `serve` runs: `max_concurrency_override` (config,
    /// environment, or `--max-batch`), else 1. `provider context set` and
    /// `explain` resolve the same count so their memory check matches serve.
    static func servedSlotCount(maxConcurrencyOverride: Int?) -> Int {
        maxConcurrencyOverride ?? 1
    }

    static func defaultContextTokens(forPhysicalMemoryGB physicalMemoryGB: Int) -> Int {
        defaults(forPhysicalMemoryGB: physicalMemoryGB).context
    }

    static func draftContextCap(forPhysicalMemoryGB physicalMemoryGB: Int) -> Int {
        switch physicalMemoryGB {
        case ...12:
            return 8_192
        case ...24:
            return 20_000
        case ...48:
            return 50_000
        default:
            return 120_000
        }
    }

    /// SPEC-028's context ceiling when `draftModel` is configured, else nil.
    /// The one owner of the draft term: every writer of `max_context_override`
    /// (recommend/apply, adoption validation, `provider context set`, the
    /// warm-switch recompute) applies it, because serve's spec-decode
    /// preflight exits `draft_model_capacity_shortfall` on a larger override.
    static func draftModelContextLimit(physicalMemoryGB: Int, draftModel: String?) -> Int? {
        guard draftModel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
        return draftContextCap(forPhysicalMemoryGB: physicalMemoryGB)
    }

    /// The draft model in an already-resolved config, trimmed; nil when unset
    /// or blank. Serve rejects a blank `draft_model` before it would matter
    /// (`--draft-model must be non-empty`), so blank never means "capped".
    static func servedDraftModel(configured raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The draft model serve will use from the config file at `configPath`
    /// (default path when nil), read without the process environment: the
    /// launchd service does not inherit the invoking shell, so a shell
    /// `MACPROVIDER_DRAFT_MODEL` (empty or not) or an invalid shell variable
    /// must neither hide nor add a draft model. Every capacity writer
    /// (recommend, adoption, calibration, the config applier under its lock)
    /// resolves the draft term here. Throws, so the caller fails closed, when
    /// serve could not load the file or would refuse its blank `draft_model`.
    static func servedDraftModel(configPath: String?) throws -> String? {
        let path = ConfigLoader.expandTilde(configPath ?? AppConfig.defaultConfigPath)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let text: String
        do {
            text = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw ServedDraftModelError.unreadableConfig(path: path, reason: String(describing: error))
        }
        return try servedDraftModel(configText: text, configPath: path)
    }

    /// `servedDraftModel(configPath:)` over config text already read, e.g.
    /// under the provider-config lock right before a write.
    static func servedDraftModel(configText: String, configPath: String) throws -> String? {
        guard !configText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let config: AppConfig
        do {
            config = try ConfigLoader.load(
                cli: CLIOverrides(configPath: configPath),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in configText }
            )
        } catch {
            throw ServedDraftModelError.unreadableConfig(path: configPath, reason: String(describing: error))
        }
        if let raw = config.draftModel, servedDraftModel(configured: raw) == nil {
            throw ServedDraftModelError.blankDraftModel(path: configPath)
        }
        return servedDraftModel(configured: config.draftModel)
    }

    static func defaultContextTokensForCurrentHost() -> Int {
        defaultContextTokens(forPhysicalMemoryGB: systemMemoryGB())
    }

    static func draftContextCapForCurrentHost() -> Int {
        draftContextCap(forPhysicalMemoryGB: systemMemoryGB())
    }

    /// The context serve runs with when nothing sets `max_context_override`:
    /// the RAM-tier default, clamped to the draft cap when a draft model is
    /// configured. Serve's spec-decode preflight and `provider context
    /// rollback` both resolve it here.
    static func unsetOverrideContext(physicalMemoryGB: Int, draftModelConfigured: Bool) -> (tokens: Int, source: MaxContextSource) {
        let ramDefault = defaultContextTokens(forPhysicalMemoryGB: physicalMemoryGB)
        guard draftModelConfigured else { return (ramDefault, .ramTierDefault) }
        let cap = draftContextCap(forPhysicalMemoryGB: physicalMemoryGB)
        return cap < ramDefault ? (cap, .draftClamp) : (ramDefault, .ramTierDefault)
    }
}

struct ProviderSnapshot: Sendable {
    let status: ProviderHealthState
    let modelID: String?
    let modelHash: String?
    let modelHashAlgorithm: String?
    let weightsManifestSHA256: String?
    let weightsManifestAlgorithm: String?
    let modelLoaded: Bool
    let uptimeSeconds: Int
    let requestsTotal: Int
    let requestsToday: Int
    let inputTokensToday: Int64
    let outputTokensToday: Int64
    let inputTokensAllTime: Int64
    let outputTokensAllTime: Int64
    let requestsInFlight: Int
    let requestsQueued: Int
    let errorsTotal: Int
    let restartCount: Int
    let memoryRSSMB: Int
    let memoryPressure: ProviderMemoryPressure
    let cpuUtilizationPercent: Double?
    let gpuUtilizationPercent: Double?
    let gpuUtilizationScope: String
    let powerSource: PowerSourceState
    let capacity: ProviderCapacity
    let requestsServedSinceLast: Int
    let avgLatencyMSSinceLast: Double?
    let throughputTPSSinceLast: Double?
    let coordinatorConnected: Bool
    let coordinatorAssignedID: String?
    let coordinatorTier: String?
    let coordinatorIdentityAdmissionMode: String?
    var coordinatorTokenScope: String? = nil
    var coordinatorRuntimeSource: String? = nil
    let recommendedBinaryVersion: String?
    let catalogCompatibilityConfirmed: Bool
    let activeRequestIDCount: Int
    let thermallyThrottled: Bool
    let thermalState: String
    let lastActivityAt: Date
    let lastPrewarmAt: Date?
    let specDecodeEnabled: Bool
    let specDecodeDraftModelID: String?
    let specDecodeNumDraftTokens: Int?
    let specDecodeDraftedTokensSinceLast: Int
    let specDecodeAcceptedTokensSinceLast: Int
    let specDecodeAcceptanceRate: Double?
    let specDecodeGeneration: Int
    let transitionID: String
    let transitionAt: Date
    let transitionReason: String
    /// Serve boots in the last 7 days (restartCount is lifetime).
    var restartCount7d: Int? = nil
    /// Start of the since-last window that requestsServedSinceLast covers.
    var windowStartedAt: Date? = nil
    /// Per-row decode rate over the window: generated tokens after the first,
    /// over the rows' own first-token-to-last-token time (SPEC-001). Nil when
    /// no completed request in the window decoded two or more tokens.
    var decodeTPSSinceLast: Double? = nil
    /// Native-MTP draft tokens proposed and accepted by the window's
    /// completed requests.
    var nativeMTPProposedTokensSinceLast = 0
    var nativeMTPAcceptedTokensSinceLast = 0
    /// SPEC-001-R011: local (non-network) use, kept out of every field above.
    var localUsage = LocalUsageSnapshot()
    /// SPEC-038 FR-CB10 item 3 (v0.3.22): the self-check admission hold.
    var cbSelfCheckAdmissionHold: ContinuousBatchingAdmissionHoldStatus? = nil
    /// Issue #2364: the first-token stall hold keeps the provider out of routing.
    var firstTokenStallHeld = false
    /// SPEC-001-R016: network requests in flight on each secondary warm
    /// member, by routing key. `requestsInFlight` counts them too.
    var secondaryRequestsInFlight: [String: Int] = [:]
    /// SPEC-001-R016: the member key of the warm member every top-level
    /// field describes, read in the same step as them. The wire picks the
    /// primary `warm_models` entry and the top-level runtime by it.
    var primaryWarmMemberKey: String? = nil
    /// SPEC-048-R013: a native-MTP admission waiting for this process to restart.
    var nativeMTPAdmissionPending: NativeMTPAdmissionPendingStatus? = nil
    /// Tier-1 external marketplace slots currently occupied on `malibu-engine`.
    /// Excluded from Malibu buyer stats, but subtracted from advertised `slotsFree`
    /// so the coordinator never double-books the GPU.
    var externalSlotsOccupied: Int = 0

    /// Network requests in flight on the primary, the model every top-level
    /// capacity field describes.
    var primaryRequestsInFlight: Int {
        max(0, requestsInFlight - secondaryRequestsInFlight.values.reduce(0, +))
    }

    /// The primary's free rows: secondary members' traffic never consumes
    /// them (R016 *Primary model*).
    var slotsFree: Int {
        if thermallyThrottled || cbSelfCheckAdmissionHold?.active == true || firstTokenStallHeld { return 0 }
        return max(0, capacity.maxConcurrency - primaryRequestsInFlight - externalSlotsOccupied)
    }

    var slotsTotal: Int {
        capacity.maxConcurrency
    }

    func safetyTelemetry(
        providerID: String?,
        modelID: String?,
        modelLoaded: Bool? = nil,
        binaryVersion: String? = nil,
        compatibilitySetID: String? = nil,
        modelHash: String? = nil,
        modelHashAlgorithm: String? = nil,
        weightsManifestSHA256: String? = nil,
        observationID: String,
        observedAt: String,
        validForMS: Int
    ) -> [String: Any] {
        let hasV2Identity = binaryVersion?.isEmpty == false
            && compatibilitySetID?.isEmpty == false
            && modelHash?.isEmpty == false
            && coordinatorAssignedID?.isEmpty == false
        var telemetry: [String: Any] = [
            "schema_version": hasV2Identity ? 2 : 1,
            "provider_id": providerID ?? NSNull(),
            "model_id": modelID ?? NSNull(),
            "model_loaded": modelLoaded ?? self.modelLoaded,
            "runtime_state": status.rawValue,
            "hardware_tier": capacity.ramTier,
            "requests_in_flight": requestsInFlight,
            "requests_queued": requestsQueued,
            "memory_rss_mb": memoryRSSMB,
            "memory_capacity_mb": capacity.ramGB * 1024,
            "memory_pressure": memoryPressure.rawValue,
            "thermal_state": thermalState,
            "thermally_throttled": thermallyThrottled,
            "restart_count": restartCount,
            "uptime_s": uptimeSeconds,
            "coordinator_connected": coordinatorConnected,
            "observation_id": observationID,
            "observed_at": observedAt,
            "valid_for_ms": validForMS,
        ]
        if hasV2Identity {
            telemetry["coordinator_session_id"] = coordinatorAssignedID!
            telemetry["cpu_utilization_pct"] = cpuUtilizationPercent ?? NSNull()
            telemetry["gpu_utilization_pct"] = gpuUtilizationPercent ?? NSNull()
            telemetry["gpu_utilization_scope"] = gpuUtilizationScope
            telemetry["power_source"] = powerSource.wireValue
            telemetry["binary_version"] = binaryVersion!
            telemetry["compatibility_set_id"] = compatibilitySetID!
            telemetry["model_hash"] = modelHash!
            if let modelHashAlgorithm {
                telemetry["model_hash_algorithm"] = modelHashAlgorithm
            }
            if let weightsManifestSHA256 {
                telemetry["weights_manifest_sha256"] = weightsManifestSHA256
                telemetry["weights_manifest_algorithm"] = ModelArtifactIdentity.safetensorsManifestV1
            }
        }
        return telemetry
    }
}

struct RequestCapacityTransitionSnapshot: Sendable {
    let sequence: Int
    let state: ProviderHealthState
    let reason: String
    let observedAt: Date
    let slotsFree: Int
    let slotsTotal: Int
    let requestsServedSinceLast: Int
    let avgLatencyMSSinceLast: Double?
    let throughputTPSSinceLast: Double?
}

/// The fields a coordinator `preflight` ack reads (issue #2246).
struct ProviderPreflightView: Sendable, Equatable {
    let status: ProviderHealthState
    let modelLoaded: Bool
    let maxContextTokens: Int
}

/// A lock-protected copy of `ProviderPreflightView` that `ProviderStatus`
/// republishes on every status, model-loaded or capacity change. The preflight
/// ack reads it without awaiting the actor, which long-context CB can keep busy
/// past the coordinator's 2 s preflight timeout.
final class ProviderPreflightCell: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ProviderPreflightView

    init(_ view: ProviderPreflightView) {
        current = view
    }

    var value: ProviderPreflightView {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func publish(_ view: ProviderPreflightView) {
        lock.lock()
        current = view
        lock.unlock()
    }
}

actor ProviderStatus {
    typealias RequestCapacityChangeHandler = @Sendable (_ transition: RequestCapacityTransitionSnapshot) -> Void

    private let startedAt = Date()
    private var modelID: String?
    private var modelHash: String?
    private var modelHashAlgorithm: String?
    private var weightsManifestSHA256: String?
    private var modelLoaded: Bool { didSet { publishPreflightView() } }
    private var capacity: ProviderCapacity { didSet { publishPreflightView() } }
    private var status: ProviderHealthState { didSet { publishPreflightView() } }
    nonisolated let preflightCell: ProviderPreflightCell
    private var requestsTotal = 0
    private var requestsToday = 0
    private var tokensTodayDayStart = ProviderStatus.utcCalendar.startOfDay(for: Date())
    private let statsStore: ProviderStatsStore?
    private let persistedProviderID: String?
    private var inputTokensToday: Int64 = 0
    private var outputTokensToday: Int64 = 0
    private var inputTokensAllTime: Int64 = 0
    private var outputTokensAllTime: Int64 = 0
    /// Every network request in flight, on any warm member: what drain,
    /// pause and idle work wait for.
    private var requestsInFlight = 0
    /// SPEC-001-R016: the network requests in flight on each warm member, by
    /// the member key the request was admitted with. A request keeps its
    /// member for its whole life; which member is primary can change
    /// (SPEC-011 R-3.10.3), so the split is taken at read time.
    private var memberInFlight: [String: Int] = [:]
    /// The member key of the current primary; nil for a process without a
    /// warm set, where every keyed request is a secondary's.
    private var primaryMemberKey: String?

    /// The part of `requestsInFlight` running on secondary members. The
    /// primary's slots exclude it.
    private var secondaryInFlight: [String: Int] {
        guard let primaryMemberKey else { return memberInFlight }
        return memberInFlight.filter { $0.key != primaryMemberKey }
    }
    private var errorsTotal = 0
    private var restartCount = 0
    private var recentRestartsAt: [Date] = []
    private var windowStartedAt = Date()
    private var windowRequests = 0
    private var windowLatencyMS = 0.0
    private var windowCompletionTokens = 0
    private var windowGenerationSeconds = 0.0
    private var windowDecodeTokens = 0
    private var windowDecodeMilliseconds: Int64 = 0
    private var windowNativeMTPProposedTokens = 0
    private var windowNativeMTPAcceptedTokens = 0
    private var coordinatorConnected = false
    private var lastConfirmedCoordinatorBuyerServingTrue = false
    private var lastConfirmedCoordinatorBuyerServingAssignedID: String?
    private var coordinatorAssignedID: String?
    private var coordinatorTier: String?
    private var coordinatorIdentityAdmissionMode: String?
    private var coordinatorTokenScope: String?
    private var coordinatorRuntimeSource: String?
    private var recommendedBinaryVersion: String?
    private var catalogCompatibilityConfirmed = false
    private var activeRequestIDs = Set<String>()
    private var cbAdmissionHold = ContinuousBatchingAdmissionHoldStatus()
    /// Start times of buyer requests admitted during the active hold and not
    /// yet finished (SPEC-038 FR-CB10 item 3, v0.3.36): the drain does not
    /// wait for them.
    private var cbAdmissionHoldArrivals: [Date] = []
    /// Issue #2364: set by `FirstTokenStallMonitor` while admitted requests
    /// get no first token and the model makes no progress; cleared only after
    /// a one-token recovery forward succeeds. Overlays ready/busy as degraded.
    private var firstTokenStallHold = false
    /// Set with the hold; cleared only when the coordinator confirms serving.
    private var firstTokenStallAwaitingReadiness = false
    private let thermalGate: ThermalGate?
    private let memoryPressureProvider: MemoryPressureProviding
    private let workloadTelemetryProvider: ProviderWorkloadTelemetryProviding
    private var lastActivityAt = Date()
    private var lastPrewarmAt: Date?
    private var lastPrewarmElapsedMS: Double?
    private var specDecodeEnabled: Bool
    private var specDecodeDraftModelID: String?
    private var specDecodeNumDraftTokens: Int?
    private var specDecodeWindowDraftedTokens = 0
    private var specDecodeWindowAcceptedTokens = 0
    private var specDecodeGeneration = 0
    private var transitionID = UUID().uuidString.lowercased()
    private var transitionAt = Date()
    private var transitionReason: String
    private var requestCapacityChangeHandler: RequestCapacityChangeHandler?
    private var requestCapacityTransitionSequence = 0
    private var lastPublishedRequestCapacitySlotsFree: Int?
    private var lastPublishedRequestCapacitySlotsTotal: Int?
    private var pendingRequestCapacitySlotsFree: Int?
    private var pendingRequestCapacitySlotsTotal: Int?
    private var lastObservedThermalThrottle = false
    // SPEC-001-R011: local requests, in admission order. They never touch
    // requestsInFlight, the since-last window, the day/all-time counters or
    // persisted stats, so heartbeats and buyer-facing stats exclude them.
    private var localPriorityPolicy = LocalPriorityPolicy()
    private var localLeases: [LocalPreemptionLease] = []
    private var localPreemptionScheduled = Set<UUID>()
    private var localUsage = LocalUsageSnapshot()
    private var localQueuedCount = 0
    private var externalSlotsOccupied = 0
    private var lastExternalSlotsGeneration: UInt64 = 0
    private var externalRequestsInFlight = 0
    /// Closed by a process-exit or update drain until the provider is reset
    /// to ready; an operator pause never closes it.
    private var localAdmissionClosed = false
    private var nativeMTPAdmissionPending: NativeMTPAdmissionPendingStatus?
    /// SPEC-048-R013: set while the provider waits to restart for a new
    /// native-MTP admission. No path may publish `ready` or `busy` or reopen
    /// local admission under it.
    private var restartDrainFence = false
    private var awaitingRemoteEngineLoad: Bool
    private var localCapacityWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(
        modelID: String?,
        modelLoaded: Bool,
        capacity: ProviderCapacity,
        modelHash: String? = nil,
        modelHashAlgorithm: String? = nil,
        weightsManifestSHA256: String? = nil,
        thermalGate: ThermalGate? = nil,
        memoryPressureProvider: MemoryPressureProviding = SystemMemoryPressureMonitor.shared,
        workloadTelemetryProvider: ProviderWorkloadTelemetryProviding = SystemProviderWorkloadTelemetryMonitor.shared,
        specDecodeDraftModelID: String? = nil,
        specDecodeNumDraftTokens: Int? = nil,
        providerID: String? = nil,
        statsStore: ProviderStatsStore? = nil
    ) {
        self.modelID = modelID
        self.modelHash = modelHash
        self.modelHashAlgorithm = modelHashAlgorithm
        self.weightsManifestSHA256 = weightsManifestSHA256
        self.modelLoaded = modelLoaded
        self.awaitingRemoteEngineLoad = !modelLoaded
        self.capacity = capacity
        self.status = modelLoaded ? .ready : .unavailable
        self.preflightCell = ProviderPreflightCell(ProviderPreflightView(
            status: modelLoaded ? .ready : .unavailable,
            modelLoaded: modelLoaded,
            maxContextTokens: capacity.maxContextTokens
        ))
        self.thermalGate = thermalGate
        self.memoryPressureProvider = memoryPressureProvider
        self.workloadTelemetryProvider = workloadTelemetryProvider
        self.specDecodeEnabled = modelLoaded && specDecodeDraftModelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        self.specDecodeDraftModelID = Self.publicSpecDecodeDraftModelID(specDecodeDraftModelID)
        self.specDecodeNumDraftTokens = self.specDecodeEnabled ? specDecodeNumDraftTokens : nil
        self.transitionReason = modelLoaded ? "model_ready" : "model_not_loaded"
        let trimmedProviderID = providerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedProviderID, !trimmedProviderID.isEmpty {
            persistedProviderID = trimmedProviderID
            self.statsStore = statsStore ?? ProviderStatsStore(providerID: trimmedProviderID)
            bootstrapPersistedStats()
        } else {
            persistedProviderID = nil
            self.statsStore = nil
        }
    }

    func beginRequest(requestID: String? = nil, warmMember: String? = nil) async -> Date {
        noteRealRequestStart()
        requestsInFlight += 1
        if let warmMember {
            memberInFlight[warmMember, default: 0] += 1
        }
        if let requestID {
            activeRequestIDs.insert(requestID)
        }
        enforceBuyerPriority()
        await refreshAvailabilityState()
        return Date()
    }

    func setRequestCapacityChangeHandler(_ handler: RequestCapacityChangeHandler?) {
        if handler != nil {
            requestCapacityTransitionSequence = 0
            lastPublishedRequestCapacitySlotsFree = nil
            lastPublishedRequestCapacitySlotsTotal = nil
            pendingRequestCapacitySlotsFree = nil
            pendingRequestCapacitySlotsTotal = nil
        } else {
            lastPublishedRequestCapacitySlotsFree = nil
            lastPublishedRequestCapacitySlotsTotal = nil
            pendingRequestCapacitySlotsFree = nil
            pendingRequestCapacitySlotsTotal = nil
        }
        requestCapacityChangeHandler = handler
    }

    func markRequestCapacitySnapshotPublished(slotsFree: Int, slotsTotal: Int, supersedesPending: Bool = false) {
        lastPublishedRequestCapacitySlotsFree = slotsFree
        lastPublishedRequestCapacitySlotsTotal = slotsTotal
        if supersedesPending {
            pendingRequestCapacitySlotsFree = nil
            pendingRequestCapacitySlotsTotal = nil
            return
        }
        if pendingRequestCapacitySlotsFree == slotsFree,
           pendingRequestCapacitySlotsTotal == slotsTotal {
            pendingRequestCapacitySlotsFree = nil
            pendingRequestCapacitySlotsTotal = nil
        }
    }

    func markRequestCapacitySnapshotFailed(slotsFree: Int, slotsTotal: Int) {
        if pendingRequestCapacitySlotsFree == slotsFree,
           pendingRequestCapacitySlotsTotal == slotsTotal {
            pendingRequestCapacitySlotsFree = nil
            pendingRequestCapacitySlotsTotal = nil
        }
    }

    /// Atomically fences new work once an operator pause or drain begins.
    /// Requests admitted before the transition remain counted and are drained;
    /// requests racing after it are rejected without entering the runtime.
    func beginRequestIfAccepting(requestID: String? = nil) async -> Date? {
        if case .admitted(let startedAt) = await admitRequest(requestID: requestID) { return startedAt }
        return nil
    }

    /// `beginRequestIfAccepting`, naming why a request was refused: a pause or
    /// drain. A buyer request is never refused for the SPEC-038 FR-CB10
    /// self-check admission hold (v0.3.36): it is admitted and waits behind
    /// the probe's exclusive inference permit; the hold yields only once a
    /// buyer has waited `selfCheckBuyerWaitYieldSeconds` behind that permit.
    ///
    /// `warmMember` is the routing key of the secondary warm member the
    /// request runs on (SPEC-001-R016), nil for the primary; pass the same
    /// key to `finishRequest`.
    func admitRequest(requestID: String? = nil, warmMember: String? = nil) async -> ProviderRequestAdmission {
        guard !localCreativeHold, status != .draining, status != .unavailable else { return .pausedOrDraining }
        // Classified before beginRequest suspends: a hold that starts during
        // that suspension must still drain this request as pre-hold work.
        let holdAtArrival = cbAdmissionHold.active ? cbAdmissionHold.holdsTotal : nil
        let startedAt = await beginRequest(requestID: requestID, warmMember: warmMember)
        if cbAdmissionHold.active, cbAdmissionHold.holdsTotal == holdAtArrival {
            cbAdmissionHoldArrivals.append(startedAt)
        }
        return .admitted(startedAt)
    }

    enum ExternalRequestAdmission: Sendable, Equatable {
        case admitted(Date)
        case pausedOrDraining
        case selfCheckHold
    }

    /// Admits a Tier 1 external-tenant request only when the provider is loaded,
    /// not draining/unavailable/paused, and not in a CB self-check admission hold.
    /// Keeps buyer counters (`requestsTotal`, `windowRequests`, tokens) untouched
    /// while making the request visible to drain and self-check hold barriers.
    func admitExternalRequest() async -> ExternalRequestAdmission {
        guard modelLoaded,
              !localAdmissionClosed,
              !localCreativeHold,
              !restartDrainFence,
              status != .draining,
              status != .unavailable else {
            return .pausedOrDraining
        }
        guard !cbAdmissionHold.active else {
            return .selfCheckHold
        }
        externalRequestsInFlight += 1
        await refreshAvailabilityState()
        return .admitted(Date())
    }

    func finishExternalRequest() async {
        externalRequestsInFlight = max(0, externalRequestsInFlight - 1)
        wakeLocalCapacityWaiters()
        await refreshAvailabilityState()
    }

    /// Buyer requests admitted during the active hold and still in flight.
    func selfCheckAdmissionHoldArrivalsInFlight() -> Int {
        cbAdmissionHold.active ? cbAdmissionHoldArrivals.count : 0
    }

    /// Buyer requests in flight that were admitted before the hold.
    func hasBuyerWorkPredatingSelfCheckAdmissionHold() -> Bool {
        requestsInFlight > selfCheckAdmissionHoldArrivalsInFlight()
    }

    /// Inference work the hold's drain waits for: everything in flight except
    /// buyers admitted during the hold, which queue behind the check instead.
    func hasInferenceWorkPredatingSelfCheckAdmissionHold() -> Bool {
        hasBuyerWorkPredatingSelfCheckAdmissionHold() || !localLeases.isEmpty || externalRequestsInFlight > 0
    }

    func requestsInFlightCount() -> Int { requestsInFlight }

    /// Network requests in flight on the primary only.
    private var primaryInFlight: Int {
        max(0, requestsInFlight - secondaryInFlight.values.reduce(0, +))
    }

    /// SPEC-038 FR-CB10 item 3 (v0.3.22): hold admission so a due self-check
    /// can run: routing sees no free slot and local use is declined; a buyer
    /// request that still arrives is admitted and queues behind the check
    /// (v0.3.36).
    /// In-flight requests are not touched; the caller waits for them. Refused (returns the reason) while an operator pause
    /// holds, the provider is draining, unavailable or degraded, or a hold is
    /// already active. Routing sees the provider busy with no free slot.
    /// `expectedEndAt` (the drain plus check bound) sets the refusals'
    /// retry hint.
    private var cbAdmissionHoldObserver: (@Sendable () async -> Void)?
    private var servedSlotsObserver: (@Sendable (Int) async -> Void)?
    private var pendingRemoteCBHold: (active: Bool, expectedEndAt: Date?)?

    func setCBAdmissionHoldObserver(_ observer: (@Sendable () async -> Void)?) {
        cbAdmissionHoldObserver = observer
    }

    func setServedSlotsObserver(_ observer: (@Sendable (Int) async -> Void)?) {
        servedSlotsObserver = observer
    }

    func beginSelfCheckAdmissionHold(expectedEndAt: Date? = nil) async -> String? {
        guard !operatorPauseFence else { return "operator_paused" }
        guard modelLoaded, status == .ready || status == .busy else { return "provider_\(status.rawValue)" }
        guard !cbAdmissionHold.active else { return "already_held" }
        cbAdmissionHold.active = true
        cbAdmissionHoldArrivals = []
        cbAdmissionHold.startedAt = Date()
        cbAdmissionHold.expectedEndAt = expectedEndAt
        cbAdmissionHold.holdsTotal += 1
        // SPEC-001-R011: routing sends buyers elsewhere for the hold, so
        // nothing else would preempt local work; preempt it now so the hold
        // drains within its bound. New local admission is fenced by the hold itself.
        preemptAdmittedLocalWork()
        await refreshAvailabilityState()
        await cbAdmissionHoldObserver?()
        return nil
    }

    /// Ends the hold and re-opens admission. A pause or drain that began
    /// during the hold keeps its state: only a ready/busy provider is
    /// re-published as available.
    func endSelfCheckAdmissionHold(outcome: String) async {
        guard cbAdmissionHold.active else { return }
        cbAdmissionHold.active = false
        cbAdmissionHoldArrivals = []
        cbAdmissionHold.startedAt = nil
        cbAdmissionHold.expectedEndAt = nil
        cbAdmissionHold.lastOutcome = outcome
        cbAdmissionHold.lastEndedAt = Date()
        wakeLocalCapacityWaiters()
        await refreshAvailabilityState()
        await cbAdmissionHoldObserver?()
    }

    /// Records a due hold that did not start (pause, drain or lifecycle lease).
    func noteSelfCheckAdmissionHoldSkipped(reason: String) {
        cbAdmissionHold.lastSkipReason = reason
        cbAdmissionHold.lastSkippedAt = Date()
    }

    func selfCheckAdmissionHoldStatus() -> ContinuousBatchingAdmissionHoldStatus { cbAdmissionHold }

    /// Issue #2364: whether the first-token stall watchdog should count time
    /// now (a loaded, unpaused provider that is ready or busy).
    func isServingForFirstTokenStallWatch() -> Bool {
        !operatorPauseFence && modelLoaded && (status == .ready || status == .busy)
    }

    /// Issue #2364: sets or clears the first-token stall hold. While held the
    /// provider reports `degraded` with no free slot; capacity transitions
    /// are not published until it clears.
    func setFirstTokenStallHold(_ held: Bool) async {
        guard firstTokenStallHold != held else { return }
        firstTokenStallHold = held
        if held { firstTokenStallAwaitingReadiness = true }
        transitionID = UUID().uuidString.lowercased()
        transitionAt = Date()
        transitionReason = held ? "first_token_stall" : "first_token_stall_recovered"
        if !held { await refreshAvailabilityState() }
    }

    func firstTokenStallHeld() -> Bool { firstTokenStallHold }

    /// Issue #2364: whether a coordinator not-serving readiness read is this
    /// provider's own stall, not a lost binding. True while held, and after a
    /// recovery while requests admitted before it are still in flight: the
    /// coordinator keeps a provider degraded until its forwarded requests end
    /// (#1684 occupancy gate), so reconnecting then would fail those requests.
    func firstTokenStallExplainsUnconfirmedReadiness() -> Bool {
        firstTokenStallHold || (firstTokenStallAwaitingReadiness && requestsInFlight > 0)
    }

    /// The coordinator confirmed buyer serving after a stall.
    func clearFirstTokenStallAwaitingReadiness() {
        firstTokenStallAwaitingReadiness = false
    }

    /// Whether a held self-check may keep running: no operator pause, and the
    /// provider is still ready/busy (not draining, unavailable or degraded).
    func isServingForSelfCheckAdmissionHold() -> Bool {
        !operatorPauseFence && modelLoaded && (status == .ready || status == .busy)
    }

    /// Retry hint for a request refused by the hold: until its bound, at least
    /// one second (the scheduler's queue-wait hint when the bound is unknown).
    func selfCheckAdmissionHoldRetryAfterSeconds(now: Date = Date()) -> Int? {
        guard cbAdmissionHold.active, let end = cbAdmissionHold.expectedEndAt else { return nil }
        return max(1, Int(end.timeIntervalSince(now).rounded(.up)))
    }

    func finishRequest(startedAt: Date, completion: CompletionResult?, failed: Bool, requestID: String? = nil, warmMember: String? = nil) async {
        noteRealRequestEnd()
        requestsInFlight = max(0, requestsInFlight - 1)
        // Read before the decrement: telemetry below describes the member
        // that is primary when the request ends.
        let onPrimary = warmMember == nil || warmMember == primaryMemberKey
        if let warmMember, let count = memberInFlight[warmMember] {
            memberInFlight[warmMember] = count > 1 ? count - 1 : nil
        }
        if let index = cbAdmissionHoldArrivals.firstIndex(of: startedAt) {
            cbAdmissionHoldArrivals.remove(at: index)
        }
        if let requestID {
            activeRequestIDs.remove(requestID)
        }
        wakeLocalCapacityWaiters()
        rolloverDayCountersIfNeeded()
        requestsTotal += 1
        requestsToday += 1
        if failed {
            errorsTotal += 1
        }

        let elapsed = max(Date().timeIntervalSince(startedAt), 0.001)
        windowRequests += 1
        windowLatencyMS += elapsed * 1000.0
        if let completion {
            windowCompletionTokens += completion.completionTokens
            windowGenerationSeconds += elapsed
            // Speculative, decode-rate and native-MTP telemetry describe the
            // primary's engine; a secondary member's rows stay out of it.
            if onPrimary {
                if completion.specDecodeGeneration == specDecodeGeneration {
                    specDecodeWindowDraftedTokens += completion.specDecodeDraftedTokens
                    specDecodeWindowAcceptedTokens += completion.specDecodeAcceptedTokens
                }
                if let sample = Self.decodeSample(completion) {
                    windowDecodeTokens += sample.tokens
                    windowDecodeMilliseconds += sample.milliseconds
                }
                windowNativeMTPProposedTokens += completion.nativeMTPProposedTokens
                windowNativeMTPAcceptedTokens += completion.nativeMTPAcceptedTokens
            }
            recordTokenUsage(
                promptTokens: completion.promptTokens,
                completionTokens: completion.completionTokens
            )
        }
        await refreshAvailabilityState()
        persistStats()
    }

    /// One request's share of the window decode rate, read from its timeline
    /// once at completion: generated tokens after the first (all channels,
    /// not the buyer-visible `completionTokens`) over first-token-to-last-
    /// token time. Nil without a decode interval, with fewer than two
    /// tokens, or for a replay waiter, whose tokens the original row counts.
    static func decodeSample(_ completion: CompletionResult) -> (tokens: Int, milliseconds: Int64)? {
        guard completion.generatedCompletionTokens >= 2,
              let timeline = completion.timeline?.snapshot(), !timeline.replayed,
              let decodeMs = timeline.decodeMs, decodeMs > 0 else { return nil }
        return (completion.generatedCompletionTokens - 1, decodeMs)
    }

    static func decodeTokensPerSecond(tokens: Int, milliseconds: Int64) -> Double? {
        milliseconds > 0 ? Double(tokens) * 1000.0 / Double(milliseconds) : nil
    }

    /// Routes a request's end to the buyer or the SPEC-001-R011 local books.
    func finishRequest(startedAt: Date, completion: CompletionResult?, failed: Bool, localLease: LocalPreemptionLease?, warmMember: String? = nil) async {
        if let localLease {
            finishLocalRequest(localLease, completion: completion, failed: failed)
        } else {
            await finishRequest(startedAt: startedAt, completion: completion, failed: failed, warmMember: warmMember)
        }
    }

    /// SPEC-001-R016: network requests in flight per secondary warm member.
    func secondaryRequestsInFlight() -> [String: Int] { secondaryInFlight }

    /// SPEC-001-R016: the member key the wire names primary now
    /// (`primaryWarmMemberKey` of the next snapshot).
    func currentPrimaryWarmMember() -> String? { primaryMemberKey }

    /// SPEC-001-R016: the member key the primary's requests are admitted
    /// with, set once the warm set adopts the boot model.
    func setPrimaryWarmMember(_ key: String) async {
        primaryMemberKey = key
        await refreshAvailabilityState()
    }

    /// SPEC-011 R-3.10.3: a warm secondary became the primary without a
    /// load. The top-level model identity and capacity now describe it, and
    /// the requests already running on each member move to the side their
    /// member is now on: the new primary's count toward the primary's
    /// slots, the old primary's toward a secondary's. The served-slot stamp
    /// restarts, because the new primary's runtime stamps its own counts.
    /// The primary's solo decode estimate: the start-up probe's result,
    /// before any warm-set contention scaling (SPEC-001-R018).
    func primarySoloThroughputEstimate() -> Double {
        capacity.throughputTPSEstimate
    }

    func promoteWarmPrimary(
        memberKey: String,
        modelID: String,
        modelHash: String?,
        modelHashAlgorithm: String?,
        weightsManifestSHA256: String?,
        maxContextTokens: Int,
        maxConcurrency: Int
    ) async {
        // The member key, identity and capacity switch before any
        // suspension (`completeTargetSwap` sets them synchronously), so no
        // snapshot sees one without the others: the wire's primary switches
        // in this one step (SPEC-001-R016).
        primaryMemberKey = memberKey
        servedSlotsStamp = nil
        await completeTargetSwap(
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            weightsManifestSHA256: weightsManifestSHA256,
            maxContextTokens: max(1, maxContextTokens),
            maxContextSource: capacity.maxContextSource,
            maxConcurrency: max(1, maxConcurrency)
        )
    }

    func currentSpecDecodeGeneration() -> Int {
        specDecodeGeneration
    }

    func resetSpecDecodeWindow() {
        specDecodeWindowDraftedTokens = 0
        specDecodeWindowAcceptedTokens = 0
    }

    func setSpecDecodeConfig(draftModelID: String?, numDraftTokens: Int?) {
        specDecodeGeneration += 1
        let enabled = modelLoaded && draftModelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        specDecodeEnabled = enabled
        specDecodeDraftModelID = enabled ? Self.publicSpecDecodeDraftModelID(draftModelID) : nil
        specDecodeNumDraftTokens = enabled ? numDraftTokens : nil
        resetSpecDecodeWindow()
    }

    /// SPEC-038-R011: the continuous-batching self-check changed the served
    /// slot count; heartbeats and relay admission read it from here.
    /// `stamp` (the runtime's swap generation) orders concurrent updates: an
    /// update stamped older than one already applied is ignored.
    private var servedSlotsStamp: Int?

    func updateServedSlots(_ slots: Int, stamp: Int? = nil) async {
        if let stamp {
            if let applied = servedSlotsStamp, stamp < applied { return }
            servedSlotsStamp = stamp
        }
        let previousSlots = capacity.maxConcurrency
        capacity = ProviderCapacity(
            maxContextOverride: capacity.maxContextTokens,
            maxConcurrencyOverride: max(1, slots),
            throughputTPSEstimate: capacity.throughputTPSEstimate,
            maxContextSource: capacity.maxContextSource,
            throughputProbe: capacity.throughputProbe
        )
        enforceBuyerPriority()
        wakeLocalCapacityWaiters()
        // Publish the new slot count at once (request-capacity handler), so
        // coordinator routing does not keep the old count until a heartbeat.
        await refreshAvailabilityState()
        if capacity.maxConcurrency != previousSlots {
            await servedSlotsObserver?(capacity.maxConcurrency)
        }
    }

    func completeTargetSwap(
        modelID: String,
        modelHash: String?,
        modelHashAlgorithm: String? = nil,
        weightsManifestSHA256: String? = nil,
        maxContextTokens: Int? = nil,
        maxContextSource: MaxContextSource? = nil,
        maxConcurrency: Int? = nil,
        specDecodeDraftModelID: String? = nil,
        specDecodeNumDraftTokens: Int? = nil,
        servedSlotsStamp stamp: Int? = nil
    ) async {
        self.modelID = modelID
        self.modelHash = modelHash
        self.modelHashAlgorithm = modelHashAlgorithm
        self.weightsManifestSHA256 = weightsManifestSHA256
        let previousSlots = capacity.maxConcurrency
        // SPEC-038-R011: the swap's served count and its generation land
        // together, before any await; a count stamped older than one already
        // applied is ignored.
        var maxConcurrency = maxConcurrency
        if let stamp {
            if let applied = servedSlotsStamp, stamp < applied {
                maxConcurrency = nil
            } else {
                servedSlotsStamp = stamp
            }
        }
        if maxContextTokens != nil || maxConcurrency != nil {
            // The startup probe is not re-run on swap, so its model id keeps
            // showing which model the carried estimate was measured on.
            capacity = ProviderCapacity(
                maxContextOverride: maxContextTokens ?? capacity.maxContextTokens,
                maxConcurrencyOverride: maxConcurrency ?? capacity.maxConcurrency,
                throughputTPSEstimate: capacity.throughputTPSEstimate,
                maxContextSource: maxContextTokens == nil
                    ? capacity.maxContextSource
                    : maxContextSource ?? .recommendationAdoption,
                throughputProbe: capacity.throughputProbe
            )
        }
        modelLoaded = true
        enforceBuyerPriority()
        wakeLocalCapacityWaiters()
        if status == .unavailable {
            transition(to: .ready, reason: "target_swap_completed")
        }
        setSpecDecodeConfig(draftModelID: specDecodeDraftModelID, numDraftTokens: specDecodeNumDraftTokens)
        await refreshAvailabilityState()
        if capacity.maxConcurrency != previousSlots {
            await servedSlotsObserver?(capacity.maxConcurrency)
        }
    }

    func recordError() {
        errorsTotal += 1
        persistStats()
    }

    func noteRealRequestStart() {
        lastActivityAt = Date()
    }

    func noteRealRequestEnd() {
        lastActivityAt = Date()
    }

    func secondsSinceLastRealActivity() -> Double {
        max(0, Date().timeIntervalSince(lastActivityAt))
    }

    func secondsSinceLastActivityOrPrewarm(now: Date = Date()) -> Double {
        let secondsSinceActivity = max(0, now.timeIntervalSince(lastActivityAt))
        guard let lastPrewarmAt else { return secondsSinceActivity }
        return min(secondsSinceActivity, max(0, now.timeIntervalSince(lastPrewarmAt)))
    }

    func noteInternalPrewarm(at: Date = Date(), elapsedMS: Double) {
        lastPrewarmAt = at
        lastPrewarmElapsedMS = elapsedMS
    }

    func setState(_ newState: ProviderHealthState, reason: String = "state_update") {
        transition(to: newState, reason: reason)
    }

    func markRemoteEngineDisconnected(reason: String = "engine_ipc_disconnected") {
        modelLoaded = false
        if status != .draining {
            transition(to: .unavailable, reason: reason)
            if !operatorPauseFence && !localCreativeHold && !restartDrainFence {
                awaitingRemoteEngineLoad = true
            }
        } else {
            awaitingRemoteEngineLoad = false
        }
        publishPreflightView()
    }

    func markRemoteEngineReconnected(reason: String = "engine_ipc_reconnected") {
        guard modelLoaded,
              awaitingRemoteEngineLoad,
              status == .unavailable else {
            return
        }
        transition(to: .ready, reason: reason)
        publishPreflightView()
    }

    func applyCoordinatorBuyerServing(
        _ latest: Bool?,
        forAssignedID fetchedAssignedID: String? = nil
    ) -> Bool? {
        if let fetchedAssignedID, fetchedAssignedID != coordinatorAssignedID {
            return CoordinatorBuyerServingHold.resolve(
                latest: nil,
                lastConfirmedTrue: lastConfirmedCoordinatorBuyerServingTrue
            ).verdict
        }
        if let current = coordinatorAssignedID,
           let held = lastConfirmedCoordinatorBuyerServingAssignedID,
           current != held {
            lastConfirmedCoordinatorBuyerServingTrue = false
        }
        let resolved = CoordinatorBuyerServingHold.resolve(
            latest: latest,
            lastConfirmedTrue: lastConfirmedCoordinatorBuyerServingTrue
        )
        lastConfirmedCoordinatorBuyerServingTrue = resolved.lastConfirmedTrue
        if let current = coordinatorAssignedID {
            lastConfirmedCoordinatorBuyerServingAssignedID = current
        }
        if resolved.lastConfirmedTrue == false {
            lastConfirmedCoordinatorBuyerServingAssignedID = coordinatorAssignedID
        }
        return resolved.verdict
    }

    func setCoordinatorSession(
        connected: Bool,
        assignedID: String? = nil,
        tier: String? = nil,
        identityAdmissionMode: String? = nil,
        tokenScope: String? = nil,
        runtimeSource: String? = nil,
        recommendedBinaryVersion: String? = nil
    ) {
        coordinatorConnected = connected
        if !connected {
            catalogCompatibilityConfirmed = false
            coordinatorIdentityAdmissionMode = nil
            coordinatorTokenScope = nil
        }
        if let assignedID {
            if let previous = coordinatorAssignedID, previous != assignedID {
                lastConfirmedCoordinatorBuyerServingTrue = false
                lastConfirmedCoordinatorBuyerServingAssignedID = nil
            }
            coordinatorAssignedID = assignedID
        }
        if let tier {
            coordinatorTier = tier
        }
        if let identityAdmissionMode {
            coordinatorIdentityAdmissionMode = identityAdmissionMode
        }
        if let tokenScope {
            coordinatorTokenScope = tokenScope
        }
        if let runtimeSource {
            coordinatorRuntimeSource = runtimeSource
        }
        if let recommendedBinaryVersion {
            self.recommendedBinaryVersion = recommendedBinaryVersion
        }
    }

    func setCatalogCompatibilityConfirmed(_ confirmed: Bool) {
        catalogCompatibilityConfirmed = confirmed
    }

    func snapshot(resetWindow: Bool = false) async -> ProviderSnapshot {
        rolloverDayCountersIfNeeded()
        // Resolve thermal state BEFORE reading any actor-isolated mutable
        // state. Actors are reentrant across `await`, so a `finishRequest`
        // running during the suspension could mutate `windowRequests` and
        // friends between read and reset.
        let throttled = await thermalGate?.isThrottled() ?? false
        let thermalState = await thermalGate?.currentState() ?? ProcessInfo.processInfo.thermalState
        let memoryPressure = memoryPressureProvider.currentMemoryPressure()
        let workload = workloadTelemetryProvider.currentWorkloadTelemetry()
        if throttled != lastObservedThermalThrottle {
            lastObservedThermalThrottle = throttled
            transitionID = UUID().uuidString.lowercased()
            transitionAt = Date()
            transitionReason = throttled ? "thermal_throttled" : "thermal_recovered"
        }
        let avgLatency = windowRequests > 0 ? windowLatencyMS / Double(windowRequests) : nil
        let throughput = windowGenerationSeconds > 0 ? Double(windowCompletionTokens) / windowGenerationSeconds : nil
        let specAcceptanceRate = specDecodeWindowDraftedTokens > 0
            ? Double(specDecodeWindowAcceptedTokens) / Double(specDecodeWindowDraftedTokens)
            : nil
        let effectiveStatus: ProviderHealthState
        if firstTokenStallHold, status == .ready || status == .busy {
            effectiveStatus = .degraded
        } else {
            effectiveStatus = ((throttled || cbAdmissionHold.active) && (status == .ready || status == .busy)) ? .busy : status
        }
        var snapshot = ProviderSnapshot(
            status: effectiveStatus,
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            weightsManifestSHA256: weightsManifestSHA256,
            weightsManifestAlgorithm: weightsManifestSHA256 == nil
                ? nil
                : ModelArtifactIdentity.safetensorsManifestV1,
            modelLoaded: modelLoaded,
            uptimeSeconds: Int(Date().timeIntervalSince(startedAt)),
            requestsTotal: requestsTotal,
            requestsToday: requestsToday,
            inputTokensToday: inputTokensToday,
            outputTokensToday: outputTokensToday,
            inputTokensAllTime: inputTokensAllTime,
            outputTokensAllTime: outputTokensAllTime,
            requestsInFlight: requestsInFlight,
            requestsQueued: max(0, primaryInFlight - capacity.maxConcurrency),
            errorsTotal: errorsTotal,
            restartCount: restartCount,
            memoryRSSMB: Self.memoryRSSMB(),
            memoryPressure: memoryPressure,
            cpuUtilizationPercent: workload.cpuUtilizationPercent,
            gpuUtilizationPercent: workload.gpuUtilizationPercent,
            gpuUtilizationScope: workload.gpuUtilizationScope,
            powerSource: workload.powerSource,
            capacity: capacity,
            requestsServedSinceLast: windowRequests,
            avgLatencyMSSinceLast: avgLatency,
            throughputTPSSinceLast: throughput,
            coordinatorConnected: coordinatorConnected,
            coordinatorAssignedID: coordinatorAssignedID,
            coordinatorTier: coordinatorTier,
            coordinatorIdentityAdmissionMode: coordinatorIdentityAdmissionMode,
            coordinatorTokenScope: coordinatorTokenScope,
            coordinatorRuntimeSource: coordinatorRuntimeSource,
            recommendedBinaryVersion: recommendedBinaryVersion,
            catalogCompatibilityConfirmed: catalogCompatibilityConfirmed,
            activeRequestIDCount: activeRequestIDs.count,
            thermallyThrottled: throttled,
            thermalState: thermalState.label,
            lastActivityAt: lastActivityAt,
            lastPrewarmAt: lastPrewarmAt,
            specDecodeEnabled: specDecodeEnabled,
            specDecodeDraftModelID: specDecodeEnabled ? specDecodeDraftModelID : nil,
            specDecodeNumDraftTokens: specDecodeEnabled ? specDecodeNumDraftTokens : nil,
            specDecodeDraftedTokensSinceLast: specDecodeWindowDraftedTokens,
            specDecodeAcceptedTokensSinceLast: specDecodeWindowAcceptedTokens,
            specDecodeAcceptanceRate: specAcceptanceRate,
            specDecodeGeneration: specDecodeGeneration,
            transitionID: transitionID,
            transitionAt: transitionAt,
            transitionReason: transitionReason,
            restartCount7d: Self.restarts(recentRestartsAt, within: Self.recentRestartWindow, of: Date()).count,
            windowStartedAt: windowStartedAt,
            decodeTPSSinceLast: Self.decodeTokensPerSecond(tokens: windowDecodeTokens, milliseconds: windowDecodeMilliseconds),
            nativeMTPProposedTokensSinceLast: windowNativeMTPProposedTokens,
            nativeMTPAcceptedTokensSinceLast: windowNativeMTPAcceptedTokens,
            cbSelfCheckAdmissionHold: cbAdmissionHold
        )
        snapshot.localUsage = currentLocalUsage()
        snapshot.firstTokenStallHeld = firstTokenStallHold
        snapshot.secondaryRequestsInFlight = secondaryInFlight
        snapshot.primaryWarmMemberKey = primaryMemberKey
        snapshot.nativeMTPAdmissionPending = nativeMTPAdmissionPending
        snapshot.externalSlotsOccupied = externalSlotsOccupied
        if resetWindow {
            windowStartedAt = Date()
            windowRequests = 0
            windowLatencyMS = 0
            windowCompletionTokens = 0
            windowGenerationSeconds = 0
            windowDecodeTokens = 0
            windowDecodeMilliseconds = 0
            windowNativeMTPProposedTokens = 0
            windowNativeMTPAcceptedTokens = 0
            specDecodeWindowDraftedTokens = 0
            specDecodeWindowAcceptedTokens = 0
        }
        return snapshot
    }

    // MARK: - SPEC-001-R011 local requests

    func setLocalPriorityPolicy(_ policy: LocalPriorityPolicy) {
        localPriorityPolicy = policy
    }

    func currentLocalUsage() -> LocalUsageSnapshot {
        var usage = localUsage
        usage.requestsInFlight = localLeases.count
        usage.reservedBuyerSlots = operatorPauseFence
            ? 0
            : localPriorityPolicy.reservation(forServedSlots: max(1, capacity.maxConcurrency))
        usage.preemptionWindowMS = localPriorityPolicy.preemptionWindowMS
        usage.queueWaitMS = localPriorityPolicy.queueWaitMS
        return usage
    }

    /// Local work runs while the model is loaded and the provider is not
    /// draining. An operator pause stops network buyers only, so the
    /// provider can still use its own model while paused.
    private var acceptsLocalRequests: Bool {
        guard modelLoaded, !localAdmissionClosed, !localCreativeHold else { return false }
        switch status {
        case .ready, .busy, .degraded: return true
        case .draining: return false
        case .unavailable: return operatorPauseFence
        }
    }

    private func localRequestFits() -> Bool {
        let slots = max(1, capacity.maxConcurrency)
        let limit = operatorPauseFence ? slots : localPriorityPolicy.localSlotLimit(forServedSlots: slots)
        return localLeases.count < limit
            && primaryInFlight + externalSlotsOccupied + localLeases.count < slots
    }

    /// Preempts every admitted local request (a self-check hold, a runtime
    /// swap drain, or a buyer that would otherwise lose its native-MTP row).
    /// Queued local requests are woken to re-check admission.
    func preemptAdmittedLocalWork() {
        localLeases.forEach { $0.preempt() }
        wakeLocalCapacityWaiters()
    }

    /// Admits a local request only into a slot no buyer holds or is reserved
    /// for. While buyers hold them it waits for a capacity change, for at most
    /// the policy's queue wait, in a bounded queue. Buyers never wait here.
    func beginLocalRequest(
        _ lease: LocalPreemptionLease,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> LocalAdmission {
        if operatorPauseFence, !modelLoaded || operatorPauseReleaseFence, !localCreativeHold,
           !isCancelled(), !Task.isCancelled,
           let reload = operatorPauseLocalReloadHandler {
            // The queue wait bounds waiting for a slot, not this one-time reload.
            await reload()
        }
        let deadline = Date().addingTimeInterval(Double(localPriorityPolicy.queueWaitMS) / 1000)
        var queued = false
        defer { if queued { localQueuedCount -= 1 } }
        while true {
            // Every outcome other than admission counts as declined.
            guard acceptsLocalRequests else {
                localUsage.requestsDeclined += 1
                return .unavailable
            }
            if lease.isPreempted {
                localUsage.requestsDeclined += 1
                return .preempted
            }
            if isCancelled() || Task.isCancelled {
                localUsage.requestsDeclined += 1
                return .cancelled
            }
            if cbAdmissionHold.active {
                localUsage.requestsDeclined += 1
                return .selfCheckAdmissionHold
            }
            if localRequestFits() {
                localLeases.append(lease)
                noteRealRequestStart()
                return .admitted(Date())
            }
            if !queued {
                guard localQueuedCount < LocalPriorityPolicy.maximumQueuedLocalRequests else {
                    localUsage.requestsDeclined += 1
                    return .preempted
                }
                localQueuedCount += 1
                queued = true
            }
            let now = Date()
            guard now < deadline else {
                localUsage.requestsDeclined += 1
                return .preempted
            }
            // Woken by any capacity change; the bounded fallback also covers
            // state transitions and client disconnects that send no wake.
            await waitForLocalCapacityChange(maxWait: min(deadline.timeIntervalSince(now), 0.25))
        }
    }

    private func waitForLocalCapacityChange(maxWait: TimeInterval) async {
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            localCapacityWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, maxWait) * 1_000_000_000))
                await self?.resumeLocalCapacityWaiter(id)
            }
        }
    }

    private func resumeLocalCapacityWaiter(_ id: UUID) {
        localCapacityWaiters.removeValue(forKey: id)?.resume()
    }

    private func wakeLocalCapacityWaiters() {
        let waiters = localCapacityWaiters
        localCapacityWaiters.removeAll()
        waiters.values.forEach { $0.resume() }
    }

    /// Idempotent: only the first call for an admitted lease counts.
    /// `succeeded` marks a completed request that has no `CompletionResult`
    /// (a token utility).
    func finishLocalRequest(
        _ lease: LocalPreemptionLease,
        completion: CompletionResult?,
        failed: Bool,
        succeeded: Bool = false
    ) {
        guard let index = localLeases.firstIndex(where: { $0 === lease }) else { return }
        localLeases.remove(at: index)
        localPreemptionScheduled.remove(lease.id)
        noteRealRequestEnd()
        localUsage.requestsTotal += 1
        if completion != nil || succeeded {
            localUsage.requestsCompleted += 1
            localUsage.promptTokensTotal += Int64(completion?.promptTokens ?? 0)
            localUsage.completionTokensTotal += Int64(completion?.completionTokens ?? 0)
        } else if lease.isPreempted {
            localUsage.requestsPreempted += 1
        } else if failed {
            localUsage.requestsFailed += 1
        } else {
            localUsage.requestsCancelled += 1
        }
        wakeLocalCapacityWaiters()
    }

    /// True while any buyer or local request holds runtime capacity. Internal
    /// work (idle prewarm, the continuous-batching self-check) yields to both;
    /// buyer-facing counters stay buyer-only.
    func hasInferenceWork() -> Bool {
        requestsInFlight > 0 || !localLeases.isEmpty || externalRequestsInFlight > 0
    }

    /// Buyer requests completed since start (#2530 item 2.4 re-measure trigger).
    func servedRequestsTotal() -> Int { requestsTotal }

    /// Buyers plus every admitted local request not yet preempted, over the
    /// served slots. Leases already scheduled for preemption still occupy
    /// their slots until their window ends.
    private func localExcess() -> Int {
        let slots = max(1, capacity.maxConcurrency)
        let active = localLeases.filter { !$0.isPreempted }
        return primaryInFlight + externalSlotsOccupied + active.count - slots
    }

    /// A buyer must never wait on local work: when buyers plus local
    /// requests exceed the served slots, preempt the newest local requests,
    /// each within the preemption window.
    private func enforceBuyerPriority() {
        let alreadyScheduled = localLeases.filter { localPreemptionScheduled.contains($0.id) && !$0.isPreempted }.count
        var excess = localExcess() - alreadyScheduled
        guard excess > 0 else { return }
        let windowMS = localPriorityPolicy.preemptionWindowMS
        let running = localLeases.filter { !localPreemptionScheduled.contains($0.id) && !$0.isPreempted }
        for lease in running.reversed() where excess > 0 {
            excess -= 1
            if windowMS <= 0 {
                lease.preempt()
            } else {
                localPreemptionScheduled.insert(lease.id)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(windowMS) * 1_000_000)
                    await self?.expirePreemptionWindow(lease)
                }
            }
        }
    }

    /// At the window's end, preempt only if buyers still need the slot: a
    /// buyer that finished inside the window leaves the local request alone.
    private func expirePreemptionWindow(_ lease: LocalPreemptionLease) {
        guard localPreemptionScheduled.remove(lease.id) != nil,
              localLeases.contains(where: { $0 === lease }) else { return }
        // While buyers still need slots, preempt the newest of this lease and
        // the leases already marked for preemption, so a buyer that left in
        // between never costs an older request its slot.
        while localExcess() > 0 {
            let candidates = localLeases.filter {
                !$0.isPreempted && ($0 === lease || localPreemptionScheduled.contains($0.id))
            }
            guard let newest = candidates.last else { return }
            localPreemptionScheduled.remove(newest.id)
            newest.preempt()
        }
    }

    /// #2772: while set, a language-model release for an operator pause holds
    /// local admission closed; a local request arriving then waits on the
    /// pause reload hook instead of being admitted onto weights going away.
    private var operatorPauseReleaseFence = false

    /// Closes local admission for an operator-pause model release, atomically
    /// with the check that no buyer, local or external work is in flight or
    /// queued. False, with nothing changed, when the release must wait.
    func beginOperatorPauseModelRelease() -> Bool {
        guard operatorPauseFence, !localCreativeHold, !restartDrainFence, !operatorPauseReleaseFence,
              !localAdmissionClosed, !hasInferenceWork(), localQueuedCount == 0 else { return false }
        operatorPauseReleaseFence = true
        localAdmissionClosed = true
        return true
    }

    func endOperatorPauseModelRelease() {
        guard operatorPauseReleaseFence else { return }
        operatorPauseReleaseFence = false
        localAdmissionClosed = restartDrainFence
        wakeLocalCapacityWaiters()
    }

    /// Reopens local admission after a process-exit or update drain that did
    /// not end the process.
    func reopenLocalAdmission() {
        guard !restartDrainFence else { return }
        localAdmissionClosed = false
    }

    /// Waits for buyer work to finish. `preemptingLocal` (process exit and
    /// update drains) also preempts local work and waits for it; an operator
    /// pause leaves local work running.
    func waitUntilDrained(timeoutSeconds: Int, preemptingLocal: Bool = false, cancellationAware: Bool = false) async -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(max(0, timeoutSeconds)))
        if preemptingLocal {
            localAdmissionClosed = true
            localLeases.forEach { $0.preempt() }
            wakeLocalCapacityWaiters()
        }
        while requestsInFlight > 0 || externalRequestsInFlight > 0 || (preemptingLocal && (!localLeases.isEmpty || localQueuedCount > 0)) {
            if Date() >= deadline || (cancellationAware && Task.isCancelled) {
                // A drain that timed out leaves the provider serving.
                if preemptingLocal { localAdmissionClosed = restartDrainFence }
                return false
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    func setNativeMTPAdmissionPending(_ pending: NativeMTPAdmissionPendingStatus?) {
        nativeMTPAdmissionPending = pending
    }

    enum RestartIdleWait: Sendable, Equatable {
        case idle
        case cancelled
        case expired
    }

    /// SPEC-048-R013: the wait before a native-MTP admission restart. Raises
    /// the restart fence (no `ready`, no reopened local admission), moves to
    /// `draining`, preempts local work as an update drain does, then waits
    /// for buyer and local work: a buyer request in flight is never cut.
    /// `drain_timeout_s` does not apply; `deadline` only bounds how long the
    /// provider stays out of routing behind a request that never ends. On
    /// `cancelled` and `expired` the fence is lowered and nothing was cut.
    func waitUntilIdleForRestart(
        deadline: Date? = nil,
        pollNanoseconds: UInt64 = NativeMTPAdmissionPickup.idlePollNanoseconds
    ) async -> RestartIdleWait {
        restartDrainFence = true
        if status == .ready || status == .busy || status == .degraded {
            transition(to: .draining, reason: NativeMTPAdmissionPickup.drainReason)
        }
        localAdmissionClosed = true
        localLeases.forEach { $0.preempt() }
        wakeLocalCapacityWaiters()
        while requestsInFlight > 0 || externalRequestsInFlight > 0 || !localLeases.isEmpty || localQueuedCount > 0 {
            if Task.isCancelled {
                lowerRestartDrainFence()
                return .cancelled
            }
            if let deadline, Date() >= deadline {
                lowerRestartDrainFence()
                return .expired
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
        return .idle
    }

    /// Ends an abandoned restart drain; the caller publishes the next state.
    func lowerRestartDrainFence() {
        restartDrainFence = false
        localAdmissionClosed = false
    }

    /// Raises the restart fence ahead of the first `draining` frame.
    func raiseRestartDrainFence() {
        restartDrainFence = true
    }

    func setExternalSlotsOccupied(_ count: Int, generation: UInt64? = nil) async {
        if let generation {
            guard generation > lastExternalSlotsGeneration else { return }
            lastExternalSlotsGeneration = generation
        }
        let clamped = max(0, count)
        guard externalSlotsOccupied != clamped else { return }
        externalSlotsOccupied = clamped
        await refreshAvailabilityState()
    }

    func syncRemoteRuntimeMetadata(
        modelID: String?,
        modelHash: String?,
        modelHashAlgorithm: String?,
        weightsManifestSHA256: String?,
        maxContextTokens: Int?,
        maxContextSource: MaxContextSource?,
        slotsTotal: Int?,
        specDecodeDraftModelID: String?,
        specDecodeNumDraftTokens: Int?,
        specDecodeGeneration: Int? = nil,
        modelLoaded: Bool,
        cbSelfCheckAdmissionHoldActive: Bool? = nil,
        cbSelfCheckAdmissionHoldExpectedEndAt: Date? = nil
    ) async {
        if let cbSelfCheckAdmissionHoldActive {
            if cbSelfCheckAdmissionHoldActive {
                if cbAdmissionHold.active {
                    if cbAdmissionHold.expectedEndAt != cbSelfCheckAdmissionHoldExpectedEndAt {
                        cbAdmissionHold.expectedEndAt = cbSelfCheckAdmissionHoldExpectedEndAt
                    }
                    pendingRemoteCBHold = nil
                } else {
                    pendingRemoteCBHold = (true, cbSelfCheckAdmissionHoldExpectedEndAt)
                }
            } else {
                pendingRemoteCBHold = nil
            }
        }
        var changed = false
        if let modelID, !modelID.isEmpty, self.modelID != modelID {
            self.modelID = modelID
            changed = true
        }
        if self.modelHash != modelHash {
            self.modelHash = modelHash
            changed = true
        }
        if self.modelHashAlgorithm != modelHashAlgorithm {
            self.modelHashAlgorithm = modelHashAlgorithm
            changed = true
        }
        if self.weightsManifestSHA256 != weightsManifestSHA256 {
            self.weightsManifestSHA256 = weightsManifestSHA256
            changed = true
        }
        if self.modelLoaded != modelLoaded {
            self.modelLoaded = modelLoaded
            changed = true
            if !modelLoaded {
                if status != .draining {
                    transition(to: .unavailable, reason: "remote_model_unloaded")
                    if !operatorPauseFence && !localCreativeHold && !restartDrainFence {
                        awaitingRemoteEngineLoad = true
                    }
                } else {
                    awaitingRemoteEngineLoad = false
                }
            } else if status == .unavailable, awaitingRemoteEngineLoad {
                transition(to: .ready, reason: "remote_model_loaded")
            }
            publishPreflightView()
        }
        let targetContext = maxContextTokens ?? capacity.maxContextTokens
        let targetSource = maxContextSource ?? capacity.maxContextSource
        let targetSlots = slotsTotal.map { max(1, $0) } ?? capacity.maxConcurrency
        if capacity.maxContextTokens != targetContext
            || capacity.maxContextSource != targetSource
            || capacity.maxConcurrency != targetSlots {
            capacity = ProviderCapacity(
                maxContextOverride: targetContext,
                maxConcurrencyOverride: targetSlots,
                throughputTPSEstimate: capacity.throughputTPSEstimate,
                maxContextSource: targetSource,
                throughputProbe: capacity.throughputProbe
            )
            changed = true
        }
        let normalizedDraft = modelLoaded ? Self.publicSpecDecodeDraftModelID(specDecodeDraftModelID) : nil
        let normalizedDraftTokens = (modelLoaded && normalizedDraft != nil) ? specDecodeNumDraftTokens : nil
        if self.specDecodeDraftModelID != normalizedDraft || self.specDecodeNumDraftTokens != normalizedDraftTokens {
            setSpecDecodeConfig(draftModelID: specDecodeDraftModelID, numDraftTokens: specDecodeNumDraftTokens)
            changed = true
        }
        if let specDecodeGeneration, self.specDecodeGeneration != specDecodeGeneration {
            self.specDecodeGeneration = specDecodeGeneration
            resetSpecDecodeWindow()
            changed = true
        }
        if let cbSelfCheckAdmissionHoldActive {
            if cbSelfCheckAdmissionHoldActive {
                if !cbAdmissionHold.active, modelLoaded, status == .ready || status == .busy {
                    changed = true
                }
            } else if cbAdmissionHold.active {
                await endSelfCheckAdmissionHold(outcome: "remote_engine_cleared")
                changed = false
            }
        }
        if changed {
            await refreshAvailabilityState()
        }
    }

    private func refreshAvailabilityState() async {
        guard modelLoaded, status == .ready || status == .busy else {
            return
        }
        if let pending = pendingRemoteCBHold, pending.active, !operatorPauseFence, !cbAdmissionHold.active {
            pendingRemoteCBHold = nil
            _ = await beginSelfCheckAdmissionHold(expectedEndAt: pending.expectedEndAt)
            return
        }
        await refreshThermalObservation()
        guard status == .ready || status == .busy, !firstTokenStallHold else {
            return
        }
        let held = cbAdmissionHold.active
        let capacityFull = held || primaryInFlight + externalSlotsOccupied >= capacity.maxConcurrency
        let nextState: ProviderHealthState = capacityFull ? .busy : .ready
        let reason = lastObservedThermalThrottle
            ? "thermal_throttled"
            : (held ? "cb_self_check_admission_hold" : (capacityFull ? "request_capacity_full" : "request_capacity_available"))
        let stateChanged = transition(to: nextState, reason: reason)
        let emittedState = lastObservedThermalThrottle ? .busy : nextState
        let slotsFree = (lastObservedThermalThrottle || held) ? 0 : max(0, capacity.maxConcurrency - primaryInFlight - externalSlotsOccupied)
        let baselineSlotsFree = pendingRequestCapacitySlotsFree ?? lastPublishedRequestCapacitySlotsFree
        let baselineSlotsTotal = pendingRequestCapacitySlotsTotal ?? lastPublishedRequestCapacitySlotsTotal
        let slotsChanged = baselineSlotsFree != slotsFree
            || baselineSlotsTotal != capacity.maxConcurrency
        if stateChanged || slotsChanged {
            pendingRequestCapacitySlotsFree = slotsFree
            pendingRequestCapacitySlotsTotal = capacity.maxConcurrency
            requestCapacityChangeHandler?(requestCapacityTransitionSnapshot(state: emittedState, reason: reason, slotsFree: slotsFree))
        }
    }

    private func refreshThermalObservation() async {
        let throttled = await thermalGate?.isThrottled() ?? false
        if throttled != lastObservedThermalThrottle {
            lastObservedThermalThrottle = throttled
            transitionID = UUID().uuidString.lowercased()
            transitionAt = Date()
            transitionReason = throttled ? "thermal_throttled" : "thermal_recovered"
        }
    }

    private func requestCapacityTransitionSnapshot(state: ProviderHealthState, reason: String, slotsFree: Int) -> RequestCapacityTransitionSnapshot {
        requestCapacityTransitionSequence += 1
        let avgLatency = windowRequests > 0 ? windowLatencyMS / Double(windowRequests) : nil
        let throughput = windowGenerationSeconds > 0 ? Double(windowCompletionTokens) / windowGenerationSeconds : nil
        return RequestCapacityTransitionSnapshot(
            sequence: requestCapacityTransitionSequence,
            state: state,
            reason: reason,
            observedAt: Date(),
            slotsFree: slotsFree,
            slotsTotal: capacity.maxConcurrency,
            requestsServedSinceLast: windowRequests,
            avgLatencyMSSinceLast: avgLatency,
            throughputTPSSinceLast: throughput
        )
    }

    /// Operator pause fence (#1880 audit R1). While set, no path inside this
    /// actor (model swap completion, request accounting, any setState caller)
    /// can make the provider ready or busy; only clearing the fence, which
    /// CoordinatorClient does on resume alone, re-opens routing.
    private(set) var operatorPauseFence = false
    private(set) var localCreativeHold = false
    /// #2772: reloads a language model released for an operator pause before
    /// a local request is admitted, so the Mac can still use its own model.
    private var operatorPauseLocalReloadHandler: (@Sendable () async -> Void)?

    func setOperatorPauseLocalReloadHandler(_ handler: (@Sendable () async -> Void)?) {
        operatorPauseLocalReloadHandler = handler
    }

    /// #2772: a local client discovering the model (Malibu chat polls
    /// `/v1/capabilities` while open) is local use of a paused provider. It
    /// keeps a loaded model from the idle release, and starts reloading a
    /// released one without holding the discovery response.
    func noteLocalModelInterest() {
        guard operatorPauseFence, !localCreativeHold else { return }
        lastActivityAt = Date()
        guard !modelLoaded || operatorPauseReleaseFence, !operatorPauseInterestReloadRunning,
              let reload = operatorPauseLocalReloadHandler else { return }
        // One reload at a time, however often clients poll.
        operatorPauseInterestReloadRunning = true
        Task { [weak self] in
            await reload()
            await self?.finishOperatorPauseInterestReload()
        }
    }

    private var operatorPauseInterestReloadRunning = false

    private func finishOperatorPauseInterestReload() {
        operatorPauseInterestReloadRunning = false
    }

    /// Host memory pressure as the kernel last reported it.
    nonisolated func currentMemoryPressure() -> ProviderMemoryPressure {
        memoryPressureProvider.currentMemoryPressure()
    }
    private var creativeHoldReleaseHandler: (@Sendable () async -> Void)?

    func setCreativeHoldReleaseHandler(_ handler: (@Sendable () async -> Void)?) {
        creativeHoldReleaseHandler = handler
    }

    func markLanguageUnloadedForCreativeHold(reason: String = "local_creative_hold") {
        modelLoaded = false
        transition(to: .unavailable, reason: reason)
    }

    func setLocalCreativeHold(_ held: Bool) async {
        let wasHeld = localCreativeHold
        localCreativeHold = held
        if held {
            transition(to: .unavailable, reason: "local_creative_hold")
            preemptAdmittedLocalWork()
        } else {
            if modelLoaded && !operatorPauseFence && status == .unavailable {
                transition(to: .ready, reason: "local_creative_hold_ended")
            } else if !modelLoaded && !operatorPauseFence && !restartDrainFence && status == .unavailable {
                awaitingRemoteEngineLoad = true
            }
            reopenLocalAdmission()
            wakeLocalCapacityWaiters()
            await refreshAvailabilityState()
            if wasHeld { await creativeHoldReleaseHandler?() }
        }
    }

    func localCreativeLanguageRestoredAfterRelease() async {
        guard modelLoaded, !localCreativeHold, !operatorPauseFence else { return }
        await creativeHoldReleaseHandler?()
    }

    @discardableResult
    private func activatePendingRemoteCBHoldStateOnlySync() -> Bool {
        guard !operatorPauseFence,
              !localCreativeHold,
              !restartDrainFence,
              modelLoaded,
              !cbAdmissionHold.active,
              let pending = pendingRemoteCBHold,
              pending.active else {
            return false
        }
        pendingRemoteCBHold = nil
        cbAdmissionHold.active = true
        cbAdmissionHoldArrivals = []
        cbAdmissionHold.startedAt = Date()
        cbAdmissionHold.expectedEndAt = pending.expectedEndAt
        cbAdmissionHold.holdsTotal += 1
        preemptAdmittedLocalWork()
        return true
    }

    func setOperatorPauseFence(_ paused: Bool) {
        operatorPauseFence = paused
        if paused {
            transition(to: .unavailable, reason: "operator_paused")
        } else if status == .ready || status == .busy {
            transition(to: status, reason: "operator_resumed")
        }
    }

    private func publishPreflightView() {
        preflightCell.publish(ProviderPreflightView(
            status: status,
            modelLoaded: modelLoaded,
            maxContextTokens: capacity.maxContextTokens
        ))
    }

    @discardableResult
    private func transition(to requestedState: ProviderHealthState, reason requestedReason: String) -> Bool {
        var newState = requestedState
        var reason = requestedReason
        var activatedPendingCBHold = false
        if requestedState == .ready || requestedState == .busy {
            if operatorPauseFence || localCreativeHold || restartDrainFence {
                awaitingRemoteEngineLoad = false
            } else if !modelLoaded {
                awaitingRemoteEngineLoad = true
            } else {
                awaitingRemoteEngineLoad = false
            }
        } else {
            awaitingRemoteEngineLoad = false
        }
        if (operatorPauseFence || localCreativeHold), newState == .ready || newState == .busy {
            newState = .unavailable
            reason = operatorPauseFence ? "operator_paused" : "local_creative_hold"
        }
        if !modelLoaded, newState == .ready || newState == .busy {
            newState = .unavailable
            reason = "model_not_loaded"
        }
        if restartDrainFence, newState == .ready || newState == .busy || newState == .degraded {
            newState = .draining
            reason = NativeMTPAdmissionPickup.drainReason
        }
        if newState == .ready || newState == .busy {
            if cbAdmissionHold.active {
                newState = .busy
                if reason != "thermal_throttled" {
                    reason = "cb_self_check_admission_hold"
                }
            } else if activatePendingRemoteCBHoldStateOnlySync() {
                activatedPendingCBHold = true
                newState = .busy
                if reason != "thermal_throttled" {
                    reason = "cb_self_check_admission_hold"
                }
            }
        }
        let stateChanged = status != newState
        if stateChanged {
            status = newState
            transitionID = UUID().uuidString.lowercased()
            transitionAt = Date()
            transitionReason = reason
        }
        if activatedPendingCBHold {
            pendingRequestCapacitySlotsFree = 0
            pendingRequestCapacitySlotsTotal = capacity.maxConcurrency
            requestCapacityChangeHandler?(
                requestCapacityTransitionSnapshot(
                    state: newState,
                    reason: reason,
                    slotsFree: 0
                )
            )
            if let observer = cbAdmissionHoldObserver {
                Task { await observer() }
            }
        }
        return stateChanged
    }

    /// "Today" counters roll over at 00:00 UTC, the same boundary the
    /// coordinator uses for USDC today, so requests and earnings agree.
    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static let recentRestartWindow: TimeInterval = 7 * 24 * 60 * 60
    static let recentRestartLimit = 512

    static func restarts(_ dates: [Date], within window: TimeInterval, of now: Date) -> [Date] {
        dates.filter { $0 <= now && now.timeIntervalSince($0) <= window }
    }

    private func rolloverDayCountersIfNeeded(now: Date = Date()) {
        let dayStart = Self.utcCalendar.startOfDay(for: now)
        guard dayStart > tokensTodayDayStart else { return }
        tokensTodayDayStart = dayStart
        requestsToday = 0
        inputTokensToday = 0
        outputTokensToday = 0
    }

    private func recordTokenUsage(promptTokens: Int, completionTokens: Int) {
        rolloverDayCountersIfNeeded()
        let input = Int64(max(0, promptTokens))
        let output = Int64(max(0, completionTokens))
        inputTokensToday += input
        outputTokensToday += output
        inputTokensAllTime += input
        outputTokensAllTime += output
    }

    private static func memoryRSSMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return max(0, Int(info.resident_size / 1_048_576))
    }

    static func publicSpecDecodeDraftModelID(_ modelID: String?) -> String? {
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if isPublicHuggingFaceModelID(raw) {
            return raw
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let canonical = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let prefix = digest.map { String(format: "%02x", $0) }.joined().prefix(32)
        return "local:\(prefix)"
    }

    private func bootstrapPersistedStats() {
        guard let statsStore, let persistedProviderID else { return }
        let now = Date()
        if let record = statsStore.load(), record.providerID == persistedProviderID {
            applyLoadedStats(record)
            restartCount = record.restartCount + 1
            recentRestartsAt = Array(
                (Self.restarts(record.recentRestartsAt ?? [], within: Self.recentRestartWindow, of: now) + [now])
                    .suffix(Self.recentRestartLimit)
            )
        } else {
            restartCount = 0
            recentRestartsAt = []
        }
        persistStats()
    }

    private func applyLoadedStats(_ record: ProviderStatsRecord) {
        requestsTotal = max(0, record.requestsTotal)
        requestsToday = max(0, record.requestsToday)
        tokensTodayDayStart = record.requestsTodayDayStart
        inputTokensToday = max(0, record.inputTokensToday)
        outputTokensToday = max(0, record.outputTokensToday)
        inputTokensAllTime = max(0, record.inputTokensAllTime)
        outputTokensAllTime = max(0, record.outputTokensAllTime)
        errorsTotal = max(0, record.errorsTotal)
        // Records written before #2029 kept a local-midnight day start. Their
        // daily counters cannot be split at the UTC boundary, so they restart
        // once rather than be shown as a UTC day they do not describe.
        if Self.utcCalendar.startOfDay(for: tokensTodayDayStart) != tokensTodayDayStart {
            tokensTodayDayStart = Self.utcCalendar.startOfDay(for: Date())
            requestsToday = 0
            inputTokensToday = 0
            outputTokensToday = 0
        }
        rolloverDayCountersIfNeeded()
    }

    private func persistStats(now: Date = Date()) {
        guard let statsStore, let persistedProviderID else { return }
        rolloverDayCountersIfNeeded(now: now)
        statsStore.save(
            ProviderStatsRecord(
                version: ProviderStatsRecord.currentVersion,
                providerID: persistedProviderID,
                requestsTotal: requestsTotal,
                requestsToday: requestsToday,
                requestsTodayDayStart: tokensTodayDayStart,
                inputTokensToday: inputTokensToday,
                outputTokensToday: outputTokensToday,
                inputTokensAllTime: inputTokensAllTime,
                outputTokensAllTime: outputTokensAllTime,
                errorsTotal: errorsTotal,
                restartCount: restartCount,
                updatedAt: now,
                recentRestartsAt: recentRestartsAt
            )
        )
    }

    private static func isPublicHuggingFaceModelID(_ value: String) -> Bool {
        guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil else {
            return false
        }
        let expanded = (value as NSString).expandingTildeInPath
        return !expanded.hasPrefix("/")
            && !expanded.hasPrefix(".")
            && !FileManager.default.fileExists(atPath: expanded)
    }
}
