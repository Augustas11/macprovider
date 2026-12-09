import Foundation
import MacProviderCore
import Darwin
import CryptoKit

protocol ProviderWebSocketTask: AnyObject, Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    var closeCodeRawValueForDiagnostics: Int? { get }
    var closeReasonTextForDiagnostics: String? { get }
}

// M1-1 follow-up (codex security audit 2026-06-11): refuse HTTP redirects
// on the provider WS connect so the Authorization: Bearer <token> header
// cannot leak to an attacker-controlled redirect target. The default
// URLSession.shared follows redirects with the credential headers attached.
// We install this delegate on a dedicated session via providerWebSocketSession
// so the same isolation holds across reconnects.
final class NoRedirectURLSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        CoordinatorClient.keepaliveDebug("ws_redirect_refused status=\(response.statusCode)")
        completionHandler(nil)
    }
}

// providerWebSocketSession is the dedicated URLSession used by the default
// webSocketFactory. URLSession retains its delegate until invalidated, so we
// keep a process-wide singleton rather than leaking one session per connect.
private let providerWebSocketSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpShouldUsePipelining = false
    config.httpAdditionalHeaders = nil
    return URLSession(
        configuration: config,
        delegate: NoRedirectURLSessionDelegate(),
        delegateQueue: nil
    )
}()

// SPEC-001-R012: the coordinator-to-provider WebSocket message limit. A
// URLSessionWebSocketTask fails the whole task on one message over its
// maximumMessageSize (NSPOSIXErrorDomain 40, close 1009), and Foundation's
// default is 1 MiB, which a large prompt's sealed inference_request exceeds.
// The provider raises the limit and advertises it in
// auth_request.tier2_capabilities.ws_max_message_bytes; the coordinator never
// writes a larger frame to this session.
let coordinatorWebSocketMaximumMessageBytes = 64 * 1024 * 1024

func makeCoordinatorWebSocketTask(
    _ request: URLRequest,
    maximumMessageSize: Int = coordinatorWebSocketMaximumMessageBytes
) -> URLSessionWebSocketTask {
    let task = providerWebSocketSession.webSocketTask(with: request)
    task.maximumMessageSize = maximumMessageSize
    return task
}

/// Largest coordinator handshake message (auth_challenge, auth_response)
/// parsed before the session is accepted: Foundation's former default.
let coordinatorHandshakeMaximumMessageBytes = 1024 * 1024

/// Received-but-unhandled coordinator message budget (four maximum-size
/// messages).
let coordinatorInboundBacklogLimitBytes = 4 * coordinatorWebSocketMaximumMessageBytes

struct CoordinatorInboundBacklogExceeded: Error, CustomStringConvertible, Equatable {
    let limitBytes: Int

    var description: String {
        "coordinator inbound backlog exceeded \(limitBytes) bytes"
    }
}

/// Preflight acks the receive loop may have in flight on the fast path at
/// once. Past this, preflight frames take the ordinary byte-budgeted inbox,
/// so a peer flooding preflight while egress is stalled cannot pile up
/// unbounded ack tasks (SPEC-001-R012 still bounds everything else).
let coordinatorPreflightFastPathLimit = 16

/// Uptime of the last frame the receive task took off the socket. The
/// receive task stamps it without touching the client actor, so frames it
/// answers itself (preflight) still count as coordinator liveness.
final class CoordinatorInboundLiveness: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 0

    func stamp() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        nanoseconds = now
        lock.unlock()
    }

    /// Test seam: backdates the stamp with the heartbeat success.
    func set(_ value: UInt64) {
        lock.lock()
        nanoseconds = value
        lock.unlock()
    }

    var lastNanoseconds: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return nanoseconds
    }
}

/// Count of fast-path preflight acks not yet sent.
final class CoordinatorInflightCounter: @unchecked Sendable {
    let limit: Int
    private let lock = NSLock()
    private var count = 0

    init(limit: Int) {
        self.limit = limit
    }

    /// Takes a slot; false when `limit` acks are already in flight.
    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count < limit else { return false }
        count += 1
        return true
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        count = max(0, count - 1)
    }

    var inFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Byte count of received coordinator messages not yet handled.
final class CoordinatorInboundBacklog: @unchecked Sendable {
    let limitBytes: Int
    private let lock = NSLock()
    private var bytes = 0

    init(limitBytes: Int) {
        self.limitBytes = limitBytes
    }

    /// Adds a received message; false when the backlog would exceed the limit.
    func add(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard bytes + count <= limitBytes else { return false }
        bytes += count
        return true
    }

    func remove(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        bytes = max(0, bytes - count)
    }

    var pendingBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }

    static func byteCount(of message: URLSessionWebSocketTask.Message) -> Int {
        switch message {
        case .string(let text):
            return text.utf8.count
        case .data(let data):
            return data.count
        @unknown default:
            return 0
        }
    }
}

extension URLSessionWebSocketTask: ProviderWebSocketTask {
    var closeCodeRawValueForDiagnostics: Int? {
        let rawValue = closeCode.rawValue
        return rawValue == URLSessionWebSocketTask.CloseCode.invalid.rawValue ? nil : rawValue
    }

    var closeReasonTextForDiagnostics: String? {
        closeReason.flatMap { String(data: $0, encoding: .utf8) }
    }
}

protocol ReceiptKeyRotatingCoordinatorClient: Sendable {
    func reconnectWithNewKey(
        _ newKey: Curve25519.Signing.PrivateKey,
        commitKey: @escaping @Sendable () async throws -> Void
    ) async throws
}

// Issue #189: heartbeat send wedged at the URLSession layer (TCP socket
// half-open or App Nap-starved task). The keepalive loop bounds each
// sendHeartbeat() with this timeout; a timeout throw routes to the
// existing closeWebSocketAfterKeepaliveFailure() → runReconnectLoop path.
struct CoordinatorHeartbeatSendTimeout: Error, CustomStringConvertible, Equatable {
    let timeoutSeconds: Double

    var description: String {
        String(format: "coordinator heartbeat send timed out after %.1fs", timeoutSeconds)
    }
}

struct CoordinatorCapacityStateUpdateTimeout: Error, CustomStringConvertible, Equatable {
    let timeoutSeconds: Double

    var description: String {
        String(format: "coordinator capacity state_update send timed out after %.1fs", timeoutSeconds)
    }
}

struct CoordinatorReceiptRotationTimeout: Error, CustomStringConvertible, Equatable {
    let timeoutSeconds: Double

    var description: String {
        String(format: "receipt key rotation timed out after %.1fs", timeoutSeconds)
    }
}

struct CoordinatorReceiptRotationInProgress: Error, CustomStringConvertible, Equatable {
    var description: String {
        "receipt key rotation already in progress"
    }
}

struct CoordinatorReceiptRotationCommittedRecoveryFailed: Error, CustomStringConvertible, Equatable {
    let underlying: String

    var description: String {
        "receipt key rotation committed locally, but coordinator publication recovery failed: \(underlying)"
    }
}

protocol ProviderSleepAssertion: AnyObject, Sendable {
    func stop()
}

final class CaffeinateSleepAssertion: ProviderSleepAssertion, @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    private init(process: Process) {
        self.process = process
    }

    /// Keeps the Mac awake and reachable (idle, disk and AC system sleep)
    /// while connected. Deliberately omits `-d` and `-u`: serving needs
    /// neither the display on nor a user-activity claim, and on a laptop
    /// `-u` turns the display back on and keeps it lit for as long as the
    /// provider is connected, even with no jobs.
    static func arguments(watchingPID pid: pid_t) -> [String] {
        ["-ims", "-w", String(pid)]
    }

    static func start() -> CaffeinateSleepAssertion? {
        let path = "/usr/bin/caffeinate"
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments(watchingPID: getpid())
        do {
            try process.run()
            return CaffeinateSleepAssertion(process: process)
        } catch {
            CoordinatorClient.keepaliveDebug("sleep_assertion_start_failed error=\(error)")
            return nil
        }
    }

    func stop() {
        lock.lock()
        let running = process
        process = nil
        lock.unlock()
        running?.terminate()
    }
}

actor CoordinatorClient {
    typealias SendOverride = @Sendable (sending [String: Any]) async throws -> Void
    typealias CoordinatorReadiness = @Sendable (
        String,
        String,
        CoordinatorReadinessClient.ExpectedCatalogEnvelope
    ) async -> CoordinatorReadinessClient.Readiness
    typealias CatalogArtifactIdentity = @Sendable (String?) async -> String?
    /// SPEC-023-R010 / AC-CAT-22 (#1705): re-runs the serve-start signed catalog
    /// fetch and returns a hello envelope for the row this process already
    /// serves, or nil when no live verified same-row document is available.
    typealias CatalogEnvelopeRefresher = @Sendable () async -> CatalogEnvelope?
    typealias NativeMTPCanaryExecutor = @Sendable (NativeMTPCanaryRequestPayload) async -> NativeMTPCanaryResultPayload
    typealias NativeMTPTupleDisableHandler = @Sendable (NativeMTPTupleDisablePayload) async -> Void
    /// Restores a tuple parked after a coordinator `bank_mismatch` so it can be
    /// offered again, after the runtime re-checked its revocation state.
    typealias NativeMTPTupleRestoreHandler = @Sendable (NativeMTPPublishedTupleOffer) async -> NativeMTPTupleRestoreOutcome
    /// SHA-256 of the self-test bank the coordinator serves now, or nil.
    typealias NativeMTPServedBankDigest = @Sendable () async -> String?
    /// SPEC-036 FR-21 teacher-forced scoring job. Nil when this runtime cannot
    /// score; the capability is then not advertised.
    typealias ComputeScoreExecutor = @Sendable (ComputeScoreProtocol.Request) async -> ComputeScoreProtocol.Result

    struct CatalogEnvelope: Sendable, Equatable {
        let releaseID: String
        let policyVersion: String
        let candidateSHA256: String
        let signerKeyID: String
        let rowIdentity: String
        let modelSHA256: String
    }

    struct NativeMTPRuntimeTuplePayload: Sendable, Equatable {
        let modelID: String
        let modelHash: String
        let modelHashAlgorithm: String
        let providerRevision: String
        let runtimeRevision: String
        let tokenizerDigest: String
        let artifactDigest: String
        let manifestDigest: String
        let sidecarDigest: String
        let providerBinarySHA256: String
        let runtimeCDHash: String
        let cacheNamespace: String
        let stateDigest: String
        let proposalDepth: Int

        var wireObject: [String: Any] {
            [
                "model_id": modelID,
                "model_hash": modelHash,
                "model_hash_algorithm": modelHashAlgorithm,
                "provider_revision": providerRevision,
                "runtime_revision": runtimeRevision,
                "tokenizer_digest": tokenizerDigest,
                "artifact_digest": artifactDigest,
                "manifest_digest": manifestDigest,
                "sidecar_digest": sidecarDigest,
                "provider_binary_sha256": providerBinarySHA256,
                "runtime_cdhash": runtimeCDHash,
                "cache_namespace": cacheNamespace,
                "state_digest": stateDigest,
                "proposal_depth": proposalDepth,
            ]
        }

        init(
            modelID: String,
            modelHash: String,
            modelHashAlgorithm: String,
            providerRevision: String,
            runtimeRevision: String,
            tokenizerDigest: String,
            artifactDigest: String,
            manifestDigest: String,
            sidecarDigest: String,
            providerBinarySHA256: String,
            runtimeCDHash: String,
            cacheNamespace: String,
            stateDigest: String,
            proposalDepth: Int
        ) {
            self.modelID = modelID
            self.modelHash = modelHash
            self.modelHashAlgorithm = modelHashAlgorithm
            self.providerRevision = providerRevision
            self.runtimeRevision = runtimeRevision
            self.tokenizerDigest = tokenizerDigest
            self.artifactDigest = artifactDigest
            self.manifestDigest = manifestDigest
            self.sidecarDigest = sidecarDigest
            self.providerBinarySHA256 = providerBinarySHA256
            self.runtimeCDHash = runtimeCDHash
            self.cacheNamespace = cacheNamespace
            self.stateDigest = stateDigest
            self.proposalDepth = proposalDepth
        }

        init(_ tuple: NativeMTPPublishedRuntimeTuple, providerRevision: String, runtimeRevision: String) {
            self.init(
                modelID: tuple.modelID,
                modelHash: tuple.modelHash,
                modelHashAlgorithm: tuple.modelHashAlgorithm,
                providerRevision: providerRevision,
                runtimeRevision: runtimeRevision,
                tokenizerDigest: tuple.tokenizerDigest,
                artifactDigest: tuple.artifactDigest,
                manifestDigest: tuple.manifestDigest,
                sidecarDigest: tuple.sidecarDigest,
                providerBinarySHA256: tuple.providerBinarySHA256,
                runtimeCDHash: tuple.runtimeCDHash,
                cacheNamespace: tuple.cacheNamespace,
                stateDigest: tuple.stateDigest,
                proposalDepth: tuple.proposalDepth
            )
        }
    }

    struct NativeMTPCanaryRequestPayload: Sendable, Equatable {
        let requestID: String
        let providerID: String
        let assignedID: String
        let modelID: String
        let modelHash: String
        let modelHashAlgorithm: String
        let providerRevision: String
        let runtimeRevision: String
        let targetGeneration: UInt64
        let tokenizerDigest: String
        let artifactDigest: String
        let manifestDigest: String
        let sidecarDigest: String
        let providerBinarySHA256: String
        let runtimeCDHash: String
        let cacheNamespace: String
        let stateDigest: String
        let runtimeTuple: NativeMTPRuntimeTuplePayload
        let challengeID: String
        let challengeCorpusSHA256: String
        let challengeBankSHA256: String
        let nativeMTPAdmissionTupleSHA256: String
        let servedSnapshotID: String
        let nativeMTPRuntimeTupleSHA256: String
        let expectedTokenIDSHA256: String
        let expectedTerminalReason: String
        let expectedCounters: NativeMTPCanaryCountersPayload
        let expectedCommittedStateSHA256: String
        let nonce: String
        let requestDigest: String
        let issuedAt: String
        let expiresAt: String
        let promptTokenIDs: [Int]
        let maxCompletionTokens: Int
        let proposalDepth: Int
    }

    struct NativeMTPCanaryCountersPayload: Sendable, Equatable {
        let acceptedTokens: UInt64
        let rejectedTokens: UInt64
        let bonusTokens: UInt64
        let committedTokens: UInt64

        var wireObject: [String: Any] {
            [
                "accepted": NSNumber(value: acceptedTokens),
                "rejected": NSNumber(value: rejectedTokens),
                "bonus": NSNumber(value: bonusTokens),
                "committed": NSNumber(value: committedTokens),
            ]
        }
    }

    struct NativeMTPCanaryResultPayload: Sendable, Equatable {
        let requestID: String
        let providerID: String
        let assignedID: String
        let requestDigest: String
        let resultDigest: String
        let targetGeneration: UInt64
        let providerRevision: String
        let runtimeRevision: String
        let challengeID: String
        let challengeBankSHA256: String
        let nonce: String
        let nativeMTPRuntimeTupleSHA256: String
        let expectedTokenIDSHA256: String
        let actualTokenIDSHA256: String
        let terminalReason: String
        let counters: NativeMTPCanaryCountersPayload
        let committedStateSHA256: String
        let actualDecodePath: String
        let fallbackUsed: Bool
        let runtimeTuple: NativeMTPRuntimeTuplePayload
        let diagnostic: String?

        var wireObject: [String: Any] {
            var object: [String: Any] = [
                "type": "native_mtp_canary_result_v1",
                "version": 1,
                "request_id": requestID,
                "provider_id": providerID,
                "assigned_id": assignedID,
                "request_digest": requestDigest,
                "result_digest": resultDigest,
                "target_generation": NSNumber(value: targetGeneration),
                "provider_revision": providerRevision,
                "runtime_revision": runtimeRevision,
                "challenge_id": challengeID,
                "challenge_bank_sha256": challengeBankSHA256,
                "nonce": nonce,
                "native_mtp_runtime_tuple_sha256": nativeMTPRuntimeTupleSHA256,
                "expected_token_id_sha256": expectedTokenIDSHA256,
                "actual_token_id_sha256": actualTokenIDSHA256,
                "terminal_reason": terminalReason,
                "counters": counters.wireObject,
                "committed_state_sha256": committedStateSHA256,
                "actual_decode_path": actualDecodePath,
                "fallback_used": fallbackUsed,
                "runtime_tuple": runtimeTuple.wireObject,
            ]
            if let diagnostic {
                object["diagnostic"] = diagnostic
            }
            return object
        }
    }

    struct NativeMTPTupleOfferPayload: Sendable, Equatable {
        let providerID: String
        let assignedID: String
        let targetGeneration: UInt64
        let providerRevision: String
        let runtimeRevision: String
        let runtimeTuple: NativeMTPRuntimeTuplePayload
        let nativeMTPAdmissionTupleSHA256: String
        let servedSnapshotID: String
        let nativeMTPRuntimeTupleSHA256: String
        let sidecarDigest: String
        let challengeBankReleaseID: String
        let challengeBankSHA256: String
        let challengeCorpusSHA256: String
        let selftestProfile: String
        let selftestPassDigest: String
        let selftestObservedAt: String

        var wireObject: [String: Any] {
            [
                "type": "native_mtp_tuple_offer_v1",
                "version": 1,
                "provider_id": providerID,
                "assigned_id": assignedID,
                "target_generation": NSNumber(value: targetGeneration),
                "provider_revision": providerRevision,
                "runtime_revision": runtimeRevision,
                "runtime_tuple": runtimeTuple.wireObject,
                "native_mtp_admission_tuple_sha256": nativeMTPAdmissionTupleSHA256,
                "served_snapshot_id": servedSnapshotID,
                "native_mtp_runtime_tuple_sha256": nativeMTPRuntimeTupleSHA256,
                "sidecar_digest": sidecarDigest,
                "challenge_bank_release_id": challengeBankReleaseID,
                "challenge_bank_sha256": challengeBankSHA256,
                "challenge_corpus_sha256": challengeCorpusSHA256,
                "selftest_profile": selftestProfile,
                "selftest_pass_digest": selftestPassDigest,
                "selftest_observed_at": selftestObservedAt,
            ]
        }
    }

    struct NativeMTPTupleDisablePayload: Sendable, Equatable {
        let providerID: String
        let assignedID: String
        let targetGeneration: UInt64
        let nativeMTPAdmissionTupleSHA256: String
        let servedSnapshotID: String
        let nativeMTPRuntimeTupleSHA256: String
        let reason: String
        let nonce: String
        let issuedAt: String
        let requestDigest: String
    }
    typealias InstalledCompatibilityManifest = @Sendable (URL, String) -> CompatibilitySetManifest?
    typealias ReloadHelperFence = @Sendable () throws -> Void

    static let binaryVersion = "1.8.328"
    private static let keepaliveDebugEnabled = ProcessInfo.processInfo.environment["MACPROVIDER_KEEPALIVE_DEBUG"] == "1"
    private static let admissionCanaryHeartbeatOverridePathEnv = "MACPROVIDER_CANARY_HEARTBEAT_OVERRIDE_PATH"
    private static let admissionCanaryCoordinatorHostEnv = "MACPROVIDER_CANARY_COORDINATOR_HOST"
    private static let productionCoordinatorHosts: Set<String> = ["coordinator.malibu.tech"]

    private let coordinatorURL: URL
    private let appConfig: AppConfig
    private let providerStatus: ProviderStatus
    private let drainTimeoutSeconds: Int
    private let providerID: String
    private let endpointURL: String?
    private let wsTunneledMode: Bool
    /// The runtime the process booted with. The relay keeps its boot
    /// identity for it (SPEC-001-R016 routing).
    private let bootModelRuntime: any ModelRuntimeServing
    /// SPEC-001-R016 warm set. Nil serves every request on `modelRuntime`.
    private let warmModels: (any WarmModelRouting)?
    /// The `supported_models` the current session's handshake declared:
    /// the v2 `auth_request` list, or empty after a legacy `hello`, which
    /// declares none. `warm_models` never names a model outside it
    /// (SPEC-002-R011 rejects such a frame whole).
    private var warmModelsSessionModels: [String]?
    /// SPEC-001-R018: the measured GPU contention the `warm_models`
    /// estimates are scaled by.
    private var warmSetContention: @Sendable () -> WarmSetContentionWindow? = { WarmSetContentionMeter.shared.window() }
    /// The current primary: what every top-level handshake and heartbeat
    /// field describes. A promotion (SPEC-011 R-3.10.3) moves it off the
    /// boot runtime.
    private var modelRuntime: any ModelRuntimeServing {
        warmModels?.primaryServingRuntime() ?? bootModelRuntime
    }
    /// The runtime of the member `snapshot` names primary: what a
    /// handshake or heartbeat built from that snapshot describes at the top
    /// level. The table marks a promoted member primary a few awaits before
    /// the provider status does; reading both through the snapshot keeps
    /// the top-level fields and `warm_models` on one primary.
    private func topLevelRuntime(for snapshot: ProviderSnapshot) -> any ModelRuntimeServing {
        snapshot.primaryWarmMemberKey.flatMap { warmModels?.servingRuntime(memberKey: $0) } ?? modelRuntime
    }
    /// Non-nil only for non-MLX serving runtimes (SPEC-046 loopback adapters,
    /// e.g. `ollama_loopback`); emitted as the `runtime_source` hello field.
    private let runtimeSource: String?

    /// True when `value` is a SPEC-046 BYOM loopback adapter's hello
    /// `runtime_source`. These serve non-catalog models by design, so they
    /// carry no signed catalog serving-capability envelope and must not be
    /// held to the catalog buyer-serving readiness contract (see the
    /// serve-flap hold in the post-auth path). Mirrors the coordinator's
    /// `isBYOMLoopbackRuntimeSource` vocabulary.
    static func isBYOMLoopbackRuntimeSource(_ value: String?) -> Bool {
        switch value {
        case "ollama_loopback", "lmstudio_loopback", "llamacpp_loopback", "openai_compatible_loopback", "mlxlm_loopback", "omlx_loopback":
            return true
        default:
            return false
        }
    }
    private let loadedModelID: String?
    private let maxBodyBytes: Int
    private let maxActiveRequests: Int
    private let supportedModels: [String]?
    private let catalogModelIDForCoordinator: String?
    /// #1816: the configured SPEC-042-R015 `pool_model_id`. A relay request
    /// alias only; never advertised as the hello model id.
    private let poolModelIDAlias: String?
    private let publishesSupportedModels: Bool
    private let warmSwapEnabled: Bool
    private let hardwareSummary: [String: Any]?
    private var providerReceiptPublicKey: String?
    private var providerAdmissionPublicKey: String?
    private var providerAdmissionNextPublicKey: String?
    private var providerAdmissionRecovery: Bool
    private var lastAdmissionProofPublicKey: String?
    private let commitAdmissionIdentityPublicKey: (@Sendable (Data, Date?) throws -> Void)?
    private let receiptBuilder: ReceiptBuilder?
    private var receiptRotationInFlight = false
    private let reconnectGraceNanoseconds: UInt64
    private let reconnectInitialBackoffNanoseconds: UInt64
    private let receiptKeyRotationTimeoutNanoseconds: UInt64
    private let connectAndRunOverride: (@Sendable () async throws -> Void)?
    private let attestationGenerator: Tier2AttestationTokenGenerating
    // SE liveness challenge signing (Phase 1, Track P1-C).
    // Nil until first challenge except isolated privacy-lab launches, which bind
    // liveness to the same scoped signer used for privacy posture and Tier2.
    // Tests inject a SELivenessTestSigning double via the init parameter.
    private var seLivenessSigner: (any SELivenessSigning)?
    private let privacySESigner: (any SEBlobSigner)?
    private let privacyLabIdentityScope: PrivacyLabIdentityScope?
    // M1-1 / XSEC-1: the factory now takes a URLRequest so the binary can
    // attach an Authorization: Bearer header when a provider token is
    // configured. The header is required when the coordinator runs with
    // auth.require_provider_tokens=true (the production posture per
    // SPEC-001). The factory signature change is intentional — keeping
    // it URL-only would require a parallel header-injection seam.
    private let webSocketFactory: @Sendable (URLRequest) -> ProviderWebSocketTask
    // SPEC-003 v0.8 FR-C9.3 — was `let` pre-v0.8, now `var` so a
    // self-minted provisional token from acceptCoordinatorSession can be
    // adopted in-process without waiting for a binary restart. Actor
    // isolation makes the mutation race-free.
    private var providerToken: String?
    // SPEC-003 v0.8 FR-C9.3 — captured at init so the persist hook in
    // acceptCoordinatorSession knows where to write the new token
    // without taking another dependency on the loader.
    private let configPath: String
    private let providerCredentialStore: any ProviderCredentialStoring
    private let providerCredentialSource: ProviderCredentialStatus.Source
    private let credentialStatusRuntime: ProviderCredentialStatusRuntime
    private let admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime
    private let sleepAssertionFactory: @Sendable () -> ProviderSleepAssertion?
    private let pairingController: PairingController
    private struct PendingAEADRekey {
        let rekeyID: String
        let assignedID: String
        let oldKID: String
        let coordinatorPublicKey: String
        let providerPublicKey: String
        let selectedAEAD: String
        let expiresAtRaw: String
        let expiresAt: Date
        let session: Tier2ProviderSession
    }

    private var inferenceRelay: InferenceRelay?
    private let localUsageStore: LocalUsageStore?
    private let ehbpIdentity: EHBPServerIdentity
    private static let fleetConversationCacheAuthority = FleetConversationCacheAuthority()
    private let fleetConversationCacheAuthorityOverride: FleetConversationCacheAuthority?
    private var localFleetConversationCacheAuthority: FleetConversationCacheAuthority {
        fleetConversationCacheAuthorityOverride ?? Self.fleetConversationCacheAuthority
    }
    private let relayBlindRuntime: RelayBlindProviderRuntime?
    private let privacyPostureProbe: (any PrivacyPostureProbe)?
    private let privacyPostureResponder: PrivacyPostureResponder?
    private let privacyAdditionalEligibilityCheck: (@Sendable () -> Bool)?
    /// SPEC-049-R035: Malibu.app's local attestor for code-bound postures.
    private let privacyCodeBoundAttestors: [any PrivacyCodeBoundAttesting]
    private var tier2Session: Tier2ProviderSession?
    private var pendingAEADRekey: PendingAEADRekey?
    private var preparingAEADRekeyID: String?
    private var inBandAEADRekeyEnabled = false
    private var autoupdateTrustState = AutoUpdateTrustState(
        v2Accepted: false,
        tier: nil,
        encryptedLegValid: false,
        attestationRequired: false,
        attestationSatisfied: false,
        tokenConfigured: false,
        tokenValidated: false,
        bearerlessDuplicate: false,
        connected: false
    )
    private var autoupdateCoordinatorPayload: [String: Any] = [:]
    private var autoupdateCoordinatorPayloadIsV2 = false
    private var autoupdateAssignedProviderTokenAdopted = false
    private var autoupdateDemotionReason: String?
    private var autoupdateDisabledForSessionReason: String?
    private var autoupdateDrainExtensions = false
    private var autoupdateAttemptedTargets = Set<String>()
    private var lastSignedRecoveryDiscoveryAttempt: Date?
    // SPEC-020-R005: consecutive coordinator-recommendation forward-progress
    // failure counter for the current recommendation identity. Drives accepted-
    // but-stuck session recovery via the signed rail once it reaches threshold.
    private var acceptedSessionRecoveryTracker = AcceptedSessionRecoveryTracker()
    // SPEC-020-R005: the raw coordinator recommendation for the current accepted
    // session, retained so the periodic heartbeat tick can re-observe a stuck
    // recommendation and accumulate the counter across ticks (the recommendation
    // is otherwise evaluated only once at session acceptance). Cleared when the
    // session resets.
    private var currentCoordinatorRecommendation: String?
    private var acceptedRecoveryReobservationInFlight = false
    private var acceptedRecoveryReobservationTask: Task<Void, Never>?
    private var acceptedRecoveryReobservationGeneration: UInt64 = 0
    private var lastAcceptedRecoveryReobservation: Date?
    // SPEC-020-R005 (re-audit HIGH-1): the normalized identity of the coordinator
    // recommendation whose PRIMARY (mutating) rail is currently in flight. The
    // pure re-observation path skips entirely while this is set for its identity,
    // so an observation can never race the primary rail or be misclassified.
    private var coordinatorRecommendationInFlightIdentity: String?
    // SPEC-020-R005 (round-4 HIGH-2): monotonically bumped whenever the coordinator
    // recommendation context changes (compat-set target reassigned, or the session
    // reset). An outcome computed against a captured generation is DISCARDED if the
    // generation has advanced by the time it resolves, so a re-entrant
    // disconnect/reconnect or changed payload can never fold a stale outcome into
    // the wrong identity's counter.
    private var coordinatorRecommendationGeneration = 0
    private var signedRecoveryInvocationStubbedForTest = false
    #if DEBUG
    private var signedRecoveryTestHook: (@Sendable () async -> Void)?
    // Test-only trust override, compiled out of release builds so it can never
    // bypass the real autoupdate trust gate in production.
    private var autoupdateTrustOverrideForTest: (@Sendable () -> AutoUpdateTrustState)?
    // Test-only headless-topology override so consumer-path R005 re-observation
    // tests do not depend on the host's real launchd/manifest state. Compiled out
    // of release builds.
    private var headlessTopologyOverrideForTest: (@Sendable () -> Bool)?
    #endif
    private var testSignedRecoveryInvocationCount = 0
    private var testLastSignedRecoveryWasAcceptedRecovery: Bool?
    private var recommendedCompatibilitySetID: String?
    /// SPEC-020-R007: set only for an accepted session whose ack revoked this
    /// exact build; cleared with the recommendation on every session change.
    private var coordinatorRevocationNotice: CoordinatorRevocationNotice?
    /// One successful `/healthz` fill for a non-revoked update-only session.
    /// A failed fetch leaves this false so the next poll retries once.
    private var updateOnlyHealthzRead = false
    /// SPEC-020-R007: retries the recommendation of a held revoked session once
    /// its per-target cooldown expires; cancelled on every session change.
    private var revokedSessionRetryTask: Task<Void, Never>?
    /// Bumped by every connection teardown; a stale restore compares it so it
    /// never tears down a newer connection's state.
    private var connectionEpoch: UInt64 = 0
    private var webSocket: ProviderWebSocketTask?
    private var coordinatorSessionAccepted = false
    private var acceptedSessionCount: UInt64 = 0
    private var runTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    // Stale heartbeats first request a reconnect. Process exit is reserved for
    // local receive/cleanup work that cannot unwind after socket cancellation.
    private var heartbeatWatchdogTask: Task<Void, Never>?
    private var heartbeatWatchdogGeneration: UInt64 = 0
    private var heartbeatRecoveryStartedNanoseconds: UInt64?
    /// Once a signal owns process exit, no liveness recovery may replace it.
    private var signalShutdownStarted = false
    /// SPEC-047-R003(iv) hold: polls readiness for an accepted session whose
    /// buyer serving the coordinator is holding on a pending BYOM admission.
    private var admissionPendingReadinessWatchTask: Task<Void, Never>?
    /// The coordinator hold the accepted session is held through: a pending
    /// BYOM admission, or (SPEC-001 v1.9.21) missing network catalog material.
    /// Like every accepted session, this hold reconnects without restarting
    /// the process when coordinator transport liveness is lost.
    private var activeBuyerServingHold: CoordinatorReadinessClient.BuyerServingHold?
    /// Issue #2497: when an unconfirmed readiness read first deferred its
    /// reconnect because requests were in flight; nil when none is deferred.
    private var readinessReconnectDeferredSince: Date?
    /// Longest a reconnect waits for in-flight requests (#2497): past it the
    /// socket closes even with requests running, so a coordinator that keeps
    /// routing to an unconfirmed session cannot hold it open forever.
    static let readinessReconnectInFlightDeferralLimitSeconds: TimeInterval = 900
    private var admissionPendingHoldActive: Bool { activeBuyerServingHold != nil }
    private var lastHeartbeatSuccessNanoseconds: UInt64 = 0
    private let inboundLiveness = CoordinatorInboundLiveness()
    private let watchdogExitHook: @Sendable (String) -> Void
    private var swapHeartbeatTask: Task<Void, Never>?
    private var sleepAssertion: ProviderSleepAssertion?
    // Whether the provider currently *intends* to keep the Mac awake. The
    // system sleep assertion is bound to serving INTENT, not to a single
    // coordinator session or the reconnect loop's lifetime. Acquiring/releasing
    // it per session let the Mac sleep during reconnect backoff, so a
    // battery/8GB Mac would only dark-wake ~every 30 minutes, reconnect for
    // ~60s, then drop again — a self-reinforcing flap that kept the provider
    // effectively offline.
    //
    // Intent is true while the provider is serving (or trying to reconnect to
    // serve) and false when it is intentionally not serving: operator pause,
    // terminal loop exit, or shutdown. Binding to intent (not the loop) means a
    // transient disconnect keeps the Mac awake, while an operator pause lets it
    // sleep, and a receipt-key rotation — which cancels the reconnect loop
    // mid-flight — does NOT drop the assertion, because intent stays true across
    // the rotation handshake.
    private var wantsSleepAssertion = false
    // Terminal latch: once the provider has permanently stopped serving
    // (shutdown), it must never re-arm keep-awake, even if a suspended
    // rotation/session-accept/resume path resumes afterward via actor reentrancy.
    private var stopped = false

    // True only while the provider can still serve or reconnect to serve. After
    // stop(), or a terminal reconnect-loop exit (below-floor version / terminal
    // bootstrap referral failure), the provider cannot serve until restart, so
    // it must be allowed to sleep.
    private var canServe: Bool {
        !stopped
            && terminalVersionFloorRejection == nil
            && terminalBootstrapReferralFailure == nil
    }

    // Declare serving intent and immediately reconcile the assertion to match.
    // Arming is gated on `canServe`: a request to keep the Mac awake is refused
    // once the provider can never serve again, so a late resume or a reentrant
    // rotation/session-accept cannot re-hold caffeinate with no serving path.
    private func setSleepAssertionDesired(_ desired: Bool) {
        wantsSleepAssertion = desired && canServe
        reconcileSleepAssertion()
    }

    // Bring the held assertion in line with intent. Idempotent: safe to call on
    // every reconnect/session-accept without churning the caffeinate child.
    private func reconcileSleepAssertion() {
        if wantsSleepAssertion {
            if sleepAssertion == nil {
                sleepAssertion = sleepAssertionFactory()
            }
        } else {
            sleepAssertion?.stop()
            sleepAssertion = nil
        }
    }
    private let sendOverride: SendOverride?
    private let streamInterval: Int
    private let credentialBootstrap: Bool
    private let bootstrapReceiptSigningKey: Curve25519.Signing.PrivateKey?
    private let bootstrapReferralCode: String?
    private var terminalBootstrapReferralFailure: ReferralBootstrapFailure?
    // #767: set when the coordinator closed us with 4004 version_unsupported.
    // Non-nil means the reconnect loop stopped on purpose and will not resume
    // until the binary is upgraded and the process restarts.
    private var terminalVersionFloorRejection: CoordinatorVersionFloorRejection?
    private let receiptIdentitySigningKeys: [Curve25519.Signing.PrivateKey]
    private let persistReceiptIdentitySigningKey: (@Sendable (Curve25519.Signing.PrivateKey) throws -> Void)?

    // Replaceable only through adoptPendingCatalogEnvelope() (#1705).
    private var catalogReleaseID: String?
    private var catalogPolicyVersion: String?
    private var catalogCandidateSHA256: String?
    private var catalogSignerKeyID: String?
    private var catalogRowIdentity: String?
    private let catalogEnvelopeRefresher: CatalogEnvelopeRefresher?
    private let catalogEnvelopeRefreshMinimumInterval: TimeInterval
    private var lastCatalogEnvelopeRefreshAt: Date?
    /// SPEC-048-R013 admission pickup: the release this process started on,
    /// the releases already checked, the one check or restart in flight, and
    /// whether the provider is refusing new requests ahead of that restart.
    private let nativeMTPAdmissionPickup: NativeMTPAdmissionPickup.Hooks?
    private let startupCatalogReleaseID: String?
    private var nativeMTPAdmissionPickupReleases: Set<String> = []
    private var nativeMTPAdmissionPickupTask: Task<Void, Never>?
    private var nativeMTPAdmissionRefreshTask: Task<Void, Never>?
    private var nativeMTPAdmissionUnavailableChecks: [String: Int] = [:]
    /// #2530 2.2: the backoff wait before an unresolved release is checked again.
    private var nativeMTPAdmissionRetryTask: Task<Void, Never>?
    private var nativeMTPAdmissionRetryReleaseID: String?
    /// True from an operator pause request until it is confirmed or rejected.
    private var operatorPauseInProgress = false
    private let nativeMTPAdmissionRefreshIntervalSeconds: Double
    private var nativeMTPAdmissionRestartDraining = false
    private var pendingCatalogEnvelope: CatalogEnvelope?
    private let compatibilitySetID: String?
    private let installedCompatibilityManifest: InstalledCompatibilityManifest
    private let catalogModelSHA256: String?
    private let catalogArtifactIdentity: CatalogArtifactIdentity
    private let nativeMTPCanaryExecutor: NativeMTPCanaryExecutor
    private let nativeMTPTupleDisableHandler: NativeMTPTupleDisableHandler
    private let nativeMTPTupleRestoreHandler: NativeMTPTupleRestoreHandler
    private let nativeMTPServedBankDigest: NativeMTPServedBankDigest
    private let computeScoreExecutor: ComputeScoreExecutor?
    /// SPEC-036 FR-26 scorer-only mode: no buyer request is served.
    private let computeScoreReference: Bool
    private var computeScoreInFlight = false
    private struct NativeMTPCanaryRun {
        let id: UInt64
        var replied: Bool
        let probe: Task<Void, Never>?
        let deadline: Task<Void, Never>?
    }
    /// Issue #2404: at most one canary probe task alive at a time.
    private var nativeMTPCanaryRun: NativeMTPCanaryRun?
    private var nativeMTPCanaryRunCounter: UInt64 = 0
    private var nativeMTPCanaryReplyMarginSeconds = CoordinatorClient.nativeMTPCanaryReplyMarginDefaultSeconds
    private let coordinatorReadiness: CoordinatorReadiness
    /// Isolated lab join only (`--isolate-lifecycle` + protected-file + a
    /// literal loopback coordinator URL): that relaxation skips the catalog
    /// preflight, so there is never a catalog envelope and the buyer-serving
    /// readiness gate would fail closed on every connect. Never set for a
    /// non-loopback coordinator.
    private let labLoopbackCatalogReadinessWaived: Bool
    private let coordinatorReadinessAttempts: Int
    private let coordinatorReadinessRetryNanoseconds: UInt64
    private let admissionPendingReadinessPollNanoseconds: UInt64
    private let autoupdateMarkerStore: AutoUpdateMarkerStore
    private let autoupdateLocalHealthRequiredConsecutiveSamples: Int
    private let autoupdateLocalStatusProbe: @Sendable () async -> [String: Any]?
    private let autoupdateLocalHealthSleep: @Sendable () async -> Void
    private let autoupdateReloadHelperFence: ReloadHelperFence
    private let lifecycleStateStore: ProviderLifecycleStateStore
    private let operatorResumeLeaseStore: ProviderLifecycleLeaseStore
    private let lifecycleOperationID: String?
    private var operatorPaused: Bool
    private var catalogWarmSwapInvalidated = false
    private var acceptedAssignedProviderID: String?
    private var lastConnectionFailureDiagnostic: String?
    private var lastConnectionFailureAt: Date?
    private var pendingRequestCapacityTransitions: [Int: RequestCapacityTransitionSnapshot] = [:]
    private var latestCoalescedRequestCapacityTransition: RequestCapacityTransitionSnapshot?
    private var nextRequestCapacityTransitionSequence: Int?
    private var sendingRequestCapacityTransitions = false
    private var activeRequestCapacityTransitionGeneration: Int?
    private var requestCapacityTransitionGeneration = 0
    private var stateUpdateSendInFlight = false
    private var stateUpdateSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastNativeMTPTupleOfferDigest: String?
    /// The tuple last offered, to recognise the coordinator's rejection of it.
    private var lastSentNativeMTPTupleOffer: NativeMTPPublishedTupleOffer?
    private var nativeMTPTupleReofferGate = NativeMTPTupleReofferGate()
    private var observedCoordinatorNativeMTPBankSHA256: String?
    private var nativeMTPServedBankPollTask: Task<Void, Never>?
    private var nativeMTPServedBankPollGeneration: UInt64 = 0
    private var nativeMTPServedBankPollDelayOverrideNanoseconds: UInt64?
    private var nativeMTPTupleOfferRetryTask: Task<Void, Never>?
    private var nativeMTPTupleOfferRetryAttempt = 0
    private var nativeMTPTupleOfferRetryDelayOverrideNanoseconds: UInt64?
    /// The parked tuple the runtime discarded (revoked while parked); never
    /// parked again for a re-offer.
    private var nativeMTPDiscardedParkedOffer: NativeMTPPublishedTupleOffer?
    private var nativeMTPParkedTupleDiscardHandlerRegistered = false
    private var nativeMTPTupleDisableReplayDigests: [String] = []
    private var nativeMTPTupleDisableReplaySet: Set<String> = []
    private static let requestCapacityStateUpdateCoalesceNanoseconds: UInt64 = 20_000_000
    private static let defaultCapacityStateUpdateSendTimeoutNanoseconds: UInt64 = 1_000_000_000
    private var capacityStateUpdateSendTimeoutNanoseconds = CoordinatorClient.defaultCapacityStateUpdateSendTimeoutNanoseconds

    init?(
        config: AppConfig,
        modelRuntime: any ModelRuntimeServing,
        warmModels: (any WarmModelRouting)? = nil,
        providerStatus: ProviderStatus,
        runtimeSource: String? = nil,
        sendOverride: SendOverride? = nil,
        reconnectGraceNanoseconds: UInt64 = 10 * 1_000_000_000,
        reconnectInitialBackoffNanoseconds: UInt64 = 1_000_000_000,
        receiptKeyRotationTimeoutNanoseconds: UInt64 = 55 * 1_000_000_000,
        attestationGenerator: Tier2AttestationTokenGenerating? = nil,
        seLivenessSignerOverride: (any SELivenessSigning)? = nil,
        privacyPostureProbeOverride: (any PrivacyPostureProbe)? = nil,
        privacyAdditionalEligibilityCheck: (@Sendable () -> Bool)? = nil,
        privacySESignerOverride: (any SEBlobSigner)? = nil,
        privacyCodeBoundAttestorsOverride: [any PrivacyCodeBoundAttesting]? = nil,
        webSocketFactory: @escaping @Sendable (URLRequest) -> ProviderWebSocketTask = { makeCoordinatorWebSocketTask($0) },
        sleepAssertionFactory: @escaping @Sendable () -> ProviderSleepAssertion? = { CaffeinateSleepAssertion.start() },
        pairingController: PairingController? = nil,
        connectAndRunOverride: (@Sendable () async throws -> Void)? = nil,
        providerReceiptPublicKey: String? = nil,
        providerAdmissionPublicKey: String? = nil,
        providerAdmissionNextPublicKey: String? = nil,
        providerAdmissionRecovery: Bool = false,
        commitAdmissionIdentityPublicKey: (@Sendable (Data, Date?) throws -> Void)? = nil,
        receiptBuilder: ReceiptBuilder? = nil,
        labLoopbackCatalogReadinessWaived: Bool = false,
        catalogReleaseID: String? = nil,
        catalogPolicyVersion: String? = nil,
        catalogCandidateSHA256: String? = nil,
        catalogSignerKeyID: String? = nil,
        catalogRowIdentity: String? = nil,
        compatibilitySetIDOverride: String? = nil,
        installedCompatibilityManifest: InstalledCompatibilityManifest? = nil,
        catalogModelSHA256: String? = nil,
        catalogArtifactIdentity: CatalogArtifactIdentity? = nil,
        nativeMTPCanaryExecutor: NativeMTPCanaryExecutor? = nil,
        nativeMTPTupleDisableHandler: NativeMTPTupleDisableHandler? = nil,
        nativeMTPTupleRestoreHandler: NativeMTPTupleRestoreHandler? = nil,
        nativeMTPServedBankDigest: NativeMTPServedBankDigest? = nil,
        computeScoreExecutor: ComputeScoreExecutor? = nil,
        catalogEnvelopeRefresher: CatalogEnvelopeRefresher? = nil,
        catalogEnvelopeRefreshMinimumInterval: TimeInterval = 300,
        nativeMTPAdmissionPickup: NativeMTPAdmissionPickup.Hooks? = nil,
        nativeMTPAdmissionRefreshIntervalSeconds: Double = NativeMTPAdmissionPickup.refreshIntervalSeconds,
        coordinatorReadiness: CoordinatorReadiness? = nil,
        coordinatorReadinessAttempts: Int = 15,
        coordinatorReadinessRetryNanoseconds: UInt64 = 2_000_000_000,
        admissionPendingReadinessPollNanoseconds: UInt64 = 15_000_000_000,
        autoupdateMarkerStore: AutoUpdateMarkerStore = AutoUpdateMarkerStore(),
        autoupdateLocalHealthRequiredConsecutiveSamples: Int = SelfUpdate.localHealthRequiredConsecutiveSamples,
        autoupdateLocalStatusProbe: (@Sendable () async -> [String: Any]?)? = nil,
        autoupdateLocalHealthSleep: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        },
        autoupdateReloadHelperFence: @escaping ReloadHelperFence = {
            try CoordinatorClient.fenceAutoupdateReloadHelpers()
        },
        credentialBootstrap: Bool = false,
        bootstrapReceiptSigningKey: Curve25519.Signing.PrivateKey? = nil,
        bootstrapReferralCode: String? = nil,
        receiptIdentitySigningKey: Curve25519.Signing.PrivateKey? = nil,
        receiptIdentitySigningKeyCandidates: [Curve25519.Signing.PrivateKey] = [],
        persistReceiptIdentitySigningKey: (@Sendable (Curve25519.Signing.PrivateKey) throws -> Void)? = nil,
        providerCredentialStore: any ProviderCredentialStoring = KeychainProviderCredentialStore(),
        providerCredentialSource: ProviderCredentialStatus.Source = .cliKeychain,
        credentialStatusRuntime: ProviderCredentialStatusRuntime = ProviderCredentialStatusRuntime(.unconfigured),
        admissionIdentityStatusRuntime: ProviderAdmissionIdentityStatusRuntime = ProviderAdmissionIdentityStatusRuntime(),
        privacyLabIdentityScope: PrivacyLabIdentityScope? = nil,
        lifecycleStateStore: ProviderLifecycleStateStore = ProviderLifecycleStateStore(),
        operatorResumeLeaseStore: ProviderLifecycleLeaseStore? = nil,
        lifecycleOperationID: String? = nil,
        operatorPausedInitially: Bool = false,
        localUsageStore: LocalUsageStore? = nil,
        ehbpIdentity: EHBPServerIdentity = EHBPServerIdentity(),
        fleetConversationCacheAuthority: FleetConversationCacheAuthority? = nil,
        watchdogExitPreparation: @escaping @Sendable () -> Void = {},
        // Issue #189: injectable in tests; production uses Darwin.exit(1)
        // so the launchd KeepAlive contract recovers the wedged process.
        watchdogExitHook: @escaping @Sendable (String) -> Void = { reason in
            FileHandle.standardError.write(Data("FATAL coordinator recovery watchdog: \(reason)\n".utf8))
            Darwin.exit(1)
        }
    ) {
        self.privacyAdditionalEligibilityCheck = privacyAdditionalEligibilityCheck
        self.privacyCodeBoundAttestors = privacyCodeBoundAttestorsOverride
            ?? [PrivacyCodeBoundSocketAttestor(), PrivacyCodeBoundMachAttestor()]
        guard let rawURL = config.coordinatorURL, let url = URL(string: rawURL) else {
            return nil
        }
        // #1354 S2: production coordinators require `wss`, but an insecure `ws`
        // scheme is allowed for loopback hosts only (localhost/127.0.0.1/::1) so
        // isolated test/staging coordinators can be reached — matching the
        // loopback exemption already honored by CoordinatorReadinessClient. Any
        // other rejection is reported explicitly instead of a silent nil, which
        // previously surfaced as a misleading "check this Mac's internet
        // connection" status with no log line.
        //
        // Parse with URLComponents so we can reject embedded userinfo and a
        // missing host, matching CoordinatorReadinessClient.readinessURL — a bare
        // `wss:///path` (no host) or a `ws://user@localhost` credential smuggle
        // must not slip through to fail later on the socket.
        guard let components = URLComponents(string: rawURL),
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            FileHandle.standardError.write(Data(
                "FATAL coordinator URL is missing a host or embeds userinfo; expected wss://host[:port]/path (or ws://<loopback> for an isolated coordinator)\n".utf8))
            return nil
        }
        let scheme = components.scheme?.lowercased()
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        switch scheme {
        case "wss":
            break
        case "ws" where isLoopback:
            break
        case "ws":
            FileHandle.standardError.write(Data(
                "FATAL coordinator URL uses insecure ws:// for non-loopback host \(host); use wss:// (ws:// is permitted only for localhost/127.0.0.1/::1)\n".utf8))
            return nil
        default:
            FileHandle.standardError.write(Data(
                "FATAL coordinator URL scheme \(scheme ?? "nil") is not supported; expected wss:// (or ws:// for a loopback coordinator)\n".utf8))
            return nil
        }
        self.coordinatorURL = url
        self.appConfig = config
        self.providerStatus = providerStatus
        self.localUsageStore = localUsageStore
        self.ehbpIdentity = ehbpIdentity
        self.fleetConversationCacheAuthorityOverride = fleetConversationCacheAuthority
        self.drainTimeoutSeconds = config.drainTimeoutSeconds
        // SPEC-001 v1.1.2 / SPEC-002 v1.0.4 F-2: provider_id is the operator-issued
        // stable identifier matching coordinator's config.providers[] map. If unset,
        // we fall back to a per-instance UUID (dev/test only — production coordinators
        // will reject with close code 4002 unknown_provider_id).
        self.providerID = config.providerID ?? UUID().uuidString
        if config.privacyClassBeta && !config.relayBlindEnabled {
            FileHandle.standardError.write(Data("FATAL privacy_class_requires_relay_blind\n".utf8))
            return nil
        }
        var selectedSELivenessSigner = seLivenessSignerOverride
        var selectedPrivacySESigner: (any SEBlobSigner)?
        var labScopedPrivacySignerForAttestation: (any SEBlobSigner)?
        if config.relayBlindEnabled {
            guard let statePath = config.relayBlindStateDirectory,
                  statePath.hasPrefix("/") else {
                FileHandle.standardError.write(Data("FATAL relay-blind provider requires an absolute external state directory\n".utf8))
                return nil
            }
            let configuredModelScope = config.supportedModels ?? [config.modelCatalogModelID ?? config.model].compactMap { $0 }
            let modelGroups = RelayBlindCatalogModels.groups(configuredModelScope)
            let modelScope = modelGroups.flatMap { $0 }.sorted()
            let runtime: RelayBlindProviderRuntime
            do {
                let root = privacyLabIdentityScope?.stateRoot
                    ?? URL(fileURLWithPath: statePath, isDirectory: true)
                let keys = try RelayBlindKeyManager(
                    directory: root,
                    models: modelScope,
                    modelGroups: modelGroups,
                    maxEncryptedRequestBytes: UInt64(min(config.maxRequestBodyBytes, 1_048_576)),
                    persistAgreementKey: !config.privacyClassBeta
                )
                let journalDirectory = config.privacyClassBeta
                    ? try PrivacyStateDirectory.executionJournal(stateRoot: root)
                    : root.appendingPathComponent("execution-journal", isDirectory: true)
                let journal = try RelayBlindExecutionJournal(directory: journalDirectory)
                runtime = RelayBlindProviderRuntime(keyManager: keys, journal: journal)
            } catch {
                FileHandle.standardError.write(Data("FATAL relay-blind provider state failed closed\n".utf8))
                return nil
            }
            self.relayBlindRuntime = runtime
            if config.privacyClassBeta {
                let signer: any SEBlobSigner
                let backend: String
                if let privacySESignerOverride {
                    signer = privacySESignerOverride
                    backend = Self.privacySEBackend(privacySESignerOverride)
                } else {
                    let production = Self.loadPrivacySEIdentity(scope: privacyLabIdentityScope)
                    signer = production.signer
                    backend = production.backend
                }
                selectedPrivacySESigner = signer
                if privacyLabIdentityScope != nil {
                    labScopedPrivacySignerForAttestation = signer
                    guard let scopedLivenessSigner = Self.labScopedLivenessSigner(
                        privacySigner: signer,
                        explicitLivenessSigner: selectedSELivenessSigner,
                        scope: privacyLabIdentityScope
                    ) else {
                        FileHandle.standardError.write(Data("FATAL privacy_class_se_liveness_identity_mismatch\n".utf8))
                        return nil
                    }
                    selectedSELivenessSigner = scopedLivenessSigner
                }
                let probe = privacyPostureProbeOverride ?? SystemPrivacyPostureProbe()
                self.privacyPostureProbe = probe
                self.privacyPostureResponder = PrivacyPostureResponder(
                    probe: probe,
                    seSigner: signer,
                    seKeyBackend: backend,
                    relayBlindRuntime: runtime,
                    providerID: self.providerID,
                    binaryVersion: Self.binaryVersion,
                    additionalEligibilityCheck: privacyAdditionalEligibilityCheck
                )
            } else {
                self.privacyPostureProbe = nil
                self.privacyPostureResponder = nil
            }
        } else {
            self.relayBlindRuntime = nil
            self.privacyPostureProbe = nil
            self.privacyPostureResponder = nil
        }
        self.endpointURL = config.endpointURL?.isEmpty == false ? config.endpointURL : nil
        self.wsTunneledMode = self.endpointURL == nil && (config.wsTunneledMode ?? true)
        self.bootModelRuntime = modelRuntime
        self.warmModels = warmModels
        let primaryRuntime: @Sendable () -> any ModelRuntimeServing = {
            warmModels?.primaryServingRuntime() ?? modelRuntime
        }
        self.runtimeSource = runtimeSource
        self.loadedModelID = config.model
        self.maxBodyBytes = config.maxRequestBodyBytes
        self.maxActiveRequests = config.maxConcurrencyOverride ?? 1
        self.supportedModels = config.supportedModels
        self.catalogModelIDForCoordinator = config.modelCatalogModelID.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        self.poolModelIDAlias = try? PoolModelServe.validatedPoolModelID(config)
        self.publishesSupportedModels = config.publishesSupportedModels
        self.warmSwapEnabled = config.enableWarmSwap
        self.hardwareSummary = ProviderHardwareSummary.liveWireObject()
        self.providerReceiptPublicKey = providerReceiptPublicKey
        self.providerAdmissionPublicKey = providerAdmissionPublicKey
        self.providerAdmissionNextPublicKey = providerAdmissionNextPublicKey
        self.providerAdmissionRecovery = providerAdmissionRecovery
        self.commitAdmissionIdentityPublicKey = commitAdmissionIdentityPublicKey
        self.receiptBuilder = receiptBuilder
        self.reconnectGraceNanoseconds = reconnectGraceNanoseconds
        self.reconnectInitialBackoffNanoseconds = reconnectInitialBackoffNanoseconds
        self.receiptKeyRotationTimeoutNanoseconds = receiptKeyRotationTimeoutNanoseconds
        if let attestationGenerator {
            self.attestationGenerator = attestationGenerator
        } else if config.privacyClassBeta, privacyLabIdentityScope != nil {
            guard let labScopedPrivacySignerForAttestation else {
                FileHandle.standardError.write(Data("FATAL privacy_class_se_identity_failed\n".utf8))
                return nil
            }
            #if arch(arm64)
            self.attestationGenerator = SecureEnclaveAttestationGenerator(signer: labScopedPrivacySignerForAttestation)
            #else
            FileHandle.standardError.write(Data("FATAL privacy_class_se_identity_failed\n".utf8))
            return nil
            #endif
        } else if privacyLabIdentityScope != nil {
            self.attestationGenerator = ManagedDeviceAttestationGenerator(artifactPath: nil, environment: [:])
        } else {
            #if arch(arm64)
            if let seGen = SecureEnclaveAttestationGenerator.loadIfAvailable() {
                self.attestationGenerator = seGen
            } else {
                self.attestationGenerator = ManagedDeviceAttestationGenerator()
            }
            #else
            self.attestationGenerator = ManagedDeviceAttestationGenerator()
            #endif
        }
        self.seLivenessSigner = selectedSELivenessSigner
        self.privacySESigner = selectedPrivacySESigner
        self.webSocketFactory = webSocketFactory
        self.providerToken = config.providerToken.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        self.configPath = config.configPath
        self.providerCredentialStore = providerCredentialStore
        self.providerCredentialSource = providerCredentialSource
        self.credentialStatusRuntime = credentialStatusRuntime
        self.admissionIdentityStatusRuntime = admissionIdentityStatusRuntime
        self.privacyLabIdentityScope = privacyLabIdentityScope
        self.lifecycleStateStore = lifecycleStateStore
        self.operatorResumeLeaseStore = operatorResumeLeaseStore ?? ProviderLifecycleLeaseStore(
            url: ProviderLifecycleLeaseStore.operatorResumeURL(lifecycleStateURL: lifecycleStateStore.url)
        )
        self.lifecycleOperationID = lifecycleOperationID
        self.operatorPaused = operatorPausedInitially
        self.sleepAssertionFactory = sleepAssertionFactory
        self.pairingController = pairingController ?? PairingController(configPath: config.configPath)
        self.connectAndRunOverride = connectAndRunOverride
        self.sendOverride = sendOverride
        self.catalogReleaseID = catalogReleaseID
        self.catalogPolicyVersion = catalogPolicyVersion
        self.catalogCandidateSHA256 = catalogCandidateSHA256
        self.catalogSignerKeyID = catalogSignerKeyID
        self.catalogRowIdentity = catalogRowIdentity
        let markerStoreForManifest = autoupdateMarkerStore
        let compatibilityManifestLoader = installedCompatibilityManifest ?? { executableURL, expectedVersion in
            // Prefer install authority when PATH is a stale regular-file copy
            // without a sibling compatibility-set.json (#616 / #610).
            let canonical = markerStoreForManifest.resolveCanonicalInstallBinary(
                launchedExecutableURL: executableURL
            )
            return CompatibilitySetManifest.loadInstalledPreferringInstallAuthority(
                launchedExecutableURL: executableURL,
                canonicalBinaryURL: canonical,
                expectedVersion: expectedVersion,
                allowProviderVersionMismatch: false,
                publicKeyPEM: markerStoreForManifest.compatibilityManifestPublicKeyPEM
            )
        }
        self.installedCompatibilityManifest = compatibilityManifestLoader
        self.compatibilitySetID = compatibilitySetIDOverride ?? Bundle.main.executableURL.flatMap {
            compatibilityManifestLoader($0, Self.binaryVersion)?.compatibilitySetID
        }
        self.catalogModelSHA256 = catalogModelSHA256
        self.catalogEnvelopeRefresher = catalogEnvelopeRefresher
        self.catalogEnvelopeRefreshMinimumInterval = catalogEnvelopeRefreshMinimumInterval
        self.nativeMTPAdmissionPickup = nativeMTPAdmissionPickup
        self.nativeMTPAdmissionRefreshIntervalSeconds = nativeMTPAdmissionRefreshIntervalSeconds
        self.startupCatalogReleaseID = catalogReleaseID
        self.catalogArtifactIdentity = catalogArtifactIdentity ?? { modelID in
            guard let modelID,
                  let directory = ModelRuntime.localHuggingFaceSnapshot(for: modelID)
            else {
                return nil
            }
            return try? ModelArtifactVerifier.canonicalArtifactHash(directory: directory)
        }
        self.computeScoreReference = config.computeScoreReference
        if let computeScoreExecutor {
            self.computeScoreExecutor = computeScoreExecutor
        } else if let bootRuntime = modelRuntime as? any EngineControlProviding {
            self.computeScoreExecutor = { request in
                await ((primaryRuntime() as? any EngineControlProviding) ?? bootRuntime).runComputeScore(request)
            }
        } else {
            self.computeScoreExecutor = nil
        }
        self.nativeMTPCanaryExecutor = nativeMTPCanaryExecutor ?? { request in
            if let runtime = primaryRuntime() as? any EngineControlProviding {
                return await runtime.runNativeMTPCanary(request)
            }
            return Self.inconclusiveNativeMTPCanaryResult(
                request: request,
                diagnostic: "native MTP canary executor unavailable"
            )
        }
        self.nativeMTPTupleDisableHandler = nativeMTPTupleDisableHandler ?? { payload in
            guard let runtime = primaryRuntime() as? any EngineControlProviding else { return }
            if payload.reason == "bank_mismatch" {
                // SPEC-048-R016 v0.1.48: fenced, kept for a re-offer.
                await runtime.parkNativeMTPTupleForReoffer(
                    admissionTupleSHA256: payload.nativeMTPAdmissionTupleSHA256,
                    servedSnapshotID: payload.servedSnapshotID,
                    targetGeneration: payload.targetGeneration
                )
            } else {
                await runtime.disableNativeMTPTuple(
                    admissionTupleSHA256: payload.nativeMTPAdmissionTupleSHA256,
                    servedSnapshotID: payload.servedSnapshotID,
                    targetGeneration: payload.targetGeneration,
                    reason: CoordinatorClient.nativeMTPStatusReason(forCoordinatorDisable: payload.reason)
                )
            }
        }
        self.nativeMTPTupleRestoreHandler = nativeMTPTupleRestoreHandler ?? { offer in
            guard let runtime = primaryRuntime() as? any EngineControlProviding else { return .gone }
            return await runtime.restoreParkedNativeMTPTuple(offer)
        }
        self.nativeMTPServedBankDigest = nativeMTPServedBankDigest ?? {
            await NativeMTPAdmissionFeed.servedBankSHA256()
        }
        self.labLoopbackCatalogReadinessWaived = labLoopbackCatalogReadinessWaived
        self.coordinatorReadiness = coordinatorReadiness ?? { providerID, assignedProviderID, expected in
            await CoordinatorReadinessClient.fetchReadiness(
                coordinatorURL: config.coordinatorURL,
                providerID: providerID,
                assignedID: assignedProviderID,
                expected: expected
            )
        }
        self.coordinatorReadinessAttempts = max(1, coordinatorReadinessAttempts)
        self.coordinatorReadinessRetryNanoseconds = coordinatorReadinessRetryNanoseconds
        self.admissionPendingReadinessPollNanoseconds = max(1, admissionPendingReadinessPollNanoseconds)
        self.autoupdateMarkerStore = autoupdateMarkerStore
        self.autoupdateLocalHealthRequiredConsecutiveSamples = max(
            1,
            autoupdateLocalHealthRequiredConsecutiveSamples
        )
        let localStatusPort = config.port
        self.autoupdateLocalStatusProbe = autoupdateLocalStatusProbe ?? {
            try? await LocalStatusClient.fetch(port: localStatusPort)
        }
        self.autoupdateLocalHealthSleep = autoupdateLocalHealthSleep
        self.autoupdateReloadHelperFence = autoupdateReloadHelperFence
        self.watchdogExitHook = { reason in
            watchdogExitPreparation()
            watchdogExitHook(reason)
        }
        self.streamInterval = max(1, config.streamInterval)
        self.credentialBootstrap = credentialBootstrap
        if credentialBootstrap {
            guard let bootstrapReceiptSigningKey,
                  let providerReceiptPublicKey,
                  Data(base64Encoded: providerReceiptPublicKey) == bootstrapReceiptSigningKey.publicKey.rawRepresentation else {
                return nil
            }
        }
        self.bootstrapReceiptSigningKey = bootstrapReceiptSigningKey
        self.bootstrapReferralCode = credentialBootstrap ? bootstrapReferralCode : nil
        self.receiptIdentitySigningKeys = receiptIdentitySigningKey.map { [$0] }
            ?? receiptIdentitySigningKeyCandidates
        self.persistReceiptIdentitySigningKey = persistReceiptIdentitySigningKey
    }

    func start() async {
        if operatorPaused {
            // A pause restored from the lifecycle state fences local admission
            // before any session or model swap can mark the provider ready.
            await providerStatus.setOperatorPauseFence(true)
        }
        if !AutoUpdater.defaultHeadlessOperatorManagedTopology(config: appConfig),
           appConfig.autoUpdateEnabled != false,
           appConfig.autoupdateEnabled != false {
            await runStartupAutoupdateRecovery()
        }
        startReconnectTask()
        startNativeMTPAdmissionRefresh()
        if warmSwapEnabled, swapHeartbeatTask == nil {
            swapHeartbeatTask = Task { [weak self] in
                await self?.consumeSwapSignals()
            }
        }
    }

    func stop() async {
        // Latch shutdown before cancelling so any suspended arm path that
        // resumes after this cannot re-hold the sleep assertion (canServe=false).
        stopped = true
        runTask?.cancel()
        nativeMTPAdmissionPickupTask?.cancel()
        nativeMTPAdmissionRetryTask?.cancel()
        nativeMTPAdmissionRefreshTask?.cancel()
        stopNativeMTPServedBankPoll()
        stopNativeMTPTupleOfferRetry()
        heartbeatTask?.cancel()
        stopHeartbeatWatchdog()
        acceptedRecoveryReobservationGeneration &+= 1
        acceptedRecoveryReobservationTask?.cancel()
        acceptedRecoveryReobservationTask = nil
        admissionPendingReadinessWatchTask?.cancel()
        activeBuyerServingHold = nil
        swapHeartbeatTask?.cancel()
        await clearRequestCapacityStateUpdateHandler()
        setSleepAssertionDesired(false)
        await inferenceRelay?.cancelAllAndClear()
        inferenceRelay = nil
        tier2Session = nil
        pendingAEADRekey = nil
        preparingAEADRekeyID = nil
        inBandAEADRekeyEnabled = false
        webSocket?.cancel(with: .goingAway, reason: nil)
        coordinatorSessionAccepted = false
        lastNativeMTPTupleOfferDigest = nil
        nativeMTPTupleDisableReplayDigests.removeAll()
        nativeMTPTupleDisableReplaySet.removeAll()
        autoupdateCoordinatorPayload = [:]
        autoupdateCoordinatorPayloadIsV2 = false
        autoupdateAssignedProviderTokenAdopted = false
        autoupdateDemotionReason = "coordinator_disconnected"
        autoupdateDisabledForSessionReason = nil
        recommendedCompatibilitySetID = nil
        coordinatorRevocationNotice = nil
        updateOnlyHealthzRead = false
        revokedSessionRetryTask?.cancel()
        revokedSessionRetryTask = nil
        currentCoordinatorRecommendation = nil
        coordinatorRecommendationGeneration &+= 1
        try? autoupdateMarkerStore.clearCompatibilityAdmission()
        autoupdateTrustState = AutoUpdateTrustState(
            v2Accepted: false,
            tier: nil,
            encryptedLegValid: false,
            attestationRequired: false,
            attestationSatisfied: false,
            tokenConfigured: false,
            tokenValidated: false,
            bearerlessDuplicate: false,
            connected: false
        )
        await providerStatus.setCoordinatorSession(connected: false)
        if !operatorPaused {
            _ = try? recordLifecycleTransition(
                to: .coordinatorUnavailable,
                reasonCode: "coordinator_stopped",
                compatibilitySetID: installedCompatibilitySetID()
            )
        }
        runTask = nil
        heartbeatTask = nil
        heartbeatWatchdogTask = nil
        admissionPendingReadinessWatchTask = nil
        swapHeartbeatTask = nil
        webSocket = nil
    }

    private func resumeAfterLocalCreativeHold() async {
        // unavailable -> ready is intentionally refused by the coordinator.
        // Cross its authenticated registration boundary instead of publishing
        // a ready transition that can never reopen buyer routing.
        let paused = await providerStatus.operatorPauseFence
        guard !operatorPaused, !paused, !stopped, !signalShutdownStarted,
              coordinatorSessionAccepted else { return }
        closeWebSocketAfterKeepaliveFailure()
    }

    private func installRequestCapacityStateUpdateHandler() async {
        await providerStatus.setCreativeHoldReleaseHandler { [weak self] in
            await self?.resumeAfterLocalCreativeHold()
        }
        requestCapacityTransitionGeneration &+= 1
        let generation = requestCapacityTransitionGeneration
        pendingRequestCapacityTransitions.removeAll()
        latestCoalescedRequestCapacityTransition = nil
        nextRequestCapacityTransitionSequence = 1
        sendingRequestCapacityTransitions = false
        activeRequestCapacityTransitionGeneration = nil
        await providerStatus.setRequestCapacityChangeHandler { [weak self] transition in
            Task { [weak self] in
                await self?.enqueueRequestCapacityStateUpdate(transition, generation: generation)
            }
        }
    }

    private func clearRequestCapacityStateUpdateHandler() async {
        await providerStatus.setCreativeHoldReleaseHandler(nil)
        requestCapacityTransitionGeneration &+= 1
        await providerStatus.setRequestCapacityChangeHandler(nil)
        pendingRequestCapacityTransitions.removeAll()
        latestCoalescedRequestCapacityTransition = nil
        nextRequestCapacityTransitionSequence = nil
        sendingRequestCapacityTransitions = false
        activeRequestCapacityTransitionGeneration = nil
    }

    private func enqueueRequestCapacityStateUpdate(_ transition: RequestCapacityTransitionSnapshot, generation: Int) async {
        guard generation == requestCapacityTransitionGeneration,
              coordinatorSessionAccepted,
              !stopped,
              !operatorPaused
        else { return }
        if let nextSequence = nextRequestCapacityTransitionSequence,
           transition.sequence < nextSequence {
            return
        }
        if sendingRequestCapacityTransitions {
            if latestCoalescedRequestCapacityTransition == nil ||
                transition.sequence >= latestCoalescedRequestCapacityTransition!.sequence {
                latestCoalescedRequestCapacityTransition = transition
            }
            return
        }
        pendingRequestCapacityTransitions[transition.sequence] = transition
        sendingRequestCapacityTransitions = true
        activeRequestCapacityTransitionGeneration = generation
        defer {
            if activeRequestCapacityTransitionGeneration == generation {
                sendingRequestCapacityTransitions = false
                activeRequestCapacityTransitionGeneration = nil
            }
        }
        try? await Task.sleep(nanoseconds: Self.requestCapacityStateUpdateCoalesceNanoseconds)
        while true {
            guard generation == requestCapacityTransitionGeneration else { return }
            let nextTransition: RequestCapacityTransitionSnapshot
            if let coalescedTransition = latestCoalescedRequestCapacityTransition {
                latestCoalescedRequestCapacityTransition = nil
                pendingRequestCapacityTransitions = pendingRequestCapacityTransitions.filter { $0.key > coalescedTransition.sequence }
                nextRequestCapacityTransitionSequence = coalescedTransition.sequence + 1
                nextTransition = coalescedTransition
            } else if let nextSequence = nextRequestCapacityTransitionSequence,
               let orderedTransition = pendingRequestCapacityTransitions.removeValue(forKey: nextSequence) {
                nextRequestCapacityTransitionSequence = nextSequence + 1
                nextTransition = orderedTransition
            } else {
                break
            }
            do {
                guard generation == requestCapacityTransitionGeneration else { return }
                try await sendStateUpdate(transition: nextTransition, generation: generation)
            } catch {
                await providerStatus.markRequestCapacitySnapshotFailed(
                    slotsFree: nextTransition.slotsFree,
                    slotsTotal: nextTransition.slotsTotal
                )
                Self.keepaliveDebug("request_capacity_state_update_error error=\(error)")
            }
        }
    }

    private func acquireStateUpdateSendPermit() async {
        if !stateUpdateSendInFlight {
            stateUpdateSendInFlight = true
            return
        }
        await withCheckedContinuation { continuation in
            stateUpdateSendWaiters.append(continuation)
        }
    }

    private func releaseStateUpdateSendPermit() {
        guard !stateUpdateSendWaiters.isEmpty else {
            stateUpdateSendInFlight = false
            return
        }
        let next = stateUpdateSendWaiters.removeFirst()
        next.resume()
    }

    /// Issue #2364: publish the first-token stall hold at once instead of at
    /// the next heartbeat. The state sent is the status snapshot's (degraded
    /// while held), so a paused provider stays paused.
    func publishFirstTokenStallState(held: Bool) async {
        guard coordinatorSessionAccepted, !stopped, !operatorPaused else { return }
        try? await sendStateUpdate(state: nil, reason: held ? "first_token_stall" : "first_token_stall_recovered")
    }

    func sendIdlePrewarmEvent(event rawEvent: String, reason: String?) async {
        guard coordinatorSessionAccepted else {
            return
        }
        var payload: [String: Any] = [
            "type": "idle_prewarm_event",
            "event": rawEvent,
        ]
        if rawEvent == "idle_prewarm_skipped", let reason {
            payload["reason"] = reason
        }
        do {
            try await send(payload)
        } catch {
            // Stdout remains the local trail while the coordinator session is
            // absent or reconnecting.
        }
    }

    private func consumeSwapSignals() async {
        // Warm-swap signals are MLX-runtime specific; loopback serving runtimes
        // (SPEC-046 adapters) never swap, so there is nothing to consume.
        // A promotion (SPEC-011 R-3.10.3) hands this subscription to the new
        // primary, so it keeps hearing the primary's swaps.
        guard let signalSource = modelRuntime as? any EngineControlProviding else { return }
        let stream = await signalSource.swapSignals()
        for await signal in stream {
            if Task.isCancelled {
                return
            }
            switch signal.outcome {
            case .loadFinished:
                continue
            case .completed:
                if primaryPromotedOffBootRuntime() {
                    // SPEC-048-R013: a pickup was computed for the boot model;
                    // a promotion abandons it, sleeping or draining.
                    nativeMTPAdmissionPickupTask?.cancel()
                }
                if catalogReleaseID != nil {
                    let runtimeSnapshot = await modelRuntime.currentSnapshot()
                    if await catalogRuntimeMatches(runtimeSnapshot) == false {
                        // A catalog row identity is model-specific. Never send a
                        // post-swap heartbeat or reconnect handshake that pairs a
                        // new model with the boot model's signed row identity.
                        // Keep local serving available, but fail closed on network
                        // admission until the provider restarts with a freshly
                        // selected catalog row.
                        catalogWarmSwapInvalidated = true
                        coordinatorSessionAccepted = false
                        lastNativeMTPTupleOfferDigest = nil
                        nativeMTPTupleDisableReplayDigests.removeAll()
                        nativeMTPTupleDisableReplaySet.removeAll()
                        await clearRequestCapacityStateUpdateHandler()
                        await providerStatus.setCatalogCompatibilityConfirmed(false)
                        Self.keepaliveDebug("catalog warm swap requires model-specific re-admission")
                        closeWebSocketAfterKeepaliveFailure()
                        continue
                    }
                    catalogWarmSwapInvalidated = false
                }
                guard coordinatorSessionAccepted || webSocket == nil else {
                    continue
                }
                // Issue #189 R1 architect MEDIUM: the warm-swap completion
                // path is the second hot heartbeat callsite. A wedged
                // URLSession.send() here would park swapHeartbeatTask
                // exactly the way it parks the keepalive loop; bound it
                // through the same 5s timeout for symmetry.
                do {
                    try await sendHeartbeatBounded(resetWindow: true)
                    recordHeartbeatSuccess()
                } catch {
                    Self.keepaliveDebug("warm_swap_heartbeat_send_error error=\(error)")
                    closeWebSocketAfterKeepaliveFailure()
                }
            case let .failed(reason):
                Self.keepaliveDebug("coordinator.warmSwap.swapFailed reason=\(reason)")
            }
        }
    }

    private func startReconnectTask() {
        guard !signalShutdownStarted, runTask == nil else { return }
        runTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    private func runReconnectLoop() async {
        // Entering the reconnect loop means the provider intends to serve, so
        // keep the Mac awake across disconnects and backoff — UNLESS the loop
        // is entered in a durable operator-paused state, in which case a paused
        // provider must be allowed to sleep. NOTE: no `defer` release here — the
        // loop is also cancelled mid-flight by receipt-key rotation, which then
        // continues serving on a fresh socket; releasing on every loop exit
        // would drop the assertion during the rotation handshake. Intent is
        // cleared explicitly at the terminal exits below and on stop()/pause.
        if !operatorPaused {
            setSleepAssertionDesired(true)
        }
        var backoffNanoseconds = reconnectInitialBackoffNanoseconds
        var failedAttempts = 0
        var consecutiveAuthProtocolFailures = 0
        while !Task.isCancelled && !signalShutdownStarted {
            if !operatorPaused {
                _ = try? recordLifecycleTransition(
                    to: .locallyReadyConnecting,
                    reasonCode: "coordinator_connecting",
                    compatibilitySetID: installedCompatibilitySetID()
                )
            }
            let acceptedBeforeAttempt = acceptedSessionCount
            do {
                try await connectAndRunOnce()
                await cleanupConnection()
                recordConnectionFailureLifecycle(
                    state: .coordinatorUnavailable,
                    reasonCode: "coordinator_connection_ended"
                )
                backoffNanoseconds = reconnectInitialBackoffNanoseconds
                failedAttempts = 0
                consecutiveAuthProtocolFailures = 0
            } catch is CancellationError {
                await cleanupConnection()
                return
            } catch is CoordinatorDrainComplete {
                // Coordinator asked us to drain (likely it is restarting).
                // We acknowledged with drain_status; the WS is already closed.
                // Wait a grace period so the coordinator has time to come back
                // before we try to reconnect, then loop.
                await cleanupConnection()
                recordConnectionFailureLifecycle(
                    state: .coordinatorUnavailable,
                    reasonCode: "coordinator_drain_complete"
                )
                print("coordinator reconnect attempt 1 scheduled after drain")
                try? await Task.sleep(nanoseconds: reconnectGraceNanoseconds)
                backoffNanoseconds = reconnectInitialBackoffNanoseconds
                failedAttempts = 0
                consecutiveAuthProtocolFailures = 0
            } catch is CoordinatorCatalogAdoptionReconnect {
                // SPEC-023 §3.6: re-hello at once with the adopted catalog
                // envelope. Not a failure: no backoff, no failure lifecycle.
                await cleanupConnection()
                if !operatorPaused {
                    _ = try? recordLifecycleTransition(
                        to: .locallyReadyConnecting,
                        reasonCode: "coordinator_catalog_adoption_reconnect",
                        compatibilitySetID: installedCompatibilitySetID()
                    )
                }
                print("coordinator reconnect scheduled to adopt catalog release_id=\(Self.sanitizedDiagnosticText(pendingCatalogEnvelope?.releaseID ?? catalogReleaseID ?? "none", maxLength: 120))")
                try? await Task.sleep(nanoseconds: reconnectInitialBackoffNanoseconds)
                backoffNanoseconds = reconnectInitialBackoffNanoseconds
                failedAttempts = 0
                consecutiveAuthProtocolFailures = 0
            } catch is CoordinatorAuthUpgradeReconnect {
                // FR-C9.3: tokenless bootstrap minted a bearer; reconnect immediately
                // so the coordinator registers auth_state=bearer_validated and the
                // session becomes buyer-routable.
                await cleanupConnection()
                if !operatorPaused {
                    _ = try? recordLifecycleTransition(
                        to: .locallyReadyConnecting,
                        reasonCode: "coordinator_auth_upgrade_reconnect",
                        compatibilitySetID: installedCompatibilitySetID()
                    )
                }
                print("coordinator reconnect scheduled after provisional token adoption")
                try? await Task.sleep(nanoseconds: reconnectGraceNanoseconds)
                backoffNanoseconds = reconnectInitialBackoffNanoseconds
                failedAttempts = 0
                consecutiveAuthProtocolFailures = 0
            } catch {
                await cleanupConnection()
                if acceptedSessionCount != acceptedBeforeAttempt {
                    backoffNanoseconds = reconnectInitialBackoffNanoseconds
                    failedAttempts = 0
                    consecutiveAuthProtocolFailures = 0
                }
                guard !signalShutdownStarted else { return }
                // #767: a 4004 version_unsupported close is TERMINAL. Retrying
                // cannot succeed until the binary is upgraded, and a below-floor
                // fleet retrying on backoff is exactly the hammering the floor
                // exists to prevent. Mirror the terminal-bootstrap pattern
                // below: record the reason, tell the operator what to do, and
                // return out of the loop entirely.
                if let floorRejection = Self.versionFloorRejection(for: error) {
                    terminalVersionFloorRejection = floorRejection
                    recordConnectionFailureDiagnostic(
                        reasonCode: "binary_version_unsupported",
                        error: error
                    )
                    recordConnectionFailureLifecycle(
                        state: .catalogIncompatible,
                        reasonCode: "binary_version_unsupported"
                    )
                    Self.emitVersionFloorUpgradeDirective(floorRejection)
                    setSleepAssertionDesired(false)
                    return
                }
                if credentialBootstrap,
                   let terminalFailure = Self.terminalBootstrapReferralFailure(for: error) {
                    terminalBootstrapReferralFailure = terminalFailure
                    setSleepAssertionDesired(false)
                    return
                }
                let classification = Self.lifecycleClassification(for: error)
                recordConnectionFailureDiagnostic(reasonCode: classification.reasonCode, error: error)
                recordConnectionFailureLifecycle(
                    state: classification.state,
                    reasonCode: classification.reasonCode
                )
                // #1705: a rejected hello never sees the current catalog on the
                // wire, so re-fetch it here instead of replaying the stale
                // envelope on long backoff until the operator restarts serve.
                if classification.reasonCode == "catalog_incompatible",
                   await refreshCatalogEnvelopeIfDue(trigger: "catalog_incompatible") {
                    try? await Task.sleep(nanoseconds: reconnectInitialBackoffNanoseconds)
                    backoffNanoseconds = reconnectInitialBackoffNanoseconds
                    failedAttempts = 0
                    consecutiveAuthProtocolFailures = 0
                    continue
                }
                failedAttempts += 1
                if Self.isFatalAuthProtocolFailure(error) {
                    consecutiveAuthProtocolFailures += 1
                } else {
                    consecutiveAuthProtocolFailures = 0
                }
                if consecutiveAuthProtocolFailures >= 3 {
                    guard !signalShutdownStarted else { return }
                    let lastError = Self.sanitizedDiagnosticText(String(describing: error))
                    let reason = "coordinator auth handshake failed \(consecutiveAuthProtocolFailures) consecutive times before session acceptance; last_error=\(lastError)"
                    FileHandle.standardError.write(Data("FATAL coordinator auth watchdog: \(reason)\n".utf8))
                    watchdogExitHook(reason)
                    setSleepAssertionDesired(false)
                    return
                }
                if failedAttempts >= 3 {
                    print("WARN coordinator reconnect failed attempt_count=\(failedAttempts) last_error=\(Self.redactedDiagnosticText(String(describing: error)))")
                }
                await runSignedRecoveryDiscoveryIfDue()
                try? await Task.sleep(nanoseconds: backoffNanoseconds)
                backoffNanoseconds = backoffNanoseconds >= 30 * 1_000_000_000
                    ? 60 * 1_000_000_000
                    : backoffNanoseconds * 2
            }
        }
    }

    private static func sanitizedDiagnosticText(_ value: String, maxLength: Int = 240) -> String {
        guard maxLength > 0 else { return "" }
        var result = ""
        result.reserveCapacity(min(value.count, maxLength + 3))
        var appended = 0
        for scalar in value.unicodeScalars {
            guard appended < maxLength else {
                result.append("...")
                return result
            }
            if CharacterSet.controlCharacters.contains(scalar) ||
                CharacterSet.newlines.contains(scalar) {
                result.append(" ")
            } else {
                result.unicodeScalars.append(scalar)
            }
            appended += 1
        }
        return result
    }

    private static func redactedDiagnosticText(_ value: String, maxLength: Int = 240) -> String {
        let replacements: [(String, String)] = [
            (#"\b[a-z][a-z0-9+.-]*://[^\s]+"#, "[redacted_url]"),
            (#"(^|[\s=])/(Users|Volumes|private|var|tmp|etc|opt)/[^\s,;]+"#, "$1[redacted_path]"),
            (#"authorization\s*:\s*bearer\s+[^\s,;]+"#, "Authorization: Bearer [redacted]"),
            (#"\bbearer\s+[^\s,;]+"#, "Bearer [redacted]"),
            (#"\b(provider[_-]?token|authorization|token)\s*[=:]\s*[^\s,;]+"#, "$1=[redacted]"),
            (#"\bmpk_[A-Za-z0-9._~+/=-]+"#, "[redacted_provider_token]"),
            (#"\bmp-[A-Za-z0-9._~+/=-]+"#, "[redacted_provider_token]"),
            (#"\b[A-Fa-f0-9]{64}\b"#, "[redacted_sha256_like]"),
        ]
        var redacted = value
        for (pattern, replacement) in replacements {
            redacted = redacted.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return sanitizedDiagnosticText(redacted, maxLength: maxLength)
    }

    private static func isFatalAuthProtocolFailure(_ error: Error) -> Bool {
        guard let authError = error as? CoordinatorAuthError else {
            return false
        }
        switch authError {
        case .rejected(let code, _):
            return code == "invalid_auth_request"
        case .invalidMessage(let message):
            let lowered = message.lowercased()
            return lowered.contains("auth_request") ||
                lowered.contains("auth_response") ||
                lowered.contains("auth_challenge") ||
                lowered.contains("unrecognized auth message")
        }
    }

    private static func terminalBootstrapReferralFailure(
        for error: Error
    ) -> ReferralBootstrapFailure? {
        guard let authError = error as? CoordinatorAuthError,
              case .rejected(let code, _) = authError else {
            return nil
        }
        return ReferralBootstrapFailure.coordinatorCode(code)
    }

    func credentialBootstrapTerminalReferralFailure() -> ReferralBootstrapFailure? {
        terminalBootstrapReferralFailure
    }

    /// A coordinator 4004 `version_unsupported` close (issue #767). This build is
    /// below the coordinator's hard admission floor, so reconnecting cannot
    /// succeed until the binary is upgraded — it is terminal, not transient.
    struct CoordinatorVersionFloorRejection: Equatable, Sendable {
        /// The version this binary reported in its hello.
        let currentVersion: String
        /// The coordinator's required minimum, when it named one. Absent means
        /// the coordinator sent a reason we could not parse a target out of;
        /// the directive degrades to "upgrade to the latest release".
        let requiredVersion: String?
        /// The sanitized close reason, for diagnostics.
        let reason: String
    }

    /// Recognises the terminal version-floor rejection. Only a `version_unsupported`
    /// rejection qualifies; every other close stays on the ordinary retry path.
    static func versionFloorRejection(for error: Error) -> CoordinatorVersionFloorRejection? {
        guard let authError = error as? CoordinatorAuthError,
              case .rejected(let code, let message) = authError,
              code == "version_unsupported" else {
            return nil
        }
        return CoordinatorVersionFloorRejection(
            currentVersion: binaryVersion,
            requiredVersion: requiredBinaryVersion(from: message),
            reason: message
        )
    }

    /// Parses the required target out of the coordinator's close reason. The
    /// coordinator sends "version_unsupported: binary_version X below required Y"
    /// (phase4-coordinator/internal/ws/server.go); an older or future coordinator
    /// that words it differently yields nil, and the caller degrades gracefully
    /// rather than printing a wrong target.
    static func requiredBinaryVersion(from reason: String) -> String? {
        let marker = "below required "
        guard let range = reason.range(of: marker) else {
            return nil
        }
        let candidate = reason[range.upperBound...]
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate, !candidate.isEmpty else {
            return nil
        }
        // Defensive: only echo a plausible version back to the operator, never
        // arbitrary coordinator-controlled text.
        let allowed = CharacterSet(charactersIn: "0123456789.")
        guard candidate.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return candidate
    }

    /// The terminal version-floor rejection that stopped the reconnect loop, if
    /// one did. Nil while the loop is healthy or stopped for any other reason.
    func coordinatorVersionFloorRejection() -> CoordinatorVersionFloorRejection? {
        terminalVersionFloorRejection
    }

    /// Emits the upgrade directive: a human line on stderr plus a structured
    /// stderr event, matching the CLI's existing emitTokenPersistEvent shape.
    static func emitVersionFloorUpgradeDirective(_ rejection: CoordinatorVersionFloorRejection) {
        let target = rejection.requiredVersion.map { "v\($0)" } ?? "the latest release"
        FileHandle.standardError.write(Data((
            "FATAL coordinator rejected this build: binary version " +
            "\(rejection.currentVersion) is below the required minimum \(target). " +
            "Upgrade with 'malibu-cli update', then restart the provider. " +
            "Reconnect attempts stopped — a below-floor build must not hammer the coordinator.\n"
        ).utf8))
        var payload: [String: String] = [
            "event": "coordinator_version_floor_rejected",
            "close_code": "4004",
            "current_binary_version": rejection.currentVersion,
            "reason": rejection.reason,
        ]
        if let requiredVersion = rejection.requiredVersion {
            payload["required_binary_version"] = requiredVersion
        }
        do {
            var data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            data.append(0x0A)
            FileHandle.standardError.write(data)
        } catch {
            FileHandle.standardError.write(Data("{\"event\":\"coordinator_version_floor_rejected\"}\n".utf8))
        }
    }

    struct ConnectionLifecycleClassification: Equatable, Sendable {
        let state: ProviderLifecycleState
        let reasonCode: String
    }

    /// Reduces transport and admission failures to stable, non-secret lifecycle
    /// reason codes. The persisted state is intentionally coarser than logs: it
    /// drives Malibu recovery UX without copying coordinator messages, URLs, or
    /// credential-bearing diagnostics into durable storage.
    static func lifecycleClassification(for error: Error) -> ConnectionLifecycleClassification {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let offlineCodes: Set<Int> = [
                URLError.notConnectedToInternet.rawValue,
                URLError.networkConnectionLost.rawValue,
                URLError.cannotFindHost.rawValue,
                URLError.dnsLookupFailed.rawValue,
                URLError.dataNotAllowed.rawValue,
                URLError.internationalRoamingOff.rawValue,
                URLError.callIsActive.rawValue,
            ]
            if offlineCodes.contains(nsError.code) {
                return ConnectionLifecycleClassification(
                    state: .networkOffline,
                    reasonCode: "network_offline"
                )
            }
        }

        if error is PrivacyCodeIdentityPending {
            return ConnectionLifecycleClassification(
                state: .coordinatorUnavailable,
                reasonCode: "privacy_code_identity_pending"
            )
        }
        guard let authError = error as? CoordinatorAuthError else {
            return ConnectionLifecycleClassification(
                state: .coordinatorUnavailable,
                reasonCode: "coordinator_unavailable"
            )
        }
        switch authError {
        case .rejected(let code, _):
            let normalized = code.lowercased()
            // Keep lifecycle wire states on the v1 enum so older Malibu readers
            // stay valid. Distinguish #582 onboarding outcomes via reason codes.
            if normalized == "autotune_evidence_required" {
                return ConnectionLifecycleClassification(
                    state: .coordinatorUnavailable,
                    reasonCode: "autotune_evidence_required"
                )
            }
            if normalized == "autotune_evidence_invalid"
                || normalized == "autotune_evidence_binary_version_mismatch"
                || normalized == "autotune_model_cap_exceeded" {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: normalized
                )
            }
            if normalized == "autotune_model_uncatalogued" {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: "autotune_model_uncatalogued"
                )
            }
            if normalized == "autotune_gate_unavailable" {
                return ConnectionLifecycleClassification(
                    state: .coordinatorUnavailable,
                    reasonCode: "autotune_gate_unavailable"
                )
            }
            // #767: below the coordinator's hard binary-version floor. Same
            // family as a catalog/compatibility rejection — this build cannot
            // serve until it is upgraded — but with its own reason code so
            // Malibu can surface "upgrade" instead of "reinstall the catalog".
            if normalized == "version_unsupported" {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: "binary_version_unsupported"
                )
            }
            // #1705: a compatibility-set rejection needs different provider
            // software; keep it apart from a catalog document rollover, which
            // the client refreshes in process.
            if normalized.hasPrefix("compatibility_set") {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: "compatibility_update_required"
                )
            }
            if normalized.contains("catalog") || normalized.contains("compatibility") {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: "catalog_incompatible"
                )
            }
            if normalized.contains("identity") {
                return ConnectionLifecycleClassification(
                    state: .identityMigrationRequired,
                    reasonCode: "identity_migration_required"
                )
            }
            // #2067: the reconnect loop retries this rejection (the auth
            // watchdog restarts serve after three in a row), so it is a
            // retryable state, not terminal `failed`.
            if normalized == "invalid_auth_request" {
                return ConnectionLifecycleClassification(
                    state: .coordinatorUnavailable,
                    reasonCode: "coordinator_auth_protocol_invalid"
                )
            }
            if normalized == "invalid_token" || normalized.contains("token") || normalized.contains("auth") {
                return ConnectionLifecycleClassification(
                    state: .authenticationRequired,
                    reasonCode: "authentication_required"
                )
            }
        case .invalidMessage(let message):
            let normalized = message.lowercased()
            if normalized.contains("catalog") || normalized.contains("compatibility") {
                return ConnectionLifecycleClassification(
                    state: .catalogIncompatible,
                    reasonCode: "catalog_incompatible"
                )
            }
            if normalized.contains("admission identity") || normalized.contains("identity_") {
                return ConnectionLifecycleClassification(
                    state: .identityMigrationRequired,
                    reasonCode: "identity_migration_required"
                )
            }
        }
        return ConnectionLifecycleClassification(
            state: .coordinatorUnavailable,
            reasonCode: "coordinator_unavailable"
        )
    }

    private func recordConnectionFailureLifecycle(
        state: ProviderLifecycleState,
        reasonCode: String
    ) {
        guard !operatorPaused else { return }
        _ = try? recordLifecycleTransition(
            to: state,
            reasonCode: reasonCode,
            compatibilitySetID: installedCompatibilitySetID()
        )
    }

    private func connectAndRunOnce() async throws {
        guard !signalShutdownStarted else { throw CancellationError() }
        if catalogReleaseID != nil, warmSwapEnabled {
            let runtimeSnapshot = await modelRuntime.currentSnapshot()
            if await catalogRuntimeMatches(runtimeSnapshot) == false {
                catalogWarmSwapInvalidated = true
            }
        }
        guard !signalShutdownStarted else { throw CancellationError() }
        guard !catalogWarmSwapInvalidated else {
            throw CoordinatorAuthError.invalidMessage(
                "catalog model changed without a model-specific signed row; restart with a fresh catalog recommendation"
            )
        }
        try await requirePrivacyCodeIdentityVerdict()
        if let connectAndRunOverride {
            try await connectAndRunOverride()
            return
        }
        do {
            try await connectAndRun()
        } catch let error as CoordinatorAuthError {
            guard case .rejected(let code, _) = error,
                  code == "invalid_token",
                  await recoverInvalidBootstrapCredential() else {
                throw error
            }
            // The recovery handshake persisted a fresh same-key credential.
            // Re-enter the ordinary authenticated path immediately; only that
            // path may confirm the credential and register the provider.
            throw CoordinatorAuthUpgradeReconnect()
        }
    }

    /// Recover an installer bootstrap credential only after the coordinator
    /// explicitly rejects its bearer. The recovery handshake omits the stale
    /// bearer and proves the durable Keychain receipt identity instead. The
    /// coordinator permits replacement only while that exact identity remains
    /// unconfirmed; confirmed ownership and ordinary operator tokens fail
    /// closed without local mutation.
    private func recoverInvalidBootstrapCredential() async -> Bool {
        guard !credentialBootstrap,
              BootstrapAuthCommand.isCredentialBootstrapPrincipal(providerID),
              let rejectedToken = providerToken,
              let receiptKey = receiptIdentitySigningKeys.first else {
            return false
        }
        var recoveryConfig = appConfig
        recoveryConfig.providerToken = nil
        let publicKey = Data(receiptKey.publicKey.rawRepresentation).base64EncodedString()
        guard let recoveryClient = CoordinatorClient(
            config: recoveryConfig,
            modelRuntime: bootModelRuntime,
            warmModels: warmModels,
            providerStatus: providerStatus,
            runtimeSource: runtimeSource,
            reconnectGraceNanoseconds: reconnectGraceNanoseconds,
            reconnectInitialBackoffNanoseconds: reconnectInitialBackoffNanoseconds,
            receiptKeyRotationTimeoutNanoseconds: receiptKeyRotationTimeoutNanoseconds,
            attestationGenerator: attestationGenerator,
            seLivenessSignerOverride: seLivenessSigner,
            privacyPostureProbeOverride: privacyPostureProbe,
            privacyAdditionalEligibilityCheck: privacyAdditionalEligibilityCheck,
            privacySESignerOverride: privacySESigner,
            webSocketFactory: webSocketFactory,
            sleepAssertionFactory: { nil },
            pairingController: pairingController,
            providerReceiptPublicKey: publicKey,
            credentialBootstrap: true,
            bootstrapReceiptSigningKey: receiptKey,
            providerCredentialStore: providerCredentialStore,
            providerCredentialSource: providerCredentialSource,
            credentialStatusRuntime: credentialStatusRuntime,
            privacyLabIdentityScope: privacyLabIdentityScope,
            watchdogExitHook: watchdogExitHook
        ) else {
            return false
        }

        do {
            try await recoveryClient.connectAndRunOnce()
        } catch is CoordinatorAuthUpgradeReconnect {
            await recoveryClient.stop()
            let recoveredFromKeychain = try? providerCredentialStore.load(providerID: providerID)
            guard let recovered = recoveredFromKeychain?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !recovered.isEmpty,
                  recovered != rejectedToken else {
                Self.keepaliveDebug("bootstrap_credential_recovery_persist_missing")
                return false
            }
            await removeRejectedLegacyCredentialSource(rejectedToken)
            providerToken = recovered
            Self.keepaliveDebug("bootstrap_credential_recovery_succeeded")
            return true
        } catch {
            await recoveryClient.stop()
            Self.keepaliveDebug("bootstrap_credential_recovery_failed error=\(Self.sanitizedDiagnosticText(String(describing: error)))")
            return false
        }
        await recoveryClient.stop()
        return false
    }

    /// #2537: the hello builds privacy key records from a posture probe whose
    /// code-signature check can block in securityd. Wait for its verdict off
    /// the actor, bounded by the probe; without one, fail this attempt so the
    /// reconnect loop backs off, logs and retries instead of hanging, and no
    /// hello is sent.
    private func requirePrivacyCodeIdentityVerdict() async throws {
        guard appConfig.privacyClassBeta,
              let privacyPostureProbe,
              let privacyPostureResponder,
              !privacyPostureResponder.isAdvertisingDisabled else {
            return
        }
        let ready = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: privacyPostureProbe.codeIdentityReady())
            }
        }
        guard ready else {
            print("WARN privacy_code_identity_pending: code signature check has no verdict; hello not sent, retrying with backoff")
            throw PrivacyCodeIdentityPending()
        }
    }

    func connectAndRunOnceForTest() async throws {
        try await connectAndRunOnce()
    }

    func reconnectWithNewKey(
        _ newKey: Curve25519.Signing.PrivateKey,
        commitKey: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard wsTunneledMode else {
            throw CoordinatorAuthError.invalidMessage("receipt key rotation requires v2 WS-tunneled auth")
        }
        guard !receiptRotationInFlight else {
            throw CoordinatorReceiptRotationInProgress()
        }
        receiptRotationInFlight = true
        defer { receiptRotationInFlight = false }

        // Round-2 audit M14: give any in-flight non-streaming inference a
        // bounded window to finish so the receipt it carries (signed with
        // the OLD key) lands on the buyer before we tear the socket down
        // and swap keys. Without this drain, a buyer mid-request sees a
        // dropped session with no receipt even though the provider
        // produced one. The budget mirrors drainTimeoutSeconds so it
        // composes with the existing shutdown path.
        if let activeRunTask = runTask {
            _ = await inferenceRelay?.waitUntilIdle(timeoutSeconds: max(1, drainTimeoutSeconds))
            activeRunTask.cancel()
            webSocket?.cancel(with: .goingAway, reason: nil)
            await activeRunTask.value
            runTask = nil
        }
        await cleanupConnection()

        let socket = try await openWebSocket()
        do {
            try await authenticateRotatedSocket(socket, newKey: newKey, commitKey: commitKey)
        } catch let error as CoordinatorReceiptRotationCommittedRecoveryFailed {
            startReconnectTask()
            throw error
        } catch {
            let rotationError = error
            if webSocket === socket {
                webSocket = nil
            }
            socket.cancel(with: .goingAway, reason: nil)
            await cleanupConnection()
            do {
                try await restoreReceiptRotationSessionWithTimeout()
            } catch {
                startReconnectTask()
                throw rotationError
            }
            throw rotationError
        }
    }
    private struct ReceiptRotationHandshakeValue: @unchecked Sendable {
        let publicKey: String
        let session: Tier2ProviderSession
        let response: [String: Any]
    }

    private enum ReceiptRotationHandshakeRace: @unchecked Sendable {
        case completed(Result<ReceiptRotationHandshakeValue, Error>)
        case timedOut
    }

    private final class ReceiptRotationHandshakeCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var result: ReceiptRotationHandshakeRace?
        private var continuation: CheckedContinuation<ReceiptRotationHandshakeRace, Never>?

        func complete(_ result: ReceiptRotationHandshakeRace) {
            lock.lock()
            if self.result != nil {
                lock.unlock()
                return
            }
            self.result = result
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }

        func wait() async -> ReceiptRotationHandshakeRace {
            if let result = storedResult() {
                return result
            }
            return await withCheckedContinuation { continuation in
                install(continuation)
            }
        }

        private func storedResult() -> ReceiptRotationHandshakeRace? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        private func install(_ continuation: CheckedContinuation<ReceiptRotationHandshakeRace, Never>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    private enum ReceiptRotationVoidRace: @unchecked Sendable {
        case completed(Result<Void, Error>)
        case timedOut
    }

    private final class ReceiptRotationVoidCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var result: ReceiptRotationVoidRace?
        private var continuation: CheckedContinuation<ReceiptRotationVoidRace, Never>?

        func complete(_ result: ReceiptRotationVoidRace) {
            lock.lock()
            if self.result != nil {
                lock.unlock()
                return
            }
            self.result = result
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }

        func wait() async -> ReceiptRotationVoidRace {
            if let result = storedResult() {
                return result
            }
            return await withCheckedContinuation { continuation in
                install(continuation)
            }
        }

        private func storedResult() -> ReceiptRotationVoidRace? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        private func install(_ continuation: CheckedContinuation<ReceiptRotationVoidRace, Never>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    private func runReceiptRotationHandshakeWithTimeout(
        socket: ProviderWebSocketTask,
        newKey: Curve25519.Signing.PrivateKey
    ) async throws -> (publicKey: String, session: Tier2ProviderSession, response: [String: Any]) {
        let timeoutNanoseconds = receiptKeyRotationTimeoutNanoseconds
        let completion = ReceiptRotationHandshakeCompletion()
        let handshakeTask = Task {
            do {
                let result = try await performRotatedAuthHandshake(socket, newKey: newKey)
                completion.complete(.completed(.success(ReceiptRotationHandshakeValue(
                    publicKey: result.publicKey,
                    session: result.session,
                    response: result.response
                ))))
            } catch {
                completion.complete(.completed(.failure(error)))
            }
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                completion.complete(.timedOut)
            } catch {
                return
            }
        }
        defer {
            handshakeTask.cancel()
            timeoutTask.cancel()
        }

        switch await completion.wait() {
        case .completed(.success(let result)):
            return (result.publicKey, result.session, result.response)
        case .completed(.failure(let error)):
            throw error
        case .timedOut:
            socket.cancel(with: .goingAway, reason: nil)
            handshakeTask.cancel()
            throw CoordinatorReceiptRotationTimeout(
                timeoutSeconds: Double(timeoutNanoseconds) / 1_000_000_000
            )
        }
    }

    private func performRotatedAuthHandshake(
        _ socket: ProviderWebSocketTask,
        newKey: Curve25519.Signing.PrivateKey
    ) async throws -> (publicKey: String, session: Tier2ProviderSession, response: [String: Any]) {
        let authAttempt = Tier2AuthAttempt()
        let publicKey = Data(newKey.publicKey.rawRepresentation).base64EncodedString()
        let initialMessage = trustedPoolCapableInitialMessage(await authInitialMessage(
            attempt: authAttempt,
            providerReceiptPublicKeyOverride: publicKey
        ))
        try await send(initialMessage, to: socket)
        let challenge = try await receiveAuthChallenge(from: socket)
        try Task.checkCancellation()
        let session = try makeTier2Session(attempt: authAttempt, challenge: challenge)
        let proofMessage = try await authProofMessage(
            challenge: challenge,
            attempt: authAttempt,
            initialMessage: initialMessage
        )
        try Task.checkCancellation()
        try await send(proofMessage, to: socket)
        let response = try await receiveAuthResponse(from: socket)
        try Task.checkCancellation()
        return (publicKey, session, response)
    }

    private func authenticateRotatedSocket(
        _ socket: ProviderWebSocketTask,
        newKey: Curve25519.Signing.PrivateKey,
        commitKey: @escaping @Sendable () async throws -> Void
    ) async throws {
        let handshake = try await runReceiptRotationHandshakeWithTimeout(socket: socket, newKey: newKey)
        try validateAcceptedAuthResponse(handshake.response, session: handshake.session)
        try await commitKey()
        providerReceiptPublicKey = handshake.publicKey
        do {
            try await acceptCoordinatorSession(
                handshake.response,
                reason: "coordinator rotated receipt key accepted",
                rehelloOnCatalogAdoption: false
            )
        } catch {
            print("WARN coordinator rotated receipt key committed but session activation failed; retrying committed receipt key publication last_error=\(error)")
            socket.cancel(with: .goingAway, reason: nil)
            await cleanupConnection()
            do {
                try await restoreReceiptRotationSessionWithTimeout()
                return
            } catch {
                throw CoordinatorReceiptRotationCommittedRecoveryFailed(underlying: String(describing: error))
            }
        }
        installTier2Session(handshake.session, socket: socket)
        runTask = Task { [weak self] in
            await self?.runAuthenticatedSocketThenReconnect(socket)
        }
    }

    private func restoreReceiptRotationSessionWithTimeout() async throws {
        let timeoutNanoseconds = receiptKeyRotationTimeoutNanoseconds
        let socket = try await openWebSocket()
        let completion = ReceiptRotationVoidCompletion()
        let restoreTask = Task {
            do {
                try await restoreReceiptRotationSession(on: socket)
                completion.complete(.completed(.success(())))
            } catch {
                completion.complete(.completed(.failure(error)))
            }
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                completion.complete(.timedOut)
            } catch {
                return
            }
        }
        defer {
            restoreTask.cancel()
            timeoutTask.cancel()
        }

        switch await completion.wait() {
        case .completed(.success):
            return
        case .completed(.failure(let error)):
            throw error
        case .timedOut:
            socket.cancel(with: .goingAway, reason: nil)
            restoreTask.cancel()
            if webSocket === socket {
                webSocket = nil
            }
            await cleanupConnection()
            throw CoordinatorReceiptRotationTimeout(
                timeoutSeconds: Double(timeoutNanoseconds) / 1_000_000_000
            )
        }
    }

    private func restoreReceiptRotationSession(on socket: ProviderWebSocketTask) async throws {
        let restoreEpoch = connectionEpoch
        do {
            let authAttempt = Tier2AuthAttempt()
            let initialMessage = trustedPoolCapableInitialMessage(await authInitialMessage(attempt: authAttempt))
            try await send(initialMessage, to: socket)
            let challenge = try await receiveAuthChallenge(from: socket)
            try Task.checkCancellation()
            let session = try makeTier2Session(attempt: authAttempt, challenge: challenge)
            let proofMessage = try await authProofMessage(
                challenge: challenge,
                attempt: authAttempt,
                initialMessage: initialMessage
            )
            try Task.checkCancellation()
            try await send(proofMessage, to: socket)
            let response = try await receiveAuthResponse(from: socket)
            try Task.checkCancellation()
            try await acceptAuthResponse(response, session: session, rehelloOnCatalogAdoption: false)
            try Task.checkCancellation()
            installTier2Session(session, socket: socket)
            runTask = Task { [weak self] in
                await self?.runAuthenticatedSocketThenReconnect(socket)
            }
        } catch {
            if webSocket === socket {
                webSocket = nil
            }
            socket.cancel(with: .goingAway, reason: nil)
            // A restore that timed out was already cleaned up, and a newer
            // connection may own the session state now: clean up only when no
            // teardown happened since this restore began.
            await cleanupConnection(ifEpoch: restoreEpoch)
            throw error
        }
    }

    private func installTier2Session(_ session: Tier2ProviderSession, socket: ProviderWebSocketTask) {
        installTier2Session(session, sendFrame: { payload in
            try await Self.send(payload, to: socket)
        })
    }

    private func installTier2SessionForCurrentConnection(_ session: Tier2ProviderSession) {
        if let webSocket {
            installTier2Session(session, socket: webSocket)
            return
        }
        installTier2Session(session, sendFrame: { [weak self] payload in
            guard let self else { throw CancellationError() }
            try await self.send(payload)
        })
    }

    private func installTier2Session(_ session: Tier2ProviderSession, sendFrame: @escaping InferenceRelay.SendFrame) {
        tier2Session = session
        inferenceRelay = InferenceRelay(
            modelRuntime: bootModelRuntime,
            warmModels: warmModels,
            providerStatus: providerStatus,
            loadedModelID: loadedModelID,
            catalogModelIDAlias: PoolModelServe.requestAlias(
                catalogModelID: catalogModelIDForCoordinator,
                poolModelID: poolModelIDAlias
            ),
            warmSwapEnabled: warmSwapEnabled,
            maxActiveRequests: maxActiveRequests,
            maxBodyBytes: maxBodyBytes,
            tier2Session: session,
            receiptBuilder: receiptBuilder,
            receiptProviderID: providerID,
            streamInterval: streamInterval,
            relayBlindRuntime: relayBlindRuntime,
            demoteAutoupdateTrust: { [weak self] reason in
                await self?.markAutoupdateTrustDemoted(reason: reason)
            },
            privacyClassBeta: appConfig.privacyClassBeta,
            postureProbe: privacyPostureProbe,
            fleetCacheAuthority: (modelRuntime is RemoteEngineRuntime) ? nil : localFleetConversationCacheAuthority,
            fleetCacheCoordinator: (modelRuntime as? RemoteEngineRuntime).map { RemoteFleetCacheCoordinator(runtime: $0) },
            purgeFleetConversation: { [modelRuntime] conversationKey in
                guard let runtime = modelRuntime as? any EngineControlProviding else { return false }
                return await runtime.purgeFleetConversation(conversationKey: conversationKey)
            },
            localUsageStore: localUsageStore,
            ehbpIdentity: ehbpIdentity,
            sendFrame: sendFrame
        )
    }

    private func markAutoupdateTrustDemoted(reason: String) {
        autoupdateDemotionReason = reason
    }

    private func runAuthenticatedSocketThenReconnect(_ socket: ProviderWebSocketTask) async {
        do {
            try await receiveLoop(socket)
            await cleanupConnection()
            recordConnectionFailureLifecycle(
                state: .coordinatorUnavailable,
                reasonCode: "coordinator_connection_ended"
            )
            runTask = nil
            startReconnectTask()
        } catch is CancellationError {
            await cleanupConnection()
            runTask = nil
        } catch is CoordinatorDrainComplete {
            await cleanupConnection()
            recordConnectionFailureLifecycle(
                state: .coordinatorUnavailable,
                reasonCode: "coordinator_drain_complete"
            )
            runTask = nil
            print("coordinator reconnect attempt 1 scheduled after drain")
            try? await Task.sleep(nanoseconds: reconnectGraceNanoseconds)
            startReconnectTask()
        } catch is CoordinatorAuthUpgradeReconnect {
            await cleanupConnection()
            if !operatorPaused {
                _ = try? recordLifecycleTransition(
                    to: .locallyReadyConnecting,
                    reasonCode: "coordinator_auth_upgrade_reconnect",
                    compatibilitySetID: installedCompatibilitySetID()
                )
            }
            runTask = nil
            print("coordinator reconnect scheduled after provisional token adoption")
            try? await Task.sleep(nanoseconds: reconnectGraceNanoseconds)
            startReconnectTask()
        } catch is CoordinatorCatalogAdoptionReconnect {
            await cleanupConnection()
            runTask = nil
            guard !Task.isCancelled, !signalShutdownStarted else { return }
            try? await Task.sleep(nanoseconds: reconnectInitialBackoffNanoseconds)
            guard !Task.isCancelled, !signalShutdownStarted else { return }
            startReconnectTask()
        } catch {
            await cleanupConnection()
            let classification = Self.lifecycleClassification(for: error)
            recordConnectionFailureDiagnostic(reasonCode: classification.reasonCode, error: error)
            recordConnectionFailureLifecycle(
                state: classification.state,
                reasonCode: classification.reasonCode
            )
            runTask = nil
            print("WARN coordinator rotated session ended last_error=\(error)")
            startReconnectTask()
        }
    }

    private func connectAndRun() async throws {
        let socket = try await openWebSocket()
        if credentialBootstrap || wsTunneledMode {
            try await connectAndRunTier2(socket: socket)
        } else {
            try await connectAndRunLegacy(socket: socket)
        }
    }

    private func openWebSocket() async throws -> ProviderWebSocketTask {
        var request = URLRequest(url: coordinatorURL)
        // M1-1 / XSEC-1: attach Authorization: Bearer when the operator has
        // issued this provider a token. Coordinator validates the header in
        // its WS upgrade path (server.go:236-262) and rejects with
        // CloseInvalidToken when auth.require_provider_tokens=true.
        // The token never appears in log lines — redactedURL only logs the
        // URL, not headers, and we don't dump headers anywhere.
        let attachesBearer = !credentialBootstrap && providerToken != nil
        if attachesBearer, let token = providerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let socket = webSocketFactory(request)
        webSocket = socket
        socket.resume()
        Self.keepaliveDebug("ws_resume url=\(Self.redactedURL(coordinatorURL)) token=\(attachesBearer ? "present" : "absent")")
        return socket
    }

    private func connectAndRunTier2(socket: ProviderWebSocketTask) async throws {
        do {
            let authAttempt = Tier2AuthAttempt()
            let initialMessage = trustedPoolCapableInitialMessage(await authInitialMessage(attempt: authAttempt))
            try await send(initialMessage)
            let challenge: [String: Any] = try await receiveAuthChallenge(from: socket)
            let session = try makeTier2Session(attempt: authAttempt, challenge: challenge)
            try await send(try await authProofMessage(
                challenge: challenge,
                attempt: authAttempt,
                initialMessage: initialMessage
            ))
            let response = try await receiveAuthResponse(from: socket)
            try await acceptAuthResponse(response, session: session)
            installTier2Session(session, socket: socket)
            try await receiveLoop(socket)
        } catch {
            guard !coordinatorSessionAccepted else {
                throw error
            }
            if let closeError = Self.authProtocolErrorFromCloseDiagnostics(socket) {
                throw closeError
            }
            throw error
        }
    }

    private static func authProtocolErrorFromCloseDiagnostics(_ socket: ProviderWebSocketTask) -> CoordinatorAuthError? {
        guard let closeCode = socket.closeCodeRawValueForDiagnostics else {
            return nil
        }
        let reason = sanitizedDiagnosticText(socket.closeReasonTextForDiagnostics ?? "")
        switch closeCode {
        case 4001 where reason.hasPrefix("invalid_auth_request"):
            return .rejected(
                code: "invalid_auth_request",
                message: reason.isEmpty ? "coordinator closed invalid auth_request" : reason
            )
        case 4001 where reason == "autotune_evidence_required"
            || reason == "autotune_evidence_invalid"
            || reason == "autotune_evidence_binary_version_mismatch"
            || reason == "autotune_model_uncatalogued"
            || reason == "autotune_model_cap_exceeded"
            || reason == "autotune_gate_unavailable"
            || reason == "catalog_incompatible":
            // Pearl hello-gate / catalog admission closes use CloseInvalidHello
            // (4001). Remap them so lifecycle UX can distinguish pending
            // hardware verification from generic reconnect (#582).
            return .rejected(code: reason, message: reason)
        case 4005 where reason == "invalid_token" ||
            reason == "bootstrap_identity_mismatch" ||
            reason == "bootstrap_token_used" ||
            reason == "bootstrap_token_expired" ||
            reason == "referral_required" ||
            reason == "referral_invalid" ||
            reason == "referral_expired" ||
            reason == "referral_revoked" ||
            reason == "referral_exhausted" ||
            reason == "referral_conflict":
            return .rejected(code: reason, message: reason)
        case 4004 where reason.hasPrefix("version_unsupported"):
            // Issue #767: the coordinator's hard binary-version floor
            // (`coordinator_advertised_version.required_binary_version`) closes
            // with CloseVersionUnsupported and a reason shaped
            // "version_unsupported: binary_version <ours> below required <theirs>".
            // Before this case the close fell through to `default: nil`, so the
            // raw transport error propagated and the reconnect loop retried
            // forever — the operator saw an unexplained flap instead of an
            // upgrade directive. The FULL reason is carried in `message` so the
            // required target can be parsed out; see requiredBinaryVersion(from:).
            return .rejected(code: "version_unsupported", message: reason)
        case 4008 where reason == "credential_bootstrap_rate_limited":
            return .rejected(code: reason, message: reason)
        case 4000 where reason == "unrecognized auth message":
            return .invalidMessage(reason)
        default:
            return nil
        }
    }

    private func connectAndRunLegacy(socket: ProviderWebSocketTask) async throws {
        tier2Session = nil
        pendingAEADRekey = nil
        preparingAEADRekeyID = nil
        inBandAEADRekeyEnabled = false
        // endpoint_url legacy mode — no relay needed.
        inferenceRelay = nil
        do {
            try await send(await helloMessage())
            try await receiveLoop(socket)
        } catch {
            if let closeError = Self.authProtocolErrorFromCloseDiagnostics(socket) {
                throw closeError
            }
            throw error
        }
    }

    // Receive/handle decoupling (provider WS drain fix). Previously this loop
    // ran `await socket.receive()` then `await handle(message)` serially on the
    // CoordinatorClient actor. While handle() suspended — drain's
    // waitUntilDrained (up to drainTimeoutSeconds), warm_up's two state_update
    // writes, acceptCoordinatorSession's token-persist + state_update, or an
    // InferenceRelay actor hop — the actor could not re-enter the loop to call
    // the next receive(). The OS WS read buffer backed up, TCP backpressure made
    // the coordinator's heartbeat/control writes block and time out (~30-48s),
    // and the coordinator dropped the session. A constrained provider thus never
    // held a steady `ready` heartbeat.
    //
    // The fix splits receiving from handling across two structured child tasks:
    //   - the receive task does only `socket.receive()` -> `continuation.yield`
    //     and loops straight back, so the socket is always drained promptly;
    //   - one drainer task consumes the stream and calls handle() serially,
    //     preserving inbound frame ordering (control/heartbeat frames are no
    //     longer blocked by inference handling, which spawns its own child Task
    //     in InferenceRelay and returns quickly).
    // The inbox is .unbounded: AsyncStream.yield never suspends, so it never
    // re-introduces producer backpressure, and unbounded never drops a control
    // frame (a bounded buffering policy would silently drop cancel/drain/
    // inference frames). On any handle() throw (e.g. CoordinatorDrainComplete or
    // a send failure) the drainer rethrows; the first child to finish ends the
    // connection and the group cancels its sibling, so the error unwinds to
    // runReconnectLoop exactly as before.
    private func receiveLoop(_ socket: ProviderWebSocketTask) async throws {
        let (inbox, continuation) = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.makeStream(
            of: URLSessionWebSocketTask.Message.self,
            bufferingPolicy: .unbounded
        )

        // SPEC-001-R012: messages may now be up to 64 MiB, so the unbounded
        // inbox is bounded by bytes instead: received-but-unhandled messages
        // past the budget end the session (reconnect) rather than grow memory.
        let backlog = CoordinatorInboundBacklog(limitBytes: coordinatorInboundBacklogLimitBytes)
        let preflightCell = providerStatus.preflightCell
        let preflightWarmModels = warmModels?.views
        let preflightPrimaryNames = preflightPrimaryNames
        let preflightSendOverride = sendOverride
        let preflightInflight = CoordinatorInflightCounter(limit: coordinatorPreflightFastPathLimit)
        let inboundLiveness = inboundLiveness
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Receive task: keep the socket drained. Captures `socket` and
            // `continuation` (both Sendable), never `self`, so nothing here
            // hops onto the actor and stalls the next receive().
            group.addTask {
                do {
                    while !Task.isCancelled {
                        let message: URLSessionWebSocketTask.Message
                        message = try await socket.receive()
                        inboundLiveness.stamp()
                        // Issue #2246: answer preflight here, from the status
                        // snapshot cell, so the ack meets the coordinator's 2 s
                        // preflight timeout even while the drainer is busy with
                        // earlier frames or the status actor is held. The ack
                        // goes out on its own task so a slow send never stalls
                        // receive().
                        if let preflight = Self.inboundPreflight(message),
                            preflightInflight.tryAcquire()
                        {
                            Self.keepaliveDebug("ws_recv type=preflight fast_path=1")
                            Task {
                                defer { preflightInflight.release() }
                                let ack = Self.preflightAck(
                                    requestID: preflight.requestID,
                                    estimatedTokens: preflight.estimatedTokens,
                                    view: preflightCell.value,
                                    servedModelID: preflight.servedModelID,
                                    warmModels: preflightWarmModels?.value,
                                    primaryNames: preflightPrimaryNames
                                )
                                if let preflightSendOverride {
                                    try? await preflightSendOverride(ack)
                                } else {
                                    try? await Self.send(ack, to: socket)
                                }
                            }
                            continue
                        }
                        guard backlog.add(CoordinatorInboundBacklog.byteCount(of: message)) else {
                            Self.keepaliveDebug("ws_inbound_backlog_exceeded limit=\(backlog.limitBytes)")
                            throw CoordinatorInboundBacklogExceeded(limitBytes: backlog.limitBytes)
                        }
                        continuation.yield(message)
                    }
                    continuation.finish()
                } catch {
                    // Finishing normally here lets the drainer win group.next()
                    // and masks a socket failure as a clean disconnect.
                    continuation.finish(throwing: error)
                    Self.keepaliveDebug("ws_receive_error error=\(error)")
                    throw error
                }
            }

            // Drainer task: serial handle() preserves frame ordering. The actor
            // hop on self.handle is the serialization point and is race-free.
            group.addTask { [self] in
                for try await message in inbox {
                    try Task.checkCancellation()
                    defer { backlog.remove(CoordinatorInboundBacklog.byteCount(of: message)) }
                    try await handle(message)
                }
            }

            // The first child to finish (normal end or throw) ends the
            // connection; cancel the sibling and unwind. Rethrowing here
            // carries CoordinatorDrainComplete / receive errors to
            // runReconnectLoop unchanged.
            do {
                try await group.next()
            } catch {
                group.cancelAll()
                // A cancelled socket/child is a transport failure unless the
                // owning serving task itself was cancelled. Otherwise the
                // reconnect loop mistakes soft recovery for operator shutdown.
                if error is CancellationError, !Task.isCancelled {
                    throw URLError(.networkConnectionLost)
                }
                throw error
            }
            group.cancelAll()
        }
    }

    /// `cleanupConnection` only if no teardown happened since `epoch` was read.
    private func cleanupConnection(ifEpoch epoch: UInt64) async {
        guard connectionEpoch == epoch else { return }
        await cleanupConnection()
    }

    private func cleanupConnection() async {
        connectionEpoch &+= 1
        // A new session re-offers a parked or unsent tuple by itself.
        stopNativeMTPServedBankPoll()
        stopNativeMTPTupleOfferRetry()
        // Issue #2404: the session's canary ends with it. The slot stays held
        // until the probe task returns, so a probe that ignores cancellation
        // still blocks a second one.
        nativeMTPCanaryRun?.probe?.cancel()
        nativeMTPCanaryRun?.deadline?.cancel()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        let watchdogGeneration = heartbeatWatchdogGeneration
        // Keep the observer alive across suspending relay cleanup. Entering
        // teardown is not proof that local recovery can actually complete.
        if heartbeatWatchdogTask != nil {
            requestHeartbeatRecovery(generation: watchdogGeneration)
        }
        admissionPendingReadinessWatchTask?.cancel()
        admissionPendingReadinessWatchTask = nil
        activeBuyerServingHold = nil
        // Deliberately do NOT release the sleep assertion here: cleanupConnection
        // runs on every disconnect, and the provider must keep the Mac awake
        // while reconnecting. Serving intent is cleared explicitly instead — at
        // the terminal loop exits, on operator pause, and on stop() — never on a
        // transient disconnect.
        await inferenceRelay?.cancelAllAndClear()
        inferenceRelay = nil
        tier2Session = nil
        pendingAEADRekey = nil
        preparingAEADRekeyID = nil
        inBandAEADRekeyEnabled = false
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        coordinatorSessionAccepted = false
        lastNativeMTPTupleOfferDigest = nil
        nativeMTPTupleDisableReplayDigests.removeAll()
        nativeMTPTupleDisableReplaySet.removeAll()
        await clearRequestCapacityStateUpdateHandler()
        autoupdateCoordinatorPayload = [:]
        autoupdateCoordinatorPayloadIsV2 = false
        autoupdateAssignedProviderTokenAdopted = false
        autoupdateDemotionReason = "coordinator_disconnected"
        recommendedCompatibilitySetID = nil
        coordinatorRevocationNotice = nil
        updateOnlyHealthzRead = false
        revokedSessionRetryTask?.cancel()
        revokedSessionRetryTask = nil
        currentCoordinatorRecommendation = nil
        coordinatorRecommendationGeneration &+= 1
        try? autoupdateMarkerStore.clearCompatibilityAdmission()
        autoupdateTrustState = AutoUpdateTrustState(
            v2Accepted: false,
            tier: nil,
            encryptedLegValid: false,
            attestationRequired: false,
            attestationSatisfied: false,
            tokenConfigured: false,
            tokenValidated: false,
            bearerlessDuplicate: false,
            connected: false
        )
        await providerStatus.setCoordinatorSession(connected: false)
        if heartbeatWatchdogGeneration == watchdogGeneration {
            stopHeartbeatWatchdog()
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) async throws {
        // Received frames are positive liveness evidence too. Successful sends
        // alone do not prove remote receipt (the OS may still queue them).
        recordHeartbeatSuccess()

        let text: String
        switch message {
        case .string(let value):
            text = value
        case .data(let data):
            text = String(decoding: data, as: UTF8.self)
        @unknown default:
            try await sendNAK(inReplyTo: "unknown", code: "unsupported_frame", message: "Unsupported WebSocket frame")
            return
        }

        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let dict = raw as? [String: Any],
              let type = dict["type"] as? String
        else {
            try await sendNAK(inReplyTo: "unknown", code: "invalid_json", message: "Coordinator message must be a JSON object")
            return
        }
        Self.keepaliveDebug("ws_recv type=\(type) bytes=\(text.utf8.count)")

        switch type {
        case "hello_ack":
            // Only a session's first ack may end it for a catalog re-hello.
            try await acceptCoordinatorSession(
                dict,
                reason: "coordinator hello_ack received",
                rehelloOnCatalogAdoption: !coordinatorSessionAccepted
            )
            // SPEC-049-R031 item 12: offer a staged identity key once the
            // session is accepted. Best effort; a revoked session never asks.
            if coordinatorRevocationNotice == nil {
                try? await sendPrivacyKeyRotationRequestIfDue()
            }
        case "ownership_event":
            try await handleOwnershipEvent(dict)
        case "ownership_status":
            try await handleOwnershipStatus(dict)
        case "preflight":
            try await handlePreflight(dict)
        case "aead_rekey_request":
            try await handleAEADRekeyRequest(dict)
        case "aead_rekey_commit":
            try await handleAEADRekeyCommit(dict)
        case "inference_request":
            // SPEC-036 FR-26: a scorer-only session refuses buyer work even
            // if a coordinator routes it some. The NAK names the request so
            // the coordinator fails it at once instead of waiting it out.
            if computeScoreReference {
                let reply = (dict["request_id"] as? String).flatMap(ChatCompletionRequest.normalizedRequestID) ?? type
                try await sendNAK(
                    inReplyTo: reply,
                    code: "unknown_message_type",
                    message: "Unrecognized message type: '\(type)'"
                )
                return
            }
            guard wsTunneledMode, let inferenceRelay else {
                try await sendNAK(
                    inReplyTo: type,
                    code: "unknown_message_type",
                    message: "Unrecognized message type: '\(type)'"
                )
                return
            }
            try await inferenceRelay.handleInferenceRequest(dict)
        case LosslessnessProbeProtocol.requestType, LosslessnessProbeProtocol.encryptedRequestType:
            try await handleLosslessnessProbeRequest(dict)
        case "compute_integrity_probe_v1.request", "compute_integrity_probe_v1.encrypted_request":
            try await handleNativePathProbeRequest(dict, profile: NativePathProbeProtocol.compute)
        case "cancel_request":
            guard wsTunneledMode, let inferenceRelay else {
                try await sendNAK(
                    inReplyTo: type,
                    code: "unknown_message_type",
                    message: "Unrecognized message type: '\(type)'"
                )
                return
            }
            try await inferenceRelay.handleCancelRequest(dict)
        case "conversation_cache_purge":
            guard wsTunneledMode, let inferenceRelay else {
                try await sendNAK(
                    inReplyTo: type,
                    code: "unknown_message_type",
                    message: "Unrecognized message type: '\(type)'"
                )
                return
            }
            try await inferenceRelay.handleConversationCachePurge(dict)
        case "drain":
            // SPEC-001 v1.1.3: coordinator drain stops registration only.
            // The local buyer HTTP server keeps serving. Throwing
            // CoordinatorDrainComplete unwinds connectAndRun and signals
            // the reconnect loop to wait a grace period before reconnecting.
            try await drainFromCoordinator(reason: "coordinator drain requested")
            throw CoordinatorDrainComplete()
        case "warm_up":
            guard !operatorPaused else {
                // A paused provider is not warmed back into routing; restate the pause.
                try await sendStateUpdate(state: .unavailable, reason: "operator_paused")
                return
            }
            try await sendStateUpdate(state: .degraded, reason: "coordinator warm_up requested")
            try await sendStateUpdate(state: .ready, reason: "warm_up complete")
        case "se_liveness_challenge":
            try await handleSELivenessChallenge(dict)
        case "privacy_key_rotation_challenge":
            try await handlePrivacyKeyRotationChallenge(dict)
        case "privacy_key_rotation_result":
            try await handlePrivacyKeyRotationResult(dict)
        case "privacy_posture_challenge":
            try await handlePrivacyPostureChallenge(dict)
        case "native_mtp_canary_request_v1":
            try await handleNativeMTPCanaryRequest(dict)
        case "native_mtp_tuple_disable_v1":
            try await handleNativeMTPTupleDisable(dict)
        case "compatibility_policy_v1":
            // Not acceptCoordinatorSession: a second hello_ack would clear v2
            // autoupdate trust. A malformed frame is NAK'd here and must not
            // throw, because a throw tears down the receive loop.
            await handleCompatibilityPolicy(dict)
        case ComputeScoreProtocol.requestType:
            try await handleComputeScoreRequest(dict)
        case let shardType where ShardGroupWire.inboundTypes.contains(shardType):
            // SPEC-036 FR-26: a scorer-only session takes no part in a shard group.
            if computeScoreReference {
                let reply = (dict["request_id"] as? String).flatMap(ChatCompletionRequest.normalizedRequestID) ?? type
                try await sendNAK(inReplyTo: reply, code: "unknown_message_type", message: "Unrecognized message type: '\(type)'")
                return
            }
            guard let participant = modelRuntime as? any ShardGroupCoordinatorParticipant else {
                try await sendNAK(inReplyTo: type, code: "unknown_message_type", message: "Unrecognized message type: '\(type)'")
                return
            }
            await participant.handleShardCoordinatorMessage(data)
            await sendShardGroupMessages(sessionStarted: false)
        default:
            try await sendNAK(
                inReplyTo: type,
                code: "unknown_message_type",
                message: "Unrecognized message type: '\(type)'"
            )
        }
    }

    private func handleNativeMTPTupleDisable(_ message: [String: Any]) async throws {
        do {
            try Self.rejectUnknownFields(message, allowed: [
                "type", "version", "provider_id", "assigned_id", "target_generation",
                "native_mtp_admission_tuple_sha256", "served_snapshot_id",
                "native_mtp_runtime_tuple_sha256",
                "reason", "nonce", "issued_at", "request_digest",
            ])
            guard try Self.requiredString(message, "type") == "native_mtp_tuple_disable_v1",
                  Self.intValue(message["version"]) == 1,
                  coordinatorSessionAccepted,
                  try Self.boundedString(message, "provider_id", maxBytes: 128) == providerID,
                  try Self.boundedString(message, "assigned_id", maxBytes: 128) == acceptedAssignedProviderID else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable binding")
            }
            let targetGeneration = try Self.uint64Value(message["target_generation"], field: "target_generation")
            let admissionTupleSHA256 = try Self.sha256String(message, "native_mtp_admission_tuple_sha256")
            let servedSnapshotID = try Self.boundedString(message, "served_snapshot_id", maxBytes: 128)
            let runtimeTupleSHA256 = try Self.sha256String(message, "native_mtp_runtime_tuple_sha256")
            let expectedRuntimeTupleSHA256 = try Self.nativeMTPRuntimeTupleSHA256(
                providerID: providerID,
                assignedID: acceptedAssignedProviderID ?? "",
                targetGeneration: targetGeneration,
                nativeMTPAdmissionTupleSHA256: admissionTupleSHA256,
                servedSnapshotID: servedSnapshotID
            )
            guard runtimeTupleSHA256 == expectedRuntimeTupleSHA256 else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable identity")
            }
            let reason = try Self.boundedString(message, "reason", maxBytes: 64)
            guard Self.nativeMTPTupleDisableReasons.contains(reason) else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable reason")
            }
            let nonce = try Self.boundedString(message, "nonce", maxBytes: 32)
            guard nonce.count == 32,
                  nonce.unicodeScalars.allSatisfy({ scalar in
                      (UnicodeScalar("0").value...UnicodeScalar("9").value).contains(scalar.value) ||
                          (UnicodeScalar("a").value...UnicodeScalar("f").value).contains(scalar.value)
                  }) else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable nonce")
            }
            let issuedAt = try Self.boundedString(message, "issued_at", maxBytes: 64)
            guard let issuedDate = Self.parseISO8601Date(issuedAt), abs(issuedDate.timeIntervalSinceNow) <= 300 else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable issued_at")
            }
            let requestDigest = try Self.sha256String(message, "request_digest")
            let expectedRequestDigest = try Self.nativeMTPTupleDisableRequestDigest(
                providerID: providerID,
                assignedID: acceptedAssignedProviderID ?? "",
                targetGeneration: targetGeneration,
                nativeMTPAdmissionTupleSHA256: admissionTupleSHA256,
                servedSnapshotID: servedSnapshotID,
                nativeMTPRuntimeTupleSHA256: runtimeTupleSHA256,
                reason: reason,
                nonce: nonce,
                issuedAt: issuedAt
            )
            guard requestDigest == expectedRequestDigest,
                  !nativeMTPTupleDisableReplaySet.contains(requestDigest) else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP tuple disable request digest")
            }
            Self.logNativeMTPCanary(Self.nativeMTPCanaryLogLine(
                event: "native_mtp_tuple_disable_received",
                fields: [
                    ("reason", reason),
                    ("target_generation", String(targetGeneration)),
                    ("issued_at", issuedAt),
                ]
            ))
            nativeMTPTupleDisableReplaySet.insert(requestDigest)
            nativeMTPTupleDisableReplayDigests.append(requestDigest)
            if nativeMTPTupleDisableReplayDigests.count > 256 {
                let evicted = nativeMTPTupleDisableReplayDigests.removeFirst()
                nativeMTPTupleDisableReplaySet.remove(evicted)
            }
            // The handler suspends; a disconnect can start a new session
            // meanwhile. The rejection belongs to this session and this offer.
            let rejectingEpoch = connectionEpoch
            let rejectedOffer = lastSentNativeMTPTupleOffer
            if reason == "bank_mismatch" {
                await registerNativeMTPParkedTupleDiscardHandlerIfNeeded()
            }
            await nativeMTPTupleDisableHandler(NativeMTPTupleDisablePayload(
                providerID: providerID,
                assignedID: acceptedAssignedProviderID ?? "",
                targetGeneration: targetGeneration,
                nativeMTPAdmissionTupleSHA256: admissionTupleSHA256,
                servedSnapshotID: servedSnapshotID,
                nativeMTPRuntimeTupleSHA256: runtimeTupleSHA256,
                reason: reason,
                nonce: nonce,
                issuedAt: issuedAt,
                requestDigest: requestDigest
            ))
            let sessionUnchanged = connectionEpoch == rejectingEpoch
            if reason == "bank_mismatch",
               let offer = rejectedOffer,
               offer != nativeMTPDiscardedParkedOffer,
               offer.nativeMTPAdmissionTupleSHA256 == admissionTupleSHA256,
               offer.servedSnapshotID == servedSnapshotID,
               offer.targetGeneration == targetGeneration {
                // Recorded against the rejecting session: when a new session
                // began during the handler, that session is still due its
                // one re-offer.
                nativeMTPTupleReofferGate.park(
                    offer,
                    session: rejectingEpoch,
                    observedCoordinatorBankSHA256: observedCoordinatorNativeMTPBankSHA256
                )
                Self.logNativeMTPTupleOffer(
                    action: "parked",
                    detail: "reason=bank_mismatch target_generation=\(targetGeneration) challenge_bank_release_id=\(Self.sanitizedDiagnosticText(offer.challengeBankReleaseID, maxLength: 120))"
                )
                if sessionUnchanged {
                    startNativeMTPServedBankPollIfNeeded()
                } else {
                    await offerNativeMTPTupleOnCurrentSession()
                }
            } else if reason != "bank_mismatch" {
                nativeMTPTupleReofferGate.clear()
                stopNativeMTPServedBankPoll()
            }
            if sessionUnchanged {
                lastNativeMTPTupleOfferDigest = nil
            }
        } catch {
            Self.logNativeMTPCanary(Self.nativeMTPCanaryLogLine(
                event: "native_mtp_tuple_disable_nak",
                fields: [
                    ("reason", (message["reason"] as? String) ?? "none"),
                    ("code", "invalid_message"),
                ]
            ))
            try await sendNAK(
                inReplyTo: "native_mtp_tuple_disable_v1",
                code: "invalid_message",
                message: "invalid native_mtp_tuple_disable_v1"
            )
        }
    }

    private func handleAEADRekeyRequest(_ message: [String: Any]) async throws {
        guard Self.intValue(message["version"]) == 1,
              let rekeyID = message["rekey_id"] as? String, !rekeyID.isEmpty,
              let assignedID = message["assigned_id"] as? String,
              assignedID == acceptedAssignedProviderID,
              let reason = message["reason"] as? String,
              reason == "request_threshold" || reason == "age_threshold",
              let oldKID = message["old_kid"] as? String,
              let coordinatorPublicKey = message["coordinator_ecdh_public_key"] as? String,
              let selectedAEAD = message["selected_aead"] as? String,
              selectedAEAD == Tier2ProviderSession.aeadSuite,
              let expiresAtRaw = message["expires_at"] as? String,
              let expiresAt = Self.parseAEADRekeyExpiry(expiresAtRaw),
              expiresAt > Date(),
              inBandAEADRekeyEnabled,
              let activeSession = tier2Session,
              activeSession.assignedID == assignedID,
              activeSession.keyID == oldKID,
              preparingAEADRekeyID == nil,
              pendingAEADRekey == nil
        else {
            throw CoordinatorAuthError.invalidMessage("invalid aead_rekey_request binding")
        }

        preparingAEADRekeyID = rekeyID
        do {
            guard let remainingSeconds = Self.rekeyWaitSeconds(until: expiresAt) else {
                throw CoordinatorAuthError.invalidMessage("expired aead_rekey_request")
            }
            if let inferenceRelay,
               await !inferenceRelay.waitUntilIdle(timeoutSeconds: remainingSeconds) {
                throw CoordinatorAuthError.invalidMessage("aead_rekey_request timed out waiting for idle relay")
            }
            guard preparingAEADRekeyID == rekeyID,
                  pendingAEADRekey == nil,
                  coordinatorSessionAccepted,
                  inBandAEADRekeyEnabled,
                  acceptedAssignedProviderID == assignedID,
                  expiresAt > Date(),
                  tier2Session?.keyID == oldKID
            else {
                throw CoordinatorAuthError.invalidMessage("stale aead_rekey_request after idle wait")
            }

            let attempt = Tier2AuthAttempt()
            let nextSession = try Tier2ProviderSession(
                attempt: attempt,
                providerID: providerID,
                assignedID: assignedID,
                coordinatorPublicKeyBase64URL: coordinatorPublicKey,
                selectedAEAD: selectedAEAD,
                expectedKeyID: nil
            )
            if message["response_chunk_plaintext_envelope"] as? Bool == true {
                nextSession.enableResponseChunkPlaintextEnvelope()
            }
            pendingAEADRekey = PendingAEADRekey(
                rekeyID: rekeyID,
                assignedID: assignedID,
                oldKID: oldKID,
                coordinatorPublicKey: coordinatorPublicKey,
                providerPublicKey: attempt.publicKeyBase64URL,
                selectedAEAD: selectedAEAD,
                expiresAtRaw: expiresAtRaw,
                expiresAt: expiresAt,
                session: nextSession
            )
            preparingAEADRekeyID = nil
            try await send([
                "type": "aead_rekey_response",
                "version": 1,
                "rekey_id": rekeyID,
                "assigned_id": assignedID,
                "old_kid": oldKID,
                "new_kid": nextSession.keyID,
                "provider_ecdh_public_key": attempt.publicKeyBase64URL,
            ])
        } catch {
            if preparingAEADRekeyID == rekeyID {
                preparingAEADRekeyID = nil
            }
            if pendingAEADRekey?.rekeyID == rekeyID {
                pendingAEADRekey = nil
            }
            throw error
        }
    }

    private func handleAEADRekeyCommit(_ message: [String: Any]) async throws {
        guard let pending = pendingAEADRekey,
              pending.expiresAt > Date(),
              Self.intValue(message["version"]) == 1,
              message["rekey_id"] as? String == pending.rekeyID,
              message["assigned_id"] as? String == pending.assignedID,
              message["old_kid"] as? String == pending.oldKID,
              message["new_kid"] as? String == pending.session.keyID,
              coordinatorSessionAccepted,
              inBandAEADRekeyEnabled,
              acceptedAssignedProviderID == pending.assignedID,
              tier2Session?.keyID == pending.oldKID
        else {
            throw CoordinatorAuthError.invalidMessage("invalid aead_rekey_commit binding")
        }

        let proofData = try pending.session.openAEADRekeyCommit(message, rekeyID: pending.rekeyID)
        guard let proofObject = try JSONSerialization.jsonObject(with: proofData) as? [String: Any],
              proofObject["type"] as? String == "aead_rekey_proof",
              Self.intValue(proofObject["version"]) == 1,
              proofObject["rekey_id"] as? String == pending.rekeyID,
              proofObject["provider_id"] as? String == providerID,
              proofObject["assigned_id"] as? String == pending.assignedID,
              proofObject["old_kid"] as? String == pending.oldKID,
              proofObject["new_kid"] as? String == pending.session.keyID,
              proofObject["provider_ecdh_public_key"] as? String == pending.providerPublicKey,
              proofObject["coordinator_ecdh_public_key"] as? String == pending.coordinatorPublicKey,
              proofObject["selected_aead"] as? String == pending.selectedAEAD,
              proofObject["expires_at"] as? String == pending.expiresAtRaw
        else {
            throw CoordinatorAuthError.invalidMessage("invalid aead_rekey_commit proof")
        }

        guard let remainingSeconds = Self.rekeyWaitSeconds(until: pending.expiresAt) else {
            throw CoordinatorAuthError.invalidMessage("expired aead_rekey_commit")
        }
        if let inferenceRelay,
           await !inferenceRelay.waitUntilIdle(timeoutSeconds: remainingSeconds) {
            throw CoordinatorAuthError.invalidMessage("aead_rekey_commit timed out waiting for idle relay")
        }
        guard pendingAEADRekey?.rekeyID == pending.rekeyID,
              pending.expiresAt > Date(),
              coordinatorSessionAccepted,
              inBandAEADRekeyEnabled,
              acceptedAssignedProviderID == pending.assignedID,
              tier2Session?.keyID == pending.oldKID
        else {
            throw CoordinatorAuthError.invalidMessage("stale aead_rekey_commit after idle wait")
        }
        let committedEnvelope = try pending.session.sealAEADRekeyCommitted(rekeyID: pending.rekeyID, proof: proofData)
        let committed: [String: Any] = [
            "type": "aead_rekey_committed",
            "version": 1,
            "rekey_id": pending.rekeyID,
            "assigned_id": pending.assignedID,
            "old_kid": pending.oldKID,
            "new_kid": pending.session.keyID,
            "encrypted": true,
            "enc": committedEnvelope,
        ]

        // Never roll back to the old epoch after proving possession of the new
        // keys. If the acknowledgement send fails, normal connection cleanup
        // forces a fresh full authentication instead of reusing counters.
        installTier2SessionForCurrentConnection(pending.session)
        pendingAEADRekey = nil
        try await send(committed)
    }

    private static func parseAEADRekeyExpiry(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: raw) {
            return parsed
        }
        let wholeSeconds = ISO8601DateFormatter()
        wholeSeconds.formatOptions = [.withInternetDateTime]
        return wholeSeconds.date(from: raw)
    }

    private static func rekeyWaitSeconds(until expiry: Date) -> Int? {
        let remaining = expiry.timeIntervalSinceNow
        guard remaining.isFinite, remaining > 0 else {
            return nil
        }
        return max(1, Int(min(ceil(remaining), Double(Int32.max))))
    }

    private func handleNativeMTPCanaryRequest(_ message: [String: Any]) async throws {
        let request: NativeMTPCanaryRequestPayload
        do {
            request = try Self.decodeNativeMTPCanaryRequest(message)
            guard coordinatorSessionAccepted,
                  request.providerID == providerID,
                  request.assignedID == acceptedAssignedProviderID
            else {
                throw CoordinatorAuthError.invalidMessage("native MTP canary session binding mismatch")
            }
        } catch {
            Self.logNativeMTPCanary(Self.nativeMTPCanaryLogLine(
                event: "native_mtp_canary_request_nak",
                fields: [
                    ("challenge_id", (message["challenge_id"] as? String) ?? "none"),
                    ("code", "invalid_message"),
                ]
            ))
            try await sendNAK(
                inReplyTo: "native_mtp_canary_request_v1",
                code: "invalid_message",
                message: "invalid native_mtp_canary_request_v1"
            )
            return
        }
        Self.logNativeMTPCanary(Self.nativeMTPCanaryLogLine(
            event: "native_mtp_canary_request_received",
            fields: [
                ("challenge_id", request.challengeID),
                ("request_id", request.requestID),
                ("target_generation", String(request.targetGeneration)),
                ("expires_at", request.expiresAt),
            ]
        ))

        let started = DispatchTime.now().uptimeNanoseconds
        let epoch = connectionEpoch
        // Issue #2404: the canary runs off the inbound handler, like compute
        // score, so a probe waiting on scheduler admission cannot hold up the
        // frames behind it. The slot is held until the probe task itself ends,
        // so a probe that ignores cancellation never gets a second one beside
        // it; a request meanwhile gets the `unavailable` reply at once.
        guard nativeMTPCanaryRun == nil else {
            await sendNativeMTPCanaryReply(
                Self.inconclusiveNativeMTPCanaryResult(
                    request: request,
                    diagnostic: "native MTP canary already running"
                ),
                epoch: epoch,
                started: started,
                outcome: "busy"
            )
            return
        }
        nativeMTPCanaryRunCounter &+= 1
        let runID = nativeMTPCanaryRunCounter
        let delay = Self.nativeMTPCanaryReplyDelay(
            issuedAt: request.issuedAt,
            expiresAt: request.expiresAt,
            margin: nativeMTPCanaryReplyMarginSeconds
        )
        let executor = nativeMTPCanaryExecutor
        // Both tasks hold self weakly: the client owns them, and a probe that
        // never returns must not keep the client alive.
        let probe = Task { [weak self] in
            let result = await executor(request)
            await self?.finishNativeMTPCanary(
                runID: runID,
                request: request,
                result: result,
                epoch: epoch,
                started: started
            )
        }
        let deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.expireNativeMTPCanary(runID: runID, request: request, epoch: epoch, started: started)
        }
        nativeMTPCanaryRun = NativeMTPCanaryRun(id: runID, replied: false, probe: probe, deadline: deadline)
    }

    /// Issue #2404: the reply must reach the coordinator before `expires_at`
    /// (SPEC-048 MTP-16: 60 s), or its sweep records a timeout and disables
    /// the tuple. The bound is the request's own issued-to-expiry window,
    /// counted on the provider's monotonic clock from when the request is
    /// handled, minus the margin; wall clocks are never compared, so provider
    /// clock skew cannot move it. A window that is absent, malformed or not
    /// positive counts as the coordinator's default 60 s. The margin covers
    /// transit and the coordinator's evaluation, which rejects any result
    /// after `expires_at`.
    static let nativeMTPCanaryReplyMarginDefaultSeconds: TimeInterval = 10
    static let nativeMTPCanaryDefaultWindowSeconds: TimeInterval = 60

    static func nativeMTPCanaryReplyDelay(
        issuedAt: String,
        expiresAt: String,
        margin: TimeInterval
    ) -> TimeInterval {
        var window = nativeMTPCanaryDefaultWindowSeconds
        if let issued = parseISO8601Date(issuedAt),
           let expiry = parseISO8601Date(expiresAt) {
            let parsed = expiry.timeIntervalSince(issued)
            if parsed.isFinite, parsed > 0 {
                window = parsed
            }
        }
        // Far-future test windows only; a real window is 60 s.
        let bound = min(window, 3_600) - margin
        return bound > 0 ? bound : 0
    }

    private func finishNativeMTPCanary(
        runID: UInt64,
        request: NativeMTPCanaryRequestPayload,
        result: NativeMTPCanaryResultPayload,
        epoch: UInt64,
        started: UInt64
    ) async {
        guard let run = nativeMTPCanaryRun, run.id == runID else { return }
        run.deadline?.cancel()
        nativeMTPCanaryRun = nil
        guard !run.replied else { return }
        var reply = result
        var outcome = "result"
        do {
            try Self.validateNativeMTPCanaryResult(result, request: request)
        } catch {
            reply = Self.inconclusiveNativeMTPCanaryResult(
                request: request,
                diagnostic: "native MTP canary executor returned invalid result"
            )
            outcome = "invalid_result"
        }
        await sendNativeMTPCanaryReply(reply, epoch: epoch, started: started, outcome: outcome)
    }

    private func expireNativeMTPCanary(
        runID: UInt64,
        request: NativeMTPCanaryRequestPayload,
        epoch: UInt64,
        started: UInt64
    ) async {
        guard var run = nativeMTPCanaryRun, run.id == runID, !run.replied else { return }
        run.replied = true
        run.probe?.cancel()
        nativeMTPCanaryRun = run
        await sendNativeMTPCanaryReply(
            Self.inconclusiveNativeMTPCanaryResult(
                request: request,
                diagnostic: "native MTP canary deadline: probe did not finish"
            ),
            epoch: epoch,
            started: started,
            outcome: "deadline"
        )
    }

    /// Sends on the session the request arrived on; a reply for an ended
    /// session is dropped with a log line, never sent on a later session.
    private func sendNativeMTPCanaryReply(
        _ reply: NativeMTPCanaryResultPayload,
        epoch: UInt64,
        started: UInt64,
        outcome: String
    ) async {
        let elapsedMS = (DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000
        var dropReason: String?
        if connectionEpoch != epoch || !coordinatorSessionAccepted {
            dropReason = "session_ended"
        } else {
            do {
                try await send(reply.wireObject)
            } catch {
                dropReason = "send_failed"
            }
        }
        Self.logNativeMTPCanary(Self.nativeMTPCanaryLogLine(
            event: dropReason == nil ? "native_mtp_canary_result_sent" : "native_mtp_canary_result_dropped",
            fields: [
                ("challenge_id", reply.challengeID),
                ("request_id", reply.requestID),
                ("terminal_reason", reply.terminalReason),
                ("decode_path", reply.actualDecodePath),
                ("diagnostic", reply.diagnostic ?? "none"),
                ("outcome", outcome),
                ("elapsed_ms", String(elapsedMS)),
            ] + (dropReason.map { [("reason", $0)] } ?? [])
        ))
    }

    func setNativeMTPCanaryReplyMarginForTest(seconds: TimeInterval) {
        nativeMTPCanaryReplyMarginSeconds = seconds
    }

    func nativeMTPCanaryInFlightForTest() -> Bool {
        nativeMTPCanaryRun != nil
    }

    /// Issue #2404: one line per native-MTP canary and disable step, so a
    /// timeout shows which side lost the frame. Values are identifiers and
    /// closed-set words only; challenge content and prompts are never logged.
    private static func logNativeMTPCanary(_ line: String) {
        FileHandle.standardError.write(Data(line.utf8))
    }

    static func nativeMTPCanaryLogLine(event: String, fields: [(String, String)]) -> String {
        let detail = fields
            .map { "\($0.0)=\(sanitizedDiagnosticText($0.1, maxLength: 128).replacingOccurrences(of: " ", with: "_"))" }
            .joined(separator: " ")
        return "event=\(event) \(detail)\n"
    }

    /// The status `last_reason` for a coordinator disable: the coordinator's
    /// own reason, so a canary timeout no longer reads as a revocation.
    /// `tuple_revoked` stays for a reason this provider does not know.
    static func nativeMTPStatusReason(forCoordinatorDisable reason: String) -> NativeMTPStatusReason {
        switch reason {
        case "mismatch": return .canaryMismatch
        case "timeout": return .canaryTimeout
        case "expired": return .canaryExpired
        case "fallback": return .canaryFallback
        case "ordinary_or_classic": return .canaryOrdinaryOrClassic
        case "operator": return .coordinatorOperator
        default: return .tupleRevoked
        }
    }

    /// SPEC-036 FR-21. The job runs off the receive loop so buyer frames keep
    /// flowing; one job at a time, a second concurrent request is answered
    /// `unavailable`. Nothing from the body or output is logged.
    private func handleComputeScoreRequest(_ message: [String: Any]) async throws {
        guard let executor = computeScoreExecutor else {
            try await sendNAK(
                inReplyTo: ComputeScoreProtocol.requestType,
                code: "unknown_message_type",
                message: "Unrecognized message type: '\(ComputeScoreProtocol.requestType)'"
            )
            return
        }
        let request: ComputeScoreProtocol.Request
        do {
            request = try ComputeScoreProtocol.decodeRequest(message)
        } catch let error as ComputeScoreProtocol.DecodeError {
            guard let echo = ComputeScoreProtocol.echoRequest(message), computeScoreSessionBound(echo) else {
                try await sendNAK(
                    inReplyTo: ComputeScoreProtocol.requestType,
                    code: "invalid_message",
                    message: "invalid \(ComputeScoreProtocol.requestType)"
                )
                return
            }
            let status: ComputeScoreProtocol.Status
            if case .tooLong(_) = error { status = .tooLong } else { status = .invalid }
            try await send(ComputeScoreProtocol.Result(request: echo, status: status).wireObject)
            return
        }
        guard computeScoreSessionBound(request) else {
            try await sendNAK(
                inReplyTo: ComputeScoreProtocol.requestType,
                code: "invalid_message",
                message: "compute score session binding mismatch"
            )
            return
        }
        // The executor checks the served model and manifest hash itself.
        guard !computeScoreInFlight else {
            try await send(ComputeScoreProtocol.Result(request: request, status: .unavailable).wireObject)
            return
        }
        computeScoreInFlight = true
        Task {
            let result = await executor(request)
            await self.finishComputeScore(result)
        }
    }

    private func computeScoreSessionBound(_ request: ComputeScoreProtocol.Request) -> Bool {
        coordinatorSessionAccepted
            && request.providerID == providerID
            && request.assignedID == acceptedAssignedProviderID
    }

    private func finishComputeScore(_ result: ComputeScoreProtocol.Result) async {
        computeScoreInFlight = false
        try? await send(result.wireObject)
    }

    static func inconclusiveNativeMTPCanaryResult(
        request: NativeMTPCanaryRequestPayload,
        diagnostic: String
    ) -> NativeMTPCanaryResultPayload {
        let counters = NativeMTPCanaryCountersPayload(
            acceptedTokens: 0,
            rejectedTokens: 0,
            bonusTokens: 0,
            committedTokens: 0
        )
        let resultDigest = nativeMTPCanaryResultDigest(
            requestID: request.requestID,
            providerID: request.providerID,
            assignedID: request.assignedID,
            requestDigest: request.requestDigest,
            targetGeneration: request.targetGeneration,
            providerRevision: request.providerRevision,
            runtimeRevision: request.runtimeRevision,
            challengeID: request.challengeID,
            challengeBankSHA256: request.challengeBankSHA256,
            nonce: request.nonce,
            nativeMTPRuntimeTupleSHA256: request.nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: request.expectedTokenIDSHA256,
            actualTokenIDSHA256: request.expectedTokenIDSHA256,
            terminalReason: "inconclusive",
            counters: counters,
            committedStateSHA256: request.expectedCommittedStateSHA256,
            actualDecodePath: "unavailable",
            fallbackUsed: false,
            runtimeTuple: request.runtimeTuple,
            diagnostic: diagnostic
        )
        return NativeMTPCanaryResultPayload(
            requestID: request.requestID,
            providerID: request.providerID,
            assignedID: request.assignedID,
            requestDigest: request.requestDigest,
            resultDigest: resultDigest,
            targetGeneration: request.targetGeneration,
            providerRevision: request.providerRevision,
            runtimeRevision: request.runtimeRevision,
            challengeID: request.challengeID,
            challengeBankSHA256: request.challengeBankSHA256,
            nonce: request.nonce,
            nativeMTPRuntimeTupleSHA256: request.nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: request.expectedTokenIDSHA256,
            actualTokenIDSHA256: request.expectedTokenIDSHA256,
            terminalReason: "inconclusive",
            counters: counters,
            committedStateSHA256: request.expectedCommittedStateSHA256,
            actualDecodePath: "unavailable",
            fallbackUsed: false,
            runtimeTuple: request.runtimeTuple,
            diagnostic: diagnostic
        )
    }

    static func nativeMTPCanaryResultDigest(
        requestID: String,
        providerID: String,
        assignedID: String,
        requestDigest: String,
        targetGeneration: UInt64,
        providerRevision: String,
        runtimeRevision: String,
        challengeID: String,
        challengeBankSHA256: String,
        nonce: String,
        nativeMTPRuntimeTupleSHA256: String,
        expectedTokenIDSHA256: String,
        actualTokenIDSHA256: String,
        terminalReason: String,
        counters: NativeMTPCanaryCountersPayload,
        committedStateSHA256: String,
        actualDecodePath: String,
        fallbackUsed: Bool,
        runtimeTuple: NativeMTPRuntimeTuplePayload,
        diagnostic: String?
    ) -> String {
        guard let generation = Int(exactly: targetGeneration),
              let accepted = Int(exactly: counters.acceptedTokens),
              let rejected = Int(exactly: counters.rejectedTokens),
              let bonus = Int(exactly: counters.bonusTokens),
              let committed = Int(exactly: counters.committedTokens)
        else {
            return ""
        }
        let value = RFC8785JCS.Value.object([
            "schema_version": .string("macprovider.native-mtp-canary-result.v1"),
            "request_id": .string(requestID),
            "provider_id": .string(providerID),
            "assigned_id": .string(assignedID),
            "request_digest": .string(requestDigest),
            "target_generation": .int(generation),
            "provider_revision": .string(providerRevision),
            "runtime_revision": .string(runtimeRevision),
            "challenge_id": .string(challengeID),
            "challenge_bank_sha256": .string(challengeBankSHA256),
            "nonce": .string(nonce),
            "native_mtp_runtime_tuple_sha256": .string(nativeMTPRuntimeTupleSHA256),
            "expected_token_id_sha256": .string(expectedTokenIDSHA256),
            "actual_token_id_sha256": .string(actualTokenIDSHA256),
            "terminal_reason": .string(terminalReason),
            "counters": .object([
                "accepted": .int(accepted),
                "rejected": .int(rejected),
                "bonus": .int(bonus),
                "committed": .int(committed),
            ]),
            "committed_state_sha256": .string(committedStateSHA256),
            "actual_decode_path": .string(actualDecodePath),
            "fallback_used": .bool(fallbackUsed),
            "runtime_tuple": nativeMTPRuntimeTupleJCSValue(runtimeTuple),
            "diagnostic": .string(diagnostic ?? ""),
        ])
        guard let canonical = try? RFC8785JCS.canonicalStringRawStrings(value) else { return "" }
        return SHA256.hash(data: Data("macprovider.native-mtp-canary-result.v1\n\(canonical)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func nativeMTPRuntimeTupleJCSValue(_ tuple: NativeMTPRuntimeTuplePayload) -> RFC8785JCS.Value {
        .object([
            "model_id": .string(tuple.modelID),
            "model_hash": .string(tuple.modelHash),
            "model_hash_algorithm": .string(tuple.modelHashAlgorithm),
            "provider_revision": .string(tuple.providerRevision),
            "runtime_revision": .string(tuple.runtimeRevision),
            "tokenizer_digest": .string(tuple.tokenizerDigest),
            "artifact_digest": .string(tuple.artifactDigest),
            "manifest_digest": .string(tuple.manifestDigest),
            "sidecar_digest": .string(tuple.sidecarDigest),
            "provider_binary_sha256": .string(tuple.providerBinarySHA256),
            "runtime_cdhash": .string(tuple.runtimeCDHash),
            "cache_namespace": .string(tuple.cacheNamespace),
            "state_digest": .string(tuple.stateDigest),
            "proposal_depth": .int(tuple.proposalDepth),
        ])
    }

    static func nativeMTPRuntimeTupleSHA256(
        providerID: String,
        assignedID: String,
        targetGeneration: UInt64,
        nativeMTPAdmissionTupleSHA256: String,
        servedSnapshotID: String
    ) throws -> String {
        guard targetGeneration <= UInt64(Int.max) else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP target generation")
        }
        let canonical = try RFC8785JCS.canonicalStringRawStrings(.object([
            "schema_version": .string("macprovider.native-mtp-runtime-tuple.v1"),
            "native_mtp_admission_tuple_sha256": .string(nativeMTPAdmissionTupleSHA256),
            "provider_id": .string(providerID),
            "assigned_id": .string(assignedID),
            "target_generation": .int(Int(targetGeneration)),
            "served_snapshot_id": .string(servedSnapshotID),
        ]))
        return SHA256.hash(data: Data("macprovider.native-mtp-runtime-tuple.v1\n\(canonical)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func nativeMTPTupleDisableRequestDigest(
        providerID: String,
        assignedID: String,
        targetGeneration: UInt64,
        nativeMTPAdmissionTupleSHA256: String,
        servedSnapshotID: String,
        nativeMTPRuntimeTupleSHA256: String,
        reason: String,
        nonce: String,
        issuedAt: String
    ) throws -> String {
        guard targetGeneration <= UInt64(Int.max) else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP target generation")
        }
        let canonical = try RFC8785JCS.canonicalStringRawStrings(.object([
            "schema_version": .int(1),
            "provider_id": .string(providerID),
            "assigned_id": .string(assignedID),
            "target_generation": .int(Int(targetGeneration)),
            "native_mtp_admission_tuple_sha256": .string(nativeMTPAdmissionTupleSHA256),
            "served_snapshot_id": .string(servedSnapshotID),
            "native_mtp_runtime_tuple_sha256": .string(nativeMTPRuntimeTupleSHA256),
            "reason": .string(reason),
            "nonce": .string(nonce),
            "issued_at": .string(issuedAt),
        ]))
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// "native_mtp:" + 64-hex tuple + ":" + a challenge id of up to 128 bytes.
    static let nativeMTPCacheNamespaceMaxBytes = 11 + 64 + 1 + 128

    private static let nativeMTPCanaryRequestKeys: Set<String> = [
        "type", "version", "request_id", "provider_id", "assigned_id",
        "model_id", "model_hash", "model_hash_algorithm", "target_generation",
        "provider_revision", "runtime_revision",
        "tokenizer_digest", "artifact_digest", "manifest_digest", "sidecar_digest",
        "provider_binary_sha256", "runtime_cdhash", "cache_namespace", "state_digest",
        "runtime_tuple", "challenge_id", "challenge_corpus_sha256", "challenge_bank_sha256",
        "native_mtp_admission_tuple_sha256", "served_snapshot_id",
        "native_mtp_runtime_tuple_sha256", "expected_token_id_sha256", "expected_terminal_reason",
        "expected_counters", "expected_committed_state_sha256", "nonce", "request_digest", "issued_at", "expires_at",
        "prompt_token_ids", "max_completion_tokens", "proposal_depth",
    ]

    private static let nativeMTPRuntimeTupleKeys: Set<String> = [
        "model_id", "model_hash", "model_hash_algorithm", "tokenizer_digest",
        "provider_revision", "runtime_revision",
        "artifact_digest", "manifest_digest", "sidecar_digest", "provider_binary_sha256",
        "runtime_cdhash", "cache_namespace", "state_digest", "proposal_depth",
    ]

    private static let nativeMTPCanaryCounterKeys: Set<String> = [
        "accepted", "rejected", "bonus", "committed",
    ]

    private static let nativeMTPTerminalReasons: Set<String> = [
        "passed", "failed", "inconclusive", "expired", "runtime_unavailable",
        "stop", "length", "cancelled", "request_failed", "batch_failed", "rejected",
    ]

    private static let nativeMTPDecodePaths: Set<String> = [
        "native_mtp", "ordinary", "classic_spec_decode", "unavailable",
    ]

    private static let nativeMTPTupleDisableReasons: Set<String> = [
        "mismatch", "timeout", "expired", "fallback", "ordinary_or_classic", "bank_mismatch", "operator",
    ]

    private static func decodeNativeMTPCanaryRequest(_ object: [String: Any]) throws -> NativeMTPCanaryRequestPayload {
        try rejectUnknownFields(object, allowed: nativeMTPCanaryRequestKeys)
        guard try requiredString(object, "type") == "native_mtp_canary_request_v1" else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary type")
        }
        guard intValue(object["version"]) == 1 else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary version")
        }
        let requestID = try boundedString(object, "request_id", maxBytes: 128)
        let providerID = try boundedString(object, "provider_id", maxBytes: 128)
        let assignedID = try boundedString(object, "assigned_id", maxBytes: 128)
        let modelID = try boundedString(object, "model_id", maxBytes: 256)
        let modelHash = try sha256String(object, "model_hash")
        let modelHashAlgorithm = try boundedString(object, "model_hash_algorithm", maxBytes: 128)
        let providerRevision = try boundedString(object, "provider_revision", maxBytes: 128)
        let runtimeRevision = try boundedString(object, "runtime_revision", maxBytes: 128)
        let targetGeneration = try uint64Value(object["target_generation"], field: "target_generation")
        let tokenizerDigest = try sha256String(object, "tokenizer_digest")
        let artifactDigest = try sha256String(object, "artifact_digest")
        let manifestDigest = try sha256String(object, "manifest_digest")
        let sidecarDigest = try sha256String(object, "sidecar_digest")
        let providerBinarySHA256 = try sha256String(object, "provider_binary_sha256")
        let runtimeCDHash = try lowercaseHexString(object, "runtime_cdhash", lengths: [40, 64])
        // Issue #2404: the provider's own namespace is `native_mtp:<64-hex>:<challenge id>`
        // and a challenge id may be 128 bytes, so 128 refused valid requests.
        let cacheNamespace = try boundedString(object, "cache_namespace", maxBytes: Self.nativeMTPCacheNamespaceMaxBytes)
        let stateDigest = try sha256String(object, "state_digest")
        let challengeID = try boundedString(object, "challenge_id", maxBytes: 128)
        let challengeCorpusSHA256 = try sha256String(object, "challenge_corpus_sha256")
        let challengeBankSHA256 = try sha256String(object, "challenge_bank_sha256")
        let nativeMTPAdmissionTupleSHA256 = try sha256String(object, "native_mtp_admission_tuple_sha256")
        let servedSnapshotID = try boundedString(object, "served_snapshot_id", maxBytes: 128)
        let runtimeTupleSHA256 = try sha256String(object, "native_mtp_runtime_tuple_sha256")
        let expectedRuntimeTupleSHA256 = try nativeMTPRuntimeTupleSHA256(
            providerID: providerID,
            assignedID: assignedID,
            targetGeneration: targetGeneration,
            nativeMTPAdmissionTupleSHA256: nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: servedSnapshotID
        )
        guard runtimeTupleSHA256 == expectedRuntimeTupleSHA256 else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP runtime tuple identity")
        }
        let expectedTokenIDSHA256 = try sha256String(object, "expected_token_id_sha256")
        let expectedTerminalReason = try boundedString(object, "expected_terminal_reason", maxBytes: 64)
        guard nativeMTPTerminalReasons.contains(expectedTerminalReason) else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary expected terminal reason")
        }
        guard let expectedCountersObject = object["expected_counters"] as? [String: Any] else {
            throw CoordinatorAuthError.invalidMessage("missing native MTP canary expected counters")
        }
        let expectedCounters = try decodeNativeMTPCanaryCounters(expectedCountersObject)
        let expectedCommittedStateSHA256 = try sha256String(object, "expected_committed_state_sha256")
        let nonce = try boundedString(object, "nonce", maxBytes: 32)
        guard nonce.count == 32,
              nonce.unicodeScalars.allSatisfy({ scalar in
                  (UnicodeScalar("0").value...UnicodeScalar("9").value).contains(scalar.value) ||
                      (UnicodeScalar("a").value...UnicodeScalar("f").value).contains(scalar.value)
              }) else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary nonce")
        }
        let requestDigest = try sha256String(object, "request_digest")
        let issuedAt = try boundedString(object, "issued_at", maxBytes: 64)
        let expiresAt = try boundedString(object, "expires_at", maxBytes: 64)
        guard parseISO8601Date(issuedAt) != nil,
              let expiry = parseISO8601Date(expiresAt),
              expiry > Date()
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary validity window")
        }
        guard let rawPromptTokens = object["prompt_token_ids"] as? [Any],
              !rawPromptTokens.isEmpty,
              rawPromptTokens.count <= 2048
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary prompt tokens")
        }
        let promptTokenIDs = try rawPromptTokens.map { value in
            guard let tokenID = intValue(value), tokenID >= 0 else {
                throw CoordinatorAuthError.invalidMessage("invalid native MTP canary token id")
            }
            return tokenID
        }
        guard let maxCompletionTokens = intValue(object["max_completion_tokens"]),
              (1...64).contains(maxCompletionTokens)
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary max_completion_tokens")
        }
        guard let proposalDepth = intValue(object["proposal_depth"]),
              (1...16).contains(proposalDepth)
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary proposal_depth")
        }
        guard let tupleObject = object["runtime_tuple"] as? [String: Any] else {
            throw CoordinatorAuthError.invalidMessage("missing native MTP canary runtime_tuple")
        }
        let runtimeTuple = try decodeNativeMTPRuntimeTuple(tupleObject, expectedDepth: proposalDepth)
        return NativeMTPCanaryRequestPayload(
            requestID: requestID,
            providerID: providerID,
            assignedID: assignedID,
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            providerRevision: providerRevision,
            runtimeRevision: runtimeRevision,
            targetGeneration: targetGeneration,
            tokenizerDigest: tokenizerDigest,
            artifactDigest: artifactDigest,
            manifestDigest: manifestDigest,
            sidecarDigest: sidecarDigest,
            providerBinarySHA256: providerBinarySHA256,
            runtimeCDHash: runtimeCDHash,
            cacheNamespace: cacheNamespace,
            stateDigest: stateDigest,
            runtimeTuple: runtimeTuple,
            challengeID: challengeID,
            challengeCorpusSHA256: challengeCorpusSHA256,
            challengeBankSHA256: challengeBankSHA256,
            nativeMTPAdmissionTupleSHA256: nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: servedSnapshotID,
            nativeMTPRuntimeTupleSHA256: runtimeTupleSHA256,
            expectedTokenIDSHA256: expectedTokenIDSHA256,
            expectedTerminalReason: expectedTerminalReason,
            expectedCounters: expectedCounters,
            expectedCommittedStateSHA256: expectedCommittedStateSHA256,
            nonce: nonce,
            requestDigest: requestDigest,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            promptTokenIDs: promptTokenIDs,
            maxCompletionTokens: maxCompletionTokens,
            proposalDepth: proposalDepth
        )
    }

    private static func decodeNativeMTPRuntimeTuple(_ object: [String: Any], expectedDepth: Int) throws -> NativeMTPRuntimeTuplePayload {
        try rejectUnknownFields(object, allowed: nativeMTPRuntimeTupleKeys)
        guard let proposalDepth = intValue(object["proposal_depth"]),
              proposalDepth == expectedDepth,
              (1...16).contains(proposalDepth)
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP runtime tuple depth")
        }
        return NativeMTPRuntimeTuplePayload(
            modelID: try boundedString(object, "model_id", maxBytes: 256),
            modelHash: try sha256String(object, "model_hash"),
            modelHashAlgorithm: try boundedString(object, "model_hash_algorithm", maxBytes: 128),
            providerRevision: try boundedString(object, "provider_revision", maxBytes: 128),
            runtimeRevision: try boundedString(object, "runtime_revision", maxBytes: 128),
            tokenizerDigest: try sha256String(object, "tokenizer_digest"),
            artifactDigest: try sha256String(object, "artifact_digest"),
            manifestDigest: try sha256String(object, "manifest_digest"),
            sidecarDigest: try sha256String(object, "sidecar_digest"),
            providerBinarySHA256: try sha256String(object, "provider_binary_sha256"),
            runtimeCDHash: try lowercaseHexString(object, "runtime_cdhash", lengths: [40, 64]),
            cacheNamespace: try boundedString(object, "cache_namespace", maxBytes: Self.nativeMTPCacheNamespaceMaxBytes),
            stateDigest: try sha256String(object, "state_digest"),
            proposalDepth: proposalDepth
        )
    }

    private static func decodeNativeMTPCanaryCounters(_ object: [String: Any]) throws -> NativeMTPCanaryCountersPayload {
        try rejectUnknownFields(object, allowed: nativeMTPCanaryCounterKeys)
        return NativeMTPCanaryCountersPayload(
            acceptedTokens: try uint64Value(object["accepted"], field: "accepted"),
            rejectedTokens: try uint64Value(object["rejected"], field: "rejected"),
            bonusTokens: try uint64Value(object["bonus"], field: "bonus"),
            committedTokens: try uint64Value(object["committed"], field: "committed")
        )
    }

    private static func validateNativeMTPCanaryResult(
        _ result: NativeMTPCanaryResultPayload,
        request: NativeMTPCanaryRequestPayload
    ) throws {
        guard result.requestID == request.requestID,
              result.providerID == request.providerID,
              result.assignedID == request.assignedID,
              result.requestDigest == request.requestDigest,
              result.targetGeneration == request.targetGeneration,
              result.providerRevision == request.providerRevision,
              result.runtimeRevision == request.runtimeRevision,
              result.challengeID == request.challengeID,
              result.challengeBankSHA256 == request.challengeBankSHA256,
              result.nonce == request.nonce,
              result.nativeMTPRuntimeTupleSHA256 == request.nativeMTPRuntimeTupleSHA256,
              result.expectedTokenIDSHA256 == request.expectedTokenIDSHA256,
              result.runtimeTuple == request.runtimeTuple,
              nativeMTPTerminalReasons.contains(result.terminalReason),
              nativeMTPDecodePaths.contains(result.actualDecodePath),
              isLowercaseSHA256(result.resultDigest),
              isLowercaseSHA256(result.actualTokenIDSHA256),
              isLowercaseSHA256(result.committedStateSHA256)
        else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary result")
        }
        let expectedDigest = nativeMTPCanaryResultDigest(
            requestID: result.requestID,
            providerID: result.providerID,
            assignedID: result.assignedID,
            requestDigest: result.requestDigest,
            targetGeneration: result.targetGeneration,
            providerRevision: result.providerRevision,
            runtimeRevision: result.runtimeRevision,
            challengeID: result.challengeID,
            challengeBankSHA256: result.challengeBankSHA256,
            nonce: result.nonce,
            nativeMTPRuntimeTupleSHA256: result.nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: result.expectedTokenIDSHA256,
            actualTokenIDSHA256: result.actualTokenIDSHA256,
            terminalReason: result.terminalReason,
            counters: result.counters,
            committedStateSHA256: result.committedStateSHA256,
            actualDecodePath: result.actualDecodePath,
            fallbackUsed: result.fallbackUsed,
            runtimeTuple: result.runtimeTuple,
            diagnostic: result.diagnostic
        )
        guard result.resultDigest == expectedDigest else {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary result digest")
        }
        if let diagnostic = result.diagnostic,
           (diagnostic.utf8.count > 512 || containsControlCharacter(diagnostic)) {
            throw CoordinatorAuthError.invalidMessage("invalid native MTP canary diagnostic")
        }
    }

    private static func rejectUnknownFields(_ object: [String: Any], allowed: Set<String>) throws {
        for key in object.keys where !allowed.contains(key) {
            throw CoordinatorAuthError.invalidMessage("unknown field \(key)")
        }
    }

    private static func requiredString(_ object: [String: Any], _ field: String) throws -> String {
        guard let value = object[field] as? String,
              !value.isEmpty,
              !containsControlCharacter(value)
        else {
            throw CoordinatorAuthError.invalidMessage("invalid string field \(field)")
        }
        return value
    }

    private static func boundedString(_ object: [String: Any], _ field: String, maxBytes: Int) throws -> String {
        let value = try requiredString(object, field)
        guard value.utf8.count <= maxBytes else {
            throw CoordinatorAuthError.invalidMessage("field \(field) exceeds \(maxBytes) bytes")
        }
        return value
    }

    private static func sha256String(_ object: [String: Any], _ field: String) throws -> String {
        let value = try boundedString(object, field, maxBytes: 64)
        guard isLowercaseSHA256(value) else {
            throw CoordinatorAuthError.invalidMessage("field \(field) must be lowercase sha256")
        }
        return value
    }

    private static func lowercaseHexString(_ object: [String: Any], _ field: String, lengths: Set<Int>) throws -> String {
        let value = try boundedString(object, field, maxBytes: lengths.max() ?? 64)
        guard lengths.contains(value.count),
              value.unicodeScalars.allSatisfy({ scalar in
                  (UnicodeScalar("0").value...UnicodeScalar("9").value).contains(scalar.value) ||
                      (UnicodeScalar("a").value...UnicodeScalar("f").value).contains(scalar.value)
              })
        else {
            throw CoordinatorAuthError.invalidMessage("field \(field) must be lowercase hex")
        }
        return value
    }

    private static func uint64Value(_ value: Any?, field: String) throws -> UInt64 {
        switch value {
        case let value as UInt64:
            return value
        case let value as Int where value >= 0:
            return UInt64(value)
        case let value as NSNumber where value.int64Value >= 0:
            return value.uint64Value
        default:
            throw CoordinatorAuthError.invalidMessage("invalid uint64 field \(field)")
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (UnicodeScalar("0").value...UnicodeScalar("9").value).contains(scalar.value) ||
                (UnicodeScalar("a").value...UnicodeScalar("f").value).contains(scalar.value)
        }
    }

    private static func containsControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let wholeSeconds = ISO8601DateFormatter()
        wholeSeconds.formatOptions = [.withInternetDateTime]
        return wholeSeconds.date(from: raw)
    }

    private func handleNativePathProbeRequest(_ message: [String: Any], profile: String) async throws {
        do { try await handleEnabledNativePathProbeRequest(message, profile: profile) }
        catch {
            try await sendNAK(inReplyTo: message["type"] as? String ?? profile + ".request", code: "invalid_message", message: "invalid native diagnostic request")
        }
    }

    private func handleEnabledNativePathProbeRequest(_ message: [String: Any], profile: String) async throws {
        guard coordinatorSessionAccepted else { throw LosslessnessProbeError.invalidEnvelope }
        let encrypted = message["type"] as? String == profile + ".encrypted_request"
        let requestID = message["request_id"] as? String
        let outer: [String: Any]
        if encrypted {
            guard let tier2Session, let requestID else { throw LosslessnessProbeError.invalidEnvelope }
            outer = try tier2Session.openLosslessnessProbeRequestPayload(message: message, requestID: requestID, profile: profile).outerEnvelope
        } else {
            guard tier2Session == nil else { throw LosslessnessProbeError.invalidEnvelope }
            outer = message
        }
        try await finishNativePathProbeRequest(outer, profile: profile, encryptedRequestID: encrypted ? requestID : nil)
    }

    private func finishNativePathProbeRequest(_ outer: [String: Any], profile: String, encryptedRequestID: String?) async throws {
        guard coordinatorSessionAccepted else { throw LosslessnessProbeError.invalidEnvelope }
        let request = try NativePathProbeProtocol.decode(outer, profile: profile)
        guard encryptedRequestID == nil || encryptedRequestID == request.probeID else { throw LosslessnessProbeError.invalidEnvelope }
        let epoch = connectionEpoch
        let snapshot = await modelRuntime.currentSnapshot()
        guard connectionEpoch == epoch, coordinatorSessionAccepted else { throw LosslessnessProbeError.invalidEnvelope }
        var actual: [String: Any] = [:]
        if let offer = snapshot.nativeMTPTupleOffer, let identity = nativeMTPTupleOfferWireIdentity(for: offer) {
            actual = ["model_id": offer.runtimeTuple.modelID, "target_model_hash": offer.runtimeTuple.modelHash,
                      "target_generation": offer.targetGeneration, "tokenizer_identity": offer.runtimeTuple.tokenizerDigest,
                      "native_mtp_runtime_tuple_sha256": identity.nativeMTPRuntimeTupleSHA256]
        }
        // R021/R018 always reject the missing independently trusted execution
        // binding before any measurement. Capability is NOT an actual path:
        // actual_decode_path remains null, even with a known current tuple.
        let result = try NativePathProbeProtocol.result(request, actual: actual)
        if let encryptedRequestID {
            guard let tier2Session else { throw LosslessnessProbeError.invalidEnvelope }
            try await send(tier2Session.sealLosslessnessProbeResult(requestID: encryptedRequestID, outerEnvelope: result, profile: profile))
        } else { try await send(result) }
    }

    private func handleLosslessnessProbeRequest(_ message: [String: Any]) async throws {
        guard appConfig.losslessnessProbeEnabled else {
            try await sendNAK(
                inReplyTo: message["type"] as? String ?? LosslessnessProbeProtocol.requestType,
                code: "losslessness_probe_disabled",
                message: "losslessness_probe_v1 is disabled by provider config"
            )
            return
        }

        do {
            try await handleEnabledLosslessnessProbeRequest(message)
        } catch is LosslessnessProbeError {
            try await sendNAK(
                inReplyTo: message["type"] as? String ?? LosslessnessProbeProtocol.requestType,
                code: "invalid_message",
                message: "invalid losslessness_probe_v1 request"
            )
        } catch is Tier2ProviderError {
            try await sendNAK(
                inReplyTo: message["type"] as? String ?? LosslessnessProbeProtocol.requestType,
                code: "invalid_message",
                message: "invalid losslessness_probe_v1 encrypted request"
            )
        }
    }

    private func handleEnabledLosslessnessProbeRequest(_ message: [String: Any]) async throws {
        let encrypted = message["type"] as? String == LosslessnessProbeProtocol.encryptedRequestType
        let outer: [String: Any]
        var encryptedRequestID: String?
        if encrypted {
            guard let tier2Session,
                  let requestID = message["request_id"] as? String, !requestID.isEmpty
            else {
                try await sendNAK(inReplyTo: LosslessnessProbeProtocol.encryptedRequestType, code: "invalid_message", message: "losslessness encrypted request requires Tier-2 session and request_id")
                return
            }
            encryptedRequestID = requestID
            outer = try tier2Session.openLosslessnessProbeRequestPayload(message: message, requestID: requestID).outerEnvelope
        } else {
            if tier2Session != nil {
                try await sendNAK(inReplyTo: LosslessnessProbeProtocol.requestType, code: "invalid_message", message: "losslessness plaintext request rejected for active Tier-2 session")
                return
            }
            outer = message
        }

        let requestEnvelope = try LosslessnessProbeProtocol.decodeEnvelope(outer, expectedType: LosslessnessProbeProtocol.requestType)
        if requestEnvelope.payload["decode_path"] as? String == "native_mtp" {
            try await finishNativePathProbeRequest(outer, profile: LosslessnessProbeProtocol.version, encryptedRequestID: encryptedRequestID)
            return
        }
        let requestPayload = try LosslessnessProbeProtocol.decodeRequestPayload(requestEnvelope.payload)
        if let encryptedRequestID, encryptedRequestID != requestEnvelope.probeID {
            try await sendNAK(inReplyTo: LosslessnessProbeProtocol.encryptedRequestType, code: "invalid_message", message: "losslessness encrypted request_id must match probe_id")
            return
        }
        let inconclusive = LosslessnessProbeRuntime.providerInconclusiveForUnavailableSampler(
            probeID: requestEnvelope.probeID,
            probeNonce: requestPayload.probeNonce,
            requestDigest: requestEnvelope.probeRequestDigest
        )
        let resultDigest = try LosslessnessProbeProtocol.digest(payload: inconclusive)
        let resultOuter: [String: Any] = [
            "type": LosslessnessProbeProtocol.resultType,
            "probe_id": requestEnvelope.probeID,
            "probe_request_digest": requestEnvelope.probeRequestDigest,
            "probe_result_digest": resultDigest,
            "payload": inconclusive,
        ]

        if encrypted {
            guard let tier2Session else {
                throw LosslessnessProbeError.invalidEnvelope
            }
            try await send(tier2Session.sealLosslessnessProbeResult(requestID: encryptedRequestID ?? requestEnvelope.probeID, outerEnvelope: resultOuter))
        } else {
            try await send(resultOuter)
        }
    }

    func handleCoordinatorPayloadForTest(_ payload: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload)
        try await handle(.string(String(decoding: data, as: UTF8.self)))
    }

    func relayAdmissionLimitForTest() -> Int {
        maxActiveRequests
    }

    static func labScopedLivenessSignerForTest(
        privacySigner: any SEBlobSigner,
        explicitLivenessSigner: (any SELivenessSigning)?,
        scope: PrivacyLabIdentityScope?
    ) -> (any SELivenessSigning)? {
        labScopedLivenessSigner(
            privacySigner: privacySigner,
            explicitLivenessSigner: explicitLivenessSigner,
            scope: scope
        )
    }

    func acceptAuthResponseForTest(_ response: [String: Any], session: Tier2ProviderSession) async throws {
        try await acceptAuthResponse(response, session: session)
    }

    func reinstallRequestCapacityStateUpdateHandlerForTest() async {
        await installRequestCapacityStateUpdateHandler()
    }

    func setCapacityStateUpdateSendTimeoutForTest(nanoseconds: UInt64) {
        capacityStateUpdateSendTimeoutNanoseconds = nanoseconds
    }

    func setWebSocketForTest(_ socket: ProviderWebSocketTask?) {
        webSocket = socket
    }

    func setWarmSetContentionForTest(_ window: WarmSetContentionWindow?) {
        warmSetContention = { window }
    }

    private func handleOwnershipEvent(_ payload: [String: Any]) async throws {
        guard let providerID = payload["provider_id"] as? String,
              providerID == self.providerID,
              let login = payload["github_login"] as? String,
              let rawEvent = payload["event"] as? String,
              let event = OwnershipEventKind(rawValue: rawEvent)
        else {
            try await sendNAK(inReplyTo: "ownership_event", code: "invalid_message", message: "Invalid ownership_event frame")
            return
        }
        try pairingController.handleOwnershipEvent(OwnershipEventFrame(providerID: providerID, githubLogin: login, event: event))
    }

    private func handleOwnershipStatus(_ payload: [String: Any]) async throws {
        guard let providerID = payload["provider_id"] as? String, providerID == self.providerID else {
            try await sendNAK(inReplyTo: "ownership_status", code: "invalid_message", message: "Invalid ownership_status frame")
            return
        }
        if payload["needs_claim"] as? Bool == true {
            try pairingController.handleNeedsClaim()
        }
    }

    func sendHeartbeatForTest() async throws {
        try await sendHeartbeat()
    }

    /// Marks the session accepted without starting the heartbeat task.
    func acceptAssignedSessionForTest(assignedID: String) {
        coordinatorSessionAccepted = true
        acceptedSessionCount &+= 1
        acceptedAssignedProviderID = assignedID
    }

    // Test seam — the sleep assertion is held for the whole serving lifetime
    // and must survive a per-connection cleanup (disconnect). These expose the
    // acquire/held/cleanup surface so a test can prove the assertion is not
    // released on disconnect and only released on stop().
    func sleepAssertionIsHeldForTest() -> Bool {
        sleepAssertion != nil
    }

    func setSleepAssertionDesiredForTest(_ desired: Bool) {
        setSleepAssertionDesired(desired)
    }

    func cleanupConnectionForTest() async {
        await cleanupConnection()
    }

    // Issue #189: test seam — exercise the 5s timeout against an
    // injected sendOverride that never returns.
    func sendHeartbeatBoundedForTest(resetWindow: Bool = true) async throws {
        try await sendHeartbeatBounded(resetWindow: resetWindow)
    }

    // Test seams exercise both recovery phases without a wall-clock wait.
    func startHeartbeatWatchdogForTest(intervalSeconds: Int) {
        startHeartbeatWatchdog(intervalSeconds: intervalSeconds)
    }

    func evaluateHeartbeatWatchdogForTest(intervalSeconds: Int) {
        evaluateHeartbeatWatchdog(tolerance: Self.heartbeatWatchdogToleranceNanoseconds(intervalSeconds: intervalSeconds))
    }

    func heartbeatRecoveryPendingForTest() -> Bool {
        heartbeatRecoveryStartedNanoseconds != nil
    }

    func seedHeartbeatRecoveryAgeForTest(ageNanoseconds: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        heartbeatRecoveryStartedNanoseconds = now > ageNanoseconds ? now - ageNanoseconds : 1
    }

    func heartbeatWatchdogGenerationForTest() -> UInt64 {
        heartbeatWatchdogGeneration
    }

    func requestHeartbeatRecoveryForTest(generation: UInt64) {
        requestHeartbeatRecovery(generation: generation)
    }

    func evaluateHeartbeatWatchdogForTest(intervalSeconds: Int, generation: UInt64) {
        evaluateHeartbeatWatchdog(
            tolerance: Self.heartbeatWatchdogToleranceNanoseconds(intervalSeconds: intervalSeconds),
            generation: generation
        )
    }

    func setAdmissionPendingHoldActiveForTest(_ active: Bool) {
        activeBuyerServingHold = active ? .modelAdmissionPending : nil
    }

    static func heartbeatWatchdogToleranceNanosecondsForTest(intervalSeconds: Int) -> UInt64 {
        heartbeatWatchdogToleranceNanoseconds(intervalSeconds: intervalSeconds)
    }

    func seedLastHeartbeatSuccessForTest(ageNanoseconds: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let seeded = now > ageNanoseconds ? now - ageNanoseconds : 1
        lastHeartbeatSuccessNanoseconds = seeded
        // Staleness means no heartbeat success and no inbound frame since.
        inboundLiveness.set(seeded)
    }

    func cancelHeartbeatWatchdogForTest() {
        stopHeartbeatWatchdog()
    }

    func suppressSignedRecoveryDiscoveryForTest() {
        lastSignedRecoveryDiscoveryAttempt = Date()
    }

    // SPEC-020-R005 test seams.
    func configureAcceptedRecoveryForTest(
        accepted: Bool,
        recommendation: String?,
        compatibilitySetID: String?
    ) {
        coordinatorSessionAccepted = accepted
        currentCoordinatorRecommendation = recommendation
        recommendedCompatibilitySetID = compatibilitySetID
        coordinatorRecommendationGeneration &+= 1
    }

    func setRecordedCooldownForTest(target: String, failureClass: AutoUpdateFailureClass) {
        autoupdateMarkerStore.recordCooldown(target: target, failureClass: failureClass)
    }

    func markTargetAttemptedForTest(_ normalizedVersion: String) {
        autoupdateAttemptedTargets.insert(normalizedVersion)
    }

    func setCoordinatorRecommendationInFlightForTest(_ normalizedIdentity: String?) {
        coordinatorRecommendationInFlightIdentity = normalizedIdentity
    }

    func recommendationGenerationForTest() -> Int {
        coordinatorRecommendationGeneration
    }

    func recommendedCompatibilitySetIDForTest() -> String? {
        recommendedCompatibilitySetID
    }

    func coordinatorRevocationNoticeForTest() -> CoordinatorRevocationNotice? {
        coordinatorRevocationNotice
    }

    func connectionEpochForTest() -> UInt64 {
        connectionEpoch
    }

    func cleanupConnectionIfEpochForTest(_ epoch: UInt64) async {
        await cleanupConnection(ifEpoch: epoch)
    }

    func revokedSessionRetryScheduledForTest() -> Bool {
        revokedSessionRetryTask != nil
    }

    func mutateRecommendedCompatibilitySetIDForTest(_ compatibilitySetID: String?) {
        recommendedCompatibilitySetID = compatibilitySetID
        coordinatorRecommendationGeneration &+= 1
    }

    func setAutoupdateDisabledForSessionReasonForTest(_ reason: String?) {
        autoupdateDisabledForSessionReason = reason
    }

    #if DEBUG
    func setAutoupdateTrustOverrideForTest(_ override: (@Sendable () -> AutoUpdateTrustState)?) {
        autoupdateTrustOverrideForTest = override
    }

    func setHeadlessTopologyOverrideForTest(_ override: (@Sendable () -> Bool)?) {
        headlessTopologyOverrideForTest = override
    }
    #endif

    @discardableResult
    func registerRecommendationOutcomeForTest(
        _ outcome: AutoUpdater.RecommendationOutcome,
        normalizedVersion: String,
        capturedCompatibilitySetID: String?,
        capturedGeneration: Int
    ) async -> Bool {
        await registerCoordinatorRecommendationOutcome(
            outcome,
            normalizedVersion: normalizedVersion,
            capturedCompatibilitySetID: capturedCompatibilitySetID,
            capturedGeneration: capturedGeneration
        )
    }

    func acceptedRecoveryPreSwapAbortReasonForTest() -> String? {
        acceptedRecoveryPreSwapAbortReason(
            capturedGeneration: coordinatorRecommendationGeneration,
            capturedIdentity: acceptedSessionRecoveryTracker.identity ?? "<none>"
        )
    }

    func acceptedRecoveryPreSwapAbortReasonForTest(
        capturedGeneration: Int,
        capturedIdentity: String
    ) -> String? {
        acceptedRecoveryPreSwapAbortReason(
            capturedGeneration: capturedGeneration,
            capturedIdentity: capturedIdentity
        )
    }

    func acceptedSessionRecoveryIdentityForTest() -> String? {
        acceptedSessionRecoveryTracker.identity
    }

    func acceptedRecoverySwapBoundaryDecisionForTest(
        capturedGeneration: Int,
        capturedIdentity: String
    ) -> AutoUpdateSwapBoundaryDecision {
        acceptedRecoverySwapBoundaryDecision(
            capturedGeneration: capturedGeneration,
            capturedIdentity: capturedIdentity
        )
    }

    func runSignedRecoveryDiscoveryForTest(now: Date) async {
        await runSignedRecoveryDiscoveryIfDue(now: now)
    }

    func applyPrimaryRecommendationOutcomeForTest(
        _ outcome: AutoUpdater.RecommendationOutcome,
        normalizedVersion: String
    ) async {
        await applyPrimaryRecommendationOutcome(
            outcome,
            normalizedVersion: normalizedVersion,
            capturedCompatibilitySetID: recommendedCompatibilitySetID,
            capturedGeneration: coordinatorRecommendationGeneration
        )
    }

    func currentCoordinatorRecommendationForTest() -> String? {
        currentCoordinatorRecommendation
    }

    func stubSignedRecoveryInvocationForTest() {
        signedRecoveryInvocationStubbedForTest = true
    }

    #if DEBUG
    func setSignedRecoveryTestHookForTest(_ hook: (@Sendable () async -> Void)?) {
        signedRecoveryTestHook = hook
    }

    func scheduleAcceptedSessionRecoveryReobservationForTest(now: Date = Date()) {
        scheduleAcceptedSessionRecoveryReobservationIfDue(now: now)
    }
    #endif

    func reobserveAcceptedSessionRecoveryForTest(now: Date) async {
        await reobserveAcceptedSessionRecoveryIfDue(now: now)
    }

    func acceptedSessionRecoveryEligibleForTest() -> Bool {
        acceptedSessionRecoveryTracker.isEligible
    }

    func acceptedSessionRecoveryFailureCountForTest() -> Int {
        acceptedSessionRecoveryTracker.consecutiveFailureCount
    }

    func signedRecoveryInvocationCountForTest() -> Int {
        testSignedRecoveryInvocationCount
    }

    func lastSignedRecoveryWasAcceptedRecoveryForTest() -> Bool? {
        testLastSignedRecoveryWasAcceptedRecovery
    }

    // Issue #189 R1 security MEDIUM: assert that any inbound frame
    // bumps the heartbeat success timestamp via handle().
    func handleForTest(_ message: URLSessionWebSocketTask.Message) async throws {
        try await handle(message)
    }

    func receiveLoopForTest(_ socket: ProviderWebSocketTask) async throws {
        try await receiveLoop(socket)
    }

    func tier2KeyIDForTest() -> String? {
        tier2Session?.keyID
    }

    func pendingAEADRekeyIDForTest() -> String? {
        pendingAEADRekey?.rekeyID
    }

    func tier2CountersForTest() -> (c2p: UInt64, p2c: UInt64)? {
        tier2Session?.countersForTest
    }

    func nanosecondsSinceLastHeartbeatSuccessForTest() -> UInt64 {
        nanosecondsSinceLastHeartbeatSuccess()
    }

    private func receiveAuthChallenge(from socket: ProviderWebSocketTask) async throws -> [String: Any] {
        let challenge = try await Self.receiveJSONObject(from: socket)
        if let rejected = Self.rejectedAuthResponseError(from: challenge) {
            throw rejected
        }
        guard challenge["type"] as? String == "auth_challenge",
              Self.intValue(challenge["version"]) == 2
        else {
            throw CoordinatorAuthError.invalidMessage("Expected auth_challenge v2")
        }
        return challenge
    }

    private static func rejectedAuthResponseError(from message: [String: Any]) -> CoordinatorAuthError? {
        guard message["type"] as? String == "auth_response",
              Self.intValue(message["version"]) == 2,
              message["status"] as? String == "rejected"
        else {
            return nil
        }
        let error = message["error"] as? [String: Any]
        return CoordinatorAuthError.rejected(
            code: error?["code"] as? String ?? "auth_rejected",
            message: error?["message"] as? String ?? "Coordinator rejected auth_response"
        )
    }

    private func receiveAuthResponse(from socket: ProviderWebSocketTask) async throws -> [String: Any] {
        let response = try await Self.receiveJSONObject(from: socket)
        guard response["type"] as? String == "auth_response",
              Self.intValue(response["version"]) == 2
        else {
            throw CoordinatorAuthError.invalidMessage("Expected auth_response v2")
        }
        return response
    }

    private func makeTier2Session(attempt: Tier2AuthAttempt, challenge: [String: Any]) throws -> Tier2ProviderSession {
        guard let assignedID = challenge["assigned_id"] as? String,
              let coordinatorPublicKey = challenge["coordinator_ecdh_public_key"] as? String
        else {
            throw CoordinatorAuthError.invalidMessage("auth_challenge missing assigned_id or coordinator_ecdh_public_key")
        }
        let selectedAEAD = (challenge["selected_aead_suite"] as? String) ?? (challenge["selected_aead"] as? String) ?? ""
        guard !selectedAEAD.isEmpty else {
            throw CoordinatorAuthError.invalidMessage("auth_challenge missing selected_aead_suite")
        }
        return try Tier2ProviderSession(
            attempt: attempt,
            providerID: providerID,
            assignedID: assignedID,
            coordinatorPublicKeyBase64URL: coordinatorPublicKey,
            selectedAEAD: selectedAEAD,
            expectedKeyID: challenge["key_id"] as? String
        )
    }

    func authProofMessage(
        challenge: [String: Any],
        attempt: Tier2AuthAttempt,
        initialMessage: [String: Any]? = nil
    ) async throws -> [String: Any] {
        guard let attemptID = challenge["auth_attempt_id"] as? String, !attemptID.isEmpty else {
            throw CoordinatorAuthError.invalidMessage("auth_challenge missing auth_attempt_id")
        }
        let snapshot = await providerStatus.snapshot()
        let token = await attestationGenerator.makeAttestationToken(
            challengeBase64URL: challenge["attestation_challenge"] as? String,
            authAttemptID: attemptID,
            providerID: providerID,
            binaryVersion: Self.binaryVersion,
            snapshot: snapshot,
            providerECDHPublicKey: attempt.publicKeyBase64URL
        )
        var proof: [String: Any] = [
            "type": "auth_request",
            "version": 2,
            "stage": "proof",
            "auth_attempt_id": attemptID,
            "provider_id": providerID,
        ]
        proof["attestation_token"] = token ?? NSNull()
        if credentialBootstrap {
            guard let initialMessage,
                  let bootstrapReceiptSigningKey else {
                throw CoordinatorAuthError.invalidMessage("credential bootstrap receipt identity unavailable")
            }
            proof["credential_bootstrap"] = true
            if let bootstrapReferralCode {
                proof["referral_code"] = bootstrapReferralCode
            }
            let transcriptSHA256 = try Self.initialAuthTranscriptHashBase64(initialMessage)
            let payload = try Self.credentialBootstrapIdentityPayload(
                challenge: challenge,
                authAttemptID: attemptID,
                providerID: providerID,
                providerECDHPublicKey: attempt.publicKeyBase64URL,
                transcriptSHA256: transcriptSHA256
            )
            let signature = try bootstrapReceiptSigningKey.signature(for: payload)
            proof["identity_signature"] = signature.base64EncodedString()
            proof["identity_signature_transcript_sha256"] = transcriptSHA256
        }

        // Every credentialed provider keeps a CLI-owned admission key in
        // Keychain. Historical mp-* coordinators use the bootstrap hint name;
        // current coordinators use admission_identity_public_key.
        let receiptIdentitySigningKey: Curve25519.Signing.PrivateKey? = {
            guard !receiptIdentitySigningKeys.isEmpty else { return nil }
            if let expected = (challenge["admission_identity_public_key"] as? String)
                ?? (challenge["bootstrap_identity_public_key"] as? String) {
                return receiptIdentitySigningKeys.first(where: {
                    Data($0.publicKey.rawRepresentation).base64EncodedString() == expected
                })
            }
            return receiptIdentitySigningKeys.count == 1 ? receiptIdentitySigningKeys[0] : nil
        }()
        if !credentialBootstrap, let receiptIdentitySigningKey, let initialMessage {
            let signingPublicKey = Data(receiptIdentitySigningKey.publicKey.rawRepresentation).base64EncodedString()
            if challenge["admission_identity_public_key"] != nil
                || challenge["bootstrap_identity_public_key"] != nil {
                try persistReceiptIdentitySigningKey?(receiptIdentitySigningKey)
                // This closure exists only while restoring/enrolling a missing
                // dedicated CLI identity. Pending rotation uses a separate CAS
                // closure and must not become current before acceptance.
                if persistReceiptIdentitySigningKey != nil {
                    providerAdmissionPublicKey = signingPublicKey
                }
            }
            let transcriptSHA256 = try Self.initialAuthTranscriptHashBase64(initialMessage)
            let payload = try Self.receiptIdentityPayload(
                authAttemptID: attemptID,
                providerID: providerID,
                providerECDHPublicKey: attempt.publicKeyBase64URL,
                transcriptSHA256: transcriptSHA256
            )
            let signature = try receiptIdentitySigningKey.signature(for: payload)
            proof["identity_signature"] = signature.base64EncodedString()
            proof["identity_signature_transcript_sha256"] = transcriptSHA256
            lastAdmissionProofPublicKey = signingPublicKey
        }

        return proof
    }

    static func receiptIdentityPayload(
        authAttemptID: String,
        providerID: String,
        providerECDHPublicKey: String,
        transcriptSHA256: String
    ) throws -> Data {
        let tuple: [String: Any] = [
            "auth_attempt_id": authAttemptID,
            "provider_id": providerID,
            "binary_version": Self.binaryVersion,
            "provider_ecdh_public_key": providerECDHPublicKey,
            "transcript_sha256": transcriptSHA256,
        ]
        return try CanonicalJSON.encode(CanonicalJSON.fromJSONLike(tuple))
    }

    /// Compute `base64(SHA-256(CanonicalJSON(initialMessage)))`. Matches
    /// what the coordinator retains from the initial auth_request stage
    /// via `phase4-coordinator/internal/ws/identity_signature.go:15`.
    static func initialAuthTranscriptHashBase64(_ message: [String: Any]) throws -> String {
        let canonical = try CanonicalJSON.encode(CanonicalJSON.fromJSONLike(message))
        let digest = SHA256.hash(data: canonical)
        return Data(digest).base64EncodedString()
    }

    static func credentialBootstrapIdentityPayload(
        challenge: [String: Any],
        authAttemptID: String,
        providerID: String,
        providerECDHPublicKey: String,
        transcriptSHA256: String
    ) throws -> Data {
        let requiredChallengeFields = [
            "type", "version", "auth_attempt_id", "assigned_id", "attestation_challenge",
            "attestation_formats", "coordinator_ecdh_public_key", "selected_aead_suite", "expires_at",
        ]
        for field in requiredChallengeFields where challenge[field] == nil {
            throw CoordinatorAuthError.invalidMessage("auth_challenge missing \(field)")
        }
        var challengeWire: [String: Any] = [:]
        for field in requiredChallengeFields {
            challengeWire[field] = challenge[field]
        }
        for field in ["selected_aead", "key_id"] where challenge[field] != nil {
            challengeWire[field] = challenge[field]
        }
        let tuple: [String: Any] = [
            "challenge": challengeWire,
            "auth_attempt_id": authAttemptID,
            "provider_id": providerID,
            "binary_version": Self.binaryVersion,
            "provider_ecdh_public_key": providerECDHPublicKey,
            "transcript_sha256": transcriptSHA256,
            "credential_bootstrap": true,
        ]
        return try CanonicalJSON.encode(CanonicalJSON.fromJSONLike(tuple))
    }

    private func acceptAuthResponse(
        _ response: [String: Any],
        session: Tier2ProviderSession,
        rehelloOnCatalogAdoption: Bool = true
    ) async throws {
        try validateAcceptedAuthResponse(response, session: session)
        tier2Session = session
        try await acceptCoordinatorSession(
            response,
            reason: "coordinator auth_response accepted",
            rehelloOnCatalogAdoption: rehelloOnCatalogAdoption
        )
    }

    /// How long a session accept waits for its catalog refresh before it
    /// carries on and leaves the refresh to stage for the next hello.
    static let catalogAdoptionRefreshBoundNanoseconds: UInt64 = 10 * 1_000_000_000

    /// Whether `task` finishes within `bound`. A task still running then is
    /// left running.
    static func finishes(_ task: Task<Bool, Never>, withinNanoseconds bound: UInt64) async -> Bool {
        let once = LoopbackResumeOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task {
                _ = await task.value
                if once.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(nanoseconds: bound)
                if once.claim() { continuation.resume(returning: false) }
            }
        }
    }

    private func validateAcceptedAuthResponse(_ response: [String: Any], session: Tier2ProviderSession) throws {
        guard response["status"] as? String == "accepted" else {
            let error = response["error"] as? [String: Any]
            throw CoordinatorAuthError.rejected(
                code: error?["code"] as? String ?? "auth_rejected",
                message: error?["message"] as? String ?? "Coordinator rejected auth_response"
            )
        }
        _ = try validateCompatibilitySetAcceptance(response)
        guard let tier2 = response["tier2_session"] as? [String: Any],
              let encryptedLeg = tier2["encrypted_leg"] as? [String: Any],
              encryptedLeg["enabled"] as? Bool == true,
              encryptedLeg["alg"] as? String == session.selectedAEAD,
              encryptedLeg["kid"] as? String == session.keyID
        else {
            throw CoordinatorAuthError.invalidMessage("auth_response missing matching encrypted_leg session")
        }
        if encryptedLeg["response_chunk_plaintext_envelope"] as? Bool == true {
            session.enableResponseChunkPlaintextEnvelope()
        }
        inBandAEADRekeyEnabled = encryptedLeg["in_band_aead_rekey_v1"] as? Bool == true
    }

    /// Persist-before-adopt for newly assigned credentials. The configured CLI
    /// custody backend is the only durable destination; a failed commit leaves the in-memory
    /// credential unchanged and fails this admission attempt.
    private func adoptAssignedProviderTokenIfPresent(_ payload: [String: Any]) async throws -> Bool {
        guard let assigned = payload["assigned_provider_token"] as? String else {
            return false
        }
        let trimmed = assigned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }
        let path = configPath
        let providerID = providerID
        let store = providerCredentialStore
        let rejectedToken = providerToken
        let result: Result<Void, Error> = await Task.detached(priority: .utility) {
            do {
                try store.replace(providerID: providerID, token: trimmed)
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success:
            Self.emitTokenPersistEvent(
                event: "provider_token_\(providerCredentialSource.rawValue)_persisted",
                path: path,
                error: nil
            )
        case .failure(let error):
            Self.emitTokenPersistEvent(
                event: "provider_token_\(providerCredentialSource.rawValue)_persist_failed",
                path: path,
                error: error
            )
            throw CoordinatorAuthError.invalidMessage("assigned provider credential could not be committed")
        }

        if let rejectedToken, rejectedToken != trimmed {
            await removeRejectedLegacyCredentialSource(rejectedToken)
        }

        self.providerToken = trimmed
        await credentialStatusRuntime.update(
            ProviderCredentialStatus(source: providerCredentialSource, state: .ready, restartSafe: true)
        )
        return true
    }

    private func removeRejectedLegacyCredentialSource(_ rejectedToken: String) async {
        guard !rejectedToken.isEmpty else { return }
        let path = configPath
        let cleanup: Result<Bool, Error> = await Task.detached(priority: .utility) {
            do {
                return .success(try ProviderTokenPersist.remove(
                    expectedToken: rejectedToken,
                    configPath: path
                ))
            } catch {
                return .failure(error)
            }
        }.value
        switch cleanup {
        case .success(true):
            Self.emitTokenPersistEvent(
                event: "provider_token_rejected_legacy_source_removed",
                path: path,
                error: nil
            )
        case .success(false):
            Self.emitTokenPersistEvent(
                event: "provider_token_rejected_legacy_source_preserved_mismatch",
                path: path,
                error: nil
            )
        case .failure(let error):
            Self.emitTokenPersistEvent(
                event: "provider_token_rejected_legacy_source_cleanup_failed",
                path: path,
                error: error
            )
        }
    }

    /// Emit a structured-log line for the FR-C9.3 persist outcome via
    /// `JSONSerialization` so embedded paths or error descriptions
    /// containing quotes/backslashes/newlines cannot break the JSON
    /// envelope. All three codex auditors (code, security, architect)
    /// independently flagged the previous hand-built JSON as injectable.
    private static func emitTokenPersistEvent(event: String, path: String, error: Error?) {
        var payload: [String: String] = [
            "event": event,
            "config_path": path,
        ]
        if let error {
            payload["error"] = String(describing: error)
        }
        do {
            var data = try JSONSerialization.data(withJSONObject: payload, options: [])
            data.append(0x0A)  // trailing newline
            FileHandle.standardError.write(data)
        } catch {
            // Encoder failure on a String:String dict is essentially
            // impossible; fall back to a safe minimal line so the
            // operator still sees something.
            FileHandle.standardError.write(Data(("{\"event\":\"" + event + "\"}\n").utf8))
        }
    }

    /// SPEC-002-R004 / SPEC-020-R007: `compatibility_set_revoked` is true only
    /// when the coordinator admitted this exact set as an exact revocation. Absent
    /// (an older coordinator) means not revoked. It is bound to the accepted set,
    /// which must equal the set this provider reported, so it can only ever speak
    /// about the running build.
    private func validateCompatibilitySetAcceptance(
        _ payload: [String: Any]
    ) throws -> (accepted: String, recommended: String, revoked: Bool)? {
        guard let compatibilitySetID else {
            return nil
        }
        guard let policy = payload["compatibility_policy"] as? String else {
            throw CoordinatorAuthError.invalidMessage(
                "coordinator omitted explicit compatibility-set policy"
            )
        }
        switch policy {
        case "configured":
            guard payload["accepted_compatibility_set_id"] as? String == compatibilitySetID,
                  let recommended = payload["recommended_compatibility_set_id"] as? String,
                  CompatibilitySetManifest.isCanonicalCompatibilitySetID(recommended) else {
                throw CoordinatorAuthError.invalidMessage(
                    "coordinator compatibility-set acknowledgement did not match installed signed set"
                )
            }
            let revoked: Bool
            switch payload["compatibility_set_revoked"] {
            case nil:
                revoked = false
            // JSONSerialization yields NSNumber for both booleans and numbers;
            // only a JSON boolean (CFBoolean) is accepted, never 0/1.
            case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID():
                revoked = flag.boolValue
            default:
                throw CoordinatorAuthError.invalidMessage(
                    "coordinator returned a malformed compatibility_set_revoked"
                )
            }
            return (compatibilitySetID, recommended, revoked)
        case "unconfigured":
            guard payload["accepted_compatibility_set_id"] == nil,
                  payload["recommended_compatibility_set_id"] == nil,
                  payload["compatibility_set_revoked"] == nil else {
                throw CoordinatorAuthError.invalidMessage(
                    "unconfigured coordinator returned a contradictory compatibility-set acknowledgement"
                )
            }
            return nil
        default:
            throw CoordinatorAuthError.invalidMessage(
                "coordinator returned an unknown compatibility-set policy"
            )
        }
    }

    /// SPEC-002-R004: a successful compatibility reload on the open socket.
    /// This does not accept the session again and does not touch autoupdate
    /// trust. An unknown field or a malformed value is a NAK; a frame for a
    /// different set is ignored. Neither throws.
    private func handleCompatibilityPolicy(_ payload: [String: Any]) async {
        do {
            try Self.rejectUnknownFields(payload, allowed: [
                "type",
                "compatibility_policy",
                "accepted_compatibility_set_id",
                "recommended_compatibility_set_id",
                "compatibility_set_revoked",
                "recommended_binary_version",
            ])
        } catch {
            try? await sendNAK(
                inReplyTo: "compatibility_policy_v1",
                code: "invalid_message",
                message: "unrecognized compatibility policy field"
            )
            return
        }
        guard coordinatorSessionAccepted,
              let installed = compatibilitySetID,
              payload["accepted_compatibility_set_id"] as? String == installed
        else {
            return
        }
        guard payload["compatibility_policy"] as? String == "configured",
              let recommended = payload["recommended_compatibility_set_id"] as? String,
              CompatibilitySetManifest.isCanonicalCompatibilitySetID(recommended),
              let version = payload["recommended_binary_version"] as? String,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            try? await sendNAK(
                inReplyTo: "compatibility_policy_v1",
                code: "invalid_message",
                message: "malformed compatibility policy"
            )
            return
        }
        let revoked: Bool
        switch payload["compatibility_set_revoked"] {
        case nil:
            revoked = false
        case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID():
            revoked = flag.boolValue
        default:
            try? await sendNAK(
                inReplyTo: "compatibility_policy_v1",
                code: "invalid_message",
                message: "malformed compatibility_set_revoked"
            )
            return
        }
        await applyLiveCompatibilityRecommendation(
            recommendedSetID: recommended,
            revoked: revoked,
            version: version
        )
    }

    /// Write the live recommendation and report whether the tuple changed.
    /// The stores run before any await, so a caller that has just checked
    /// `coordinatorRevocationNotice` cannot lose that check to another frame.
    private func storeLiveCompatibilityRecommendation(
        recommendedSetID: String,
        revoked: Bool,
        version: String
    ) -> Bool {
        guard coordinatorSessionAccepted, let installed = compatibilitySetID else { return false }
        let previousRecommended = recommendedCompatibilitySetID
        let previousRevoked = coordinatorRevocationNotice != nil
        let previousVersion = autoupdateCoordinatorPayload["recommended_binary_version"] as? String
        recommendedCompatibilitySetID = recommendedSetID
        if revoked {
            coordinatorRevocationNotice = CoordinatorRevocationNotice(
                revokedCompatibilitySetID: installed,
                recommendedCompatibilitySetID: recommendedSetID
            )
        } else {
            coordinatorRevocationNotice = nil
        }
        autoupdateCoordinatorPayload["recommended_binary_version"] = version
        guard previousRecommended != recommendedSetID || previousRevoked != revoked || previousVersion != version else {
            return false
        }
        coordinatorRecommendationGeneration &+= 1
        return true
    }

    /// Write the live recommendation. Bump the generation and start an update
    /// only when the recommended set, the revocation, or the version changed.
    /// The revocation notice is set before the updater runs, so a downgrade of
    /// an older target is eligible on this call.
    private func applyLiveCompatibilityRecommendation(
        recommendedSetID: String,
        revoked: Bool,
        version: String
    ) async {
        guard storeLiveCompatibilityRecommendation(
            recommendedSetID: recommendedSetID,
            revoked: revoked,
            version: version
        ), let installed = compatibilitySetID else { return }
        await providerStatus.setCoordinatorSession(connected: true, recommendedBinaryVersion: version)
        do {
            try autoupdateMarkerStore.persistCompatibilityAdmission(
                acceptedCompatibilitySetID: installed,
                recommendedCompatibilitySetID: recommendedSetID
            )
        } catch {
            // The live fields already moved. A marker miss must not drop the socket.
        }
        await runAutoupdateIfEligible(version)
    }

    /// The policy frame was missed. `/healthz` carries the same recommendation
    /// the frame would have, without a credential. Returns true once a read
    /// succeeded or the session already has a revocation notice, so the watch
    /// does not poll for the life of the socket. A failed read returns false.
    private func noteUpdateOnlyReadinessFromHealthz() async -> Bool {
        guard let installed = compatibilitySetID,
              let url = DoctorRunner.healthzURL(coordinatorURL: coordinatorURL.absoluteString)
        else {
            return true
        }
        if coordinatorRevocationNotice != nil {
            return true
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.url == url,
              (200 ..< 300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["recommended_binary_version"] as? String,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let target = object["compatibility_policy_target_id"] as? String,
              CompatibilitySetManifest.isCanonicalCompatibilitySetID(target)
        else {
            return false
        }
        // The GET is an await. A frame that landed during it owns the notice.
        // This check and the stores below stay on this turn, with no await
        // between them, so the health body cannot clear that notice.
        guard coordinatorRevocationNotice == nil else { return true }
        let revokedIDs = object["compatibility_policy_revoked_ids"] as? [String] ?? []
        guard storeLiveCompatibilityRecommendation(
            recommendedSetID: target,
            revoked: revokedIDs.contains(installed),
            version: version
        ), let accepted = compatibilitySetID else { return true }
        await providerStatus.setCoordinatorSession(connected: true, recommendedBinaryVersion: version)
        do {
            try autoupdateMarkerStore.persistCompatibilityAdmission(
                acceptedCompatibilitySetID: accepted,
                recommendedCompatibilitySetID: target
            )
        } catch {}
        await runAutoupdateIfEligible(version)
        return true
    }

    private func acceptCoordinatorSession(
        _ payload: [String: Any],
        reason: String,
        rehelloOnCatalogAdoption: Bool = true
    ) async throws {
        let compatibilityAdmission: (accepted: String, recommended: String, revoked: Bool)?
        do {
            compatibilityAdmission = try validateCompatibilitySetAcceptance(payload)
        } catch {
            recommendedCompatibilitySetID = nil
            coordinatorRevocationNotice = nil
            try? autoupdateMarkerStore.clearCompatibilityAdmission()
            throw error
        }
        if catalogReleaseID != nil, payload["catalog_compatible"] as? Bool != true {
            throw CoordinatorAuthError.invalidMessage("coordinator did not accept provider catalog release")
        }
        var catalogRefresh: Task<Bool, Never>?
        if catalogReleaseID != nil,
           let currentCandidateSHA256 = payload["catalog_candidate_sha256"] as? String,
           !currentCandidateSHA256.isEmpty,
           currentCandidateSHA256 != catalogCandidateSHA256 {
            // #1705: admitted on an older document. The refresh starts now and
            // overlaps the identity steps below.
            catalogRefresh = Task { await self.refreshCatalogEnvelopeIfDue(trigger: "hello_ack") }
        }
        try await reconcileAdmissionIdentityIfNeeded(payload)
        // SPEC-003 v0.8.2 FR-C9.3 — single hook for both v1 (hello_ack)
        // and v2 (auth_response) ack paths since both funnel here.
        // Awaited so that persist-before-adopt holds: see
        // adoptAssignedProviderTokenIfPresent doc-comment.
        let assignedProviderTokenAdopted = try await adoptAssignedProviderTokenIfPresent(payload)
        if assignedProviderTokenAdopted {
            // The current tokenless WS session stays auth_state=self_minted and is
            // not buyer-routable until we reconnect with Authorization: Bearer.
            throw CoordinatorAuthUpgradeReconnect()
        }
        // SPEC-023 §3.6 (#2530): the coordinator reads the catalog envelope
        // only from a session's first frame, and a connected session never
        // sends another, so an envelope staged for "the next hello" waited
        // for a disconnect. When the refresh verifies a same-row envelope in
        // time, the session ends here, before it publishes any state or
        // serves, and reconnects at once; that hello adopts the envelope
        // exactly as a start does (`adoptPendingCatalogEnvelope`). A refresh
        // still running past the bound keeps going and stages for the next hello.
        if rehelloOnCatalogAdoption, let catalogRefresh,
           await Self.finishes(catalogRefresh, withinNanoseconds: Self.catalogAdoptionRefreshBoundNanoseconds),
           pendingCatalogEnvelope != nil {
            throw CoordinatorCatalogAdoptionReconnect()
        }
        do {
            try pairingController.handlePairingMaterial(
                pairOT: payload["pair_ot"] as? String,
                claimURL: payload["claim_url"] as? String,
                portalBaseURL: payload["portal_base_url"] as? String
            )
        } catch {
            Self.emitClaimURLHandoffEvent(error: error)
        }
        let interval = max(Self.intValue(payload["heartbeat_interval_s"]) ?? 30, 1)
        let isV2 = payload["type"] as? String == "auth_response" && payload["status"] as? String == "accepted"
        // A cancelled (timed-out) restore must not publish a stale session's
        // admission, recommendation or revocation after cleanup.
        try Task.checkCancellation()
        autoupdateCoordinatorPayload = payload
        autoupdateCoordinatorPayloadIsV2 = isV2
        autoupdateAssignedProviderTokenAdopted = assignedProviderTokenAdopted
        autoupdateDemotionReason = nil
        autoupdateTrustState = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: isV2,
            session: tier2Session,
            providerToken: providerToken,
            assignedProviderTokenAdopted: assignedProviderTokenAdopted,
            acceptProvisional: AutoUpdateConfig.acceptProvisional(appConfig)
        )
        autoupdateDrainExtensions = payload["autoupdate_drain_extensions"] as? Bool == true
        autoupdateAttemptedTargets.removeAll()
        recommendedCompatibilitySetID = compatibilityAdmission?.recommended
        coordinatorRevocationNotice = compatibilityAdmission.flatMap { admission in
            admission.revoked
                ? CoordinatorRevocationNotice(
                    revokedCompatibilitySetID: admission.accepted,
                    recommendedCompatibilitySetID: admission.recommended
                )
                : nil
        }
        coordinatorRecommendationGeneration &+= 1
        autoupdateDisabledForSessionReason = nil
        do {
            if let compatibilityAdmission {
                try autoupdateMarkerStore.persistCompatibilityAdmission(
                    acceptedCompatibilitySetID: compatibilityAdmission.accepted,
                    recommendedCompatibilitySetID: compatibilityAdmission.recommended
                )
            } else {
                try autoupdateMarkerStore.clearCompatibilityAdmission()
            }
        } catch {
            autoupdateDisabledForSessionReason = "compatibility_admission_persist_failed"
        }
        await providerStatus.setCoordinatorSession(
            connected: true,
            assignedID: payload["assigned_id"] as? String,
            tier: payload["tier"] as? String,
            identityAdmissionMode: payload["identity_admission_mode"] as? String,
            tokenScope: payload["token_scope"] as? String,
            runtimeSource: runtimeSource,
            recommendedBinaryVersion: payload["recommended_binary_version"] as? String
        )
        acceptedAssignedProviderID = (payload["assigned_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        await providerStatus.setCatalogCompatibilityConfirmed(
            catalogReleaseID == nil || payload["catalog_compatible"] as? Bool == true
        )
        coordinatorSessionAccepted = true
        acceptedSessionCount &+= 1
        if let tier = payload["tier"] as? String {
            print("Coordinator tier: \(tier)")
        }
        // A live, non-paused session means the provider is serving. This is
        // load-bearing for the receipt-key-rotation session that runs outside
        // runReconnectLoop(); it is idempotent for the ordinary loop path.
        if !operatorPaused {
            setSleepAssertionDesired(true)
        }
        await installRequestCapacityStateUpdateHandler()
        startHeartbeat(intervalSeconds: interval)
        if operatorPaused {
            // The first wire state of a fresh session must already carry the
            // pause; a stale local `ready` (e.g. left by a coordinator drain)
            // would otherwise route buyer traffic to a paused provider.
            await providerStatus.setOperatorPauseFence(true)
            await providerStatus.setState(.unavailable, reason: "operator_paused")
        }
        try await sendStateUpdate(state: nil, reason: operatorPaused ? "operator_paused" : reason)
        if let participant = modelRuntime as? any ShardGroupCoordinatorParticipant {
            await participant.setShardChangeHandler { [weak self] in
                await self?.sendShardGroupMessages(sessionStarted: false)
            }
        }
        await sendShardGroupMessages(sessionStarted: true)
        if operatorPaused {
            _ = try recordLifecycleTransition(
                to: .pausedByOperator,
                reasonCode: "operator_pause_restored_after_admission",
                compatibilitySetID: installedCompatibilitySetID(),
                writer: .operatorCommand,
                operatorPaused: true
            )
            return
        }
        var buyerServingHeldForAdmission = false
        var skipAcceptTimeAutoupdate = false
        if lifecycleOperationID != nil, coordinatorRevocationNotice != nil {
            // SPEC-020-R007 / SPEC-002-R004: the coordinator admitted this exact
            // build as revoked, an update-only session it never routes. The
            // buyer-serving readiness gate can never confirm it, and dropping the
            // session would leave the recommendation (the only way back) unrun.
            // Hold it, non-serving, and let the updater act below. Connect and
            // auth alone never retire a rollback: a pending marker commits only
            // through the same proofs as any held session.
            buyerServingHeldForAdmission = true
            print("Coordinator session accepted update-only: this build is revoked; following the coordinator recommendation")
            do {
                _ = try recordLifecycleTransition(
                    to: .locallyReadyConnecting,
                    reasonCode: Self.revokedUpdateOnlyLifecycleReasonCode,
                    compatibilitySetID: installedCompatibilitySetID()
                )
            } catch {
                // A lifecycle matrix miss must not drop the update-only session.
            }
            await finalizeAdmissionBoundaryAfterServingProof(
                successReason: "revoked_update_only_session_held",
                servingConfirmed: false
            )
        } else if lifecycleOperationID != nil {
            // #1816: a native pool-entry session has no catalog envelope by
            // design, exactly like a loopback one, so it is held the same way
            // instead of flapping on the catalog readiness gate. The
            // coordinator's pool binding, not this client, decides whether it
            // serves.
            if CoordinatorClient.isBYOMLoopbackRuntimeSource(runtimeSource) || poolModelIDAlias != nil {
                // SPEC-046/047 (#1569 serve-flap fix): a BYOM loopback runtime
                // serves a non-catalog model and is non-buyer-serving by
                // design. It has no signed catalog envelope
                // (catalogReleaseID/catalogSignerKeyID/catalogRowIdentity are
                // nil), so waitForCoordinatorServingCapabilityOutcome() short-
                // circuits to .unconfirmed WITHOUT ever calling the
                // coordinator, and the .unconfirmed throw below would fail
                // closed and flap the accepted session before it can ever be
                // admitted or synthetically probed. Hold the accepted session
                // instead: it is non-earning (never promotes to serving_buyers,
                // and the coordinator's money-path admission gate keeps it
                // non-settleable), and the coordinator's model admission and
                // synthetic probe run over this held wire. The admission-
                // pending readiness watch started below is a no-op for it —
                // pollAdmissionPendingReadiness() ends immediately once
                // acceptedReadinessEnvelope() is nil.
                buyerServingHeldForAdmission = true
                // A held loopback session never promotes to serving_buyers, so
                // it would otherwise never reach finalizeAdmissionBoundaryAfter-
                // ServingProof and a self-updated loopback's pending autoupdate
                // marker would stay uncommitted for the life of the session.
                // Finalize the boundary here as every other admitted session
                // eventually does, but pass servingConfirmed:false because a
                // held loopback has NOT confirmed buyer-serving — so a pending
                // local-signed marker commits only after waitForStableLocal-
                // AutoupdateHealth (matching startup recovery), and every other
                // marker (or no marker) stays .pendingRollback / .noPendingUpdate.
                // Connect+auth+hold alone never retires rollback.
                await finalizeAdmissionBoundaryAfterServingProof(
                    successReason: CoordinatorClient.isBYOMLoopbackRuntimeSource(runtimeSource)
                        ? "byom_loopback_session_held"
                        : "pool_model_session_held",
                    servingConfirmed: false
                )
            } else {
            switch await waitForCoordinatorServingCapabilityOutcome() {
            case .confirmed:
                break
            case .updateOnly:
                // Stay open. A fresh below-floor admission has no revocation
                // notice and the ack is still the payload, so the updater
                // below must run: there is no reload frame on this connect.
                // Skip only when exact revocation, or a frame, already stored
                // a different recommendation during this accept.
                buyerServingHeldForAdmission = true
                let ackVersion = payload["recommended_binary_version"] as? String
                let liveVersion = autoupdateCoordinatorPayload["recommended_binary_version"] as? String
                if coordinatorRevocationNotice != nil || liveVersion != ackVersion {
                    skipAcceptTimeAutoupdate = true
                }
                print("Coordinator session accepted update-only: this build is no longer buyer-routable")
                do {
                    _ = try recordLifecycleTransition(
                        to: .locallyReadyConnecting,
                        reasonCode: Self.revokedUpdateOnlyLifecycleReasonCode,
                        compatibilitySetID: installedCompatibilitySetID()
                    )
                } catch {}
                await finalizeAdmissionBoundaryAfterServingProof(
                    successReason: "revoked_update_only_session_held",
                    servingConfirmed: false
                )
            case .held(let hold):
                // SPEC-047-R003(iv): `settlement_capable` is granted only
                // while THIS live session is bound and hash-verified, and
                // SPEC-047-R006 clears the binding on disconnect. A BYOM
                // candidate is therefore legitimately not buyer-serving
                // until it is settled, and dropping the session here would
                // make settlement unreachable. Hold the accepted session
                // (heartbeats keep the binding alive) and promote to
                // serving_buyers once the coordinator confirms readiness.
                // SPEC-001 v1.9.21: `catalog_material_missing` is held the
                // same way; only a network catalog update can clear it, so
                // reconnecting would just churn the session.
                buyerServingHeldForAdmission = true
                enterAdmissionPendingHold(hold)
            case .unconfirmed:
                do {
                    _ = try recordLifecycleTransition(
                        to: .locallyReadyConnecting,
                        reasonCode: "buyer_serving_readiness_unconfirmed",
                        compatibilitySetID: installedCompatibilitySetID()
                    )
                } catch {
                    // Reconnect can race serve startup (`validating_catalog`).
                    // The readiness throw below is the fail-closed contract;
                    // a lifecycle matrix miss must not replace it.
                }
                throw CoordinatorAuthError.invalidMessage("coordinator buyer-serving readiness was not confirmed")
            }
            }
        }
        if !buyerServingHeldForAdmission {
            do {
                _ = try recordLifecycleTransition(
                    to: .servingBuyers,
                    reasonCode: "coordinator_buyer_serving_confirmed",
                    compatibilitySetID: installedCompatibilitySetID()
                )
            } catch {
                // Same reconnect race: the wire session is accepted.
            }
            await finalizeAdmissionBoundaryAfterServingProof(
                successReason: "coordinator_admitted_serving_capability_confirmed"
            )
        }
        // A session that connected before any offer (ordinary catalog
        // readiness) still has to enter the hold when an offer later
        // flips buyer_serving to false. The watch is cheap HTTP.
        // A revoked update-only session is never buyer-serving. The watch
        // stays up when the notice is not set yet: an omitted buyer_serving
        // is .updateOnly, and that poll reads /healthz if the policy frame
        // was missed. A bare not-serving false still reconnects only when
        // this session has no revocation notice (SPEC-020-R007, SPEC-002-R004).
        if coordinatorRevocationNotice == nil {
            startAdmissionPendingReadinessWatch()
        }
        if skipAcceptTimeAutoupdate {
            return
        }
        if let recommended = payload["recommended_binary_version"] as? String {
            let trust = currentAutoupdateTrustState()
            guard trust.isEligible else {
                let parsed = try? AutoUpdateRecommendation.validate(recommended)
                if let parsed,
                   SelfUpdate.compareSemver(Self.binaryVersion, parsed.normalized) == .orderedAscending
                {
                    print("A newer version is available (v\(parsed.normalized)). Run 'malibu-cli update' to upgrade.")
                }
                await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                    updateID: UUID().uuidString.lowercased(),
                    currentVersion: Self.binaryVersion,
                    targetVersion: parsed?.normalized ?? "<notify-only>",
                    phase: .eligibility,
                    outcome: .skipped,
                    reason: trust.lossReason,
                    attempt: 1
                ))
                return
            }
            await runAutoupdateIfEligible(recommended)
        }
    }

    private func recordConnectionFailureDiagnostic(reasonCode: String, error: Error) {
        let nsError = error as NSError
        let raw = "\(reasonCode): domain=\(nsError.domain) code=\(nsError.code)"
        lastConnectionFailureDiagnostic = Self.redactedDiagnosticText(raw, maxLength: 160)
        lastConnectionFailureAt = Date()
    }

    func recordConnectionFailureDiagnosticForTest(reasonCode: String, error: Error) async {
        recordConnectionFailureDiagnostic(reasonCode: reasonCode, error: error)
    }

    func diagnosticStatusPayloadForTest(reason: String = "test") async -> [String: Any] {
        await diagnosticStatusPayload(reason: reason)
    }

    private func sendDiagnosticStatus(reason: String) async throws {
        let payload = await diagnosticStatusPayload(reason: reason)
        guard payload["assigned_id"] as? String != nil else { return }
        try await send(payload)
    }

    private func diagnosticStatusPayload(reason: String) async -> [String: Any] {
        let snapshot = await providerStatus.snapshot()
        let observedAt = Date()
        let assignedID = snapshot.coordinatorAssignedID ?? acceptedAssignedProviderID
        var payload: [String: Any] = [
            "type": "diagnostic_status",
            "schema_version": 1,
            "reason": Self.sanitizedDiagnosticText(reason, maxLength: 64),
            "observed_at": ISO8601DateFormatter().string(from: observedAt),
            "provider_id": providerID,
            "assigned_id": assignedID ?? NSNull(),
            "binary_version": Self.binaryVersion,
            "status": snapshot.status.rawValue,
            "model_id": coordinatorWireModelID(for: snapshot.modelID),
            "model_loaded": snapshot.modelLoaded,
            "model_hash": snapshot.modelHash ?? NSNull(),
            "model_hash_algorithm": snapshot.modelHashAlgorithm ?? NSNull(),
            "weights_manifest_sha256": snapshot.weightsManifestSHA256 ?? NSNull(),
            "weights_manifest_algorithm": snapshot.weightsManifestAlgorithm ?? NSNull(),
            "uptime_s": snapshot.uptimeSeconds,
            "requests_total": snapshot.requestsTotal,
            "requests_in_flight": snapshot.requestsInFlight,
            "errors_total": snapshot.errorsTotal,
            "restart_count": snapshot.restartCount,
            "memory_rss_mb": snapshot.memoryRSSMB,
            "memory_pressure": snapshot.memoryPressure.rawValue,
            "thermal_state": snapshot.thermalState,
            "thermally_throttled": snapshot.thermallyThrottled,
            "capacity": [
                "ram_gb": snapshot.capacity.ramGB,
                "ram_tier": snapshot.capacity.ramTier,
                "max_context_tokens": snapshot.capacity.maxContextTokens,
                "max_concurrency": snapshot.capacity.maxConcurrency,
                "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
            ] as [String: Any],
            "coordinator": [
                "connected": snapshot.coordinatorConnected,
                "session": assignedID ?? NSNull(),
                "tier": snapshot.coordinatorTier ?? NSNull(),
                "identity_admission_mode": snapshot.coordinatorIdentityAdmissionMode ?? NSNull(),
                "recommended_binary_version": snapshot.recommendedBinaryVersion ?? NSNull(),
            ] as [String: Any],
            "credential": [
                "token_configured": providerToken != nil,
                "bootstrap_mode": credentialBootstrap,
            ] as [String: Any],
            "catalog": [
                "release_id": catalogReleaseID ?? NSNull(),
                "policy_version": catalogPolicyVersion ?? NSNull(),
                "candidate_sha256": catalogCandidateSHA256 ?? NSNull(),
                "signer_key_id": catalogSignerKeyID ?? NSNull(),
                "row_identity": catalogRowIdentity ?? NSNull(),
            ] as [String: Any],
            "compatibility_set_id": compatibilitySetID ?? NSNull(),
        ]
        if let lastConnectionFailureDiagnostic {
            payload["last_connection_failure"] = [
                "at": lastConnectionFailureAt.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull(),
                "diagnostic": lastConnectionFailureDiagnostic,
            ] as [String: Any]
        }
        return payload
    }

    /// The server returns its authoritative active key after every accepted
    /// signed admission. Persist a staged rotation before adopting the session;
    /// an unknown key fails closed instead of silently changing local custody.
    func reconcileAdmissionIdentityIfNeeded(_ payload: [String: Any]) async throws {
        let admissionIdentityContractExpected = providerAdmissionPublicKey != nil
            || providerAdmissionNextPublicKey != nil
            || providerAdmissionRecovery
            || lastAdmissionProofPublicKey != nil
        guard admissionIdentityContractExpected else {
            return
        }
        guard let active = payload["admission_identity_public_key"] as? String,
              !active.isEmpty else {
            await admissionIdentityStatusRuntime.recordFailure(
                "coordinator_omitted_admission_identity_contract",
                recoveryAction: "retry_or_run_credentials_repair"
            )
            throw CoordinatorAuthError.invalidMessage("coordinator omitted the admission identity contract")
        }
        guard let raw = Data(base64Encoded: active), raw.count == 32 else {
            await admissionIdentityStatusRuntime.recordFailure(
                "coordinator_returned_invalid_admission_identity",
                recoveryAction: "retry_or_run_credentials_repair"
            )
            throw CoordinatorAuthError.invalidMessage("coordinator returned an invalid admission identity")
        }
        let activeDigest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        guard let generation = payload["identity_generation"] as? Int,
              generation >= 1,
              let keyRole = payload["identity_admission_key_role"] as? String,
              ["current", "previous", "recovery"].contains(keyRole) else {
            await admissionIdentityStatusRuntime.recordFailure(
                "coordinator_returned_incomplete_admission_identity_contract",
                recoveryAction: "retry_or_run_credentials_repair"
            )
            throw CoordinatorAuthError.invalidMessage("coordinator returned an incomplete admission identity contract")
        }
        let previousValidUntil: Date?
        if let text = payload["admission_identity_previous_valid_until"] as? String {
            guard let parsed = CredentialRestartProver.parseISO8601(text) else {
                await admissionIdentityStatusRuntime.recordFailure(
                    "coordinator_returned_invalid_previous_identity_deadline",
                    recoveryAction: "retry_or_run_credentials_repair"
                )
                throw CoordinatorAuthError.invalidMessage(
                    "coordinator returned an invalid previous admission identity deadline"
                )
            }
            previousValidUntil = parsed
        } else {
            previousValidUntil = nil
        }
        if active == providerAdmissionPublicKey {
            if providerAdmissionRecovery {
                guard generation >= 2,
                      ["recovery", "current"].contains(keyRole),
                      let commitAdmissionIdentityPublicKey else {
                    await admissionIdentityStatusRuntime.recordFailure(
                        "coordinator_did_not_authorize_identity_recovery",
                        recoveryAction: "obtain_operator_recovery_approval_then_retry"
                    )
                    throw CoordinatorAuthError.invalidMessage("coordinator did not authorize admission identity recovery")
                }
                try commitAdmissionIdentityPublicKey(raw, nil)
                providerAdmissionRecovery = false
                await admissionIdentityStatusRuntime.recordAccepted(
                    coordinatorPublicKeySHA256: activeDigest,
                    generation: generation,
                    keyRole: keyRole,
                    localState: "ready",
                    localSource: providerCredentialSource.rawValue,
                    localPublicKeySHA256: activeDigest,
                    recoveryAction: "none",
                    replaceLocalKeyState: true
                )
            } else {
                guard keyRole == "current" else {
                    await admissionIdentityStatusRuntime.recordFailure(
                        "coordinator_returned_mismatched_admission_identity_role",
                        recoveryAction: "retry_or_run_credentials_repair"
                    )
                    throw CoordinatorAuthError.invalidMessage("coordinator returned a mismatched admission identity role")
                }
                await admissionIdentityStatusRuntime.recordAccepted(
                    coordinatorPublicKeySHA256: activeDigest,
                    generation: generation,
                    keyRole: keyRole
                )
            }
            return
        }
        if active == providerAdmissionNextPublicKey,
           generation >= 2,
           keyRole == "current" {
            guard let previousValidUntil, let commitAdmissionIdentityPublicKey else {
                await admissionIdentityStatusRuntime.recordFailure(
                    "coordinator_omitted_previous_identity_deadline",
                    recoveryAction: "retry_or_run_credentials_repair"
                )
                throw CoordinatorAuthError.invalidMessage(
                    "coordinator omitted the previous admission identity deadline"
                )
            }
            let previousDigest = providerAdmissionPublicKey
                .flatMap { Data(base64Encoded: $0) }
                .map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            try commitAdmissionIdentityPublicKey(raw, previousValidUntil)
            providerAdmissionPublicKey = active
            providerAdmissionNextPublicKey = nil
            let stillValid = previousValidUntil > Date()
            let previousValidUntilText = stillValid
                ? Self.formatAdmissionIdentityDeadline(previousValidUntil)
                : nil
            await admissionIdentityStatusRuntime.recordAccepted(
                coordinatorPublicKeySHA256: activeDigest,
                generation: generation,
                keyRole: keyRole,
                localState: "ready",
                localSource: providerCredentialSource.rawValue,
                localPublicKeySHA256: activeDigest,
                previousPublicKeySHA256: stillValid ? previousDigest : nil,
                previousValidUntil: previousValidUntilText,
                recoveryAction: "none",
                replaceLocalKeyState: true
            )
            return
        }

        // A rolled-back binary may prove the coordinator's bounded previous
        // key. The authenticated response still names the authoritative current
        // public key, which cannot restore a missing private key. Admit this
        // degraded session without changing custody; rotation remains disabled.
        if keyRole == "previous",
           generation >= 2,
           let lastAdmissionProofPublicKey,
           lastAdmissionProofPublicKey == providerAdmissionPublicKey,
           lastAdmissionProofPublicKey != active {
            guard let previousValidUntil, previousValidUntil > Date() else {
                await admissionIdentityStatusRuntime.recordFailure(
                    "coordinator_previous_identity_deadline_expired_or_missing",
                    recoveryAction: "restore_current_key_or_run_recover_admission_identity"
                )
                throw CoordinatorAuthError.invalidMessage(
                    "coordinator returned an expired or missing previous admission identity deadline"
                )
            }
            await admissionIdentityStatusRuntime.recordAccepted(
                coordinatorPublicKeySHA256: activeDigest,
                generation: generation,
                keyRole: keyRole,
                localState: "degraded_previous_key",
                previousValidUntil: Self.formatAdmissionIdentityDeadline(previousValidUntil),
                recoveryAction: "restore_current_key_or_run_recover_admission_identity"
            )
            return
        }
        await admissionIdentityStatusRuntime.recordFailure(
            "coordinator_accepted_unknown_admission_identity",
            recoveryAction: "run_credentials_repair_or_recover_admission_identity"
        )
        throw CoordinatorAuthError.invalidMessage("coordinator accepted an unknown admission identity")
    }

    private static func formatAdmissionIdentityDeadline(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private enum AdmissionUpdateBoundary: Equatable {
        case noPendingUpdate
        case committed(AutoUpdatePendingMarker)
        case restoredPrevious(AutoUpdatePendingMarker)
        case pendingRollback
    }

    private func commitPendingAutoupdateAfterServingProof(servingConfirmed: Bool = true) async -> AdmissionUpdateBoundary {
        guard let completedAutoupdate = try? autoupdateMarkerStore.readPending() else {
            return .noPendingUpdate
        }
        if completedAutoupdate.transactionState == .restoringPrevious
            || completedAutoupdate.transactionState == .awaitingPreviousReadiness
        {
            guard completedAutoupdate.previousVersion == Self.binaryVersion,
                  previousCompatibilitySetMatchesInstalled(completedAutoupdate),
                  await restoredPreviousAdmissionProven(completedAutoupdate),
                  await waitForStableRestoredPreviousContinuousBatching(completedAutoupdate)
            else {
                return .pendingRollback
            }
            do {
                let transactionLock = try autoupdateMarkerStore.acquireRecoveryLock()
                defer { withExtendedLifetime(transactionLock) {} }
                guard var current = try autoupdateMarkerStore.readPending(),
                      current.updateID == completedAutoupdate.updateID,
                      current.transactionState == .restoringPrevious
                        || current.transactionState == .awaitingPreviousReadiness
                else {
                    throw AutoUpdateMarkerError.invalidMarker
                }
                if current.transactionState == .restoringPrevious {
                    current = try autoupdateMarkerStore.markPreviousRestoredAwaitingReadiness(current)
                }
                try autoupdateMarkerStore.completeRestoredPreviousSet(current)
                return .restoredPrevious(current)
            } catch {
                await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                    updateID: completedAutoupdate.updateID,
                    currentVersion: Self.binaryVersion,
                    targetVersion: completedAutoupdate.targetVersion,
                    phase: .rollback,
                    outcome: .failure,
                    reason: "previous_set_readiness_cleanup_failed",
                    attempt: 1,
                    failureClass: .other
                ))
                return .pendingRollback
            }
        }
        guard completedAutoupdate.targetVersion == Self.binaryVersion else {
            return .pendingRollback
        }
        // The old `malibu-cli update` process owns this transaction and
        // may still roll back its child. The child must not clear either the
        // marker or the legacy YAML credential.
        guard completedAutoupdate.commitOwner != "self_update" else {
            return .pendingRollback
        }
        guard pendingCompatibilitySetMatchesInstalled(completedAutoupdate) else {
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: completedAutoupdate.updateID,
                currentVersion: Self.binaryVersion,
                targetVersion: completedAutoupdate.targetVersion,
                phase: .postStart,
                outcome: .failure,
                reason: "compatibility_set_readiness_mismatch",
                attempt: 1,
                failureClass: .other
            ))
            return .pendingRollback
        }
        if !localSignedSetRecoveryAllowed(completedAutoupdate) {
            guard await waitForCoordinatorServingCapability() else {
                return .pendingRollback
            }
        }
        if (localSignedSetRecoveryAllowed(completedAutoupdate) && !servingConfirmed)
            || completedAutoupdate.previousContinuousBatching != nil {
            // A caller that did not confirm coordinator buyer-serving (a held
            // BYOM loopback, which by design never becomes buyer-serving)
            // commits a local-signed marker only after the SAME local health
            // proof startup recovery requires (waitForStableLocalAutoupdate-
            // Health). Connect+auth+hello_ack alone is not sufficient to retire
            // rollback for a self-updated binary whose local serving path may be
            // broken. A marker that preserved active continuous batching must
            // also re-prove local CB even when coordinator buyer-serving has
            // already been confirmed.
            guard await waitForStableLocalAutoupdateHealth(completedAutoupdate) else {
                await recordLocalSignedSetHealthFailure(completedAutoupdate, phase: .postStart)
                return .pendingRollback
            }
        }
        do {
            let transactionLock = try autoupdateMarkerStore.acquireRecoveryLock()
            defer { withExtendedLifetime(transactionLock) {} }
            guard let current = try autoupdateMarkerStore.readPending(),
                  current.updateID == completedAutoupdate.updateID,
                  current.targetVersion == completedAutoupdate.targetVersion,
                  current.targetPath == completedAutoupdate.targetPath,
                  current.backupPath == completedAutoupdate.backupPath else {
                throw AutoUpdateMarkerError.invalidMarker
            }
            try autoupdateMarkerStore.completeSuccessfulUpdate(current)
            try autoupdateMarkerStore.finalizeSuccessfulUpdate(current)
            return .committed(completedAutoupdate)
        } catch {
            // Preserve the sentinel/pending state when cleanup is incomplete so
            // startup recovery can finish it idempotently. Credential cleanup
            // is also withheld because rollback may still restore an old binary.
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: completedAutoupdate.updateID,
                currentVersion: Self.binaryVersion,
                targetVersion: completedAutoupdate.targetVersion,
                phase: .postStart,
                outcome: .failure,
                reason: "buyer_serving_commit_cleanup_failed",
                attempt: 1,
                failureClass: .other
            ))
            return .pendingRollback
        }
    }

    private func finalizeAdmissionBoundaryAfterServingProof(successReason: String, servingConfirmed: Bool = true) async {
        let updateBoundary = await commitPendingAutoupdateAfterServingProof(servingConfirmed: servingConfirmed)
        if updateBoundary != .pendingRollback {
            // A pre-v1.8.34 rollback binary cannot read CLI Keychain. Commit
            // the coordinator update transaction before removing its YAML
            // compatibility bearer; failed readiness must leave rollback viable.
            await finalizeLegacyCredentialSourceAfterAdmission()
        }
        if case .committed(let completedAutoupdate) = updateBoundary {
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: completedAutoupdate.updateID,
                currentVersion: Self.binaryVersion,
                targetVersion: completedAutoupdate.targetVersion,
                phase: .postStart,
                outcome: .success,
                reason: successReason,
                attempt: 1
            ))
        } else if case .restoredPrevious(let completedAutoupdate) = updateBoundary {
            let restoredRevoked = coordinatorRevocationNotice?.revokedCompatibilitySetID != nil
                && coordinatorRevocationNotice?.revokedCompatibilitySetID == completedAutoupdate.previousCompatibilitySetID
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: completedAutoupdate.updateID,
                currentVersion: Self.binaryVersion,
                targetVersion: completedAutoupdate.targetVersion,
                phase: .rollback,
                outcome: .success,
                reason: restoredRevoked
                    ? "previous_compatibility_set_restored_update_only"
                    : "previous_compatibility_set_admitted_and_buyer_serving",
                attempt: 1,
                extraMetadata: Self.downgradeDirectionMetadata(target: completedAutoupdate.targetVersion)
            ))
        }
    }

    /// The restored previous set is admitted again. Ordinarily that means
    /// coordinator buyer-serving. SPEC-020-R007: when the restored set is the
    /// exactly revoked build a failed downgrade rolled back to, buyer serving
    /// can never come; the proof is instead that this live session revokes
    /// exactly that set and the restored process is stably healthy locally.
    /// The routing fence stays (the session remains update-only).
    private func restoredPreviousAdmissionProven(_ marker: AutoUpdatePendingMarker) async -> Bool {
        if let notice = coordinatorRevocationNotice,
           let previousID = marker.previousCompatibilitySetID,
           notice.revokedCompatibilitySetID == previousID {
            return await waitForStableRestoredPreviousLocalHealth(marker)
        }
        return await waitForCoordinatorServingCapability()
    }

    private func waitForStableRestoredPreviousLocalHealth(_ marker: AutoUpdatePendingMarker) async -> Bool {
        let expectedInstanceKey = "\(getpid()):\(RouterHandler.serviceInstanceID)"
        for sample in 0 ..< autoupdateLocalHealthRequiredConsecutiveSamples {
            guard !Task.isCancelled else { return false }
            let status = await autoupdateLocalStatusProbe()
            guard Self.restoredPreviousContinuousBatchingInstanceKey(
                status,
                marker: marker,
                expectedServiceInstanceID: RouterHandler.serviceInstanceID,
                expectedProcessID: getpid()
            ) == expectedInstanceKey else {
                return false
            }
            if sample + 1 < autoupdateLocalHealthRequiredConsecutiveSamples {
                await autoupdateLocalHealthSleep()
            }
        }
        return true
    }

    private func localSignedSetRecoveryAllowed(_ marker: AutoUpdatePendingMarker) -> Bool {
        marker.updateAuthorityMode == "signed_release"
            && marker.targetCompatibilitySetID != nil
            && marker.targetCompatibilitySetSHA256 != nil
            && marker.discoveryHeadSequence != nil
            && marker.discoveryHeadSHA256 != nil
    }

    private func recordLocalSignedSetHealthFailure(
        _ marker: AutoUpdatePendingMarker,
        phase: AutoUpdatePhase
    ) async {
        guard let reason = AutoUpdateContinuousBatchingPreservationGate.failureEventReason(
            by: await autoupdateLocalStatusProbe(),
            previous: marker.previousContinuousBatching
        ) else { return }
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: marker.updateID,
            currentVersion: Self.binaryVersion,
            targetVersion: marker.targetVersion,
            phase: phase,
            outcome: .failure,
            reason: reason,
            attempt: 1,
            failureClass: .postStartHealthFailed
        ))
    }

    private func waitForStableRestoredPreviousContinuousBatching(
        _ marker: AutoUpdatePendingMarker
    ) async -> Bool {
        guard marker.previousContinuousBatching != nil else { return true }
        let expectedInstanceKey = "\(getpid()):\(RouterHandler.serviceInstanceID)"
        for sample in 0 ..< autoupdateLocalHealthRequiredConsecutiveSamples {
            guard !Task.isCancelled else { return false }
            let status = await autoupdateLocalStatusProbe()
            guard Self.restoredPreviousContinuousBatchingInstanceKey(
                status,
                marker: marker,
                expectedServiceInstanceID: RouterHandler.serviceInstanceID,
                expectedProcessID: getpid()
            ) == expectedInstanceKey else {
                await recordRestoredPreviousContinuousBatchingFailure(marker, status: status)
                return false
            }
            if sample + 1 < autoupdateLocalHealthRequiredConsecutiveSamples {
                await autoupdateLocalHealthSleep()
            }
        }
        return true
    }

    private func recordRestoredPreviousContinuousBatchingFailure(
        _ marker: AutoUpdatePendingMarker,
        status: [String: Any]?
    ) async {
        guard let reason = AutoUpdateContinuousBatchingPreservationGate.failureEventReason(
            by: status,
            previous: marker.previousContinuousBatching
        ) else { return }
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: marker.updateID,
            currentVersion: Self.binaryVersion,
            targetVersion: marker.targetVersion,
            phase: .rollback,
            outcome: .failure,
            reason: reason,
            attempt: 1,
            failureClass: .postStartHealthFailed
        ))
    }

    static func restoredPreviousContinuousBatchingInstanceKey(
        _ status: [String: Any]?,
        marker: AutoUpdatePendingMarker,
        expectedServiceInstanceID: String,
        expectedProcessID: pid_t
    ) -> String? {
        guard let previousVersion = marker.previousVersion else { return nil }
        return localHealthyTargetInstanceKey(
            status,
            targetVersion: previousVersion,
            expectedCompatibilitySetID: marker.previousCompatibilitySetID,
            expectedCompatibilitySetSHA256: marker.previousCompatibilitySetSHA256,
            previousContinuousBatching: marker.previousContinuousBatching,
            expectedServiceInstanceID: expectedServiceInstanceID,
            expectedProcessID: expectedProcessID
        )
    }

    static func restoredPreviousContinuousBatchingSatisfied(
        _ status: [String: Any]?,
        marker: AutoUpdatePendingMarker,
        expectedServiceInstanceID: String,
        expectedProcessID: pid_t
    ) -> Bool {
        restoredPreviousContinuousBatchingInstanceKey(
            status,
            marker: marker,
            expectedServiceInstanceID: expectedServiceInstanceID,
            expectedProcessID: expectedProcessID
        ) != nil
    }

    private func waitForStableLocalAutoupdateHealth(
        _ marker: AutoUpdatePendingMarker
    ) async -> Bool {
        let expectedInstanceKey = "\(getpid()):\(RouterHandler.serviceInstanceID)"
        for sample in 0 ..< autoupdateLocalHealthRequiredConsecutiveSamples {
            guard !Task.isCancelled else { return false }
            let status = await autoupdateLocalStatusProbe()
            guard Self.localHealthyTargetInstanceKey(
                status,
                targetVersion: marker.targetVersion,
                expectedCompatibilitySetID: marker.targetCompatibilitySetID,
                expectedCompatibilitySetSHA256: marker.targetCompatibilitySetSHA256,
                previousContinuousBatching: marker.previousContinuousBatching,
                expectedServiceInstanceID: RouterHandler.serviceInstanceID,
                expectedProcessID: getpid()
            ) == expectedInstanceKey else {
                return false
            }
            if sample + 1 < autoupdateLocalHealthRequiredConsecutiveSamples {
                await autoupdateLocalHealthSleep()
            }
        }
        return true
    }

    static func localHealthyTargetInstanceKey(
        _ status: [String: Any]?,
        targetVersion: String,
        expectedCompatibilitySetID: String?,
        expectedCompatibilitySetSHA256: String?,
        previousContinuousBatching: AutoUpdateContinuousBatchingPreservationSnapshot? = nil,
        expectedServiceInstanceID: String,
        expectedProcessID: pid_t
    ) -> String? {
        guard let status,
              status["binary_version"] as? String == targetVersion,
              expectedCompatibilitySetID == nil
                || status["compatibility_set_id"] as? String == expectedCompatibilitySetID,
              expectedCompatibilitySetSHA256 == nil
                || status["compatibility_set_sha256"] as? String == expectedCompatibilitySetSHA256,
              let health = status["status"] as? String,
              ["ready", "busy", "degraded"].contains(health),
              let serviceInstance = status["service_instance"] as? [String: Any],
              serviceInstance["instance_id"] as? String == expectedServiceInstanceID,
              let processID = serviceInstance["pid"] as? Int,
              processID == Int(expectedProcessID),
              !expectedServiceInstanceID.isEmpty,
              expectedProcessID > 0
        else {
            return nil
        }
        guard AutoUpdateContinuousBatchingPreservationGate.isSatisfied(
            by: status,
            previous: previousContinuousBatching
        ) else {
            return nil
        }
        return "\(processID):\(expectedServiceInstanceID)"
    }

    private func pendingCompatibilitySetMatchesInstalled(_ marker: AutoUpdatePendingMarker) -> Bool {
        switch (marker.targetCompatibilitySetID, marker.targetCompatibilitySetSHA256) {
        case (nil, nil):
            return true
        case let (.some(expectedID), .some(expectedDigest)):
            guard let installed = installedCompatibilityManifest(
                URL(fileURLWithPath: marker.targetPath),
                Self.binaryVersion
            ) else { return false }
            return installed.compatibilitySetID == expectedID
                && installed.envelopeSHA256 == expectedDigest
        default:
            return false
        }
    }

    private func previousCompatibilitySetMatchesInstalled(_ marker: AutoUpdatePendingMarker) -> Bool {
        guard let expectedVersion = marker.previousVersion,
              let expectedID = marker.previousCompatibilitySetID,
              let expectedDigest = marker.previousCompatibilitySetSHA256,
              let installed = installedCompatibilityManifest(
                  URL(fileURLWithPath: marker.targetPath),
                  expectedVersion
              )
        else { return false }
        return installed.compatibilitySetID == expectedID
            && installed.envelopeSHA256 == expectedDigest
            && compatibilitySetID == expectedID
    }

    func finalizeCredentialAfterAutoupdateBoundaryForTest(assignedProviderID: String) async {
        acceptedAssignedProviderID = assignedProviderID
        let boundary = await commitPendingAutoupdateAfterServingProof()
        if boundary != .pendingRollback {
            await finalizeLegacyCredentialSourceAfterAdmission()
        }
    }

    /// The compatibility YAML remains intact until a restarted provider that
    /// resolved this exact value from CLI Keychain completes authenticated
    /// coordinator admission and publishes its first state update. Cleanup is
    /// compare-and-remove under the config lock, so a newer or conflicting
    /// credential is never deleted.
    private func finalizeLegacyCredentialSourceAfterAdmission() async {
        let status = await credentialStatusRuntime.snapshot()
        guard status.source == providerCredentialSource,
              status.migrationPending,
              let expected = providerToken,
              !expected.isEmpty else {
            return
        }
        let store = providerCredentialStore
        let providerID = providerID
        let path = configPath
        let result: Result<Bool, Error> = await Task.detached(priority: .utility) {
            do {
                guard try store.load(providerID: providerID) == expected else {
                    return .success(false)
                }
                return .success(try ProviderTokenPersist.remove(
                    expectedToken: expected,
                    configPath: path
                ))
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(true):
            await credentialStatusRuntime.update(
                ProviderCredentialStatus(source: providerCredentialSource, state: .ready, restartSafe: true)
            )
            Self.emitTokenPersistEvent(
                event: "provider_token_legacy_source_removed_after_admission",
                path: path,
                error: nil
            )
        case .success(false):
            Self.emitTokenPersistEvent(
                event: "provider_token_legacy_source_preserved_mismatch",
                path: path,
                error: nil
            )
        case .failure(let error):
            Self.emitTokenPersistEvent(
                event: "provider_token_legacy_source_cleanup_failed",
                path: path,
                error: error
            )
        }
    }

    private static func emitClaimURLHandoffEvent(error: Error) {
        let payload = [
            "event": "claim_url_handoff_failed",
            "error": String(describing: error),
        ]
        do {
            var data = try JSONSerialization.data(withJSONObject: payload, options: [])
            data.append(0x0A)
            FileHandle.standardError.write(data)
        } catch {
            FileHandle.standardError.write(Data("{\"event\":\"claim_url_handoff_failed\"}\n".utf8))
        }
    }

    /// Rollback is committed only after the coordinator's public readiness
    /// verdict confirms admitted buyer-serving capability for the provider's
    /// current or previous signed catalog. A connected/accepted WebSocket alone
    /// is insufficient, while a busy provider remains serving-capable.
    private func waitForCoordinatorServingCapability() async -> Bool {
        await waitForCoordinatorServingCapabilityOutcome() == .confirmed
    }

    private enum ServingCapabilityOutcome: Equatable {
        case confirmed
        case unconfirmed
        /// Exact revocation during accept. The socket stays up. The ack's
        /// recommendation is stale, so accept does not start an update.
        case updateOnly
        /// The coordinator holds buyer serving for a closed reason
        /// (`buyer_serving_hold`: a pending BYOM admission, or missing
        /// network catalog material). Authoritative and cleared only by the
        /// coordinator side, so it is not retried on the readiness budget.
        case held(CoordinatorReadinessClient.BuyerServingHold)
    }

    static let admissionPendingLifecycleReasonCode = "byom_admission_pending_buyer_serving"

    static let revokedUpdateOnlyLifecycleReasonCode = "compatibility_set_revoked_update_only"
    static let admissionConfirmedLifecycleReasonCode = "coordinator_buyer_serving_confirmed_after_admission"
    static let catalogMaterialMissingLifecycleReasonCode = "catalog_material_missing_buyer_serving"
    static let catalogMaterialConfirmedLifecycleReasonCode = "coordinator_buyer_serving_confirmed_after_catalog_material"

    /// What promotion after a hold records, named for the hold that ended.
    static func buyerServingHoldEnded(
        _ hold: CoordinatorReadinessClient.BuyerServingHold
    ) -> (lifecycleReasonCode: String, autoupdateSuccessReason: String, consoleMessage: String) {
        switch hold {
        case .modelAdmissionPending:
            return (
                admissionConfirmedLifecycleReasonCode,
                "coordinator_admitted_serving_capability_confirmed_after_admission",
                "Coordinator confirmed buyer serving after model admission"
            )
        case .catalogMaterialMissing:
            return (
                catalogMaterialConfirmedLifecycleReasonCode,
                "coordinator_admitted_serving_capability_confirmed_after_catalog_material",
                "Coordinator confirmed buyer serving after the network catalog added this model"
            )
        }
    }

    private func acceptedReadinessEnvelope() -> (assignedProviderID: String, expected: CoordinatorReadinessClient.ExpectedCatalogEnvelope)? {
        guard let assignedProviderID = acceptedAssignedProviderID,
              !assignedProviderID.isEmpty,
              let releaseID = catalogReleaseID,
              let policyVersion = catalogPolicyVersion,
              let candidateSHA256 = catalogCandidateSHA256,
              let signerKeyID = catalogSignerKeyID,
              let rowIdentity = catalogRowIdentity
        else {
            return nil
        }
        return (
            assignedProviderID,
            CoordinatorReadinessClient.ExpectedCatalogEnvelope(
                releaseID: releaseID,
                policyVersion: policyVersion,
                candidateSHA256: candidateSHA256,
                signerKeyID: signerKeyID,
                rowIdentity: rowIdentity
            )
        )
    }

    private func waitForCoordinatorServingCapabilityOutcome() async -> ServingCapabilityOutcome {
        guard let (assignedProviderID, expected) = acceptedReadinessEnvelope() else {
            if labLoopbackCatalogReadinessWaived {
                print("WARN lab_loopback_readiness_waived isolated lab join has no catalog envelope; treating loopback coordinator buyer-serving readiness as confirmed")
                return .confirmed
            }
            return .unconfirmed
        }
        for attempt in 0 ..< coordinatorReadinessAttempts {
            switch await coordinatorReadiness(providerID, assignedProviderID, expected) {
            case .confirmed:
                return .confirmed
            case .updateOnly:
                return .updateOnly
            case .notServing(hold: .some(let hold)):
                return .held(hold)
            case .notServing(hold: nil), .indeterminate:
                break
            }
            guard attempt + 1 < coordinatorReadinessAttempts,
                  coordinatorReadinessRetryNanoseconds > 0,
                  !Task.isCancelled
            else {
                break
            }
            try? await Task.sleep(nanoseconds: coordinatorReadinessRetryNanoseconds)
        }
        return .unconfirmed
    }

    /// While the coordinator holds buyer serving on a pending BYOM admission,
    /// re-read readiness on a fixed cadence. Confirmation promotes the held
    /// session to `serving_buyers` exactly as the accept path would have; a
    /// `false` that no longer carries the hold (the candidate went terminal,
    /// or another readiness gate now applies) closes the socket so the
    /// ordinary reconnect path re-derives the session at the next hello.
    private func startAdmissionPendingReadinessWatch() {
        admissionPendingReadinessWatchTask?.cancel()
        let pollNanoseconds = admissionPendingReadinessPollNanoseconds
        admissionPendingReadinessWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.pollAdmissionPendingReadiness() { return }
            }
        }
    }

    /// Record the hold and keep the accepted session. Lifecycle bookkeeping
    /// must not drop the live session (reconnect can still be in
    /// `validating_catalog`).
    private func enterAdmissionPendingHold(_ hold: CoordinatorReadinessClient.BuyerServingHold) {
        activeBuyerServingHold = hold
        let reasonCode: String
        switch hold {
        case .modelAdmissionPending:
            reasonCode = Self.admissionPendingLifecycleReasonCode
            print("Coordinator session accepted; buyer serving held while model admission is pending")
        case .catalogMaterialMissing:
            reasonCode = Self.catalogMaterialMissingLifecycleReasonCode
            print("Coordinator session accepted; buyer serving held: the network catalog has no verified material for this model yet")
        }
        do {
            _ = try recordLifecycleTransition(
                to: .locallyReadyConnecting,
                reasonCode: reasonCode,
                compatibilitySetID: installedCompatibilitySetID()
            )
        } catch {}
    }

    /// One readiness poll for an accepted session. Returns true when the watch
    /// is finished (torn down). Confirmation after a hold promotes; a later
    /// offer can re-enter the hold, so confirmation does not stop the watch.
    private func pollAdmissionPendingReadiness() async -> Bool {
        guard coordinatorSessionAccepted,
              let (assignedProviderID, expected) = acceptedReadinessEnvelope()
        else {
            return true
        }
        switch await coordinatorReadiness(providerID, assignedProviderID, expected) {
        case .confirmed:
            await providerStatus.clearFirstTokenStallAwaitingReadiness()
            readinessReconnectDeferredSince = nil
            if let endedHold = activeBuyerServingHold {
                activeBuyerServingHold = nil
                let ended = Self.buyerServingHoldEnded(endedHold)
                _ = try? recordLifecycleTransition(
                    to: .servingBuyers,
                    reasonCode: ended.lifecycleReasonCode,
                    compatibilitySetID: installedCompatibilitySetID()
                )
                await finalizeAdmissionBoundaryAfterServingProof(successReason: ended.autoupdateSuccessReason)
                print(ended.consoleMessage)
            }
            return false
        case .notServing(hold: .some(let hold)):
            if activeBuyerServingHold != hold {
                enterAdmissionPendingHold(hold)
            }
            return false
        case .indeterminate:
            return false
        case .updateOnly:
            if coordinatorRevocationNotice == nil && !updateOnlyHealthzRead {
                if await noteUpdateOnlyReadinessFromHealthz() {
                    updateOnlyHealthzRead = true
                }
            }
            return false
        case .notServing(hold: nil):
            if coordinatorRevocationNotice != nil {
                return false
            }
            // Issue #2364: the first-token stall hold publishes `degraded`, so
            // the coordinator's false is this provider's own hold, not a lost
            // binding, and stays false after the recovery until the requests
            // forwarded before it end. Reconnecting would fail those requests
            // mid-flight, count circuit-breaker faults and repeat every poll
            // of a long stall; the coordinator confirms once they end.
            if await providerStatus.firstTokenStallExplainsUnconfirmedReadiness() {
                return false
            }
            // Issue #2497: a provider busy with a long prefill answers the
            // coordinator's probes late and reads unconfirmed; closing the
            // socket then fails every forwarded request mid-stream
            // (ws_dead_mid_request). The coordinator routes nothing new to an
            // unconfirmed provider, so the requests drain and the next poll
            // with none in flight reconnects.
            let inFlight = await providerStatus.requestsInFlightCount()
            let now = Date()
            if inFlight > 0 {
                if let since = readinessReconnectDeferredSince {
                    if now.timeIntervalSince(since) < Self.readinessReconnectInFlightDeferralLimitSeconds {
                        return false
                    }
                    print("Coordinator buyer-serving readiness still not confirmed after \(Int(Self.readinessReconnectInFlightDeferralLimitSeconds)) s with \(inFlight) request(s) in flight; reconnecting")
                } else {
                    readinessReconnectDeferredSince = now
                    print("Coordinator buyer-serving readiness was not confirmed; reconnect deferred until \(inFlight) in-flight request(s) end")
                    return false
                }
            }
            readinessReconnectDeferredSince = nil
            activeBuyerServingHold = nil
            _ = try? recordLifecycleTransition(
                to: .locallyReadyConnecting,
                reasonCode: "buyer_serving_readiness_unconfirmed",
                compatibilitySetID: installedCompatibilitySetID()
            )
            print("Coordinator buyer-serving readiness was not confirmed after the model admission hold ended; reconnecting")
            closeWebSocketAfterKeepaliveFailure()
            return true
        }
    }

    @discardableResult
    private func recordLifecycleTransition(
        to state: ProviderLifecycleState,
        reasonCode: String,
        compatibilitySetID: String?,
        writer: ProviderLifecycleWriter = .serve,
        operationID: String? = nil,
        operatorPaused: Bool? = nil
    ) throws -> ProviderLifecycleStateRecord? {
        guard let lifecycleOperationID else { return nil }
        return try lifecycleStateStore.transition(
            to: state,
            reasonCode: reasonCode,
            writer: writer,
            providerID: providerID,
            modelID: loadedModelID,
            compatibilitySetID: compatibilitySetID,
            operationID: operationID ?? lifecycleOperationID,
            operatorPaused: operatorPaused
        )
    }

    private func installedCompatibilitySetID() -> String? {
        compatibilitySetID
    }

    private func runStartupAutoupdateRecovery() async {
        guard let binaryURL = CompatibilitySetManifest.resolvedExecutableURL(
            Bundle.main.executableURL
        ) else { return }
        await runStartupAutoupdateRecovery(binaryURL: binaryURL, markerStore: autoupdateMarkerStore)
    }

    func runStartupAutoupdateRecoveryForTest(binaryURL: URL, markerStore: AutoUpdateMarkerStore) async {
        await runStartupAutoupdateRecovery(binaryURL: binaryURL, markerStore: markerStore)
    }

    private func runStartupAutoupdateRecovery(binaryURL: URL, markerStore: AutoUpdateMarkerStore) async {
        let transactionLock: AutoUpdateLock
        do {
            transactionLock = try markerStore.acquireRecoveryLock()
        } catch {
            return
        }
        defer { withExtendedLifetime(transactionLock) {} }
        let binaryDir = binaryURL.deletingLastPathComponent()
        let pending: AutoUpdatePendingMarker?
        do {
            pending = try markerStore.readPending()
        } catch {
            markerStore.recoverInvalidPendingMarker()
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: UUID().uuidString.lowercased(),
                currentVersion: Self.binaryVersion,
                targetVersion: "<invalid>",
                phase: .rollback,
                outcome: .failure,
                reason: "marker_invalid",
                attempt: 1,
                failureClass: .orphanedPendingMarker
            ))
            return
        }
        for sentinel in markerStore.successSentinels(in: binaryDir) {
            let payload: (
                updateID: String,
                binaryVersion: String,
                targetCompatibilitySetID: String?,
                targetCompatibilitySetSHA256: String?
            )
            do {
                payload = try markerStore.readSuccessSentinel(sentinel)
            } catch {
                try? FileManager.default.removeItem(at: sentinel)
                continue
            }
            guard payload.binaryVersion == Self.binaryVersion else {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "binary_version_mismatch",
                    sentinel: sentinel
                )
                continue
            }
            guard let pending else {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "no_matching_pending",
                    sentinel: sentinel
                )
                continue
            }
            guard pending.updateID == payload.updateID else {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "update_id_mismatch",
                    sentinel: sentinel
                )
                continue
            }
            if let expectedID = payload.targetCompatibilitySetID,
               expectedID != pending.targetCompatibilitySetID {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "success_set_id_mismatch",
                    sentinel: sentinel
                )
                continue
            }
            if let expectedSHA = payload.targetCompatibilitySetSHA256,
               expectedSHA != pending.targetCompatibilitySetSHA256 {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "success_set_digest_mismatch",
                    sentinel: sentinel
                )
                continue
            }
            guard pendingCompatibilitySetMatchesInstalled(pending) else {
                await recordOrphanedSuccessSentinel(
                    updateID: payload.updateID,
                    targetVersion: payload.binaryVersion,
                    reason: "installed_set_mismatch",
                    sentinel: sentinel
                )
                continue
            }
            if localSignedSetRecoveryAllowed(pending),
               !(await waitForStableLocalAutoupdateHealth(pending)) {
                await recordLocalSignedSetHealthFailure(pending, phase: .postStart)
                return
            }
            do {
                if !localSignedSetRecoveryAllowed(pending) {
                    try await sendStateUpdate(state: nil, reason: "autoupdate_post_start_success")
                }
                try markerStore.completeSuccessfulUpdate(pending)
                try markerStore.finalizeSuccessfulUpdate(pending)
                await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                    updateID: payload.updateID,
                    currentVersion: Self.binaryVersion,
                    targetVersion: pending.targetVersion,
                    phase: .postStart,
                    outcome: .success,
                    reason: localSignedSetRecoveryAllowed(pending)
                        ? "local_signed_set_health_succeeded"
                        : "post_start_rejoin_succeeded",
                    attempt: 1
                ))
                return
            } catch {
                await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                    updateID: payload.updateID,
                    currentVersion: Self.binaryVersion,
                    targetVersion: pending.targetVersion,
                    phase: .postStart,
                    outcome: .failure,
                    reason: "post_start_success_publish_or_cleanup_failed",
                    attempt: 1,
                    failureClass: .other
                ))
            }
        }
        if let marker = pending {
            if marker.targetVersion == Self.binaryVersion,
               marker.commitOwner != "self_update",
               localSignedSetRecoveryAllowed(marker),
               pendingCompatibilitySetMatchesInstalled(marker) {
                guard await waitForStableLocalAutoupdateHealth(marker) else {
                    await recordLocalSignedSetHealthFailure(marker, phase: .postStart)
                    return
                }
                do {
                    try markerStore.completeSuccessfulUpdate(marker)
                    try markerStore.finalizeSuccessfulUpdate(marker)
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: marker.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: marker.targetVersion,
                        phase: .postStart,
                        outcome: .success,
                        reason: "local_signed_set_health_succeeded",
                        attempt: 1
                    ))
                } catch {
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: marker.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: marker.targetVersion,
                        phase: .postStart,
                        outcome: .failure,
                        reason: "local_success_cleanup_failed",
                        attempt: 1,
                        failureClass: .other
                    ))
                }
                return
            }
            guard Self.autoupdateMarkerDeadlineExpired(marker.markerDeadline) else {
                return
            }
            do {
                try autoupdateReloadHelperFence()
            } catch {
                await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                    updateID: marker.updateID,
                    currentVersion: Self.binaryVersion,
                    targetVersion: marker.targetVersion,
                    phase: .rollback,
                    outcome: .failure,
                    reason: "reload_helper_fence_failed",
                    attempt: 1,
                    failureClass: .other
                ))
                return
            }
            let outcome = markerStore.recoverOrphanedMarker(marker) {
                try SelfUpdate.reloadRestoredEngineLaunchdIfNeeded(homeDirectory: markerStore.homeDirectory)
            }
            switch outcome {
                case .restored(let recovered):
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: recovered.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: recovered.targetVersion,
                        phase: .rollback,
                        outcome: .failure,
                        reason: "orphaned_pending_marker_recovered",
                        attempt: 1,
                        failureClass: .orphanedPendingMarker
                    ))
                case .restoredAwaitingReadiness(let recovered):
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: recovered.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: recovered.targetVersion,
                        phase: .rollback,
                        outcome: .inProgress,
                        reason: "previous_set_restored_awaiting_buyer_serving",
                        attempt: 1,
                        failureClass: .orphanedPendingMarker
                    ))
                case let .engineReloadFailed(recovered, _):
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: recovered.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: recovered.targetVersion,
                        phase: .rollback,
                        outcome: .failure,
                        reason: "engine_launchd_reload_failed",
                        attempt: 1,
                        failureClass: .orphanedPendingMarker
                    ))
                    return
                case .markerInvalid:
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: UUID().uuidString.lowercased(),
                        currentVersion: Self.binaryVersion,
                        targetVersion: "<invalid>",
                        phase: .rollback,
                        outcome: .failure,
                        reason: "marker_invalid",
                        attempt: 1,
                        failureClass: .orphanedPendingMarker
                    ))
                case let .backupCorrupt(recovered, reason):
                    autoupdateDisabledForSessionReason = "rollback_backup_corrupt"
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: recovered.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: recovered.targetVersion,
                        phase: .rollback,
                        outcome: .failure,
                        reason: reason,
                        attempt: 1,
                        failureClass: .rollbackBackupCorrupt
                    ))
                case let .rollbackTargetDisallowed(recovered):
                    autoupdateDisabledForSessionReason = "rollback_target_disallowed"
                    await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                        updateID: recovered.updateID,
                        currentVersion: Self.binaryVersion,
                        targetVersion: recovered.targetVersion,
                        phase: .rollback,
                        outcome: .failure,
                        reason: "rollback_target_disallowed",
                        attempt: 1,
                        failureClass: .rollbackTargetDisallowed
                    ))
            }
        } else {
            for backup in markerStore.rollbackBackups(in: binaryDir) {
                try? FileManager.default.removeItem(at: backup)
            }
        }
    }

    private static func fenceAutoupdateReloadHelpers() throws {
        try SelfUpdate.fenceProviderReloadLaunchdJobs(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            servicePresent: SelfUpdate.launchctlServicePresent,
            loadedServiceLabels: SelfUpdate.launchctlServiceLabels,
            runLaunchctl: { arguments, allowFailure in
                _ = try SelfUpdate.runLaunchctlCommand(
                    arguments: arguments,
                    allowFailure: allowFailure
                )
            }
        )
    }

    private func recordOrphanedSuccessSentinel(updateID: String, targetVersion: String, reason: String, sentinel: URL) async {
        try? FileManager.default.removeItem(at: sentinel)
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: updateID,
            currentVersion: Self.binaryVersion,
            targetVersion: targetVersion,
            phase: .postStart,
            outcome: .failure,
            reason: reason,
            attempt: 1,
            failureClass: .orphanedSuccessSentinel
        ))
    }

    // Provider WS keepalive fix. The coordinator advertises heartbeat_interval_s
    // (typically 30) and we previously slept the FULL interval before the first
    // keepalive, then on each tick sent a WebSocket control PING followed by a
    // heartbeat. That kept a constrained provider out of the `ready` pool via a
    // connect -> i/o-timeout -> disconnect -> reconnect loop, for two reasons
    // confirmed against the coordinator code:
    //
    //   1. A provider->coordinator WS control PING is actively harmful here. The
    //      coordinator's gobwas reader auto-writes a PONG to the raw conn
    //      (server.go readClientData / ControlFrameHandler), but the coordinator
    //      only ever sets the connection write deadline inside its runWriter
    //      text-frame path (relay.go:106, write_timeout_s=10) and never clears
    //      it. Once the connection has been idle past that absolute 10s deadline,
    //      the PONG write fails immediately with "write tcp ... i/o timeout" and
    //      the coordinator drops the session. So the PING we sent to keep the
    //      link alive was the very thing triggering the disconnect — which is
    //      why the drop cadence tracked our ping period.
    //   2. The coordinator does not count provider control frames as liveness:
    //      readProviderLoop ignores any non-text frame (server.go:1127) and only
    //      text frames refresh activity. A PING would not have kept us alive even
    //      without bug (1).
    //
    // The fix: send a heartbeat TEXT frame on a short sub-interval tick and send
    // no control pings. A text frame routes through the coordinator's runWriter,
    // which sets a FRESH write deadline before writing, and reaches handleMessage
    // which refreshes liveness. The tick is capped well under the coordinator's
    // 10s write deadline (and any proxy idle timeout) so the connection never
    // sits idle long enough for the stale-deadline write to fire. The since-last
    // metrics window is still rolled only on the full coordinator interval
    // (resetWindow), so heartbeat metrics are unchanged from before.
    private static let keepaliveTickCeilingSeconds = 5
    // Issue #189: hard ceiling on one heartbeat send. URLSession.send() can
    // queue frames without surfacing TCP half-open until the OS reaps the
    // socket minutes/hours later. 5s comfortably exceeds normal RTT to the
    // coordinator (sub-100ms) and is well under the 90s
    // provider_inactive_threshold, so a wedged send fails fast and the
    // existing closeWebSocketAfterKeepaliveFailure → reconnect path fires
    // before the coordinator decides we're gone.
    private static let heartbeatSendTimeoutSeconds: Double = 5
    // The 15s liveness tolerance requests transport recovery, never process
    // exit. It is independent of the coordinator-configured heartbeat interval.
    private static let heartbeatWatchdogToleranceMultiplier: Int = 3
    // A one-second coordinator heartbeat previously produced a three-second
    // watchdog tolerance even though a single bounded send is allowed five
    // seconds. Brief post-boot or inference contention could therefore kill a
    // healthy provider before the send timeout had a chance to reconnect it.
    // Keep the historical 15-second upper bound as the minimum as well: it is
    // still far below coordinator inactivity while exceeding the send bound.
    private static let heartbeatWatchdogMinimumToleranceSeconds: Int = 15
    // Only local recovery is bounded: remote unavailability and reconnect
    // backoff may last indefinitely without unloading the resident model.
    private static let heartbeatRecoveryTimeoutNanoseconds: UInt64 = 60_000_000_000
    private func startHeartbeat(intervalSeconds: Int) {
        guard !signalShutdownStarted, !stopped else { return }
        heartbeatTask?.cancel()
        let tickSeconds = max(1, min(intervalSeconds, Self.keepaliveTickCeilingSeconds))
        Self.keepaliveDebug("heartbeat_start interval_s=\(intervalSeconds) tick_s=\(tickSeconds)")
        // Seed last-success to "now" so the watchdog doesn't fire before
        // the very first tick completes.
        lastHeartbeatSuccessNanoseconds = DispatchTime.now().uptimeNanoseconds
        startHeartbeatWatchdog(intervalSeconds: intervalSeconds)
        let generation = heartbeatWatchdogGeneration
        heartbeatTask = Task { [weak self] in
            var secondsSinceWindowReset = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tickSeconds) * 1_000_000_000)
                if Task.isCancelled {
                    return
                }
                secondsSinceWindowReset += tickSeconds
                // Roll the metrics window only on the full coordinator interval;
                // intermediate ticks are keepalive heartbeats that report the
                // same accumulating window without resetting it.
                let rollWindow = secondsSinceWindowReset >= intervalSeconds
                if rollWindow {
                    secondsSinceWindowReset = 0
                }
                do {
                    // Issue #189: bound the send so a wedged URLSession does
                    // not silently absorb every tick for hours.
                    try await self?.sendHeartbeatBounded(resetWindow: rollWindow)
                    guard !Task.isCancelled,
                          await self?.recordHeartbeatSuccess(generation: generation) == true else { return }
                    // SPEC-020-R005 (HIGH-1): re-observe a stuck coordinator
                    // recommendation on the periodic tick so the accepted-session
                    // recovery counter can accumulate to the threshold. Self-
                    // throttled and single-in-flight; runs off the heartbeat loop
                    // so signed-recovery downloads never stall keepalives.
                    await self?.scheduleAcceptedSessionRecoveryReobservationIfDue()
                } catch {
                    Self.keepaliveDebug("keepalive_send_error error=\(error)")
                    await self?.requestHeartbeatRecovery(generation: generation)
                    return
                }
            }
        }
    }

    // Issue #189: separate liveness observer. The heartbeat task itself
    // can be App Nap-starved (the originally reported failure mode); a
    // task that just sleeps and inspects a timestamp is cheaper to
    // schedule and acts as an independent timer of last resort.
    //
    // Tolerance derives from tickSeconds (the actual tick cadence,
    // capped at keepaliveTickCeilingSeconds = 5s), NOT from the
    // coordinator-supplied intervalSeconds. This keeps the watchdog
    // reconnect threshold bounded at 15s regardless of operator/coordinator
    // misconfiguration and avoids integer-overflow math at the
    // extremes (Int.max heartbeat_interval_s no longer traps).
    private func startHeartbeatWatchdog(intervalSeconds: Int) {
        guard !signalShutdownStarted, !stopped else { return }
        stopHeartbeatWatchdog()
        let generation = heartbeatWatchdogGeneration
        let tickSeconds = max(1, min(intervalSeconds, Self.keepaliveTickCeilingSeconds))
        let tolerance = Self.heartbeatWatchdogToleranceNanoseconds(intervalSeconds: intervalSeconds)
        // Check at a sub-tick cadence so an overrun is detected within
        // one extra tick rather than after the next full tick boundary.
        let checkNanoseconds = UInt64(tickSeconds) * 500_000_000
        heartbeatWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: checkNanoseconds)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.evaluateHeartbeatWatchdog(tolerance: tolerance, generation: generation) { return }
            }
        }
    }

    /// Check and act in one actor turn so shutdown and session replacement
    /// cannot race a recovery action into the wrong socket or exit path.
    @discardableResult
    private func evaluateHeartbeatWatchdog(tolerance: UInt64, generation: UInt64? = nil) -> Bool {
        guard !Task.isCancelled, !signalShutdownStarted, !stopped else { return true }
        if let generation, generation != heartbeatWatchdogGeneration { return true }
        if let recoveryStarted = heartbeatRecoveryStartedNanoseconds {
            let now = DispatchTime.now().uptimeNanoseconds
            let recoveryElapsed = now > recoveryStarted ? now - recoveryStarted : 0
            guard recoveryElapsed >= Self.heartbeatRecoveryTimeoutNanoseconds else { return false }
            watchdogExitHook("local coordinator recovery wedged: socket cancellation/cleanup made no progress for \(recoveryElapsed / 1_000_000_000)s")
            return true
        }
        guard nanosecondsSinceLastHeartbeatSuccess() >= tolerance else { return false }
        requestHeartbeatRecovery(generation: heartbeatWatchdogGeneration)
        return false
    }

    private func requestHeartbeatRecovery(generation: UInt64) {
        guard !signalShutdownStarted, !stopped,
              generation == heartbeatWatchdogGeneration,
              heartbeatRecoveryStartedNanoseconds == nil else { return }
        heartbeatRecoveryStartedNanoseconds = DispatchTime.now().uptimeNanoseconds
        Self.keepaliveDebug("heartbeat_recovery_requested local_timeout_s=60")
        closeWebSocketAfterKeepaliveFailure()
    }

    private func stopHeartbeatWatchdog() {
        heartbeatWatchdogGeneration &+= 1
        heartbeatRecoveryStartedNanoseconds = nil
        heartbeatWatchdogTask?.cancel()
        heartbeatWatchdogTask = nil
    }

    private func recordHeartbeatSuccess() {
        lastHeartbeatSuccessNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    @discardableResult
    private func recordHeartbeatSuccess(generation: UInt64) -> Bool {
        guard generation == heartbeatWatchdogGeneration else { return false }
        recordHeartbeatSuccess()
        return true
    }

    private static func heartbeatWatchdogToleranceNanoseconds(intervalSeconds: Int) -> UInt64 {
        let tickSeconds = max(1, min(intervalSeconds, keepaliveTickCeilingSeconds))
        let toleranceSeconds = max(
            tickSeconds * heartbeatWatchdogToleranceMultiplier,
            heartbeatWatchdogMinimumToleranceSeconds
        )
        return UInt64(toleranceSeconds) * 1_000_000_000
    }

    private func nanosecondsSinceLastHeartbeatSuccess() -> UInt64 {
        // A heartbeat success or any received frame (including preflight the
        // receive task answers itself) is coordinator liveness.
        let heartbeat = lastHeartbeatSuccessNanoseconds
        guard heartbeat != 0 else { return 0 }
        let last = max(heartbeat, inboundLiveness.lastNanoseconds)
        let now = DispatchTime.now().uptimeNanoseconds
        return now > last ? now - last : 0
    }

    // Issue #189: structured concurrency wrapper. The send task races a
    // sleep task; whichever finishes first wins and the other is
    // cancelled.
    //
    // Subtlety (R1 code/architect/security HIGH↔MEDIUM convergent):
    // URLSessionWebSocketTask.send() is NOT cancellation-cooperative
    // once the underlying TCP socket is half-open; Task.cancel alone
    // will not unblock it, and TaskGroup deinit awaits all children.
    // Before the timeout child throws, it explicitly calls
    // cancel(with:reason:) on the captured WebSocket task — that
    // forces URLSession to surface a transport error on the in-flight
    // send, which lets the send child unwind so the group can return.
    // In production the captured socket is non-nil; in unit tests
    // the WS is mocked via sendOverride and the cancellation arrives
    // through the existing cooperative Task.cancel path.
    //
    // Issue #2246: only the send is under the timer. Building the payload
    // awaits runtime, conversation-cache and scheduler state that a
    // long-context CB commit can hold for seconds; timing that out cancelled
    // a healthy socket and cut every in-flight stream. A build that never
    // finishes is left to the heartbeat watchdog, which requests transport
    // recovery once no heartbeat has succeeded within its tolerance.
    private func sendHeartbeatBounded(resetWindow: Bool) async throws {
        let built = try await buildHeartbeatPayload(resetWindow: resetWindow)
        let socketRef = webSocket
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                try await self?.sendBuiltHeartbeat(built)
            }
            group.addTask {
                let nanoseconds = UInt64(Self.heartbeatSendTimeoutSeconds * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                // Force the wedged URLSession.send() to error out so
                // the racing send child can unwind. Calling cancel on
                // a closed/nil task is safe and idempotent.
                socketRef?.cancel(with: .goingAway, reason: nil)
                throw CoordinatorHeartbeatSendTimeout(timeoutSeconds: Self.heartbeatSendTimeoutSeconds)
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        if resetWindow {
            renewCompatibilityAdmission()
        }
    }

    private func renewCompatibilityAdmission() {
        guard coordinatorSessionAccepted,
              let accepted = compatibilitySetID,
              let recommended = recommendedCompatibilitySetID else {
            return
        }
        do {
            try autoupdateMarkerStore.persistCompatibilityAdmission(
                acceptedCompatibilitySetID: accepted,
                recommendedCompatibilitySetID: recommended
            )
        } catch {
            autoupdateDisabledForSessionReason = "compatibility_admission_persist_failed"
        }
    }

    private func closeWebSocketAfterKeepaliveFailure() {
        guard !signalShutdownStarted else { return }
        webSocket?.cancel(with: .goingAway, reason: nil)
    }

    private func handlePreflight(_ message: [String: Any]) async throws {
        try await send(Self.preflightAck(
            requestID: message["request_id"] as? String ?? "",
            estimatedTokens: message["estimated_tokens"] as? Int ?? 0,
            view: providerStatus.preflightCell.value,
            servedModelID: Self.preflightServedModelID(message["served_model_id"]),
            warmModels: warmModels?.views.value,
            primaryNames: preflightPrimaryNames
        ))
    }

    /// The names the primary answers to outside the warm set: the boot model
    /// and its catalog wire id.
    private var preflightPrimaryNames: [String?] { [loadedModelID, catalogModelIDForCoordinator] }

    /// R016 `served_model_id` on `preflight`: absent or null is the primary;
    /// any other non-string names no member.
    static func preflightServedModelID(_ wire: Any?) -> String?? {
        switch wire {
        case nil, is NSNull: return .some(nil)
        case let value as String: return .some(value)
        default: return .none
        }
    }

    /// Issue #2246: the preflight ack is answered from the status actor's
    /// lock-protected preflight view, never by awaiting the actor or runtime.
    /// SPEC-001-R016: with a warm set, a `served_model_id` naming a `warm`
    /// secondary member is answered for that member (its context capacity,
    /// the process health); one naming no `warm` member is refused
    /// `model_not_loaded`. Absent, it is today's answer for the primary.
    /// `servedModelID` is `.none` for a malformed (non-string) id.
    static func preflightAck(
        requestID: String,
        estimatedTokens: Int,
        view: ProviderPreflightView,
        servedModelID: String?? = .some(nil),
        warmModels: [WarmModelMemberView]? = nil,
        primaryNames: [String?] = []
    ) -> [String: Any] {
        guard let warmModels else { return preflightAck(requestID: requestID, estimatedTokens: estimatedTokens, view: view) }
        guard let servedModelID else { return preflightModelNotLoaded(requestID: requestID) }
        let trimmed = servedModelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return preflightAck(requestID: requestID, estimatedTokens: estimatedTokens, view: view) }
        let key = SupportedModels.foldedModelID(trimmed)
        guard let member = warmModels.first(where: { $0.key == key }) else {
            let namesPrimary = primaryNames.contains {
                $0.map { SupportedModels.foldedModelID($0.trimmingCharacters(in: .whitespacesAndNewlines)) } == key
            }
            return namesPrimary
                ? preflightAck(requestID: requestID, estimatedTokens: estimatedTokens, view: view)
                : preflightModelNotLoaded(requestID: requestID)
        }
        guard member.state == .warm else { return preflightModelNotLoaded(requestID: requestID) }
        if member.primary { return preflightAck(requestID: requestID, estimatedTokens: estimatedTokens, view: view) }
        // A secondary whose runtime has published nothing is not yet servable.
        guard let info = member.info else { return preflightModelNotLoaded(requestID: requestID) }
        return preflightAck(
            requestID: requestID,
            estimatedTokens: estimatedTokens,
            view: ProviderPreflightView(status: view.status, modelLoaded: true, maxContextTokens: info.maxContextTokens)
        )
    }

    private static func preflightModelNotLoaded(requestID: String) -> [String: Any] {
        [
            "type": "preflight_ack",
            "request_id": requestID,
            "accepted": false,
            "reason": "model_not_loaded",
        ]
    }

    static func preflightAck(requestID: String, estimatedTokens: Int, view: ProviderPreflightView) -> [String: Any] {
        if estimatedTokens > view.maxContextTokens {
            return [
                "type": "preflight_ack",
                "request_id": requestID,
                "accepted": false,
                "reason": "context_exceeds_capacity",
                "max_context_tokens": view.maxContextTokens,
            ]
        } else if view.status == .draining {
            return [
                "type": "preflight_ack",
                "request_id": requestID,
                "accepted": false,
                "reason": "draining",
            ]
        } else if !view.modelLoaded {
            return [
                "type": "preflight_ack",
                "request_id": requestID,
                "accepted": false,
                "reason": "model_not_loaded",
            ]
        } else if view.status == .unavailable {
            return [
                "type": "preflight_ack",
                "request_id": requestID,
                "accepted": false,
                "reason": "unhealthy",
            ]
        }
        return [
            "type": "preflight_ack",
            "request_id": requestID,
            "accepted": true,
            "estimated_wait_ms": 0,
        ]
    }

    /// A `preflight` frame's request fields, read in the receive task so the
    /// ack does not queue behind slower inbound frames. Only short text frames
    /// are parsed; preflight is a few dozen bytes and inference frames can be
    /// megabytes.
    static func inboundPreflight(_ message: URLSessionWebSocketTask.Message) -> (requestID: String, estimatedTokens: Int, servedModelID: String??)? {
        guard case .string(let text) = message,
              text.utf8.count <= 4096,
              text.contains("\"preflight\""),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              object["type"] as? String == "preflight" else {
            return nil
        }
        return (object["request_id"] as? String ?? "", object["estimated_tokens"] as? Int ?? 0, preflightServedModelID(object["served_model_id"]))
    }

    func pauseByOperator() async -> ProviderControlCommandResult {
        if operatorPaused {
            return .accepted
        }

        operatorPauseInProgress = true
        defer { operatorPauseInProgress = false }
        await providerStatus.setState(.draining, reason: "operator_pause_draining")
        do {
            try await sendStateUpdate(state: nil, reason: "operator_pause_draining")
        } catch {
            // A disconnected coordinator must not prevent a local pause. Closing
            // the socket also prevents a stale remote route from surviving until
            // the next heartbeat timeout.
            webSocket?.cancel(with: .goingAway, reason: nil)
        }

        guard await providerStatus.waitUntilDrained(timeoutSeconds: drainTimeoutSeconds) else {
            await setLocalReady(reason: "operator_pause_drain_timeout")
            try? await sendStateUpdate(state: nil, reason: "operator_pause_drain_timeout")
            return .rejected("drain_timeout")
        }

        let operationID = "operator-pause:\(UUID().uuidString.lowercased())"
        do {
            _ = try recordLifecycleTransition(
                to: .pausedByOperator,
                reasonCode: "operator_pause_confirmed",
                compatibilitySetID: installedCompatibilitySetID(),
                writer: .operatorCommand,
                operationID: operationID,
                operatorPaused: true
            )
        } catch {
            await setLocalReady(reason: "operator_pause_persistence_failed")
            try? await sendStateUpdate(state: nil, reason: "operator_pause_persistence_failed")
            return .rejected("lifecycle_state_persistence_failed")
        }

        operatorPaused = true
        // A paused provider is fenced from buyer work and is not serving, so it
        // must be allowed to sleep: drop the keep-awake assertion until resume.
        setSleepAssertionDesired(false)
        await providerStatus.setOperatorPauseFence(true)
        await providerStatus.setState(.unavailable, reason: "operator_paused")
        do {
            try await sendStateUpdate(state: nil, reason: "operator_paused")
        } catch {
            webSocket?.cancel(with: .goingAway, reason: nil)
        }
        return .accepted
    }

    func resumeByOperator() async -> ProviderControlCommandResult {
        guard operatorPaused else {
            return .accepted
        }

        let operationID = "operator-resume:\(UUID().uuidString.lowercased())"
        let resumeLease: ProviderLifecycleLeaseRecord
        do {
            // Publish grace before the durable pause fence is cleared. The
            // watchdog must be able to read it while HTTP is still recovering.
            // A separate slot cannot displace an update/maintenance lease.
            // The unpaused replay guard above never renews an existing window.
            resumeLease = try operatorResumeLeaseStore.acquireOperatorResumeGrace()
        } catch {
            return .rejected("operator_resume_grace_persistence_failed")
        }
        do {
            _ = try recordLifecycleTransition(
                to: .locallyReadyConnecting,
                reasonCode: "operator_resume_requested",
                compatibilitySetID: installedCompatibilitySetID(),
                writer: .operatorCommand,
                operationID: operationID,
                operatorPaused: false
            )
        } catch {
            _ = try? operatorResumeLeaseStore.clear(ifLeaseID: resumeLease.leaseID)
            return .rejected("lifecycle_state_persistence_failed")
        }

        operatorPaused = false
        await providerStatus.setOperatorPauseFence(false)
        // Resuming means the provider intends to serve again: re-arm keep-awake
        // so the reconnect/serving path cannot let the Mac sleep. The canServe
        // gate makes this a no-op if the loop already exited terminally (e.g.
        // below-floor version), so a resume cannot keep a non-serving Mac awake.
        setSleepAssertionDesired(true)
        await setLocalReady(reason: "operator_resumed")
        do {
            try await sendStateUpdate(state: nil, reason: "operator_resumed")
        } catch {
            webSocket?.cancel(with: .goingAway, reason: nil)
            return .accepted
        }

        guard coordinatorSessionAccepted else {
            return .accepted
        }
        // The coordinator deliberately refuses provider-originated `ready`
        // transitions from `unavailable`; otherwise a faulted provider could
        // launder itself back into routing. Operator pause uses that same
        // unavailable state, so resume must cross the coordinator's safe
        // recovery boundary: a fresh authenticated registration. Closing this
        // accepted socket lets the existing reconnect loop re-authenticate and
        // re-register without weakening the coordinator's anti-laundering rule.
        if lifecycleOperationID != nil {
            _ = try? recordLifecycleTransition(
                to: .locallyReadyConnecting,
                reasonCode: "operator_resume_reconnect_requested",
                compatibilitySetID: installedCompatibilitySetID(),
                writer: .operatorCommand,
                operationID: operationID,
                operatorPaused: false
            )
        }
        closeWebSocketAfterKeepaliveFailure()
        return .accepted
    }

    /// Claim exit before any potentially long self-check cleanup. Keep the
    /// accepted socket for the later drain, but prevent recovery from replacing
    /// the signal's exit code or restarting liveness tasks across suspension.
    func beginSignalShutdown() {
        signalShutdownStarted = true
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopHeartbeatWatchdog()
        acceptedRecoveryReobservationGeneration &+= 1
        acceptedRecoveryReobservationTask?.cancel()
        acceptedRecoveryReobservationTask = nil
    }

    func drainForExit(reason: String) async {
        // Used by SIGTERM signal handler — drain in-flight buyer requests,
        // notify coordinator, then return for explicit process-local cleanup.
        // The signal handler owns exit after cold writes have drained too.
        // Issue #189 R1 security LOW: cancel the heartbeat watchdog on
        // drain entry. Otherwise a watchdog-triggered Darwin.exit(1)
        // could race the orderly drain and drop the final drain_status
        // frame (and the SIGTERM-requested exit code).
        // R2 security LOW: also stop the heartbeat tick task here so a
        // bounded-send timeout cannot force-cancel the WS while the
        // drain_status sequence is still being emitted.
        beginSignalShutdown()
        try? await sendStateUpdate(state: .draining, reason: reason)
        try? await sendDrainStatus(phase: "starting")
        try? await sendDrainStatus(phase: "in_progress")
        let drained = await providerStatus.waitUntilDrained(timeoutSeconds: drainTimeoutSeconds, preemptingLocal: true)
        if !drained {
            await inferenceRelay?.cancelAll()
            _ = await inferenceRelay?.waitUntilIdle(timeoutSeconds: 5)
        }
        try? await sendDrainStatus(phase: "complete")
        webSocket?.cancel(with: .goingAway, reason: nil)
    }

    /// Handle a coordinator-initiated drain (typically because the coordinator
    /// is shutting down or restarting). Sends the drain_status sequence,
    /// closes the WebSocket, but does NOT exit the process — the local buyer
    /// HTTP server keeps serving direct traffic. The reconnect loop will
    /// attempt to rejoin the coordinator after a grace period.
    /// SPEC-001 v1.1.4 § 6.5: after drain_status=complete, the provider's
    /// internal state machine MUST be reset back to .ready before the next
    /// hello, since hello starts a fresh coordinator session and any
    /// `draining` status carried over from the previous session would be
    /// reported in the very first heartbeat and stick (the coordinator
    /// has no implicit "draining → ready" transition).
    func drainFromCoordinator(reason: String) async throws {
        // Issue #189 R1 security LOW: cancel the watchdog at drain
        // ENTRY (not just at the end of the drain) so a watchdog
        // exit cannot race the in-progress drain_status sequence.
        // R2 security LOW: also stop the heartbeat tick task here so
        // a bounded-send timeout cannot force-cancel the WS while
        // the drain_status sequence is still being emitted.
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopHeartbeatWatchdog()
        try? await sendStateUpdate(state: .draining, reason: reason)
        try? await sendDrainStatus(phase: "starting")
        try? await sendDrainStatus(phase: "in_progress")
        let drained = await providerStatus.waitUntilDrained(timeoutSeconds: drainTimeoutSeconds)
        if !drained {
            await inferenceRelay?.cancelAll()
            _ = await inferenceRelay?.waitUntilIdle(timeoutSeconds: 5)
        }
        try? await sendDrainStatus(phase: "complete")
        webSocket?.cancel(with: .goingAway, reason: nil)
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopHeartbeatWatchdog()
        // Keep the sleep assertion: a drain is a coordinator restart, after
        // which the reconnect loop reconnects. Releasing here would let the Mac
        // sleep during the drain grace window and stall the reconnect. The loop
        // releases it on terminal exit; stop() releases it on shutdown.
        // v1.1.4: reset local state for the next coordinator session.
        // Local HTTP server kept serving throughout drain; provider is ready,
        // unless the operator paused it: the pause must survive the drain so
        // the next session's first state_update is not a routable `ready`.
        await setReadyUnlessOperatorPaused(reason: "drain_complete")
    }

    /// Local `ready` for the operator pause and resume paths. A provider
    /// waiting to restart for a native-MTP admission (SPEC-048-R013) stays
    /// closed to new work instead.
    private func setLocalReady(reason: String) async {
        if nativeMTPAdmissionRestartDraining {
            await providerStatus.setState(.draining, reason: NativeMTPAdmissionPickup.drainReason)
        } else {
            await providerStatus.setState(.ready, reason: reason)
        }
    }

    /// The single local "back to ready" reset for drain, warm-up and autoupdate
    /// reconcile paths. An operator pause is durable intent that only
    /// resumeByOperator() clears, so while paused these resets land on
    /// `unavailable` instead of re-entering buyer routing.
    private func setReadyUnlessOperatorPaused(reason: String) async {
        if nativeMTPAdmissionRestartDraining {
            // SPEC-048-R013: still waiting to restart; stay closed to new work.
            await providerStatus.setState(
                operatorPaused ? .unavailable : .draining,
                reason: operatorPaused ? "operator_paused" : NativeMTPAdmissionPickup.drainReason
            )
            return
        }
        // SPEC-001-R011: an update drain that did not end the process
        // reopens local admission.
        await providerStatus.reopenLocalAdmission()
        if operatorPaused {
            await providerStatus.setState(.unavailable, reason: "operator_paused")
        } else {
            await providerStatus.setState(.ready, reason: reason)
        }
    }

    private func runAutoupdateIfEligible(_ recommended: String) async {
        // MEDIUM-1: validate/normalize the recommendation ONCE. An invalid
        // recommendation still emits the invalid-version event (via the updater)
        // but never enters the R005 identity/counter path — a raw, unnormalized,
        // or unvalidated version must never become an R005 identity or land in an
        // unredacted event target_version.
        guard let parsed = try? AutoUpdateRecommendation.validate(recommended) else {
            _ = await makeCoordinatorRecommendationUpdater().handleCoordinatorRecommendation(recommended)
            return
        }
        let normalized = parsed.normalized
        let trust = currentAutoupdateTrustState()
        guard trust.isEligible else {
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: UUID().uuidString.lowercased(),
                currentVersion: Self.binaryVersion,
                targetVersion: normalized,
                phase: .eligibility,
                outcome: .skipped,
                reason: trust.lossReason,
                attempt: 1
            ))
            return
        }
        // SPEC-020-R005 (HIGH-1): remember the active recommendation so the
        // heartbeat tick can re-observe it while the accepted session persists, and
        // mark this identity in flight so a pure re-observation can never interleave
        // with (or be evaluated against) the primary rail. The in-flight mark covers
        // the whole remainder of this method — including its own signed-recovery
        // invocation — and is cleared on exit.
        currentCoordinatorRecommendation = recommended
        coordinatorRecommendationInFlightIdentity = normalized
        defer {
            if coordinatorRecommendationInFlightIdentity == normalized {
                coordinatorRecommendationInFlightIdentity = nil
            }
        }
        guard !autoupdateAttemptedTargets.contains(normalized) else {
            await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
                updateID: UUID().uuidString.lowercased(),
                currentVersion: Self.binaryVersion,
                targetVersion: normalized,
                phase: .cooldown,
                outcome: .skipped,
                reason: "already_attempted_this_session",
                attempt: 1
            ))
            return
        }
        autoupdateAttemptedTargets.insert(normalized)
        // HIGH-2: capture the recommendation context BEFORE the evaluating await, so
        // a re-entrant change (disconnect/reconnect, changed payload) that mutates
        // the live context is detected and the stale outcome discarded.
        let capturedCompat = recommendedCompatibilitySetID
        let capturedGeneration = coordinatorRecommendationGeneration
        let outcome = await makeCoordinatorRecommendationUpdater().handleCoordinatorRecommendation(recommended)
        // SPEC-020-R007: a recommendation that is not newer is never an R005
        // stuck signal (R005's signed rail never downgrades); a revoked build's
        // downgrade is retried by the held-session retry below instead.
        if SelfUpdate.compareSemver(Self.binaryVersion, normalized) == .orderedAscending {
            await applyPrimaryRecommendationOutcome(
                outcome,
                normalizedVersion: normalized,
                capturedCompatibilitySetID: capturedCompat,
                capturedGeneration: capturedGeneration
            )
        }
        if capturedGeneration == coordinatorRecommendationGeneration {
            await reconcileRevokedSessionAfterUnfinishedAutoupdate()
            scheduleRevokedSessionRetryIfNeeded(normalizedVersion: normalized, recommended: recommended)
        }
    }

    /// SPEC-020-R007: an attempt that returned without restarting may have left
    /// a held revoked session draining with its heartbeat stopped. Restore the
    /// local state (the coordinator still never routes the session, it stays
    /// update-only) and the keepalive, so the session survives to retry and a
    /// restored build can prove local health.
    private func reconcileRevokedSessionAfterUnfinishedAutoupdate() async {
        guard coordinatorRevocationNotice != nil, coordinatorSessionAccepted else { return }
        if await providerStatus.snapshot().status == .draining {
            await setReadyUnlessOperatorPaused(reason: "autoupdate_not_completed")
        }
        if heartbeatTask == nil {
            startHeartbeat(intervalSeconds: max(Self.intValue(autoupdateCoordinatorPayload["heartbeat_interval_s"]) ?? 30, 1))
        }
    }

    /// Post-outcome handling shared by the primary coordinator rail. Folds the
    /// outcome into the R005 counter and, while still holding an accepted session,
    /// invokes the signed recovery rail if the recommendation is now persistently
    /// stuck. handleCoordinatorRecommendation has fully returned (its mutation lock
    /// released) so the two rails run strictly sequentially, never concurrently for
    /// the same target.
    private func applyPrimaryRecommendationOutcome(
        _ outcome: AutoUpdater.RecommendationOutcome,
        normalizedVersion: String,
        capturedCompatibilitySetID: String?,
        capturedGeneration: Int
    ) async {
        let applied = await registerCoordinatorRecommendationOutcome(
            outcome,
            normalizedVersion: normalizedVersion,
            capturedCompatibilitySetID: capturedCompatibilitySetID,
            capturedGeneration: capturedGeneration
        )
        if applied, outcome == .forwardProgress {
            // HIGH-2: a recommendation that reached forward progress is resolved.
            // Drop the cached recommendation so no later heartbeat re-observation
            // can re-arm eligibility for this identity — only a NEW coordinator
            // recommendation may drive R005 again. Only when the outcome actually
            // applied to the current identity (a stale/discarded outcome must not
            // clear a newer recommendation's cache).
            currentCoordinatorRecommendation = nil
        }
        await runSignedRecoveryDiscoveryIfDue()
    }

    /// A coordinator-rail move to an older target only exists under
    /// SPEC-020-R007, so its events carry the downgrade direction.
    static func downgradeDirectionMetadata(target: String) -> [String: String] {
        SelfUpdate.compareSemver(binaryVersion, target) == .orderedDescending
            ? ["update_direction": AutoUpdater.downgradeFromRevokedReason]
            : [:]
    }

    /// SPEC-020-R007 critical section: `body` sees the live snapshot and runs
    /// on this actor, so no session change can interleave with it.
    private func withLiveDowngradeAuthorization(
        _ body: @Sendable (LiveDowngradeAuthorization) throws -> Void
    ) throws {
        try body(liveRevocationSnapshot())
    }

    private func liveRevocationSnapshot() -> LiveDowngradeAuthorization {
        LiveDowngradeAuthorization(
            trust: currentAutoupdateTrustState(),
            notice: coordinatorRevocationNotice,
            recommendedCompatibilitySetID: recommendedCompatibilitySetID,
            recommendedBinaryVersion: (autoupdateCoordinatorPayload["recommended_binary_version"] as? String)
                .flatMap { try? AutoUpdateRecommendation.validate($0).normalized },
            sessionGeneration: coordinatorRecommendationGeneration
        )
    }

    /// SPEC-020-R007: a held revoked session has no buyer traffic and no other
    /// way back, and `autoupdateAttemptedTargets` allows one attempt per
    /// session. When an attempt did not end the process, retry the same
    /// recommendation after its persisted cooldown, while this exact session
    /// (generation) still holds the same revocation. The updater re-checks
    /// every gate, so a retry is never weaker than the first attempt.
    private func scheduleRevokedSessionRetryIfNeeded(normalizedVersion: String, recommended: String) {
        // Only a recorded failure (a cooldown) is retried; a refusal or a
        // not-attempted recommendation is not.
        guard coordinatorRevocationNotice != nil, revokedSessionRetryTask == nil,
              let until = autoupdateMarkerStore.activeCooldown(target: normalizedVersion)?.until
        else { return }
        let generation = coordinatorRecommendationGeneration
        let notice = coordinatorRevocationNotice
        let delay = max(until.timeIntervalSinceNow, 1)
        revokedSessionRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.retryRevokedSessionRecommendation(
                generation: generation,
                notice: notice,
                normalizedVersion: normalizedVersion,
                recommended: recommended
            )
        }
    }

    private func retryRevokedSessionRecommendation(
        generation: Int,
        notice: CoordinatorRevocationNotice?,
        normalizedVersion: String,
        recommended: String
    ) async {
        revokedSessionRetryTask = nil
        guard coordinatorSessionAccepted,
              generation == coordinatorRecommendationGeneration,
              notice != nil,
              notice == coordinatorRevocationNotice
        else { return }
        // An in-process restore (a failure after activation) leaves the
        // restored transaction awaiting readiness; retire it on the same proof
        // as at session acceptance before retrying, or the retry would only
        // meet the pending transaction.
        await reconcileRevokedSessionAfterUnfinishedAutoupdate()
        await finalizeAdmissionBoundaryAfterServingProof(
            successReason: "revoked_update_only_session_held",
            servingConfirmed: false
        )
        // Retry only once no transaction is pending; otherwise it would only
        // meet `autoupdate_already_pending`. Reconnect recovery still applies.
        guard coordinatorSessionAccepted,
              generation == coordinatorRecommendationGeneration,
              notice == coordinatorRevocationNotice,
              (try? autoupdateMarkerStore.readPending()) == nil
        else { return }
        autoupdateAttemptedTargets.remove(normalizedVersion)
        await runAutoupdateIfEligible(recommended)
    }

    private func makeCoordinatorRecommendationUpdater() -> AutoUpdater {
        let remoteEngine = bootModelRuntime as? RemoteEngineRuntime
        return AutoUpdater(
            config: appConfig,
            currentVersion: Self.binaryVersion,
            providerStatus: providerStatus,
            expectedCompatibilitySetID: recommendedCompatibilitySetID,
            coordinatorRevocation: coordinatorRevocationNotice,
            liveRevocation: { body in try await self.withLiveDowngradeAuthorization(body) },
            downgradeSessionGeneration: coordinatorRecommendationGeneration,
            markerStore: autoupdateMarkerStore,
            trustProvider: { await self.currentAutoupdateTrustState() },
            drain: { target in try await self.autoupdateDrain(target: target) },
            sendReady: { try await self.sendStateUpdate(state: .ready, reason: "autoupdate_timeout_skipped_ready") },
            setUpdaterEngineReloadInProgress: { inProgress in
                await remoteEngine?.setUpdaterEngineReloadInProgress(inProgress)
            }
        )
    }

    /// SPEC-020-R005 (re-audit HIGH-1/HIGH-2): while an accepted session persists
    /// and its coordinator recommendation stays stuck, the recommendation is
    /// otherwise evaluated only once (at acceptance) — a duplicate primary
    /// evaluation exits via `already_attempted_this_session` before registering an
    /// outcome, so the counter would freeze at 1 and never reach the threshold.
    ///
    /// This periodic re-observation (hooked into the heartbeat tick) is a PURE,
    /// READ-ONLY observation: it never calls `handleCoordinatorRecommendation`,
    /// never acquires the mutation lock, and never installs. It only reads the
    /// valid R005 stuck-state signals for the cached recommendation and, when one
    /// is present, routes that observation through the counter. This is what keeps
    /// it from racing the primary rail (HIGH-1) or re-arming after forward progress
    /// via a re-triggered cooldown (HIGH-2).
    private func scheduleAcceptedSessionRecoveryReobservationIfDue(now: Date = Date()) {
        guard !signalShutdownStarted, !stopped, coordinatorSessionAccepted else { return }
        guard acceptedRecoveryReobservationTask == nil, !acceptedRecoveryReobservationInFlight else { return }
        guard currentCoordinatorRecommendation != nil else { return }
        if let last = lastAcceptedRecoveryReobservation,
           now.timeIntervalSince(last) < 300 {
            return
        }
        acceptedRecoveryReobservationGeneration &+= 1
        let generation = acceptedRecoveryReobservationGeneration
        acceptedRecoveryReobservationTask = Task { [weak self] in
            guard let self else { return }
            await self.reobserveAcceptedSessionRecoveryIfDue(now: now)
            await self.clearAcceptedRecoveryReobservationTask(generation: generation)
        }
    }

    private func clearAcceptedRecoveryReobservationTask(generation: UInt64) {
        guard acceptedRecoveryReobservationGeneration == generation else { return }
        acceptedRecoveryReobservationTask = nil
    }

    private func reobserveAcceptedSessionRecoveryIfDue(now: Date = Date()) async {
        guard coordinatorSessionAccepted else { return }
        guard let recommended = currentCoordinatorRecommendation else { return }
        guard let parsed = try? AutoUpdateRecommendation.validate(recommended) else { return }
        let normalized = parsed.normalized
        // HIGH-1: never observe while the primary rail owns this identity.
        guard coordinatorRecommendationInFlightIdentity != normalized else { return }
        guard !acceptedRecoveryReobservationInFlight else { return }
        if let lastAcceptedRecoveryReobservation,
           now.timeIntervalSince(lastAcceptedRecoveryReobservation) < acceptedRecoveryReobservationIntervalSeconds() {
            return
        }
        acceptedRecoveryReobservationInFlight = true
        lastAcceptedRecoveryReobservation = now
        defer { acceptedRecoveryReobservationInFlight = false }

        let capturedCompat = recommendedCompatibilitySetID
        let capturedGeneration = coordinatorRecommendationGeneration
        guard let outcome = observeAcceptedSessionRecoveryStuckState(normalizedVersion: normalized) else {
            // No stuck signal → observe nothing (no increment, no signed rail).
            return
        }
        await registerCoordinatorRecommendationOutcome(
            outcome,
            normalizedVersion: normalized,
            capturedCompatibilitySetID: capturedCompat,
            capturedGeneration: capturedGeneration
        )
        await runSignedRecoveryDiscoveryIfDue(now: now)
    }

    /// Pure, read-only classification of the current recommendation's R005
    /// stuck-state. Returns `.missingTarget` when the coordinator advertises a
    /// newer binary version with no installable compatibility-set target, or
    /// `.cooldownActive` when a recorded cooldown/failure keeps the target
    /// unusable; `nil` (observe nothing) otherwise. NEVER mutates, NEVER acquires
    /// the mutation lock, NEVER runs the installer.
    /// Whether this provider is a headless_fleet / system-domain node whose
    /// updates are operator-managed (SPEC-020 R-4.13). Wraps the shared
    /// determination so tests can pin it without depending on host launchd state.
    private func isHeadlessOperatorManagedTopology() -> Bool {
        #if DEBUG
        if let headlessTopologyOverrideForTest {
            return headlessTopologyOverrideForTest()
        }
        #endif
        return AutoUpdater.defaultHeadlessOperatorManagedTopology(config: appConfig)
    }

    private func observeAcceptedSessionRecoveryStuckState(
        normalizedVersion: String
    ) -> AutoUpdater.RecommendationOutcome? {
        // A disabled provider is intentionally not updating — not stuck — and the
        // signed rail would no-op anyway.
        guard AutoUpdateConfig.enabled(appConfig) else { return nil }
        // A headless_fleet / system-domain provider is operator-managed (SPEC-020
        // R-4.13): neither the consumer nor the signed-recovery rail can converge
        // it, so it is not "stuck." Never let re-observation increment R005 for it
        // — otherwise the counter climbs to threshold and pointlessly invokes the
        // signed rail every interval even though the primary path already emitted
        // the headless_operator_update_required skip.
        guard !isHeadlessOperatorManagedTopology() else { return nil }
        // round-6 MEDIUM: R005 eligibility is for a CURRENT recommendation that
        // cannot make forward progress, NOT a not-newer / no-op target. A
        // recommendation that is not strictly newer than the running binary is a
        // no-op (the primary rail returns target_not_newer), so it can never be a
        // stuck signal — never count its (possibly stale) cooldown. This gate must
        // precede BOTH the missing-target and the cooldown observation.
        guard SelfUpdate.compareSemver(Self.binaryVersion, normalizedVersion) == .orderedAscending else {
            return nil
        }
        // Missing installable compatibility target: newer recommended version with
        // no compatibility-set id (the live production stuck state). Unchanged — this
        // classifies every tick regardless of cooldown and reaches threshold.
        if recommendedCompatibilitySetID == nil {
            return .missingTarget
        }
        // round-8 HIGH: has-compat-set repeatedly-unusable target. The robust stuck
        // signal is "this newer target was ATTEMPTED this session and made no forward
        // progress" — because `autoupdateAttemptedTargets` blocks any further primary
        // progress on it for the session, it is persistently unusable whether or not a
        // cooldown is momentarily active. Keying on a momentary cooldown was fragile:
        // the single ~300s cooldown expires before the (>= 300s) re-observation
        // interval, so the counter plateaued at 1 and never armed. (The not-newer
        // guard above still excludes no-op targets, so an attempted not-newer target
        // is never counted — round-6 MEDIUM stays fixed.) A cooldown that IS active is
        // kept as an OR for the pre-attempt-record window.
        if autoupdateAttemptedTargets.contains(normalizedVersion)
            || autoupdateMarkerStore.activeCooldown(target: normalizedVersion) != nil {
            return .cooldownActive
        }
        return nil
    }

    private func acceptedRecoveryReobservationIntervalSeconds() -> TimeInterval {
        let jitter = TimeInterval(Int.random(in: 0...30))
        return 300 + jitter
    }

    private func recommendationIdentity(normalizedVersion: String, compatibilitySetID: String?) -> String {
        "\(normalizedVersion)|\(compatibilitySetID ?? "<none>")"
    }

    /// SPEC-020-R005 counter + R-6.8 observability. Increments on
    /// missing-target/recorded-failure/cooldown, resets on forward progress or a
    /// recommendation-identity change, and emits the per-increment, per-reset, and
    /// becoming-eligible events. Identity = (NORMALIZED recommended version,
    /// recommended compatibility-set id) — the caller passes a validated, normalized
    /// version so `v1.7.0` and `1.7.0` map to one identity and no raw text lands in
    /// the (unredacted) event `target_version`.
    ///
    /// round-4 HIGH-2: the outcome was computed against a captured recommendation
    /// context (`capturedCompatibilitySetID` + `capturedGeneration`). Because the
    /// actor is re-entrant across the evaluating await, a disconnect/reconnect or
    /// changed coordinator payload can mutate that context before the outcome
    /// resolves. If the captured context no longer matches live state, the outcome
    /// is DISCARDED (the tracker is not touched) so a stale outcome can never fold
    /// into the wrong identity's counter. Returns true iff the outcome was applied.
    @discardableResult
    private func registerCoordinatorRecommendationOutcome(
        _ outcome: AutoUpdater.RecommendationOutcome,
        normalizedVersion: String,
        capturedCompatibilitySetID: String?,
        capturedGeneration: Int
    ) async -> Bool {
        let identity = recommendationIdentity(normalizedVersion: normalizedVersion, compatibilitySetID: capturedCompatibilitySetID)
        let liveIdentity = recommendationIdentity(normalizedVersion: normalizedVersion, compatibilitySetID: recommendedCompatibilitySetID)
        guard capturedGeneration == coordinatorRecommendationGeneration, identity == liveIdentity else {
            await emitAcceptedRecoveryEvent(
                reason: "accepted_session_recovery_outcome_discarded_stale",
                version: normalizedVersion,
                identity: identity,
                count: acceptedSessionRecoveryTracker.consecutiveFailureCount,
                extra: ["live_identity": liveIdentity]
            )
            return false
        }
        let transition = acceptedSessionRecoveryTracker.register(outcome: outcome, identity: identity)
        for event in transition.events {
            switch event {
            case let .increment(reason, count):
                await emitAcceptedRecoveryEvent(
                    reason: "accepted_session_recovery_failure_increment",
                    version: normalizedVersion,
                    identity: identity,
                    count: count,
                    extra: ["increment_reason": reason.rawValue]
                )
            case let .reset(reason, count):
                await emitAcceptedRecoveryEvent(
                    reason: "accepted_session_recovery_counter_reset",
                    version: normalizedVersion,
                    identity: identity,
                    count: count,
                    extra: ["reset_reason": reason.rawValue]
                )
            case let .eligible(count, threshold):
                await emitAcceptedRecoveryEvent(
                    reason: "accepted_session_recovery_eligible",
                    version: normalizedVersion,
                    identity: identity,
                    count: count,
                    extra: ["failure_threshold": String(threshold)]
                )
            }
        }
        return true
    }

    private func emitAcceptedRecoveryEvent(
        reason: String,
        version: String,
        identity: String,
        count: Int,
        extra: [String: String]
    ) async {
        var meta = extra
        meta["recommendation_identity"] = identity
        meta["consecutive_failure_count"] = String(count)
        // R-6.8 events reuse the redaction-bearing AutoUpdateEvent (R-6.6). They
        // are counter observations, not update attempts, so they carry the
        // coordinator source with an eligibility phase / skipped outcome.
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: UUID().uuidString.lowercased(),
            currentVersion: Self.binaryVersion,
            targetVersion: version,
            source: .coordinator,
            phase: .eligibility,
            outcome: .skipped,
            reason: reason,
            attempt: 1,
            extraMetadata: meta
        ))
    }

    private func runSignedRecoveryDiscoveryIfDue(now: Date = Date()) async {
        // SPEC-020-R005: the signed rail fires when the provider holds no accepted
        // session (the original SPEC-020-R001 reach) OR when it holds an accepted
        // session but the current coordinator recommendation is persistently stuck
        // (consecutive-failure count has reached the threshold).
        let acceptedRecovery = coordinatorSessionAccepted
        if acceptedRecovery, !acceptedSessionRecoveryTracker.isEligible {
            return
        }
        // round-4 HIGH-1(a): for the ACCEPTED-session R005 trigger, re-check current
        // autoupdate trust BEFORE invoking the signed rail. Trust-loss (token /
        // attestation degraded) must take precedence — the accepted-session recovery
        // must not install while the coordinator session's trust is gone. The
        // non-accepted (disconnected) signed-recovery path is unchanged: it
        // intentionally does not gate on coordinator-session trust.
        if acceptedRecovery, !currentAutoupdateTrustState().isEligible {
            await emitAcceptedRecoveryEvent(
                reason: "accepted_session_recovery_trust_lost_preinvocation",
                version: "<discovery>",
                identity: acceptedSessionRecoveryTracker.identity ?? "<none>",
                count: acceptedSessionRecoveryTracker.consecutiveFailureCount,
                extra: ["loss_reason": currentAutoupdateTrustState().lossReason]
            )
            return
        }
        if let lastSignedRecoveryDiscoveryAttempt,
           now.timeIntervalSince(lastSignedRecoveryDiscoveryAttempt) < signedRecoveryDiscoveryIntervalSeconds() {
            return
        }
        lastSignedRecoveryDiscoveryAttempt = now
        if signedRecoveryInvocationStubbedForTest {
            testSignedRecoveryInvocationCount += 1
            testLastSignedRecoveryWasAcceptedRecovery = acceptedRecovery
            #if DEBUG
            if let hook = signedRecoveryTestHook {
                await hook()
            }
            #endif
            return
        }
        // AC-V0.1-R005-4: an accepted-session recovery that still holds a live
        // coordinator session MUST drain via the coordinator-aware path
        // (state_update + drain_status) so the coordinator stops routing buyers
        // while the swap runs. MEDIUM: the drain mode is decided at DRAIN TIME from
        // live session state (not captured here), and falls back to the local drain
        // if the session dropped between discovery and drain. Signed-release
        // authority for the swap is unchanged.
        let remoteEngine = bootModelRuntime as? RemoteEngineRuntime
        let updater = AutoUpdater(
            config: appConfig,
            currentVersion: Self.binaryVersion,
            providerStatus: providerStatus,
            markerStore: autoupdateMarkerStore,
            trustProvider: { await self.currentAutoupdateTrustState() },
            drain: { target in await self.signedRecoveryDrain(target: target) },
            sendReady: { try await self.signedRecoverySendReady() },
            setUpdaterEngineReloadInProgress: { inProgress in
                await remoteEngine?.setUpdaterEngineReloadInProgress(inProgress)
            }
        )
        var attribution: [String: String] = [:]
        var preSwapGuard: (@Sendable () async -> String?)?
        var swapBoundaryGate: (@Sendable () async -> AutoUpdateSwapBoundaryDecision)?
        if acceptedRecovery {
            // R-6.8: attribute the accepted-session invocation to R005. The
            // `source` stays github_poll per R-6.4; attribution rides in metadata.
            attribution = [
                "accepted_session_recovery": "true",
                "recommendation_identity": acceptedSessionRecoveryTracker.identity ?? "<none>",
                "consecutive_failure_count": String(acceptedSessionRecoveryTracker.consecutiveFailureCount),
            ]
            // round-5 HIGH: capture the recommendation identity + generation at the
            // point the R005 recovery run is INVOKED, so the guard detects a context
            // change even before the lagging tracker eligibility catches up.
            let capturedGeneration = coordinatorRecommendationGeneration
            let capturedIdentity = acceptedSessionRecoveryTracker.identity ?? "<none>"
            // Cheap pre-drain early-out — avoids a pointless drain if already
            // superseded/trust-lost. NOT authoritative (a suspension, the drain,
            // follows it); the swap-boundary gate below is the authority.
            preSwapGuard = { [weak self] in
                guard let self else { return "accepted_session_recovery_client_gone" }
                return await self.acceptedRecoveryPreSwapAbortReason(
                    capturedGeneration: capturedGeneration,
                    capturedIdentity: capturedIdentity
                )
            }
            // round-6 HIGH: the authoritative gate, evaluated AT the swap boundary
            // (no await before the swap). It re-runs the FULL trust + generation +
            // identity + eligibility decision, so a context change during the drain
            // await aborts the swap. Session-dropped → nil abort reason → .proceed as
            // the disconnected R001 rail (no coordinator-session trust gate), which is
            // the round-5 accepted→disconnected fallback.
            swapBoundaryGate = { [weak self] in
                guard let self else { return .abort(reason: "accepted_session_recovery_client_gone") }
                return await self.acceptedRecoverySwapBoundaryDecision(
                    capturedGeneration: capturedGeneration,
                    capturedIdentity: capturedIdentity
                )
            }
        }
        await updater.handleSignedReleaseDiscovery(
            attribution: attribution,
            preSwapGuard: preSwapGuard,
            swapBoundaryGate: swapBoundaryGate
        )
    }

    /// round-4 HIGH-1 + round-5/6 HIGH: pre-swap re-validation for the accepted-
    /// session R005 rail, used both as the cheap pre-drain early-out and as the
    /// authoritative swap-boundary gate. Aborts if the accepted-session invariants no
    /// longer hold: trust lost, the recommendation context changed since invocation
    /// (generation or identity), or the tracker is no longer eligible. Returns nil to
    /// proceed. When the session has dropped entirely, returns nil so recovery can
    /// proceed on the disconnected R001 rail (whose swap does not gate on session
    /// trust).
    private func acceptedRecoveryPreSwapAbortReason(
        capturedGeneration: Int,
        capturedIdentity: String
    ) -> String? {
        guard coordinatorSessionAccepted else {
            // Session dropped mid-flight: no accepted-session invariant to protect;
            // let the (now disconnected-authority) swap proceed as an R001 recovery.
            return nil
        }
        guard currentAutoupdateTrustState().isEligible else {
            return "trust_state_lost"
        }
        // round-5 HIGH: a context change (generation bump, or the tracker's identity
        // moved) means the primary rail is viable again for a NEW recommendation.
        // Tracker eligibility lags a generation change by one outcome registration,
        // so never rely on `isEligible` alone.
        guard coordinatorRecommendationGeneration == capturedGeneration,
              (acceptedSessionRecoveryTracker.identity ?? "<none>") == capturedIdentity else {
            return "accepted_session_recovery_superseded_by_primary"
        }
        guard acceptedSessionRecoveryTracker.isEligible else {
            return "accepted_session_recovery_superseded_by_primary"
        }
        return nil
    }

    /// round-6 HIGH: single source of truth for the accepted-session swap-boundary
    /// decision. Wraps `acceptedRecoveryPreSwapAbortReason` into the swap gate's
    /// decision type. Used verbatim by the production swap-boundary closure so a test
    /// exercises exactly the production decision.
    private func acceptedRecoverySwapBoundaryDecision(
        capturedGeneration: Int,
        capturedIdentity: String
    ) -> AutoUpdateSwapBoundaryDecision {
        if let reason = acceptedRecoveryPreSwapAbortReason(
            capturedGeneration: capturedGeneration,
            capturedIdentity: capturedIdentity
        ) {
            return .abort(reason: reason)
        }
        return .proceed
    }

    private func signedRecoveryDiscoveryIntervalSeconds() -> TimeInterval {
        let jitter = TimeInterval(Int.random(in: 0...30))
        return 300 + jitter
    }

    private func currentAutoupdateTrustState() -> AutoUpdateTrustState {
        #if DEBUG
        if let autoupdateTrustOverrideForTest {
            return autoupdateTrustOverrideForTest()
        }
        #endif
        if let reason = autoupdateDisabledForSessionReason {
            return AutoUpdateTrustState(
                v2Accepted: false,
                tier: nil,
                encryptedLegValid: false,
                attestationRequired: false,
                attestationSatisfied: false,
                tokenConfigured: providerToken?.isEmpty == false,
                tokenValidated: false,
                bearerlessDuplicate: false,
                connected: false,
                stableReason: reason
            )
        }
        guard !autoupdateCoordinatorPayload.isEmpty else {
            return AutoUpdateTrustState(
                v2Accepted: false,
                tier: nil,
                encryptedLegValid: false,
                attestationRequired: false,
                attestationSatisfied: false,
                tokenConfigured: providerToken?.isEmpty == false,
                tokenValidated: providerToken?.isEmpty == false,
                bearerlessDuplicate: false,
                connected: false,
                stableReason: autoupdateDemotionReason ?? "coordinator_disconnected"
            )
        }
        var state = AutoUpdateTrustState.fromCoordinatorPayload(
            autoupdateCoordinatorPayload,
            isV2: autoupdateCoordinatorPayloadIsV2,
            session: tier2Session,
            providerToken: providerToken,
            assignedProviderTokenAdopted: autoupdateAssignedProviderTokenAdopted,
            acceptProvisional: AutoUpdateConfig.acceptProvisional(appConfig)
        )
        if let reason = autoupdateDemotionReason {
            switch reason {
            case "encrypted_leg_invalidated":
                state = AutoUpdateTrustState(
                    v2Accepted: state.v2Accepted,
                    tier: state.tier,
                    encryptedLegValid: false,
                    attestationRequired: state.attestationRequired,
                    attestationSatisfied: state.attestationSatisfied,
                    tokenConfigured: state.tokenConfigured,
                    tokenValidated: state.tokenValidated,
                    bearerlessDuplicate: state.bearerlessDuplicate,
                    connected: state.connected,
                    stableReason: reason,
                    acceptProvisional: state.acceptProvisional
                )
            case "tier_demoted":
                state = AutoUpdateTrustState(
                    v2Accepted: state.v2Accepted,
                    tier: "provisional",
                    encryptedLegValid: state.encryptedLegValid,
                    attestationRequired: state.attestationRequired,
                    attestationSatisfied: state.attestationSatisfied,
                    tokenConfigured: state.tokenConfigured,
                    tokenValidated: state.tokenValidated,
                    bearerlessDuplicate: state.bearerlessDuplicate,
                    connected: state.connected,
                    stableReason: reason,
                    acceptProvisional: state.acceptProvisional
                )
            case "token_revoked":
                state = AutoUpdateTrustState(
                    v2Accepted: state.v2Accepted,
                    tier: state.tier,
                    encryptedLegValid: state.encryptedLegValid,
                    attestationRequired: state.attestationRequired,
                    attestationSatisfied: state.attestationSatisfied,
                    tokenConfigured: true,
                    tokenValidated: false,
                    bearerlessDuplicate: state.bearerlessDuplicate,
                    connected: state.connected,
                    stableReason: reason,
                    acceptProvisional: state.acceptProvisional
                )
            case "attestation_state_degraded":
                state = AutoUpdateTrustState(
                    v2Accepted: state.v2Accepted,
                    tier: state.tier,
                    encryptedLegValid: state.encryptedLegValid,
                    attestationRequired: true,
                    attestationSatisfied: false,
                    tokenConfigured: state.tokenConfigured,
                    tokenValidated: state.tokenValidated,
                    bearerlessDuplicate: state.bearerlessDuplicate,
                    connected: state.connected,
                    stableReason: reason,
                    acceptProvisional: state.acceptProvisional
                )
            default:
                state = AutoUpdateTrustState(
                    v2Accepted: state.v2Accepted,
                    tier: state.tier,
                    encryptedLegValid: state.encryptedLegValid,
                    attestationRequired: state.attestationRequired,
                    attestationSatisfied: state.attestationSatisfied,
                    tokenConfigured: state.tokenConfigured,
                    tokenValidated: state.tokenValidated,
                    bearerlessDuplicate: state.bearerlessDuplicate,
                    connected: false,
                    stableReason: reason,
                    acceptProvisional: state.acceptProvisional
                )
            }
        }
        autoupdateTrustState = state
        return state
    }

    private static func autoupdateTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func autoupdateMarkerDeadlineExpired(_ raw: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        guard let deadline = formatter.date(from: raw) else {
            return true
        }
        return Date() >= deadline
    }

    /// Reference flag set once a coordinator-visible drain side effect (the
    /// `state_update(draining)` frame, or a drain_status send) has SUCCEEDED, so a
    /// caller can distinguish a throw before any coordinator side effect from one
    /// after. Actor-isolated in practice; only ever touched on the actor.
    private final class CoordinatorDrainSideEffect {
        var fired = false
    }

    private func autoupdateDrain(
        target: String,
        sideEffect: CoordinatorDrainSideEffect? = nil
    ) async throws -> Bool {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopHeartbeatWatchdog()
        try await sendStateUpdate(state: .draining, reason: "autoupdate_to_\(target)")
        // The coordinator has now seen the draining frame (it stops routing buyers);
        // any later throw must be reconciled, not silently degraded.
        sideEffect?.fired = true
        try await sendDrainStatus(phase: "starting")
        try await sendDrainStatus(phase: "in_progress")
        let softDrained = await providerStatus.waitUntilDrained(timeoutSeconds: 120, preemptingLocal: true)
        if softDrained {
            try await sendDrainStatus(phase: "complete")
            return true
        }
        let snapshot = await providerStatus.snapshot()
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: UUID().uuidString.lowercased(),
            currentVersion: Self.binaryVersion,
            targetVersion: target,
            phase: .drain,
            outcome: .inProgress,
            reason: "soft_drain_timeout",
            attempt: 1,
            inflightRequests: snapshot.requestsInFlight,
            extraMetadata: Self.downgradeDirectionMetadata(target: target)
        ))
        let hardDrained = await providerStatus.waitUntilDrained(timeoutSeconds: 30, preemptingLocal: true)
        if hardDrained {
            try await sendDrainStatus(phase: "complete")
            return true
        }
        try await sendDrainStatus(phase: autoupdateDrainExtensions ? "timeout_skipped" : "complete")
        return false
    }

    private func autoupdateLocalDrain(target: String) async -> Bool {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopHeartbeatWatchdog()
        await providerStatus.setState(.draining, reason: "autoupdate_to_\(target)")
        let softDrained = await providerStatus.waitUntilDrained(timeoutSeconds: 120, preemptingLocal: true)
        if softDrained {
            return true
        }
        let snapshot = await providerStatus.snapshot()
        await AutoUpdateEventStore.shared.record(AutoUpdateEvent(
            updateID: UUID().uuidString.lowercased(),
            currentVersion: Self.binaryVersion,
            targetVersion: target,
            phase: .drain,
            outcome: .inProgress,
            reason: "soft_drain_timeout",
            attempt: 1,
            inflightRequests: snapshot.requestsInFlight
        ))
        let hardDrained = await providerStatus.waitUntilDrained(timeoutSeconds: 30, preemptingLocal: true)
        if !hardDrained {
            await setReadyUnlessOperatorPaused(reason: "autoupdate_drain_timeout")
        }
        return hardDrained
    }

    func autoupdateLocalDrainForTest(target: String) async -> Bool {
        await autoupdateLocalDrain(target: target)
    }

    /// SPEC-020-R005 drain selector for the signed recovery rail. The mode is
    /// decided at DRAIN TIME from live session state — coordinator-aware only while
    /// an accepted session is still present.
    ///
    /// MEDIUM (round-3): the coordinator-aware drain can throw AFTER it has already
    /// emitted a coordinator-visible side effect (the `state_update(draining)`
    /// frame). Silently falling back to the local drain there would leave the
    /// coordinator holding a stale draining/routing view for a live accepted
    /// session (AC-V0.1-R005-4 nonconformance). So:
    /// - throw BEFORE any coordinator side effect fired → local fallback is fine
    ///   (the coordinator never saw draining);
    /// - throw AFTER a side effect fired → best-effort send a terminal ready so the
    ///   coordinator abandons the draining view, and ABORT this drain cycle (do not
    ///   swap under a half-broken coordinator view; a later re-observation retries);
    /// - if that terminal ready ALSO fails the session is genuinely dead → local
    ///   fallback is acceptable, logged.
    private func signedRecoveryDrain(target: String) async -> Bool {
        if coordinatorSessionAccepted {
            let sideEffect = CoordinatorDrainSideEffect()
            do {
                return try await autoupdateDrain(target: target, sideEffect: sideEffect)
            } catch {
                Self.keepaliveDebug("signed_recovery_coordinator_drain_fallback error=\(Self.sanitizedDiagnosticText(String(describing: error)))")
                if sideEffect.fired {
                    // round-4 MEDIUM-1: a coordinator-visible drain side effect (the
                    // draining frame) already fired. Attempt the terminal ready
                    // reconcile best-effort, but ABORT the recovery cycle regardless
                    // of whether that send succeeds — never fall through to a local
                    // drain + swap behind a partially committed coordinator drain (on
                    // a transient ready failure the coordinator can still hold the
                    // stale draining view while the swap proceeds). A later re-
                    // observation tick retries if still stuck.
                    _ = await sendCoordinatorReadyBestEffort(reason: "autoupdate_drain_aborted_partial")
                    return false
                }
            }
        }
        return await autoupdateLocalDrain(target: target)
    }

    /// Best-effort tell the coordinator the provider is ready again (used to undo a
    /// partially committed coordinator drain). Returns true if the ready frame was
    /// sent; on failure it still reconciles local state to ready and returns false.
    private func sendCoordinatorReadyBestEffort(reason: String) async -> Bool {
        do {
            try await sendStateUpdate(state: .ready, reason: reason)
            return true
        } catch {
            Self.keepaliveDebug("signed_recovery_ready_send_failed error=\(Self.sanitizedDiagnosticText(String(describing: error)))")
            await setReadyUnlessOperatorPaused(reason: reason)
            return false
        }
    }

    private func signedRecoverySendReady() async throws {
        if coordinatorSessionAccepted {
            do {
                try await sendStateUpdate(state: .ready, reason: "autoupdate_timeout_skipped_ready")
                return
            } catch {
                Self.keepaliveDebug("signed_recovery_coordinator_ready_fallback error=\(Self.sanitizedDiagnosticText(String(describing: error)))")
            }
        }
        await setReadyUnlessOperatorPaused(reason: "autoupdate_timeout_skipped_ready")
    }

    func signedRecoveryDrainForTest(target: String) async -> Bool {
        await signedRecoveryDrain(target: target)
    }

    // resetWindow=true rolls the since-last metrics window (the coordinator-
    // interval heartbeat). Intermediate keepalive heartbeats (sent on the short
    // sub-interval tick to keep the connection alive) pass resetWindow=false so
    // the since-last window stays aligned to the full coordinator interval and
    // metrics are unchanged from the prior single-heartbeat-per-interval cadence.
    private func coordinatorWireModelID(for servedModelID: String?) -> String {
        guard let servedModelID, !servedModelID.isEmpty else {
            return ""
        }
        guard let catalogModelIDForCoordinator,
              let loadedModelID,
              !loadedModelID.isEmpty,
              servedModelID == loadedModelID
        else {
            return servedModelID
        }
        return catalogModelIDForCoordinator
    }

    /// `runtimeWireModelID` is the coordinator wire identity of the model the
    /// runtime has loaded now (`coordinatorWireModelID(for:)`, so an
    /// alias-configured model resolves to its catalog id). Guaranteed modes
    /// are claimed only when that identity is the advertised `wireModelID`;
    /// a mismatch (swap in flight) claims the conservative non-guaranteed set.
    static func toolSelectionCapabilities(wireModelID: String, runtimeWireModelID: String?, runtimeSource: String?) -> [[String: Any]] {
        guard !wireModelID.isEmpty, let runtimeWireModelID else { return [] }
        let runtime = runtimeSource ?? "mlx_cache"
        return [[
            "model_id": wireModelID,
            "runtime": runtime,
            "modes": ToolSelectionPolicy.modes(
                modelID: runtimeWireModelID == wireModelID ? wireModelID : nil, runtime: runtime
            ),
            "validation": "schema-holdback-v1",
            // SPEC-018 §3.11 v0.3.3: guaranteed modes accept ordinary OpenAI
            // parameters objects, not only the strict subset. The coordinator
            // routes a non-strict schema only to a provider declaring this.
            "schema_profiles": [Self.ordinaryParametersSchemaProfile],
        ]]
    }

    static let ordinaryParametersSchemaProfile = "ordinary-parameters-v1"

    /// Implementation identity only. The coordinator separately requires a
    /// qualification for the exact provider/configuration before image routing.
    static func appendNativeVisionCapability(
        to message: inout [String: Any], snapshot: RuntimeSnapshot,
        wireModelID: String, runtimeSource: String?, configuredModelID: String? = nil
    ) {
        message.removeValue(forKey: "vision_runtime_capabilities")
        // #2016: a catalog-bound provider loads under its rate-card key and
        // advertises the catalog HF id; that mapping holds only while the
        // configured model is the loaded one (coordinatorWireModelID).
        guard runtimeSource == nil || runtimeSource == NativeVisionProfile.runtime,
              snapshot.state == .ready,
              let profile = snapshot.nativeVisionProfile,
              let snapshotModelID = snapshot.modelID,
              snapshotModelID == wireModelID || snapshotModelID == configuredModelID,
              NativeVisionProfile.supports(modelID: wireModelID),
              let hash = snapshot.modelHash, hash == profile.artifactSHA256,
              snapshot.modelHashAlgorithm == ModelArtifactIdentity.snapshotManifestV1,
              let weights = snapshot.weightsManifestSHA256,
              !wireModelID.isEmpty,
              message["model_id"] as? String == wireModelID,
              message["model_hash"] as? String == hash,
              message["model_hash_algorithm"] as? String == snapshot.modelHashAlgorithm,
              message["weights_manifest_sha256"] as? String == weights else { return }
        message["vision_runtime_capabilities"] = [[
            "model_id": wireModelID,
            "model_hash": hash,
            "model_hash_algorithm": ModelArtifactIdentity.snapshotManifestV1,
            "weights_manifest_sha256": weights,
            "processor_digest": profile.processorConfigSHA256,
            "runtime": NativeVisionProfile.runtime,
            "runtime_revision": KVBuildIdentity.mlxSwiftLMRevision,
            "media_profile": NativeVisionProfile.identifier,
        ]]
    }

    /// SPEC-051-R029: the shard group messages a head or member has to send now
    /// (registration, group heartbeat, member hello). Best effort: a failed send
    /// is retried on the next tick, and the session's own keepalive decides its fate.
    private func sendShardGroupMessages(sessionStarted: Bool) async {
        await sendShardGroupObjects(buildShardGroupMessages(sessionStarted: sessionStarted))
    }

    /// Builds the shard-group messages. This awaits the status and shard
    /// actors, so heartbeats call it while building, outside the bounded send.
    private func buildShardGroupMessages(sessionStarted: Bool) async -> [[String: Any]] {
        guard let participant = modelRuntime as? any ShardGroupCoordinatorParticipant else { return [] }
        let snapshot = await providerStatus.snapshot(resetWindow: false)
        let context = ShardCoordinatorContext(providerID: providerID, wireModelID: coordinatorWireModelID(for: snapshot.modelID))
        return await participant.shardCoordinatorMessages(context: context, sessionStarted: sessionStarted).compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
    }

    private func sendShardGroupObjects(_ objects: [[String: Any]]) async {
        for object in objects {
            do {
                try await send(object)
            } catch {
                Self.keepaliveDebug("shard_group_send_error error=\(error)")
                return
            }
        }
    }

    private func sendHeartbeat(resetWindow: Bool = true) async throws {
        try await sendBuiltHeartbeat(buildHeartbeatPayload(resetWindow: resetWindow))
    }

    /// A finished heartbeat payload handed from the build to the bounded send.
    private struct BuiltHeartbeat: @unchecked Sendable {
        let payload: [String: Any]
        /// Built with the heartbeat so the bounded send awaits only the socket.
        let shardGroupMessages: [[String: Any]]
    }

    private func buildHeartbeatPayload(resetWindow: Bool) async throws -> BuiltHeartbeat {
        let prelimSnapshot = await providerStatus.snapshot()
        let modelRuntime = topLevelRuntime(for: prelimSnapshot)
        let engineRuntimeSnapshot = await modelRuntime.currentSnapshot()
        let snapshot = await providerStatus.snapshot(resetWindow: resetWindow)
        let snapshotWireModelID = coordinatorWireModelID(for: snapshot.modelID)
        var payload: [String: Any] = [
            "type": "heartbeat",
            "status": snapshot.status.rawValue,
            "model_id": snapshotWireModelID,
            "model_params_b": snapshot.capacity.modelParamsB(modelID: snapshotWireModelID),
            "ram_gb": snapshot.capacity.ramGB,
            "max_context_tokens": snapshot.capacity.maxContextTokens,
            "max_concurrency": snapshot.capacity.maxConcurrency,
            "slots_free": snapshot.slotsFree,
            "slots_total": snapshot.slotsTotal,
            "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
            "requests_served_since_last": snapshot.requestsServedSinceLast,
            "avg_latency_ms_since_last": nullableNumber(snapshot.avgLatencyMSSinceLast),
            "throughput_tps_since_last": nullableNumber(snapshot.throughputTPSSinceLast),
            // SPEC-001 heartbeat decode telemetry (#2319): per-row decode rate
            // from the request timelines and native-MTP draft acceptance.
            // Observability only; the coordinator ignores unknown keys.
            "decode_tps_since_last": nullableNumber(snapshot.decodeTPSSinceLast),
            "native_mtp_proposed_tokens_since_last": snapshot.nativeMTPProposedTokensSinceLast,
            "native_mtp_accepted_tokens_since_last": snapshot.nativeMTPAcceptedTokensSinceLast,
        ]
        if let hardwareSummary {
            payload["hardware_summary"] = hardwareSummary
        }
        // SPEC-038 v0.3.15: the on-device CB self-check state, for the release
        // canary and operators. Absent until a self-check exists.
        payload["conversation_cache"] = await modelRuntime.conversationCacheCounters().jsonObject
        let heartbeatWireModelID = coordinatorWireModelID(for: engineRuntimeSnapshot.modelID)
        let heartbeatToolCaps = Self.toolSelectionCapabilities(
            wireModelID: heartbeatWireModelID,
            runtimeWireModelID: engineRuntimeSnapshot.modelID.map { coordinatorWireModelID(for: $0) },
            runtimeSource: runtimeSource
        )
        payload["tool_selection_capabilities"] = heartbeatToolCaps
        let heartbeatProbedReport = CapabilityProbeEvaluator.evaluateLoadedRuntime(
            wireModelID: heartbeatWireModelID,
            runtimeSource: runtimeSource,
            templateSupportsThinkingToggle: engineRuntimeSnapshot.templateSupportsThinkingToggle,
            supportsTools: !heartbeatToolCaps.isEmpty
        )
        if let probedWire = Self.probedCapabilitiesWire(
            wireModelID: heartbeatWireModelID,
            runtimeSource: runtimeSource,
            report: heartbeatProbedReport
        ) {
            payload["probed_capabilities"] = probedWire
        }
        payload["verification_tier"] = Self.verificationTier(
            runtimeSource: runtimeSource,
            catalogWarmSwapInvalidated: catalogWarmSwapInvalidated
        )
        if let selfCheck = engineRuntimeSnapshot.continuousBatching?.selfCheck {
            payload["cb_self_check"] = selfCheck.jsonObject
        }
        // SPEC-001-R006: the MLX engine profile, a routing prior only. An
        // external loopback runtime already reports its class at auth.
        if !CoordinatorClient.isBYOMLoopbackRuntimeSource(runtimeSource) {
            payload["engine_profile"] = EngineProfile(
                snapshot: engineRuntimeSnapshot,
                chip: hardwareSummary?["chip"] as? String,
                ramGB: snapshot.capacity.ramGB,
                maxContextTokens: snapshot.capacity.maxContextTokens
            ).wireObject
        }
        appendRelayBlindKeyRecords(to: &payload)
        appendPrivacyKeyRecords(to: &payload)
        appendEHBPKeyConfig(to: &payload)
        var specDecodeTelemetryMatchesRuntime = true
        var specDecodeTelemetryRuntimeEligible = true
        if warmSwapEnabled {
            let runtimeSnapshot = await modelRuntime.currentSnapshot()
            let runtimeModelID = runtimeSnapshot.modelID
            let runtimeWireModelID = coordinatorWireModelID(for: runtimeModelID)
            if catalogReleaseID != nil {
                guard await catalogRuntimeMatches(runtimeSnapshot) else {
                    catalogWarmSwapInvalidated = true
                    throw CoordinatorAuthError.invalidMessage(
                        "warm-swapped model has no model-specific signed catalog admission"
                    )
                }
            }
            payload["model_id"] = runtimeWireModelID
            payload["model_params_b"] = snapshot.capacity.modelParamsB(modelID: runtimeWireModelID)
            if let modelHash = runtimeSnapshot.modelHash {
                payload["model_hash"] = modelHash
                if let algorithm = runtimeSnapshot.modelHashAlgorithm {
                    payload["model_hash_algorithm"] = algorithm
                }
            }
            if let weights = runtimeSnapshot.weightsManifestSHA256 {
                payload["weights_manifest_sha256"] = weights
                payload["weights_manifest_algorithm"] = ModelArtifactIdentity.safetensorsManifestV1
            }
            payload["loading"] = runtimeSnapshot.state == .loading || runtimeSnapshot.state == .draining
            specDecodeTelemetryMatchesRuntime = runtimeSnapshot.specDecodeGeneration == snapshot.specDecodeGeneration
            specDecodeTelemetryRuntimeEligible = runtimeSnapshot.state == .ready && runtimeSnapshot.hasTargetCompatibleDraft
        } else if let modelHash = snapshot.modelHash,
                  let algorithm = snapshot.modelHashAlgorithm {
            payload["model_hash"] = modelHash
            payload["model_hash_algorithm"] = algorithm
            if let weights = snapshot.weightsManifestSHA256 {
                payload["weights_manifest_sha256"] = weights
                payload["weights_manifest_algorithm"] = ModelArtifactIdentity.safetensorsManifestV1
            }
        }
        Self.appendNativeVisionCapability(
            to: &payload, snapshot: engineRuntimeSnapshot,
            wireModelID: coordinatorWireModelID(for: engineRuntimeSnapshot.modelID),
            runtimeSource: runtimeSource,
            configuredModelID: loadedModelID
        )
        if appConfig.publishesSpecDecodeTelemetry {
            if specDecodeTelemetryMatchesRuntime && specDecodeTelemetryRuntimeEligible {
                payload["spec_decode_enabled"] = snapshot.specDecodeEnabled
                payload["spec_decode_draft_model_id"] = snapshot.specDecodeDraftModelID ?? NSNull()
                payload["spec_decode_num_draft_tokens"] = snapshot.specDecodeNumDraftTokens ?? NSNull()
                payload["spec_decode_drafted_tokens_since_last"] = snapshot.specDecodeDraftedTokensSinceLast
                payload["spec_decode_accepted_tokens_since_last"] = snapshot.specDecodeAcceptedTokensSinceLast
                payload["spec_decode_acceptance_rate"] = nullableNumber(snapshot.specDecodeAcceptanceRate)
            } else {
                payload["spec_decode_enabled"] = false
                payload["spec_decode_draft_model_id"] = NSNull()
                payload["spec_decode_num_draft_tokens"] = NSNull()
                payload["spec_decode_drafted_tokens_since_last"] = 0
                payload["spec_decode_accepted_tokens_since_last"] = 0
                payload["spec_decode_acceptance_rate"] = NSNull()
            }
        }
        if let event = await AutoUpdateEventStore.shared.lastWireObject() {
            payload["last_autoupdate_event"] = event
        }
        // SPEC-025 §5.4 / SPEC-001 §6.15.2 (F5): supervisor telemetry, separate
        // from last_autoupdate_event and observability-only. service_instance_id
        // is always carried so the coordinator can correlate a supervisor restart
        // (which names the OLD instance) with this NEW post-restart instance.
        payload["service_instance_id"] = RouterHandler.serviceInstanceID
        if let supervisorEvent = SupervisorBeaconReader.lastWireObject() {
            payload["last_supervisor_event"] = supervisorEvent
        }
        let observedAt = Date()
        payload["safety_telemetry"] = snapshot.safetyTelemetry(
            providerID: providerID,
            modelID: payload["model_id"] as? String ?? snapshotWireModelID,
            binaryVersion: Self.binaryVersion,
            compatibilitySetID: compatibilitySetID,
            modelHash: payload["model_hash"] as? String ?? snapshot.modelHash,
            modelHashAlgorithm: payload["model_hash_algorithm"] as? String ?? snapshot.modelHashAlgorithm,
            weightsManifestSHA256: payload["weights_manifest_sha256"] as? String ?? snapshot.weightsManifestSHA256,
            observationID: UUID().uuidString.lowercased(),
            observedAt: ISO8601DateFormatter().string(from: observedAt),
            validForMS: 90_000
        )
        appendWarmModels(to: &payload, snapshot: snapshot)
        let shardGroupMessages = await buildShardGroupMessages(sessionStarted: false)
        if let heartbeatBeforeSendForTest {
            await heartbeatBeforeSendForTest()
        }
        return BuiltHeartbeat(payload: payload, shardGroupMessages: shardGroupMessages)
    }

    private func sendBuiltHeartbeat(_ built: BuiltHeartbeat) async throws {
        var payload = built.payload
        // Clamp at send time, after every await of the build: a pause accepted
        // while this heartbeat was being built must not be overtaken by a stale
        // ready/busy (#1880 audit R2).
        if operatorPaused,
           let status = payload["status"] as? String,
           status == ProviderHealthState.ready.rawValue || status == ProviderHealthState.busy.rawValue {
            payload["status"] = ProviderHealthState.unavailable.rawValue
        }
        try await send(payload)
        try await sendPrivacyKeyRotationRequestIfDue()
        await sendShardGroupObjects(built.shardGroupMessages)
    }

    /// Test seam: runs at the end of the heartbeat build, outside the bounded
    /// send timer and before the send-time pause clamp.
    private var heartbeatBeforeSendForTest: (@Sendable () async -> Void)?

    func setHeartbeatBeforeSendForTest(_ hook: (@Sendable () async -> Void)?) {
        heartbeatBeforeSendForTest = hook
    }

    private func applyAdmissionCanaryHeartbeatOverride(to payload: inout [String: Any]) throws {
        guard payload["type"] as? String == "heartbeat" else {
            return
        }
        guard let rawPath = Darwin.getenv(Self.admissionCanaryHeartbeatOverridePathEnv) else {
            return
        }
        #if DEBUG || MACPROVIDER_ADMISSION_CANARY
        try validateAdmissionCanaryOverrideCoordinator()
        let path = String(cString: rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            return
        }
        try Self.validateAdmissionCanaryOverrideFile(path: path)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override must be a JSON object")
        }
        let stringFields: Set<String> = [
            "model_id",
            "model_hash",
            "model_hash_algorithm",
            "weights_manifest_sha256",
            "weights_manifest_algorithm",
            "catalog_release_id",
            "catalog_policy_version",
            "catalog_candidate_sha256",
            "catalog_signer_key_id",
            "catalog_row_identity",
        ]
        for (key, value) in object {
            if key == "type" {
                continue
            }
            if stringFields.contains(key) {
                guard let string = value as? String,
                      !string.isEmpty,
                      string.utf8.count <= 256
                else {
                    throw CoordinatorAuthError.invalidMessage("invalid canary heartbeat override string field \(key)")
                }
                payload[key] = string
                continue
            }
            if key == "model_params_b" {
                guard let number = value as? NSNumber,
                      number.doubleValue >= 0,
                      number.doubleValue <= 10_000
                else {
                    throw CoordinatorAuthError.invalidMessage("invalid canary heartbeat override model_params_b")
                }
                payload[key] = number.doubleValue
                continue
            }
            throw CoordinatorAuthError.invalidMessage("unsupported canary heartbeat override field \(key)")
        }
        payload["type"] = "heartbeat"
        if var safetyTelemetry = payload["safety_telemetry"] as? [String: Any] {
            safetyTelemetry["model_id"] = payload["model_id"]
            if let modelHash = payload["model_hash"] {
                safetyTelemetry["model_hash"] = modelHash
            }
            if let modelHashAlgorithm = payload["model_hash_algorithm"] {
                safetyTelemetry["model_hash_algorithm"] = modelHashAlgorithm
            }
            if let weightsManifestSHA256 = payload["weights_manifest_sha256"] {
                safetyTelemetry["weights_manifest_sha256"] = weightsManifestSHA256
                safetyTelemetry["weights_manifest_algorithm"] = payload["weights_manifest_algorithm"] ?? ModelArtifactIdentity.safetensorsManifestV1
            }
            payload["safety_telemetry"] = safetyTelemetry
        }
        #else
        _ = rawPath
        throw CoordinatorAuthError.invalidMessage("canary heartbeat override is not available in production builds")
        #endif
    }

    private func validateAdmissionCanaryOverrideCoordinator() throws {
        guard let rawHost = coordinatorURL.host,
              let host = Self.canonicalAdmissionCanaryCoordinatorHost(rawHost),
              !host.isEmpty
        else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override requires a coordinator host")
        }
        guard !Self.productionCoordinatorHosts.contains(host) else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override refuses production coordinator host")
        }
        guard let rawExpectedHost = Darwin.getenv(Self.admissionCanaryCoordinatorHostEnv) else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override requires \(Self.admissionCanaryCoordinatorHostEnv)")
        }
        guard let expectedHost = Self.canonicalAdmissionCanaryCoordinatorHost(String(cString: rawExpectedHost)),
              expectedHost == host
        else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override coordinator host mismatch")
        }
    }

    private static func canonicalAdmissionCanaryCoordinatorHost(_ raw: String) -> String? {
        let host = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host.isEmpty ? nil : host
    }

    private static func validateAdmissionCanaryOverrideFile(path: String) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override must be a regular file")
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= 8_192 else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override file is too large")
        }
        #if os(macOS)
        let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value
        guard owner == Darwin.geteuid() else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override file must be owned by the current user")
        }
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        guard mode & 0o077 == 0 else {
            throw CoordinatorAuthError.invalidMessage("canary heartbeat override file must not be group/world accessible")
        }
        #endif
    }

    private func sendStateUpdate(state requestedState: ProviderHealthState?, reason requestedReason: String) async throws {
        // SPEC-001-R011: publishing ready ends any update drain, so local
        // admission reopens with it.
        if requestedState == .ready, !nativeMTPAdmissionRestartDraining {
            await providerStatus.reopenLocalAdmission()
        }
        var newState = requestedState
        var reason = requestedReason
        if operatorPaused, newState == .ready || newState == .busy {
            // Backstop for every caller that publishes `ready`: only
            // resumeByOperator() (which clears operatorPaused first) may lift a pause.
            newState = .unavailable
            reason = "operator_paused"
        }
        if nativeMTPAdmissionRestartDraining, newState == .ready || newState == .busy {
            // SPEC-048-R013: a new session or a finished coordinator drain must
            // not reopen routing while the provider waits to restart.
            newState = .draining
            reason = NativeMTPAdmissionPickup.drainReason
        }
        if let newState {
            await providerStatus.setState(newState, reason: reason)
        }
        await acquireStateUpdateSendPermit()
        defer { releaseStateUpdateSendPermit() }
        let snapshot = await providerStatus.snapshot()
        var payload: [String: Any] = [
            "type": "state_update",
            "state": snapshot.status.rawValue,
            "reason": reason,
            "since": ISO8601DateFormatter().string(from: Date()),
            "metrics_snapshot": [
                "slots_free": snapshot.slotsFree,
                "slots_total": snapshot.slotsTotal,
                "requests_served_since_last": snapshot.requestsServedSinceLast,
                "avg_latency_ms_since_last": nullableNumber(snapshot.avgLatencyMSSinceLast),
                "throughput_tps_since_last": nullableNumber(snapshot.throughputTPSSinceLast),
            ],
        ]
        if let event = await AutoUpdateEventStore.shared.lastWireObject() {
            payload["last_autoupdate_event"] = event
        }
        // SPEC-025 §5.4 / SPEC-001 §6.15.2 (F5): supervisor telemetry, separate
        // from last_autoupdate_event and observability-only. service_instance_id
        // is always carried so the coordinator can correlate a supervisor restart
        // (which names the OLD instance) with this NEW post-restart instance.
        payload["service_instance_id"] = RouterHandler.serviceInstanceID
        if let supervisorEvent = SupervisorBeaconReader.lastWireObject() {
            payload["last_supervisor_event"] = supervisorEvent
        }
        try await send(payload)
        await providerStatus.markRequestCapacitySnapshotPublished(
            slotsFree: snapshot.slotsFree,
            slotsTotal: snapshot.slotsTotal,
            supersedesPending: true
        )
        if coordinatorSessionAccepted {
            do {
                try await sendDiagnosticStatus(reason: reason)
            } catch {
                Self.keepaliveDebug("diagnostic_status_send_error error=\(Self.sanitizedDiagnosticText(String(describing: error)))")
            }
            do {
                try await sendNativeMTPTupleOfferIfAvailable()
            } catch {
                Self.logNativeMTPTupleOffer(
                    action: "send_failed",
                    detail: "error=\(Self.sanitizedDiagnosticText(String(describing: error)))"
                )
            }
        }
    }

    private func sendNativeMTPTupleOfferIfAvailable() async throws {
        guard coordinatorSessionAccepted,
              let assignedID = acceptedAssignedProviderID,
              !assignedID.isEmpty else {
            return
        }
        // Every suspension below can span a disconnect; nothing this call
        // records may land on a session other than the one it began on.
        let epoch = connectionEpoch
        let snapshot = await modelRuntime.currentSnapshot()
        guard connectionEpoch == epoch, coordinatorSessionAccepted else { return }
        let publishedBox = (modelRuntime as? ModelRuntime)?.nativeMTPPublishedTupleOffer
        let publishedTuple = publishedBox?.current()
        let publishedOffer: NativeMTPPublishedTupleOffer?
        if publishedTuple == nil,
           let controlProvider = modelRuntime as? any EngineControlProviding {
            publishedOffer = await controlProvider.currentNativeMTPPublishedTupleOffer()
            guard connectionEpoch == epoch, coordinatorSessionAccepted else { return }
        } else {
            publishedOffer = nil
        }
        var publishedGeneration: Int? = publishedTuple?.generation ?? publishedOffer.map { Int($0.targetGeneration) }
        var published = snapshot.nativeMTPTupleOffer ?? publishedTuple?.offer ?? publishedOffer
        if let published, let parked = nativeMTPTupleReofferGate.parked?.offer, parked != published {
            // A new load published its own tuple: the parked one is gone.
            nativeMTPTupleReofferGate.clear()
            stopNativeMTPServedBankPoll()
        }
        if published == nil,
           let due = nativeMTPTupleReofferGate.reofferDue(
            session: connectionEpoch,
            observedCoordinatorBankSHA256: observedCoordinatorNativeMTPBankSHA256
           ) {
            switch await nativeMTPTupleRestoreHandler(due) {
            case .restored:
                break
            case .revocationUnavailable:
                // Fail closed: it stays parked; a later trigger may try again.
                Self.logNativeMTPTupleOffer(action: "skipped", detail: "reason=revocation_state_unavailable")
                return
            case .gone, .revoked:
                if nativeMTPTupleReofferGate.parked?.offer == due {
                    nativeMTPTupleReofferGate.clear()
                    stopNativeMTPServedBankPoll()
                }
                Self.logNativeMTPTupleOffer(action: "skipped", detail: "reason=parked_tuple_not_restorable")
                return
            }
            nativeMTPTupleReofferGate.markRestored()
            stopNativeMTPServedBankPoll()
            published = due
            publishedGeneration = publishedBox?.current().generation ?? Int(due.targetGeneration)
            Self.logNativeMTPTupleOffer(action: "restored", detail: "target_generation=\(due.targetGeneration)")
            // The restored tuple is the runtime's published offer now; a
            // session that ended meanwhile offers it from its successor.
            guard connectionEpoch == epoch, coordinatorSessionAccepted else { return }
            lastNativeMTPTupleOfferDigest = nil
        }
        guard let offer = published else { return }
        guard let identity = nativeMTPTupleOfferWireIdentity(for: offer) else {
            Self.logNativeMTPTupleOffer(action: "skipped", detail: "reason=missing_wire_identity")
            return
        }
        let offerDigestInput = [
            identity.nativeMTPRuntimeTupleSHA256,
            offer.challengeBankSHA256,
            offer.selftestPassDigest,
            String(offer.targetGeneration),
            assignedID,
        ].joined(separator: "\n")
        let offerDigest = SHA256.hash(data: Data(offerDigestInput.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        guard offerDigest != lastNativeMTPTupleOfferDigest else { return }
        let payload = NativeMTPTupleOfferPayload(
            providerID: providerID,
            assignedID: assignedID,
            targetGeneration: offer.targetGeneration,
            providerRevision: identity.providerRevision,
            runtimeRevision: identity.runtimeRevision,
            runtimeTuple: NativeMTPRuntimeTuplePayload(
                offer.runtimeTuple,
                providerRevision: identity.providerRevision,
                runtimeRevision: identity.runtimeRevision
            ),
            nativeMTPAdmissionTupleSHA256: identity.nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: identity.servedSnapshotID,
            nativeMTPRuntimeTupleSHA256: identity.nativeMTPRuntimeTupleSHA256,
            sidecarDigest: offer.sidecarDigest,
            challengeBankReleaseID: offer.challengeBankReleaseID,
            challengeBankSHA256: offer.challengeBankSHA256,
            challengeCorpusSHA256: offer.challengeCorpusSHA256,
            selftestProfile: offer.selftestProfile,
            selftestPassDigest: offer.selftestPassDigest,
            selftestObservedAt: ISO8601DateFormatter().string(from: offer.selftestObservedAt)
        )
        // Last check, with no suspension before the send: the runtime still
        // publishes exactly this tuple at the same spec-decode generation. A
        // load or warm swap during the restore or snapshot read cleared or
        // replaced it; the stale tuple is never offered.
        if let publishedBox {
            let now = publishedBox.current()
            guard now.offer == offer, now.generation == publishedGeneration else {
                if nativeMTPTupleReofferGate.parked?.offer == offer {
                    nativeMTPTupleReofferGate.clear()
                    stopNativeMTPServedBankPoll()
                }
                Self.logNativeMTPTupleOffer(action: "skipped", detail: "reason=runtime_tuple_changed")
                return
            }
        }
        do {
            try await send(payload.wireObject)
        } catch {
            // A failed send leaves the tuple due: retry on this session with
            // a bounded backoff; a new session offers it by itself.
            if connectionEpoch == epoch, coordinatorSessionAccepted {
                scheduleNativeMTPTupleOfferRetry()
            }
            throw error
        }
        stopNativeMTPTupleOfferRetry()
        // The dedupe and the rejection key are session-scoped: a send that
        // completes after a disconnect must not suppress the new session's
        // first offer.
        guard connectionEpoch == epoch else { return }
        lastNativeMTPTupleOfferDigest = offerDigest
        lastSentNativeMTPTupleOffer = offer
        Self.logNativeMTPTupleOffer(
            action: "sent",
            detail: "target_generation=\(offer.targetGeneration) runtime_tuple_sha256=\(identity.nativeMTPRuntimeTupleSHA256)"
        )
    }

    /// SPEC-048-R016 v0.1.48 trigger 2: while a tuple waits for a re-offer,
    /// poll the coordinator's served self-test bank (60 s doubling to 15 min)
    /// and offer again once it serves the bank this provider qualified on.
    private func startNativeMTPServedBankPollIfNeeded() {
        guard nativeMTPServedBankPollTask == nil, !stopped else { return }
        nativeMTPServedBankPollGeneration &+= 1
        let generation = nativeMTPServedBankPollGeneration
        let fetchDigest = nativeMTPServedBankDigest
        let delayOverride = nativeMTPServedBankPollDelayOverrideNanoseconds
        nativeMTPServedBankPollTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let delay = delayOverride ?? NativeMTPServedBankPoll.delaySeconds(attempt: attempt) * 1_000_000_000
                try? await Task.sleep(nanoseconds: delay)
                attempt += 1
                guard !Task.isCancelled,
                      let client = self,
                      await client.nativeMTPTupleAwaitingReoffer() else {
                    break
                }
                // The fetch suspends: a poll stopped meanwhile (a new
                // session, a discarded or restored tuple) must not observe.
                if let digest = await fetchDigest(), !Task.isCancelled {
                    await client.observeCoordinatorNativeMTPChallengeBank(sha256: digest, pollGeneration: generation)
                }
            }
            await self?.nativeMTPServedBankPollEnded(generation)
        }
    }

    /// Re-attempts a tuple offer whose send failed while the session stayed
    /// accepted: 5 s doubling to 5 minutes, one task at a time, stopped by a
    /// successful send or the end of the session.
    private func scheduleNativeMTPTupleOfferRetry() {
        guard nativeMTPTupleOfferRetryTask == nil, !stopped else { return }
        let epoch = connectionEpoch
        let attempt = nativeMTPTupleOfferRetryAttempt
        nativeMTPTupleOfferRetryAttempt += 1
        let delay = nativeMTPTupleOfferRetryDelayOverrideNanoseconds
            ?? min(UInt64(5) << UInt64(min(attempt, 6)), 300) * 1_000_000_000
        nativeMTPTupleOfferRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.retryNativeMTPTupleOffer(epoch: epoch)
        }
    }

    private func retryNativeMTPTupleOffer(epoch: UInt64) async {
        nativeMTPTupleOfferRetryTask = nil
        guard connectionEpoch == epoch, coordinatorSessionAccepted else { return }
        await acquireStateUpdateSendPermit()
        defer { releaseStateUpdateSendPermit() }
        do {
            try await sendNativeMTPTupleOfferIfAvailable()
        } catch {
            Self.logNativeMTPTupleOffer(
                action: "send_failed",
                detail: "error=\(Self.sanitizedDiagnosticText(String(describing: error)))"
            )
        }
    }

    private func stopNativeMTPTupleOfferRetry() {
        nativeMTPTupleOfferRetryTask?.cancel()
        nativeMTPTupleOfferRetryTask = nil
        nativeMTPTupleOfferRetryAttempt = 0
    }

    private func stopNativeMTPServedBankPoll() {
        nativeMTPServedBankPollTask?.cancel()
        nativeMTPServedBankPollTask = nil
        nativeMTPServedBankPollGeneration &+= 1
    }

    private func nativeMTPServedBankPollEnded(_ generation: UInt64) {
        guard generation == nativeMTPServedBankPollGeneration else { return }
        nativeMTPServedBankPollTask = nil
    }

    private func nativeMTPTupleAwaitingReoffer() -> Bool {
        nativeMTPTupleReofferGate.awaitingReoffer
    }

    private func observeCoordinatorNativeMTPChallengeBank(sha256: String, pollGeneration: UInt64) async {
        guard pollGeneration == nativeMTPServedBankPollGeneration else { return }
        await observeCoordinatorNativeMTPChallengeBank(sha256: sha256)
    }

    private func observeCoordinatorNativeMTPChallengeBank(sha256: String) async {
        guard sha256 != observedCoordinatorNativeMTPBankSHA256 else { return }
        observedCoordinatorNativeMTPBankSHA256 = sha256
        await offerNativeMTPTupleOnCurrentSession()
    }

    private func offerNativeMTPTupleOnCurrentSession() async {
        guard coordinatorSessionAccepted, nativeMTPTupleReofferGate.awaitingReoffer else { return }
        await acquireStateUpdateSendPermit()
        defer { releaseStateUpdateSendPermit() }
        do {
            try await sendNativeMTPTupleOfferIfAvailable()
        } catch {
            Self.logNativeMTPTupleOffer(
                action: "send_failed",
                detail: "error=\(Self.sanitizedDiagnosticText(String(describing: error)))"
            )
        }
    }

    private func registerNativeMTPParkedTupleDiscardHandlerIfNeeded() async {
        guard !nativeMTPParkedTupleDiscardHandlerRegistered,
              let runtime = modelRuntime as? any EngineControlProviding else { return }
        nativeMTPParkedTupleDiscardHandlerRegistered = true
        await runtime.setNativeMTPParkedTupleDiscardHandler { [weak self] offer in
            await self?.nativeMTPParkedTupleDiscarded(offer)
        }
    }

    /// The runtime discarded a parked tuple (revoked, or disabled for another
    /// reason, while it waited): drop its re-offer at once.
    func nativeMTPParkedTupleDiscarded(_ offer: NativeMTPPublishedTupleOffer) {
        nativeMTPDiscardedParkedOffer = offer
        guard nativeMTPTupleReofferGate.parked?.offer == offer else { return }
        nativeMTPTupleReofferGate.clear()
        stopNativeMTPServedBankPoll()
        Self.logNativeMTPTupleOffer(action: "discarded", detail: "reason=parked_tuple_revoked target_generation=\(offer.targetGeneration)")
    }

    func sendNativeMTPTupleOfferForTest() async throws {
        try await sendNativeMTPTupleOfferIfAvailable()
    }

    func observeCoordinatorNativeMTPChallengeBankForTest(sha256: String) async {
        await observeCoordinatorNativeMTPChallengeBank(sha256: sha256)
    }

    func setNativeMTPTupleOfferRetryDelayForTest(nanoseconds: UInt64) {
        nativeMTPTupleOfferRetryDelayOverrideNanoseconds = nanoseconds
    }

    func setNativeMTPServedBankPollDelayForTest(nanoseconds: UInt64) {
        nativeMTPServedBankPollDelayOverrideNanoseconds = nanoseconds
    }

    func nativeMTPServedBankPollTaskForTest() -> Task<Void, Never>? {
        nativeMTPServedBankPollTask
    }

    func observedCoordinatorNativeMTPBankSHA256ForTest() -> String? {
        observedCoordinatorNativeMTPBankSHA256
    }

    func nativeMTPTupleAwaitingReofferForTest() -> Bool {
        nativeMTPTupleReofferGate.awaitingReoffer
    }

    /// The tuple offer gates the coordinator's native-MTP canary (SPEC-031-R033),
    /// so its outcome is logged unconditionally rather than behind
    /// MACPROVIDER_KEEPALIVE_DEBUG. It is sent at most once per session and
    /// tuple, plus the bounded re-offers of a parked tuple (SPEC-048-R016 v0.1.48).
    private static func logNativeMTPTupleOffer(action: String, detail: String) {
        FileHandle.standardError.write(Data(nativeMTPTupleOfferLogLine(action: action, detail: detail).utf8))
    }

    static func nativeMTPTupleOfferLogLine(action: String, detail: String) -> String {
        "event=native_mtp_tuple_offer action=\(action) \(detail)\n"
    }

    private struct NativeMTPTupleOfferWireIdentity {
        let providerRevision: String
        let runtimeRevision: String
        let nativeMTPAdmissionTupleSHA256: String
        let servedSnapshotID: String
        let nativeMTPRuntimeTupleSHA256: String
    }

    private func nativeMTPTupleOfferWireIdentity(for offer: NativeMTPPublishedTupleOffer) -> NativeMTPTupleOfferWireIdentity? {
        guard let assignedID = acceptedAssignedProviderID,
              Self.isLowercaseSHA256(offer.nativeMTPAdmissionTupleSHA256),
              !offer.servedSnapshotID.isEmpty,
              offer.servedSnapshotID.utf8.count <= 128,
              !Self.containsControlCharacter(offer.servedSnapshotID),
              !assignedID.isEmpty,
              !providerID.isEmpty else {
            return nil
        }
        guard let runtimeTupleSHA256 = try? Self.nativeMTPRuntimeTupleSHA256(
            providerID: providerID,
            assignedID: assignedID,
            targetGeneration: offer.targetGeneration,
            nativeMTPAdmissionTupleSHA256: offer.nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: offer.servedSnapshotID
        ) else {
            return nil
        }
        return NativeMTPTupleOfferWireIdentity(
            providerRevision: offer.providerRevision,
            runtimeRevision: offer.runtimeRevision,
            nativeMTPAdmissionTupleSHA256: offer.nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: offer.servedSnapshotID,
            nativeMTPRuntimeTupleSHA256: runtimeTupleSHA256
        )
    }

    private func sendStateUpdate(transition: RequestCapacityTransitionSnapshot, generation: Int) async throws {
        await acquireStateUpdateSendPermit()
        defer { releaseStateUpdateSendPermit() }
        if let latestTransition = latestCoalescedRequestCapacityTransition,
           latestTransition.sequence > transition.sequence {
            return
        }
        var payload: [String: Any] = [:]
        if let event = await AutoUpdateEventStore.shared.lastWireObject() {
            payload["last_autoupdate_event"] = event
        }
        payload["service_instance_id"] = RouterHandler.serviceInstanceID
        if let supervisorEvent = SupervisorBeaconReader.lastWireObject() {
            payload["last_supervisor_event"] = supervisorEvent
        }
        if let latestTransition = latestCoalescedRequestCapacityTransition,
           latestTransition.sequence > transition.sequence {
            return
        }
        let finalSnapshot = await providerStatus.snapshot()
        guard !operatorPaused,
              finalSnapshot.status == .ready || finalSnapshot.status == .busy else {
            return
        }
        let wireSlotsFree = finalSnapshot.slotsFree
        let wireSlotsTotal = finalSnapshot.slotsTotal
        let wireState: ProviderHealthState = wireSlotsFree > 0 ? .ready : .busy
        let wireReason: String = finalSnapshot.thermallyThrottled
            ? "thermal_throttled"
            : (wireSlotsFree > 0 ? "request_capacity_available" : "request_capacity_full")
        payload["type"] = "state_update"
        payload["state"] = wireState.rawValue
        payload["reason"] = wireReason
        payload["since"] = ISO8601DateFormatter().string(from: transition.observedAt)
        payload["metrics_snapshot"] = [
            "slots_free": wireSlotsFree,
            "slots_total": wireSlotsTotal,
            "requests_served_since_last": transition.requestsServedSinceLast,
            "avg_latency_ms_since_last": nullableNumber(transition.avgLatencyMSSinceLast),
            "throughput_tps_since_last": nullableNumber(transition.throughputTPSSinceLast),
        ]
        guard generation == requestCapacityTransitionGeneration,
              coordinatorSessionAccepted,
              !stopped,
              !operatorPaused,
              finalSnapshot.status == .ready || finalSnapshot.status == .busy
        else { return }
        try await sendCapacityStateUpdateBounded(payload)
        guard generation == requestCapacityTransitionGeneration,
              coordinatorSessionAccepted,
              !stopped
        else { return }
        await providerStatus.markRequestCapacitySnapshotPublished(
            slotsFree: wireSlotsFree,
            slotsTotal: wireSlotsTotal
        )
    }

    private func sendCapacityStateUpdateBounded(_ payload: sending [String: Any]) async throws {
        var preparedPayload = payload
        try applyAdmissionCanaryHeartbeatOverride(to: &preparedPayload)
        if let sendOverride {
            try await sendOverride(preparedPayload)
            return
        }
        guard let socketRef = webSocket else { throw CancellationError() }
        let data = try JSONSerialization.data(withJSONObject: preparedPayload, options: [.withoutEscapingSlashes])
        let text = String(decoding: data, as: UTF8.self)
        let message = URLSessionWebSocketTask.Message.string(text)
        if let type = preparedPayload["type"] as? String {
            Self.keepaliveDebug("ws_send type=\(type) bytes=\(text.utf8.count)")
        }
        let timeoutNanoseconds = capacityStateUpdateSendTimeoutNanoseconds
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let wsSendStart = clockMonotonicMicros()
                try await socketRef.send(message)
                EgressPerfTraceKey.current?.recordWSSend(durationMicros: clockMonotonicMicros() &- wsSendStart)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                socketRef.cancel(with: .goingAway, reason: nil)
                let timeoutSeconds = Double(timeoutNanoseconds) / 1_000_000_000
                throw CoordinatorCapacityStateUpdateTimeout(timeoutSeconds: timeoutSeconds)
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func sendDrainStatus(phase: String) async throws {
        let snapshot = await providerStatus.snapshot()
        try await send([
            "type": "drain_status",
            "phase": phase,
            "inflight_requests": snapshot.requestsInFlight,
            "estimated_drain_seconds": 0,
        ])
    }

    private func sendNAK(inReplyTo: String, code: String, message: String) async throws {
        try await send([
            "type": "nak",
            "in_reply_to": inReplyTo,
            "error": [
                "code": code,
                "message": message,
            ],
        ])
    }

    // MARK: - SE Liveness Challenge (Phase 1, Track P1-C)

    private func handleSELivenessChallenge(_ dict: [String: Any]) async throws {
        guard
            let nonce = dict["nonce"] as? String,
            let timestamp = dict["timestamp"] as? String,
            !nonce.isEmpty
        else {
            print("WARN se_liveness_challenge missing nonce or timestamp — ignoring")
            return
        }

        // Lazily load the SE identity on arm64; use injected signer in tests.
        if seLivenessSigner == nil {
            if privacyLabIdentityScope != nil {
                print("WARN SE liveness challenge received without scoped privacy SE signer — ignoring")
                return
            }
            #if arch(arm64)
            if let seIdentity = try? SecureEnclaveIdentity.loadOrCreate() {
                seLivenessSigner = seIdentity
            } else {
                print("WARN SE liveness challenge received but SecureEnclaveIdentity unavailable — ignoring")
                return
            }
            #else
            print("WARN SE liveness challenge received on non-arm64 — ignoring")
            return
            #endif
        }

        guard let signer = seLivenessSigner else { return }

        let message = (nonce + timestamp).data(using: .utf8)!
        let signature: Data
        do {
            signature = try signer.sign(message)
        } catch {
            print("ERROR SE liveness signing failed: \(error.localizedDescription)")
            return
        }

        try await send([
            "type": "se_liveness_response",
            "version": 1,
            "nonce": nonce,
            "timestamp": timestamp,
            "public_key": signer.publicKeyBase64,
            "signature": signature.base64EncodedString(),
        ])
        print("se_liveness_response sent (nonce prefix: \(nonce.prefix(8))…)")
    }

    func authInitialMessage(
        attempt: Tier2AuthAttempt,
        providerReceiptPublicKeyOverride: String? = nil
    ) async -> [String: Any] {
        lastAdmissionProofPublicKey = nil
        let snapshot = await providerStatus.snapshot()
        let modelRuntime = topLevelRuntime(for: snapshot)
        // Issue #203: when warm-swap is enabled, the authoritative
        // post-swap model metadata lives in `ModelRuntime.currentSnapshot()`,
        // not in `ProviderStatus` (which carries boot-time / pre-swap
        // values that drift). helloMessage already routes through the
        // runtime snapshot; authInitialMessage (v2 auth) historically
        // missed this, so a reconnect AFTER a completed warm-swap
        // re-admitted the provider with the STALE pre-swap model_id
        // until the next regular heartbeat corrected it. Coordinator
        // routing decisions in that window used the wrong metadata.
        // Fix: source modelID + modelHash from the same place
        // helloMessage does.
        let wireModelID: String
        let resolvedModelHash: String?
        let resolvedModelHashAlgorithm: String?
        let resolvedWeightsManifestSHA256: String?
        if warmSwapEnabled {
            let runtimeSnapshot = await modelRuntime.currentSnapshot()
            wireModelID = coordinatorWireModelID(for: runtimeSnapshot.modelID)
            resolvedModelHash = runtimeSnapshot.modelHash
            resolvedModelHashAlgorithm = runtimeSnapshot.modelHashAlgorithm
            resolvedWeightsManifestSHA256 = runtimeSnapshot.weightsManifestSHA256
        } else {
            wireModelID = coordinatorWireModelID(for: snapshot.modelID)
            resolvedModelHash = snapshot.modelHash
            resolvedModelHashAlgorithm = snapshot.modelHashAlgorithm
            resolvedWeightsManifestSHA256 = snapshot.weightsManifestSHA256
        }
        var message: [String: Any] = [
            "type": "auth_request",
            "version": 2,
            "stage": "initial",
            "provider_id": providerID,
            "hostname": Host.current().localizedName ?? "unknown",
            "model_id": wireModelID,
            "model_params_b": snapshot.capacity.modelParamsB(modelID: wireModelID),
            "ram_gb": snapshot.capacity.ramGB,
            "max_context_tokens": snapshot.capacity.maxContextTokens,
            "max_concurrency": snapshot.capacity.maxConcurrency,
            "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
            "binary_version": Self.binaryVersion,
            "provider_ecdh_public_key": attempt.publicKeyBase64URL,
            "tier2_capabilities": [
                "encrypted_leg": true,
                "attestation": true,
                "aead_suites": [Tier2ProviderSession.aeadSuite],
                "response_chunk_plaintext_envelope": true,
                "in_band_aead_rekey_v1": true,
                // SPEC-001 v1.9.21: this build holds its session through
                // buyer_serving_hold=catalog_material_missing.
                "catalog_material_hold_v1": true,
                // SPEC-001-R005: this build signs the SPEC-015 §N.13
                // relay-blind-settlement-v1 receipt.
                "relay_blind_settlement_receipt_v1": true,
                // SPEC-036 FR-21: this runtime runs teacher-forced scoring jobs.
                ComputeScoreProtocol.capability: computeScoreExecutor != nil,
                // SPEC-001-R012: the largest coordinator-to-provider message
                // this session's WebSocket accepts.
                "ws_max_message_bytes": coordinatorWebSocketMaximumMessageBytes,
            ],
        ]
        if await advertisesFleetCacheProtocol() {
            message["fleet_cache_protocol"] = 1
        }
        // SPEC-036 FR-26: a scorer-only session says so, so the coordinator
        // never routes it buyer traffic.
        if computeScoreReference {
            var capabilities = message["tier2_capabilities"] as? [String: Any] ?? [:]
            capabilities[ComputeScoreProtocol.referenceCapability] = true
            message["tier2_capabilities"] = capabilities
        }
        // SPEC-051-R029: a shard group head or member says so in its capabilities.
        if let participant = modelRuntime as? any ShardGroupCoordinatorParticipant {
            var capabilities = message["tier2_capabilities"] as? [String: Any] ?? [:]
            capabilities[participant.shardCapability] = true
            message["tier2_capabilities"] = capabilities
        }
        let resolvedCatalog: [String]
        do {
            resolvedCatalog = try SupportedModels.validate(
                model: wireModelID,
                supportedModels: supportedModels
            )
        } catch {
            resolvedCatalog = [wireModelID]
        }
        message["supported_models"] = resolvedCatalog
        warmModelsSessionModels = resolvedCatalog
        appendRelayBlindKeyRecords(to: &message)
        appendPrivacyKeyRecords(to: &message)
        appendEHBPKeyConfig(to: &message)
        if publishesSupportedModels {
            message["publishes_supported_models"] = true
        }
        appendCatalogAdmissionMetadata(to: &message, wireModelID: wireModelID)
        let receiptPublicKey = providerReceiptPublicKeyOverride ?? providerReceiptPublicKey
        if let receiptPublicKey, !receiptPublicKey.isEmpty {
            message["provider_receipt_public_key"] = receiptPublicKey
        }
        if let providerAdmissionPublicKey, !providerAdmissionPublicKey.isEmpty,
           !credentialBootstrap {
            message["provider_admission_public_key"] = providerAdmissionPublicKey
        }
        if let providerAdmissionNextPublicKey, !providerAdmissionNextPublicKey.isEmpty,
           !credentialBootstrap {
            message["provider_admission_next_public_key"] = providerAdmissionNextPublicKey
        }
        if providerAdmissionRecovery, !credentialBootstrap {
            message["provider_admission_recovery"] = true
        }
        if let compatibilitySetID {
            message["compatibility_set_id"] = compatibilitySetID
        }
        let authRuntimeSnapshot = await modelRuntime.currentSnapshot()
        let authToolCaps = Self.toolSelectionCapabilities(
            wireModelID: wireModelID, runtimeWireModelID: authRuntimeSnapshot.modelID.map { coordinatorWireModelID(for: $0) },
            runtimeSource: runtimeSource
        )
        message["tool_selection_capabilities"] = authToolCaps
        let authProbedReport = authRuntimeSnapshot.modelID.flatMap { _ in
            CapabilityProbeEvaluator.evaluateLoadedRuntime(
                wireModelID: wireModelID,
                runtimeSource: runtimeSource,
                templateSupportsThinkingToggle: authRuntimeSnapshot.templateSupportsThinkingToggle,
                supportsTools: !authToolCaps.isEmpty
            )
        }
        if let probedWire = Self.probedCapabilitiesWire(
            wireModelID: wireModelID,
            runtimeSource: runtimeSource,
            report: authProbedReport
        ) {
            message["probed_capabilities"] = probedWire
        }
        message["verification_tier"] = Self.verificationTier(
            runtimeSource: runtimeSource,
            catalogWarmSwapInvalidated: catalogWarmSwapInvalidated
        )
        // SPEC-047 v0.1.6 auth `runtime_source` (#1690 M6): the WS-tunneled
        // session must declare its SPEC-046 loopback adapter exactly as the
        // legacy hello does, or the coordinator records it as a native session
        // (no FR-HG8 sandbox, and no SPEC-042-R004 runtime-allowlist binding).
        if let runtimeSource {
            message["runtime_source"] = runtimeSource
        }
        if let endpointURL {
            message["endpoint_url"] = endpointURL
        }
        if let modelHash = resolvedModelHash {
            message["model_hash"] = modelHash
            if let resolvedModelHashAlgorithm {
                message["model_hash_algorithm"] = resolvedModelHashAlgorithm
            }
        }
        if let resolvedWeightsManifestSHA256 {
            message["weights_manifest_sha256"] = resolvedWeightsManifestSHA256
            message["weights_manifest_algorithm"] = ModelArtifactIdentity.safetensorsManifestV1
        }
        if credentialBootstrap {
            message["credential_bootstrap"] = true
            if let bootstrapReferralCode {
                message["referral_code"] = bootstrapReferralCode
            }
        }
        let visionSnapshot = await modelRuntime.currentSnapshot()
        Self.appendNativeVisionCapability(
            to: &message, snapshot: visionSnapshot,
            wireModelID: coordinatorWireModelID(for: visionSnapshot.modelID),
            runtimeSource: runtimeSource,
            configuredModelID: loadedModelID
        )
        appendWarmModels(to: &message, snapshot: snapshot)
        return message
    }

    private func trustedPoolCapableInitialMessage(_ message: [String: Any]) -> [String: Any] {
        var message = message
        var capabilities = message["tier2_capabilities"] as? [String: Any] ?? [:]
        capabilities["trusted_pool_v1"] = true
        message["tier2_capabilities"] = capabilities
        return message
    }

    private func appendCatalogAdmissionMetadata(to message: inout [String: Any], wireModelID: String) {
        adoptPendingCatalogEnvelope()
        let catalogWireModelID = catalogModelIDForCoordinator ?? loadedModelID ?? ""
        guard !catalogWarmSwapInvalidated, wireModelID == catalogWireModelID else { return }
        if let catalogReleaseID { message["catalog_release_id"] = catalogReleaseID }
        if let catalogPolicyVersion { message["catalog_policy_version"] = catalogPolicyVersion }
        if let catalogCandidateSHA256 { message["catalog_candidate_sha256"] = catalogCandidateSHA256 }
        if let catalogSignerKeyID { message["catalog_signer_key_id"] = catalogSignerKeyID }
        if let catalogRowIdentity { message["catalog_row_identity"] = catalogRowIdentity }
    }

    private func advertisesFleetCacheProtocol() async -> Bool {
        guard let runtime = modelRuntime as? any EngineControlProviding else { return false }
        if modelRuntime is RemoteEngineRuntime {
            return await runtime.isFleetCachePurgeReady()
        }
        guard localFleetConversationCacheAuthority.isAvailable else { return false }
        return await runtime.isFleetCachePurgeReady()
    }

    func helloMessage() async -> [String: Any] {
        let snapshot = await providerStatus.snapshot()
        let modelRuntime = topLevelRuntime(for: snapshot)
        // A hello declares no supported_models: its session serves the
        // top-level model alone.
        warmModelsSessionModels = []
        var message: [String: Any] = [
            "type": "hello",
            "version": 1,
            "tier": 1,
            "provider_id": providerID,
            "hostname": Host.current().localizedName ?? "unknown",
            "model_id": snapshot.modelID ?? "",
            "model_params_b": snapshot.capacity.modelParamsB(modelID: snapshot.modelID),
            "ram_gb": snapshot.capacity.ramGB,
            "max_context_tokens": snapshot.capacity.maxContextTokens,
            "max_concurrency": snapshot.capacity.maxConcurrency,
            "throughput_tps_estimate": snapshot.capacity.throughputTPSEstimate,
            "binary_version": Self.binaryVersion,
            "attestation": NSNull(),
        ]
        if await advertisesFleetCacheProtocol() {
            message["fleet_cache_protocol"] = 1
        }
        if let endpointURL {
            message["endpoint_url"] = endpointURL
        }
        let wireModelIDForHello: String
        let hashForHello: String?
        let hashAlgorithmForHello: String?
        let weightsManifestForHello: String?
        if warmSwapEnabled {
            let runtimeSnapshot = await modelRuntime.currentSnapshot()
            wireModelIDForHello = coordinatorWireModelID(for: runtimeSnapshot.modelID)
            hashForHello = runtimeSnapshot.modelHash
            hashAlgorithmForHello = runtimeSnapshot.modelHashAlgorithm
            weightsManifestForHello = runtimeSnapshot.weightsManifestSHA256
            if catalogReleaseID != nil,
               await catalogRuntimeMatches(runtimeSnapshot) == false {
                catalogWarmSwapInvalidated = true
            }
        } else {
            wireModelIDForHello = coordinatorWireModelID(for: snapshot.modelID)
            hashForHello = snapshot.modelHash
            hashAlgorithmForHello = snapshot.modelHashAlgorithm
            weightsManifestForHello = snapshot.weightsManifestSHA256
        }
        message["model_id"] = wireModelIDForHello
        message["model_params_b"] = snapshot.capacity.modelParamsB(modelID: wireModelIDForHello)
        if let hashForHello {
            message["model_hash"] = hashForHello
            if let hashAlgorithmForHello {
                message["model_hash_algorithm"] = hashAlgorithmForHello
            }
        }
        if let weightsManifestForHello {
            message["weights_manifest_sha256"] = weightsManifestForHello
            message["weights_manifest_algorithm"] = ModelArtifactIdentity.safetensorsManifestV1
        }
        let helloRuntimeSnapshot = await modelRuntime.currentSnapshot()
        let helloToolCaps = Self.toolSelectionCapabilities(
            wireModelID: wireModelIDForHello, runtimeWireModelID: helloRuntimeSnapshot.modelID.map { coordinatorWireModelID(for: $0) },
            runtimeSource: runtimeSource
        )
        message["tool_selection_capabilities"] = helloToolCaps
        let helloProbedReport = helloRuntimeSnapshot.modelID.flatMap { _ in
            CapabilityProbeEvaluator.evaluateLoadedRuntime(
                wireModelID: wireModelIDForHello,
                runtimeSource: runtimeSource,
                templateSupportsThinkingToggle: helloRuntimeSnapshot.templateSupportsThinkingToggle,
                supportsTools: !helloToolCaps.isEmpty
            )
        }
        if let probedWire = Self.probedCapabilitiesWire(
            wireModelID: wireModelIDForHello,
            runtimeSource: runtimeSource,
            report: helloProbedReport
        ) {
            message["probed_capabilities"] = probedWire
        }
        message["verification_tier"] = Self.verificationTier(
            runtimeSource: runtimeSource,
            catalogWarmSwapInvalidated: catalogWarmSwapInvalidated
        )
        appendCatalogAdmissionMetadata(to: &message, wireModelID: wireModelIDForHello)
        if let compatibilitySetID {
            message["compatibility_set_id"] = compatibilitySetID
        }
        // NEW (#1569): non-MLX serving runtimes declare their SPEC-046 loopback
        // adapter so the coordinator can admit them as route-excluded sandbox
        // sessions. Omitted for the MLX path (back-compat: no new wire field).
        if let runtimeSource {
            message["runtime_source"] = runtimeSource
        }
        appendPrivacyKeyRecords(to: &message)
        appendEHBPKeyConfig(to: &message)
        let visionSnapshot = await modelRuntime.currentSnapshot()
        Self.appendNativeVisionCapability(
            to: &message, snapshot: visionSnapshot,
            wireModelID: coordinatorWireModelID(for: visionSnapshot.modelID),
            runtimeSource: runtimeSource,
            configuredModelID: loadedModelID
        )
        appendWarmModels(to: &message, snapshot: snapshot)
        return message
    }

    /// SPEC-001-R016: `warm_models` beside the top-level fields, which keep
    /// describing the primary and take the primary entry's values
    /// (`WarmModelsWire.attach`). Absent without a warm set, so a provider
    /// with none sends exactly today's message; a coordinator that predates
    /// the field ignores the unknown key.
    private func appendWarmModels(to message: inout [String: Any], snapshot: ProviderSnapshot) {
        guard let warmModels else { return }
        WarmModelsWire.attach(
            to: &message,
            primarySlotsTotal: snapshot.slotsTotal,
            primarySlotsFree: snapshot.slotsFree,
            primaryMemberKey: snapshot.primaryWarmMemberKey,
            views: warmModels.views.value,
            sessionModels: warmModelsSessionModels,
            contention: warmSetContention()
        )
    }

    /// Privacy mode never also advertises those keys as `relay_blind_key_records`.
    private func appendRelayBlindKeyRecords(to message: inout [String: Any]) {
        guard !appConfig.privacyClassBeta,
              let relayBlindRuntime,
              let records = try? relayBlindRuntime.advertisedRecords() else {
            return
        }
        message["relay_blind_key_records"] = records.map(\.wireObject)
    }

    /// Nil from the responder omits the field. An empty array is sent as an empty advertisement.
    /// The SPEC-049 §4.10 enrollment claim rides beside a non-empty advertisement only.
    private func appendPrivacyKeyRecords(to message: inout [String: Any]) {
        guard appConfig.privacyClassBeta,
              let privacyPostureResponder,
              let records = privacyPostureResponder.privacyKeyRecords() else {
            return
        }
        message["privacy_key_records"] = records
        if !records.isEmpty, let claim = privacyPostureResponder.enrollmentClaim() {
            message["privacy_enrollment"] = claim
        }
    }

    private func appendEHBPKeyConfig(to message: inout [String: Any]) {
        message["ehbp_key_config"] = ehbpIdentity.configBytes.base64EncodedString()
        message["ehbp_key_id"] = ehbpIdentity.keyFingerprint
    }

    /// Production SE failure exits. `CoordinatorClient.init` returning nil does not stop `serve`.
    private static func loadPrivacySEIdentity(scope: PrivacyLabIdentityScope? = nil) -> (signer: any SEBlobSigner, backend: String) {
        #if arch(arm64)
        do {
            let identity = try SecureEnclaveIdentity.loadOrCreate(
                label: scope?.secureEnclaveLabel,
                quiet: true,
                fileBackedURL: scope?.secureEnclaveFileURL
            )
            return (identity, identity.backendName)
        } catch {
            FileHandle.standardError.write(Data("FATAL privacy_class_se_identity_failed\n".utf8))
            Darwin.exit(78)
        }
        #else
        FileHandle.standardError.write(Data("FATAL privacy_class_se_identity_failed\n".utf8))
        Darwin.exit(78)
        #endif
    }

    private static func labScopedLivenessSigner(
        privacySigner: any SEBlobSigner,
        explicitLivenessSigner: (any SELivenessSigning)?,
        scope: PrivacyLabIdentityScope?
    ) -> (any SELivenessSigning)? {
        guard scope != nil else { return explicitLivenessSigner }
        let expected = privacySigner.publicKeyRaw.base64EncodedString()
        if let explicitLivenessSigner {
            return explicitLivenessSigner.publicKeyBase64 == expected ? explicitLivenessSigner : nil
        }
        guard let shared = privacySigner as? any SELivenessSigning,
              shared.publicKeyBase64 == expected else {
            return nil
        }
        return shared
    }

    private static func privacySEBackend(_ signer: any SEBlobSigner) -> String {
        #if arch(arm64)
        if let identity = signer as? SecureEnclaveIdentity {
            return identity.backendName
        }
        #endif
        return PrivacyClassConstants.seBackendFile
    }

    private func handlePrivacyPostureChallenge(_ dict: [String: Any]) async throws {
        guard appConfig.privacyClassBeta, let privacyPostureResponder else { return }
        guard coordinatorSessionAccepted,
              let assigned = acceptedAssignedProviderID,
              !assigned.isEmpty else {
            return
        }
        let reply: PrivacyPostureReply?
        do {
            reply = try privacyPostureResponder.respondWithCodeBound(to: dict, assignedSession: assigned)
        } catch {
            return
        }
        guard let reply else { return }
        // Without a Malibu.app attestor the posture goes out at once, alone,
        // and stays device-bound (the CLI-only install).
        let attestors = privacyCodeBoundAttestors.filter(\.mayBeAvailable)
        guard !attestors.isEmpty else {
            try await send(reply.response)
            try await sendPrivacyKeyRotationRequestIfDue()
            return
        }
        // SPEC-049-R035 item 4: ask each attestor channel in turn, off the
        // receive loop (each may take up to 3 s), then send the evidence
        // immediately before the posture. Without evidence the posture goes alone.
        guard let response = try? JSONSerialization.data(withJSONObject: reply.response, options: [.withoutEscapingSlashes]) else {
            return
        }
        let request = reply.codeBoundRequest
        let socket = webSocket
        Task { [weak self] in
            var evidence: [Data] = []
            for attestor in attestors {
                if let message = await PrivacyCodeBoundEvidence.fetch(request: request, attestor: attestor) {
                    evidence.append(message)
                }
            }
            await self?.sendPrivacyPosture(response, evidence: evidence, assignedSession: assigned, socket: socket)
        }
    }

    /// Sends the evidence and the posture back to back on the connection
    /// and session that were challenged. Both are re-checked before each
    /// frame, because a reconnect can happen while a send is suspended; a
    /// connection that changed gets nothing.
    private func sendPrivacyPosture(_ response: Data, evidence: [Data], assignedSession: String, socket: ProviderWebSocketTask?) async {
        func stillChallenged() -> Bool {
            coordinatorSessionAccepted && acceptedAssignedProviderID == assignedSession && webSocket === socket
        }
        guard stillChallenged(), let posture = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any] else {
            return
        }
        for encoded in evidence {
            guard let message = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else { continue }
            try? await send(message)
            guard stillChallenged() else { return }
        }
        try? await send(posture)
        try? await sendPrivacyKeyRotationRequestIfDue()
    }

    /// SPEC-049-R031: offers a staged identity key after session accept, a
    /// posture, or a heartbeat, at most once per rotation interval, until a
    /// rotation is promoted. A coordinator without rotation ignores it.
    private func sendPrivacyKeyRotationRequestIfDue() async throws {
        guard appConfig.privacyClassBeta, let privacyPostureResponder, coordinatorSessionAccepted,
              let request = privacyPostureResponder.rotationRequest() else {
            return
        }
        try await send(request)
    }

    private func handlePrivacyKeyRotationChallenge(_ dict: [String: Any]) async throws {
        guard appConfig.privacyClassBeta, let privacyPostureResponder,
              coordinatorSessionAccepted,
              let assigned = acceptedAssignedProviderID,
              !assigned.isEmpty else {
            return
        }
        let message: [String: Any]?
        do {
            message = try privacyPostureResponder.respondToRotation(challenge: dict, assignedSession: assigned)
        } catch {
            return
        }
        guard let message else { return }
        try await send(message)
    }

    private func handlePrivacyKeyRotationResult(_ dict: [String: Any]) async throws {
        guard appConfig.privacyClassBeta, let privacyPostureResponder else { return }
        let promoted: Bool
        do {
            promoted = try privacyPostureResponder.applyRotationResult(dict)
        } catch {
            FileHandle.standardError.write(Data("privacy_class identity_rotation_failed\n".utf8))
            return
        }
        let reason = (dict["reason"] as? String).map { String($0.filter { $0.isASCII && ($0.isLetter || $0 == "_") }.prefix(48)) } ?? ""
        guard promoted else {
            FileHandle.standardError.write(Data("privacy_class identity_rotation_not_accepted reason=\(reason)\n".utf8))
            return
        }
        FileHandle.standardError.write(Data("privacy_class identity_rotated\n".utf8))
        // Re-advertise under the new identity now; the coordinator challenges
        // the changed key set immediately (SPEC-049-R005).
        try await sendHeartbeatBounded(resetWindow: false)
    }

    /// Runs the injected refresher at most once per minimum interval and stages
    /// a new envelope for the next hello only when it is complete, differs from
    /// the advertised document, still names the loaded artifact, and keeps the
    /// advertised row identity. Row identity binds the gate fields and the
    /// structured policy digest, so a policy change on the same weights still
    /// needs a restart (SPEC-023-R010). Returns whether an envelope was staged.
    /// A hello_ack accept re-hellos at once with a staged envelope
    /// (`acceptCoordinatorSession`); other triggers leave it for the next hello.
    @discardableResult
    private func refreshCatalogEnvelopeIfDue(trigger: String) async -> Bool {
        guard let catalogEnvelopeRefresher,
              let previousReleaseID = catalogReleaseID,
              !catalogWarmSwapInvalidated
        else {
            return false
        }
        let now = Date()
        if let lastCatalogEnvelopeRefreshAt,
           now.timeIntervalSince(lastCatalogEnvelopeRefreshAt) < catalogEnvelopeRefreshMinimumInterval {
            return false
        }
        lastCatalogEnvelopeRefreshAt = now
        let refreshed = await catalogEnvelopeRefresher()
        let outcome: String
        var servesLoadedModel = false
        if let refreshed {
            let fields = [
                refreshed.releaseID,
                refreshed.policyVersion,
                refreshed.candidateSHA256,
                refreshed.signerKeyID,
                refreshed.rowIdentity,
            ]
            let loadedModelSHA256 = catalogModelSHA256?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            servesLoadedModel = !fields.contains(where: \.isEmpty)
                && loadedModelSHA256 != nil
                && refreshed.modelSHA256.lowercased() == loadedModelSHA256
            if fields.contains(where: \.isEmpty) {
                outcome = "incomplete_envelope"
            } else if loadedModelSHA256 == nil
                || refreshed.modelSHA256.lowercased() != loadedModelSHA256
                || refreshed.rowIdentity.lowercased() != catalogRowIdentity?.lowercased() {
                outcome = "row_changed_restart_required"
            } else if refreshed.candidateSHA256 == (pendingCatalogEnvelope?.candidateSHA256 ?? catalogCandidateSHA256),
                      refreshed.signerKeyID == (pendingCatalogEnvelope?.signerKeyID ?? catalogSignerKeyID) {
                outcome = "unchanged"
            } else {
                pendingCatalogEnvelope = refreshed
                outcome = "adopted_next_hello"
            }
        } else {
            outcome = "no_verified_same_row_catalog"
        }
        print("coordinator catalog refresh trigger=\(trigger) outcome=\(outcome) old_release_id=\(Self.sanitizedDiagnosticText(previousReleaseID, maxLength: 120)) new_release_id=\(Self.sanitizedDiagnosticText(refreshed?.releaseID ?? "none", maxLength: 120))")
        if let refreshed, servesLoadedModel {
            considerNativeMTPAdmissionPickup(refreshed)
        }
        return outcome == "adopted_next_hello"
    }

    /// SPEC-048-R013: a catalog activation leaves a session whose row did not
    /// change connected, and such a session gets no new accept, so a provider
    /// with a pickup re-reads the signed catalog on a timer as well. The
    /// refresh keeps its own minimum interval.
    private func startNativeMTPAdmissionRefresh() {
        guard nativeMTPAdmissionPickup != nil, catalogEnvelopeRefresher != nil,
              nativeMTPAdmissionRefreshTask == nil, nativeMTPAdmissionRefreshIntervalSeconds > 0
        else { return }
        let interval = nativeMTPAdmissionRefreshIntervalSeconds
        nativeMTPAdmissionRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let factor = Double.random(in: NativeMTPAdmissionPickup.refreshJitterFactor)
                try? await Task.sleep(nanoseconds: UInt64(interval * factor * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.refreshCatalogEnvelopeIfDue(trigger: "native_mtp_admission_timer")
            }
        }
    }

    func startNativeMTPAdmissionRefreshForTest() {
        startNativeMTPAdmissionRefresh()
    }

    func startSwapSignalConsumerForTest() {
        guard swapHeartbeatTask == nil else { return }
        swapHeartbeatTask = Task { [weak self] in
            await self?.consumeSwapSignals()
        }
    }

    /// SPEC-048-R013: a verified catalog document for the loaded weights
    /// under a release other than the one this process started on may carry
    /// a new native-MTP admission. Each release is checked once, one at a
    /// time; a release this process started on never triggers, so a restart
    /// cannot repeat itself.
    private func considerNativeMTPAdmissionPickup(_ envelope: CatalogEnvelope) {
        guard let hooks = nativeMTPAdmissionPickup,
              let startupCatalogReleaseID,
              envelope.releaseID != startupCatalogReleaseID || hooks.retryStartupRelease,
              nativeMTPAdmissionPickupTask == nil,
              !signalShutdownStarted,
              nativeMTPAdmissionPickupReleases.insert(envelope.releaseID).inserted
        else {
            return
        }
        // #2530 2.2: a newer release supersedes a waiting retry of an older
        // one, so a stale retry cannot restart after a newer verdict.
        if let waiting = nativeMTPAdmissionRetryReleaseID, waiting != envelope.releaseID {
            nativeMTPAdmissionRetryTask?.cancel()
            nativeMTPAdmissionRetryTask = nil
            nativeMTPAdmissionRetryReleaseID = nil
        }
        nativeMTPAdmissionPickupTask = Task {
            await self.runNativeMTPAdmissionPickup(envelope, hooks: hooks)
        }
    }

    private func runNativeMTPAdmissionPickup(
        _ envelope: CatalogEnvelope,
        hooks: NativeMTPAdmissionPickup.Hooks
    ) async {
        let releaseID = envelope.releaseID
        let release = Self.sanitizedDiagnosticText(releaseID, maxLength: 120)
        func log(_ outcome: String, _ extra: String = "") {
            print("event=native_mtp_admission_pickup outcome=\(outcome) release_id=\(release)\(extra)")
        }
        func reportRestartRequired() async {
            await providerStatus.setNativeMTPAdmissionPending(NativeMTPAdmissionPendingStatus(
                releaseID: releaseID, phase: .restartRequired, drainNotBefore: nil, modelID: loadedModelID
            ))
        }
        // SPEC-048-R013: the check is computed for the boot model, and a
        // restart brings the boot model back as the primary. Once a warm
        // member has been promoted the pickup is abandoned instead: the
        // admission is reported pending and nothing drains or exits.
        func abandonIfPrimaryPromoted() async -> Bool {
            guard !stopped, !signalShutdownStarted, primaryPromotedOffBootRuntime() else { return false }
            await abandonNativeMTPAdmissionRestart(releaseID: releaseID, reopen: nativeMTPAdmissionRestartDraining)
            log("abandoned_primary_promoted")
            return true
        }
        let check = await hooks.newlyActivatable(envelope)
        guard check == .activatable else {
            log(check.rawValue)
            nativeMTPAdmissionPickupTask = nil
            if check == .unavailable {
                // #2530 2.2: fetch or transport failures are checked again
                // after a backoff of 1 minute doubling to 1 hour, so a release
                // whose feeds come back is picked up without waiting for the
                // next release. Past `maxUnavailableChecks` the release is
                // reported, and still retried at the cap.
                let attempts = (nativeMTPAdmissionUnavailableChecks[releaseID] ?? 0) + 1
                nativeMTPAdmissionUnavailableChecks[releaseID] = attempts
                if attempts == NativeMTPAdmissionPickup.maxUnavailableChecks {
                    // Not dropped silently: the release is still unresolved.
                    await providerStatus.setNativeMTPAdmissionPending(NativeMTPAdmissionPendingStatus(
                        releaseID: releaseID, phase: .checkExhausted, drainNotBefore: nil, modelID: loadedModelID
                    ))
                    log("check_exhausted")
                }
                scheduleNativeMTPAdmissionRetry(
                    envelope,
                    after: NativeMTPAdmissionPickup.retryBackoffSeconds(attempt: attempts),
                    hooks: hooks
                )
            }
            return
        }
        if await abandonIfPrimaryPromoted() { return }
        guard hooks.supervised() else {
            // Nothing restarts this process after an exit: report and keep serving.
            await reportRestartRequired()
            log("restart_required_unsupervised")
            nativeMTPAdmissionPickupTask = nil
            return
        }
        // #2530 2.2: a retry of the release this process started on may be
        // spent once per attempt, up to `maxStartupRetryRestarts` across
        // process starts; attempt k waits at least the k-th backoff, so a
        // start that keeps failing its admission fetch restarts ever less
        // often and then stops. Any other release costs one restart.
        let startupRetry = releaseID == startupCatalogReleaseID
        var claimedAttempt: Int?
        for attempt in 1...(startupRetry ? NativeMTPAdmissionPickup.maxStartupRetryRestarts : 1) {
            if hooks.claim(NativeMTPAdmissionPickup.claimKey(
                releaseID: releaseID, startupRetry: startupRetry, attempt: attempt
            )) {
                claimedAttempt = attempt
                break
            }
        }
        guard let claimedAttempt else {
            // Already spent on this release, or the record cannot be written.
            await reportRestartRequired()
            log("claim_refused")
            nativeMTPAdmissionPickupTask = nil
            return
        }
        var delay = NativeMTPAdmissionPickup.jitterSeconds(unit: hooks.randomUnit())
        if startupRetry, claimedAttempt > 1 {
            delay += NativeMTPAdmissionPickup.retryBackoffSeconds(attempt: claimedAttempt)
        }
        await providerStatus.setNativeMTPAdmissionPending(NativeMTPAdmissionPendingStatus(
            releaseID: releaseID, phase: .scheduled, drainNotBefore: Date().addingTimeInterval(delay), modelID: loadedModelID
        ))
        log("scheduled", " delay_s=\(Int(delay))")
        await hooks.sleep(delay)
        if await abandonIfPrimaryPromoted() { return }
        var deadline = Date().addingTimeInterval(hooks.maxWaitSeconds)
        while true {
            // An update in flight replaces the process itself, and a pause
            // (requested or confirmed) is the operator's: never drain or exit
            // under either; carry on once it is over.
            while autoupdateInFlightOrPending() || operatorPaused || operatorPauseInProgress {
                if await abandonIfPrimaryPromoted() { return }
                guard !Task.isCancelled, !signalShutdownStarted else { return }
                // #2530 2.3: the operator, not the pickup, holds a paused
                // provider out of routing, so pause time does not count
                // toward the cap. The cap restarts when the pause ends;
                // a pause longer than the cap no longer spends the release.
                if operatorPaused || operatorPauseInProgress {
                    deadline = Date().addingTimeInterval(hooks.maxWaitSeconds)
                }
                if Date() >= deadline {
                    await abandonNativeMTPAdmissionRestart(releaseID: releaseID)
                    log("abandoned_wait_expired")
                    return
                }
                try? await Task.sleep(nanoseconds: NativeMTPAdmissionPickup.idlePollNanoseconds)
            }
            if await abandonIfPrimaryPromoted() { return }
            guard !Task.isCancelled, !signalShutdownStarted else { return }
            nativeMTPAdmissionRestartDraining = true
            await providerStatus.raiseRestartDrainFence()
            await providerStatus.setNativeMTPAdmissionPending(NativeMTPAdmissionPendingStatus(
                releaseID: releaseID, phase: .waitingForIdle, drainNotBefore: nil, modelID: loadedModelID
            ))
            log("waiting_for_idle")
            // New requests are refused from here, by the coordinator (draining
            // is not routable) and locally; requests in flight finish.
            try? await sendStateUpdate(state: .draining, reason: NativeMTPAdmissionPickup.drainReason)
            switch await providerStatus.waitUntilIdleForRestart(deadline: deadline) {
            case .idle:
                break
            case .cancelled:
                if await abandonIfPrimaryPromoted() { return }
                if !signalShutdownStarted, !stopped {
                    await abandonNativeMTPAdmissionRestart(releaseID: releaseID)
                }
                return
            case .expired:
                // #2530 2.3: a pause that began during the drain owns the
                // wait; wait it out with a fresh cap instead of spending the
                // release.
                if operatorPaused || operatorPauseInProgress { continue }
                // A request that never ends must not park the provider.
                await abandonNativeMTPAdmissionRestart(releaseID: releaseID)
                log("abandoned_wait_expired")
                return
            }
            guard !signalShutdownStarted else { return }
            if operatorPaused || operatorPauseInProgress || autoupdateInFlightOrPending() { continue }
            break
        }
        if await abandonIfPrimaryPromoted() { return }
        log("restarting")
        hooks.requestExit()
    }

    /// #2530 2.2: checks an unresolved release again after `seconds`. The
    /// release stays marked as checked while it waits, so a refresh does not
    /// start a second check of it; a newer release is still checked.
    private func scheduleNativeMTPAdmissionRetry(
        _ envelope: CatalogEnvelope,
        after seconds: Double,
        hooks: NativeMTPAdmissionPickup.Hooks
    ) {
        nativeMTPAdmissionRetryTask?.cancel()
        nativeMTPAdmissionRetryReleaseID = envelope.releaseID
        print("event=native_mtp_admission_pickup outcome=retry_scheduled release_id=\(Self.sanitizedDiagnosticText(envelope.releaseID, maxLength: 120)) delay_s=\(Int(seconds))")
        nativeMTPAdmissionRetryTask = Task { [weak self] in
            await hooks.retrySleep(seconds)
            guard !Task.isCancelled, let self else { return }
            await self.retryNativeMTPAdmissionPickup(envelope)
        }
    }

    private func retryNativeMTPAdmissionPickup(_ envelope: CatalogEnvelope) {
        // Cancelled (superseded or stopped) after its sleep: do nothing, and
        // leave a newer retry's handle in place.
        guard !Task.isCancelled, nativeMTPAdmissionRetryReleaseID == envelope.releaseID else { return }
        nativeMTPAdmissionRetryTask = nil
        nativeMTPAdmissionRetryReleaseID = nil
        guard !stopped else { return }
        nativeMTPAdmissionPickupReleases.remove(envelope.releaseID)
        considerNativeMTPAdmissionPickup(envelope)
    }

    /// SPEC-001-R016: a warm member other than the runtime this process
    /// started with is the primary (SPEC-011 R-3.10.3). A swap of the
    /// primary reloads the boot runtime in place and never counts.
    private func primaryPromotedOffBootRuntime() -> Bool {
        guard let primary = warmModels?.primaryServingRuntime() else { return false }
        return primary !== bootModelRuntime
    }

    /// An update being evaluated, applied, or not yet finalized after its
    /// relaunch (pending marker). An exit inside that window could leave the
    /// update unfinalized past its deadline and roll it back. A marker that
    /// cannot be read counts as pending.
    private func autoupdateInFlightOrPending() -> Bool {
        if coordinatorRecommendationInFlightIdentity != nil { return true }
        do {
            return try autoupdateMarkerStore.readPending() != nil
        } catch {
            return true
        }
    }

    /// Gives up a restart without cutting anything: the provider serves
    /// again and reports that the admission still needs a restart. The
    /// release stays checked, so the next release or the next start retries.
    /// `reopen` false: the pickup never drained (a promotion during its
    /// delay), so the serving state is not touched.
    private func abandonNativeMTPAdmissionRestart(releaseID: String, reopen: Bool = true) async {
        nativeMTPAdmissionRestartDraining = false
        await providerStatus.lowerRestartDrainFence()
        await providerStatus.setNativeMTPAdmissionPending(NativeMTPAdmissionPendingStatus(
            releaseID: releaseID, phase: .restartRequired, drainNotBefore: nil, modelID: loadedModelID
        ))
        // An update drain or an operator-pause drain in progress owns the
        // state; only the fence is lowered then.
        if reopen, !autoupdateInFlightOrPending(), !operatorPauseInProgress {
            await setReadyUnlessOperatorPaused(reason: "native_mtp_admission_restart_abandoned")
            try? await sendStateUpdate(state: nil, reason: "native_mtp_admission_restart_abandoned")
        }
        nativeMTPAdmissionPickupTask = nil
    }

    private func adoptPendingCatalogEnvelope() {
        guard let pending = pendingCatalogEnvelope else { return }
        pendingCatalogEnvelope = nil
        guard catalogReleaseID != nil, !catalogWarmSwapInvalidated else { return }
        catalogReleaseID = pending.releaseID
        catalogPolicyVersion = pending.policyVersion
        catalogCandidateSHA256 = pending.candidateSHA256
        catalogSignerKeyID = pending.signerKeyID
        catalogRowIdentity = pending.rowIdentity
    }

    private func catalogRuntimeMatches(_ snapshot: RuntimeSnapshot) async -> Bool {
        let catalogWireModelID = catalogModelIDForCoordinator ?? loadedModelID ?? ""
        let wireModelID = coordinatorWireModelID(for: snapshot.modelID)
        guard wireModelID == catalogWireModelID else { return false }
        // Generation zero is the boot artifact already admitted by startup
        // preflight's canonical all-file artifact-set verifier. Recompute only
        // after a completed warm swap, including same-model-ID swaps.
        guard snapshot.specDecodeGeneration > 0 else { return true }
        guard let expected = catalogModelSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !expected.isEmpty else {
            return true
        }
        let resolved = await catalogArtifactIdentity(snapshot.modelID)
        let actual = resolved?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return actual == expected
    }

    private func send(_ payload: sending [String: Any]) async throws {
        var outbound = payload
        try applyAdmissionCanaryHeartbeatOverride(to: &outbound)
        if let sendOverride {
            try await sendOverride(outbound)
            return
        }
        guard let webSocket else { throw CancellationError() }
        try await Self.send(outbound, to: webSocket)
    }

    private func send(_ payload: [String: Any], to webSocket: ProviderWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let text = String(decoding: data, as: UTF8.self)
        if let type = payload["type"] as? String {
            Self.keepaliveDebug("ws_send type=\(type) bytes=\(text.utf8.count)")
        }
        try await webSocket.send(.string(text))
    }

    private static func send(_ payload: sending [String: Any], to webSocket: ProviderWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let text = String(decoding: data, as: UTF8.self)
        if let type = payload["type"] as? String {
            keepaliveDebug("ws_send type=\(type) bytes=\(text.utf8.count)")
        }
        let wsSendStart = clockMonotonicMicros()
        try await webSocket.send(.string(text))
        EgressPerfTraceKey.current?.recordWSSend(durationMicros: clockMonotonicMicros() &- wsSendStart)
    }

    private static func receiveJSONObject(from webSocket: ProviderWebSocketTask) async throws -> [String: Any] {
        let message = try await webSocket.receive()
        // SPEC-001-R012: handshake messages are small and fixed-shape; refuse a
        // large one before JSON materialization so the post-auth message limit
        // never becomes a pre-auth parse cost.
        guard CoordinatorInboundBacklog.byteCount(of: message) <= coordinatorHandshakeMaximumMessageBytes else {
            throw CoordinatorAuthError.invalidMessage("Coordinator handshake message too large")
        }
        let text: String
        switch message {
        case .string(let value):
            text = value
        case .data(let data):
            text = String(decoding: data, as: UTF8.self)
        @unknown default:
            throw CoordinatorAuthError.invalidMessage("Unsupported WebSocket frame")
        }
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let dict = raw as? [String: Any]
        else {
            throw CoordinatorAuthError.invalidMessage("Coordinator message must be a JSON object")
        }
        if let type = dict["type"] as? String {
            keepaliveDebug("ws_recv type=\(type) bytes=\(text.utf8.count)")
        }
        return dict
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int:
            return value
        case let value as NSNumber:
            return value.intValue
        default:
            return nil
        }
    }

    fileprivate static func keepaliveDebug(_ message: String) {
        guard keepaliveDebugEnabled else { return }
        let timestamp = String(format: "%.2f", Date().timeIntervalSince1970)
        FileHandle.standardError.write(Data("[keepalive \(timestamp)] \(message)\n".utf8))
    }

    private static func redactedURL(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        return components?.string ?? "\(url.scheme ?? "wss")://\(url.host ?? "unknown")"
    }

    private func nullableNumber(_ value: Double?) -> Any {
        guard let value else { return NSNull() }
        return value
    }

}

extension CoordinatorClient: ReceiptKeyRotatingCoordinatorClient {}

/// Signals "coordinator asked us to drain, handle complete, reconnect later
/// after a grace period." Caught by runReconnectLoop.
struct CoordinatorDrainComplete: Error {}

/// #2537: the code-signature check had no verdict within its bound, so the
/// attempt ends before a hello that would carry privacy key records.
struct PrivacyCodeIdentityPending: Error, CustomStringConvertible {
    var description: String { "privacy_code_identity_pending" }
}

/// FR-C9.3 — coordinator minted a provisional bearer on a tokenless connect;
/// reconnect with Authorization so auth_state becomes bearer_validated.
struct CoordinatorAuthUpgradeReconnect: Error {}

/// SPEC-023 §3.6 (#2530): the session accept verified a newer same-row
/// catalog envelope; reconnect so the next hello carries it.
struct CoordinatorCatalogAdoptionReconnect: Error {}

enum CoordinatorAuthError: Error, Equatable, CustomStringConvertible {
    case invalidMessage(String)
    case rejected(code: String, message: String)

    var description: String {
        switch self {
        case .invalidMessage(let message):
            return message
        case .rejected(let code, let message):
            return "\(code): \(message)"
        }
    }
}
