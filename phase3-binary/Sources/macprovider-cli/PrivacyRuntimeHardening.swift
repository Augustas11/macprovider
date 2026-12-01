import Darwin
import Foundation
import MacProviderCore
import Security

// SPEC-049-R007 posture flags. The SDK does not import these macros, so the
// values are spelled out. Sources: <sys/codesign.h>, <sys/ptrace.h>,
// <sys/proc.h>, <sys/csr.h>.

enum PrivacyPostureFlags {
    /// `<sys/codesign.h>` CS_OPS_STATUS.
    static let csOpsStatus: UInt32 = 0
    /// `<sys/codesign.h>` CS_VALID.
    static let csValid: UInt32 = 0x0000_0001
    /// `<sys/codesign.h>` CS_GET_TASK_ALLOW.
    static let csGetTaskAllow: UInt32 = 0x0000_0004
    /// `<sys/codesign.h>` CS_HARD.
    static let csHard: UInt32 = 0x0000_0100
    /// `<sys/codesign.h>` CS_KILL.
    static let csKill: UInt32 = 0x0000_0200
    /// `<sys/codesign.h>` CS_RUNTIME. Hardened runtime.
    static let csRuntime: UInt32 = 0x0001_0000
    /// `<sys/codesign.h>` CS_DEBUGGED.
    static let csDebugged: UInt32 = 0x1000_0000
    /// `<sys/ptrace.h>` PT_DENY_ATTACH. Swift does not import this request.
    static let ptDenyAttach: Int32 = 31
    /// `<sys/proc.h>` P_TRACED. Debugged process being traced.
    static let pTraced: UInt32 = 0x0000_0800
    /// `<sys/csr.h>` CSR_ALLOW_UNRESTRICTED_FS `(1 << 1)`.
    /// `csr_check` returns 0 when this protection is disabled.
    static let csrAllowUnrestrictedFS: UInt32 = 0x2

    static let requiredStatus: UInt32 = csValid | csHard | csKill | csRuntime
}

enum PrivacyEntitlement {
    static let getTaskAllow = "com.apple.security.get-task-allow"
    static let disableLibraryValidation = "com.apple.security.cs.disable-library-validation"
    static let allowDyldEnvironmentVariables = "com.apple.security.cs.allow-dyld-environment-variables"
}

enum PrivacyHardeningCode {
    static let coreDumps = "core_dumps"
    static let crashReports = "crash_reports"
    static let ptDenyAttach = "pt_deny_attach"
    static let pTraced = "p_traced"
    static let pTracedUnreadable = "p_traced_unreadable"
    static let csopsUnreadable = "csops_unreadable"
    static let missingCSValid = "missing_cs_valid"
    static let missingCSHard = "missing_cs_hard"
    static let missingCSKill = "missing_cs_kill"
    static let missingCSRuntime = "missing_cs_runtime"
    static let csDebugged = "cs_debugged"
    static let csGetTaskAllow = "cs_get_task_allow"
    static let getTaskAllow = "get_task_allow"
    static let libraryValidation = "library_validation"
    static let codeSignatureInvalid = "code_signature_invalid"
    /// #2537: the signature check did not finish within its bound.
    static let codeSignaturePending = "code_signature_pending"
    static let cdhashInvalid = "cdhash_invalid"
    static let teamIDMissing = "team_id_missing"
    static let signingIdentifierMissing = "signing_identifier_missing"
    static let entitlementGetTaskAllow = "entitlement_get_task_allow"
    static let entitlementDisableLibraryValidation = "entitlement_disable_library_validation"
    static let entitlementAllowDyldEnvironmentVariables = "entitlement_allow_dyld_environment_variables"
    static let sipDisabled = "sip_disabled"
    static let envDYLD = "env_dyld"
    static let envCBTrace = "env_macprovider_cb_trace"
    static let envPerfTrace = "env_macprovider_perf_trace"
    static let envKeepaliveDebug = "env_macprovider_keepalive_debug"
    static let envAllowTestFixtures = "env_macprovider_allow_test_fixtures"
    static let diagnosticEnv = "diagnostic_env"
    static let loopbackRuntime = "loopback_runtime"
    /// SPEC-049-R007 item 8 (v0.7.0): the privacy path could reach the KV disk
    /// tier or the continuous-batching replay-claim store. An enabled tier
    /// alone is not a refusal. The code name is kept for compatibility.
    static let kvDiskTierPrivacyBypass = "kv_disk_tier_privacy_bypass_failed"
    static let relayBlindDisabled = "relay_blind_disabled"
    static let stateDirectoryMissing = "state_directory_missing"
    static let runtimeSource = "runtime_source"
    static let binaryVersion = "binary_version"
    static let probeRejected = "probe_rejected"
    static let notArm64 = "not_arm64"
    static let seIdentityUnavailable = "se_identity_unavailable"
    static let stateDirectoryUnavailable = "state_directory_unavailable"
    static let configurationChanged = "configuration_changed"
}

enum PrivacySIP {
    /// `csr_check(CSR_ALLOW_UNRESTRICTED_FS)` returns 0 when that protection is
    /// disabled (the operation is allowed). SIP-on is any non-zero return.
    /// `nil` means the symbol is missing, which SPEC-049-R007 treats as SIP off.
    static func unrestrictedFilesystemProtected(_ csrCheckResult: Int32?) -> Bool {
        guard let csrCheckResult else { return false }
        return csrCheckResult != 0
    }
}

struct PrivacyCodeIdentity: Equatable, Sendable {
    var signatureValid: Bool
    var cdhashHex: String
    var teamID: String
    var signingIdentifier: String
    var grantedEntitlements: Set<String>

    static let unavailable = PrivacyCodeIdentity(
        signatureValid: false,
        cdhashHex: "",
        teamID: "",
        signingIdentifier: "",
        grantedEntitlements: []
    )
}

struct PrivacyPostureObservation: Equatable, Sendable {
    var hardenedRuntime: Bool
    var libraryValidation: Bool
    var getTaskAllow: Bool
    var csDebugged: Bool
    var pTraced: Bool
    var ptDenyAttachApplied: Bool
    var coreDumpsDisabled: Bool
    var sipEnabled: Bool
    var diagnosticEnvClear: Bool
    /// Wire field `kv_disk_tier_disabled`. Since SPEC-049 v0.6.0 it means the
    /// privacy path cannot reach the KV disk tier, not that the tier is off;
    /// since v0.7.0 it also covers the continuous-batching replay-claim store.
    var kvDiskTierDisabled: Bool
    var runtimeSource: String
    var codeCDHash: String
    var teamID: String
    var signingIdentifier: String
    var binaryVersion: String
    var failureReasons: [String]
    /// #2537: the code-signature check has not finished yet. The observation
    /// then carries `code_signature_pending` and no code identity, so it can
    /// never be attested; the responder skips it without latching.
    var codeIdentityPending: Bool = false
    /// SPEC-049 (Related: #2552): task crash-exception ports were cleared so
    /// ReportCrash does not persist crash reports with stack/register residue.
    var crashReportsSuppressed: Bool = true
}

protocol PrivacyPostureProbe: Sendable {
    func observe() -> PrivacyPostureObservation
    /// Read-only P_TRACED and CS_DEBUGGED. Must not call ptrace or setrlimit.
    func isTracedOrDebugged() -> Bool
    /// #2537: true once the code-signature check has a verdict. Bounded: a
    /// check that has not finished returns false rather than blocking.
    func codeIdentityReady() -> Bool
}

extension PrivacyPostureProbe {
    func codeIdentityReady() -> Bool { true }
}

struct PrivacyPostureSyscalls: Sendable {
    var disableCoreDumps: @Sendable () -> Bool
    var denyAttach: @Sendable () -> Bool
    var processIsTraced: @Sendable () -> Bool?
    var codeSignStatus: @Sendable () -> UInt32?
    /// `nil` means the check did not finish within its bound (#2537).
    var readCodeIdentity: @Sendable () -> PrivacyCodeIdentity?
    /// `nil` means `csr_check` is missing. Otherwise the raw `csr_check` result
    /// for the mask the probe passes (`CSR_ALLOW_UNRESTRICTED_FS`).
    var csrCheck: @Sendable (UInt32) -> Int32?
    var environment: @Sendable () -> [String: String]
    var suppressCrashReports: @Sendable () -> Bool = { true }

    /// Production hooks. `denyAttach` calls `ptrace(PT_DENY_ATTACH)` and
    /// `suppressCrashReports` clears Mach crash exception ports.
    /// Tests pass their own hooks and must not use this value.
    static let live = PrivacyPostureSyscalls(
        disableCoreDumps: PrivacyPostureLiveSyscalls.disableCoreDumps,
        denyAttach: PrivacyPostureLiveSyscalls.ptraceDenyAttach,
        processIsTraced: PrivacyPostureLiveSyscalls.processIsTraced,
        codeSignStatus: PrivacyPostureLiveSyscalls.codeSignStatus,
        readCodeIdentity: { PrivacyCodeIdentityReader.live.identity() },
        csrCheck: PrivacyPostureLiveSyscalls.csrCheck,
        environment: { ProcessInfo.processInfo.environment },
        suppressCrashReports: PrivacyPostureLiveSyscalls.suppressCrashReports
    )
}

struct SystemPrivacyPostureProbe: PrivacyPostureProbe {
    var syscalls: PrivacyPostureSyscalls

    /// Live process probe. `observe()` calls `ptrace(PT_DENY_ATTACH)`.
    /// Tests must use `init(syscalls:)` and must not call this initializer.
    init() {
        self.init(syscalls: .live)
    }

    init(syscalls: PrivacyPostureSyscalls) {
        self.syscalls = syscalls
    }

    func observe() -> PrivacyPostureObservation {
        // SPEC-049-R007 order. Later steps still run after an earlier failure
        // so the fatal line names every broken check.
        let coreDumpsDisabled = syscalls.disableCoreDumps()
        let crashReportsSuppressed = syscalls.suppressCrashReports()
        let ptDenyAttachApplied = syscalls.denyAttach()
        let tracedRead = syscalls.processIsTraced()
        let status = syscalls.codeSignStatus()
        let identityRead = syscalls.readCodeIdentity()
        let identity = identityRead ?? .unavailable
        let sipResult = syscalls.csrCheck(PrivacyPostureFlags.csrAllowUnrestrictedFS)
        let envCodes = PrivacyRuntimeHardening.refusedEnvironmentCodes(syscalls.environment())

        var reasons: [String] = []
        if !coreDumpsDisabled { reasons.append(PrivacyHardeningCode.coreDumps) }
        if !crashReportsSuppressed { reasons.append(PrivacyHardeningCode.crashReports) }
        if !ptDenyAttachApplied { reasons.append(PrivacyHardeningCode.ptDenyAttach) }

        let pTraced: Bool
        if let tracedRead {
            pTraced = tracedRead
            if tracedRead { reasons.append(PrivacyHardeningCode.pTraced) }
        } else {
            pTraced = true
            reasons.append(PrivacyHardeningCode.pTracedUnreadable)
        }

        var hardenedRuntime = false
        var csDebugged = true
        var csGetTaskAllowFlag = true
        if let status {
            hardenedRuntime = status & PrivacyPostureFlags.csRuntime != 0
            csDebugged = status & PrivacyPostureFlags.csDebugged != 0
            csGetTaskAllowFlag = status & PrivacyPostureFlags.csGetTaskAllow != 0
            if status & PrivacyPostureFlags.csValid == 0 { reasons.append(PrivacyHardeningCode.missingCSValid) }
            if status & PrivacyPostureFlags.csHard == 0 { reasons.append(PrivacyHardeningCode.missingCSHard) }
            if status & PrivacyPostureFlags.csKill == 0 { reasons.append(PrivacyHardeningCode.missingCSKill) }
            if !hardenedRuntime { reasons.append(PrivacyHardeningCode.missingCSRuntime) }
            if csDebugged { reasons.append(PrivacyHardeningCode.csDebugged) }
            if csGetTaskAllowFlag { reasons.append(PrivacyHardeningCode.csGetTaskAllow) }
        } else {
            reasons.append(PrivacyHardeningCode.csopsUnreadable)
        }

        if identityRead == nil {
            reasons.append(PrivacyHardeningCode.codeSignaturePending)
        } else if !identity.signatureValid {
            reasons.append(PrivacyHardeningCode.codeSignatureInvalid)
        }
        let entitlements = identity.grantedEntitlements
        if entitlements.contains(PrivacyEntitlement.getTaskAllow) {
            reasons.append(PrivacyHardeningCode.entitlementGetTaskAllow)
        }
        if entitlements.contains(PrivacyEntitlement.disableLibraryValidation) {
            reasons.append(PrivacyHardeningCode.entitlementDisableLibraryValidation)
        }
        if entitlements.contains(PrivacyEntitlement.allowDyldEnvironmentVariables) {
            reasons.append(PrivacyHardeningCode.entitlementAllowDyldEnvironmentVariables)
        }
        reasons.append(contentsOf: envCodes)

        let csopsUnreadable = status == nil
        return PrivacyPostureObservation(
            hardenedRuntime: hardenedRuntime,
            libraryValidation: identity.signatureValid && !entitlements.contains(PrivacyEntitlement.disableLibraryValidation),
            getTaskAllow: csGetTaskAllowFlag || entitlements.contains(PrivacyEntitlement.getTaskAllow) || csopsUnreadable,
            csDebugged: csDebugged,
            pTraced: pTraced,
            ptDenyAttachApplied: ptDenyAttachApplied,
            coreDumpsDisabled: coreDumpsDisabled,
            sipEnabled: PrivacySIP.unrestrictedFilesystemProtected(sipResult),
            diagnosticEnvClear: envCodes.isEmpty,
            kvDiskTierDisabled: PrivacyRuntimeHardening.privacyPathBypassesDiskSinks(),
            runtimeSource: PrivacyClassConstants.runtimeSource,
            codeCDHash: identity.cdhashHex,
            teamID: identity.teamID,
            signingIdentifier: identity.signingIdentifier,
            binaryVersion: CoordinatorClient.binaryVersion,
            failureReasons: reasons,
            codeIdentityPending: identityRead == nil,
            crashReportsSuppressed: crashReportsSuppressed
        )
    }

    func codeIdentityReady() -> Bool {
        syscalls.readCodeIdentity() != nil
    }

    func isTracedOrDebugged() -> Bool {
        guard let traced = syscalls.processIsTraced() else { return true }
        if traced { return true }
        guard let flags = syscalls.codeSignStatus() else { return true }
        return flags & PrivacyPostureFlags.csDebugged != 0
    }
}

/// Swift `Result` requires `Failure: Error`. `[String]` does not conform, so
/// this keeps the plan's success/failure shape with the reason codes as the
/// failure value.
enum PrivacyHardeningOutcome: Equatable {
    case success(PrivacyPostureObservation)
    case failure([String])
}

enum PrivacyRuntimeHardening {
    private static let decryptRecheckLock = NSLock()
    /// SPEC-049-R007. Set for the process lifetime when a privacy decrypt
    /// recheck fails. Separate from `recheckBeforeDecrypt`, which stays a pure
    /// probe read so a later clean probe is still observable.
    private static var decryptRecheckDidFail = false

    static var decryptRecheckFailed: Bool {
        decryptRecheckLock.lock()
        defer { decryptRecheckLock.unlock() }
        return decryptRecheckDidFail
    }

    static func noteDecryptRecheckFailed() {
        decryptRecheckLock.lock()
        decryptRecheckDidFail = true
        decryptRecheckLock.unlock()
    }

    static func resetDecryptRecheckForTest() {
        decryptRecheckLock.lock()
        decryptRecheckDidFail = false
        decryptRecheckLock.unlock()
    }

    static func apply(
        probe: some PrivacyPostureProbe,
        config: AppConfig
    ) -> PrivacyHardeningOutcome {
        var observation = probe.observe()
        let probeReasons = observation.failureReasons
        if let loopback = LoopbackServeSelection.select(config.model) {
            observation.runtimeSource = loopback.runtimeSource
        }
        if !privacyPathBypassesDiskSinks() {
            observation.kvDiskTierDisabled = false
        }
        let reasons = failureReasons(observation: observation, config: config, probeReasons: probeReasons)
        observation.failureReasons = reasons
        if reasons.isEmpty {
            return .success(observation)
        }
        return .failure(reasons)
    }

    /// SPEC-049-R010 and R007 item 8 (v0.7.0): every barrier between a
    /// privacy-class request and the disk holds: the KV disk tier and the
    /// continuous-batching replay-claim store. The tier itself may be on for
    /// ordinary traffic. Posture field `kv_disk_tier_disabled` reports this
    /// result, so a build that lost any barrier cannot attest it.
    static func privacyPathBypassesDiskSinks() -> Bool {
        let privacy = KVIngestProvenance.privacy
        return !privacy.mayUseReusableKVCache
            && !privacy.mayPersistRequestDerivedState
            && !ModelRuntime.coldTierAdmits(provenance: privacy)
            && !ModelRuntime.allowsConversationCacheLease(provenance: privacy, nativeAllows: true)
            && !KVDiskCacheGate.persists(
                conversationKey: KVDiskCacheGate.syntheticPrefix + "privacy-bypass-check",
                provenance: privacy)
            && !ContinuousBatchRuntimeReplayAuthority.persistsClaim(for: privacy)
            && privacyReplayClaimStaysInMemory()
    }

    /// Runs the path a privacy request takes into continuous batching: the
    /// live relay-to-row mapping must keep `.privacy`, and the production
    /// replay authority must claim it, and refuse its replay, without its
    /// store. The probe's store sits under a character device, so it cannot
    /// be created and any claim that reached it throws, as the ordinary
    /// control does; nothing is created, read, or written.
    static func privacyReplayClaimStaysInMemory() -> Bool {
        let body = #"{"model":"privacy-bypass-check","messages":[{"role":"user","content":"x"}]}"#
        guard let request = try? ChatCompletionRequest.parse(data: Data(body.utf8))
            .withRequestID("privacy-bypass-check-\(UUID().uuidString)")
            .withIngestProvenance(.privacy),
            let submission = try? ModelRuntime.continuousBatchSubmission(
                for: request, promptTokens: [1], maxOutputTokens: 1),
            submission.schedulerRequest.ingestProvenance == .privacy
        else { return false }
        let authority = ContinuousBatchRuntimeReplayAuthority(
            storeURL: URL(fileURLWithPath: "/dev/null/macprovider-privacy-bypass-check", isDirectory: true))
        let key = ContinuousBatchSchedulerReplayKey(
            requestID: submission.requestID,
            fingerprintSHA256: Data(repeating: 0, count: 32),
            ingestProvenance: submission.schedulerRequest.ingestProvenance)
        // Positive control: an ordinary claim does go to the store, and fails.
        let ordinary = ContinuousBatchSchedulerReplayKey(
            requestID: submission.requestID + "-ordinary",
            fingerprintSHA256: Data(repeating: 0, count: 32),
            ingestProvenance: .relay)
        return (try? authority.claim(key)) == .claimed
            && (try? authority.claim(key)) == .duplicateSameRequest
            && (try? authority.claim(ordinary)) == nil
    }

    /// True only when P_TRACED and CS_DEBUGGED are both clear and readable.
    /// An unreadable check fails closed. This does not call ptrace.
    static func recheckBeforeDecrypt(probe: some PrivacyPostureProbe) -> Bool {
        !probe.isTracedOrDebugged()
    }

    static func fatalLine(reasons: [String]) -> String {
        let codes = reasons.isEmpty ? "unspecified" : reasons.joined(separator: ",")
        return "FATAL privacy_class_hardening_failed reasons=\(codes)\n"
    }

    static func refusedEnvironmentCodes(_ environment: [String: String]) -> [String] {
        var codes: [String] = []
        if environment.keys.contains(where: { $0.hasPrefix("DYLD_") }) {
            codes.append(PrivacyHardeningCode.envDYLD)
        }
        let named: [(String, String)] = [
            ("MACPROVIDER_CB_TRACE", PrivacyHardeningCode.envCBTrace),
            ("MACPROVIDER_PERF_TRACE", PrivacyHardeningCode.envPerfTrace),
            ("MACPROVIDER_KEEPALIVE_DEBUG", PrivacyHardeningCode.envKeepaliveDebug),
            ("MACPROVIDER_ALLOW_TEST_FIXTURES", PrivacyHardeningCode.envAllowTestFixtures),
        ]
        for (name, code) in named where environment[name] != nil {
            codes.append(code)
        }
        return codes
    }

    private static func failureReasons(
        observation: PrivacyPostureObservation,
        config: AppConfig,
        probeReasons: [String]
    ) -> [String] {
        var reasons: [String] = []
        func add(_ code: String) {
            guard isBoundedCode(code), !reasons.contains(code) else { return }
            reasons.append(code)
        }
        if !observation.coreDumpsDisabled { add(PrivacyHardeningCode.coreDumps) }
        if !observation.crashReportsSuppressed { add(PrivacyHardeningCode.crashReports) }
        if !observation.ptDenyAttachApplied { add(PrivacyHardeningCode.ptDenyAttach) }
        if observation.pTraced { add(PrivacyHardeningCode.pTraced) }
        if !observation.hardenedRuntime { add(PrivacyHardeningCode.missingCSRuntime) }
        if !observation.libraryValidation { add(PrivacyHardeningCode.libraryValidation) }
        if observation.getTaskAllow { add(PrivacyHardeningCode.getTaskAllow) }
        if observation.csDebugged { add(PrivacyHardeningCode.csDebugged) }
        if !observation.sipEnabled { add(PrivacyHardeningCode.sipDisabled) }
        if !observation.diagnosticEnvClear { add(PrivacyHardeningCode.diagnosticEnv) }
        if !observation.kvDiskTierDisabled {
            add(PrivacyHardeningCode.kvDiskTierPrivacyBypass)
        }
        if observation.runtimeSource != PrivacyClassConstants.runtimeSource {
            add(PrivacyHardeningCode.runtimeSource)
        }
        if LoopbackServeSelection.select(config.model) != nil {
            add(PrivacyHardeningCode.loopbackRuntime)
        }
        if !isCodeCDHash(observation.codeCDHash) { add(PrivacyHardeningCode.cdhashInvalid) }
        if !isTeamID(observation.teamID) { add(PrivacyHardeningCode.teamIDMissing) }
        if !isSigningIdentifier(observation.signingIdentifier) {
            add(PrivacyHardeningCode.signingIdentifierMissing)
        }
        if observation.binaryVersion != CoordinatorClient.binaryVersion {
            add(PrivacyHardeningCode.binaryVersion)
        }
        if !config.relayBlindEnabled { add(PrivacyHardeningCode.relayBlindDisabled) }
        if !hasConfiguredStateDirectory(config) { add(PrivacyHardeningCode.stateDirectoryMissing) }
        for code in probeReasons {
            if isBoundedCode(code) {
                add(code)
            } else {
                add(PrivacyHardeningCode.probeRejected)
            }
        }
        return reasons
    }

    /// Absolute configured path. The relay-blind manager creates the directory
    /// after this check and before any coordinator connection.
    static func hasConfiguredStateDirectory(_ config: AppConfig) -> Bool {
        guard let raw = config.relayBlindStateDirectory else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 1 && trimmed.hasPrefix("/")
    }

    private static func isBoundedCode(_ code: String) -> Bool {
        let bytes = Array(code.utf8)
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7a) || byte == 0x5f
        }
    }

    static func isCodeCDHash(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 40 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    static func isTeamID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a)
        }
    }

    static func isSigningIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...256).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in byte >= 0x21 && byte <= 0x7e }
    }
}

/// #2537: `SecCodeCheckValidity` can block without bound in a synchronous
/// securityd call while it evaluates the signature's timestamp, which hung
/// provider reconnect after a network drop. This runs the check on its own
/// thread, at most one at a time, and waits only up to `timeout`; `nil` means
/// no verdict yet and the caller must not claim one.
///
/// A finished verdict is kept for the process. The code a process runs is
/// fixed at exec (its CDHash cannot change), the kernel kills it on an
/// invalid page (CS_HARD | CS_KILL), and every posture observation still
/// re-reads CS_VALID through `csops`. A failed verdict is kept too, which is
/// the fail-closed direction.
final class PrivacyCodeIdentityReader: @unchecked Sendable {
    static let liveTimeout: TimeInterval = 20
    static let live = PrivacyCodeIdentityReader(timeout: liveTimeout, read: PrivacyCodeSignature.readSelf)

    private let read: @Sendable () -> PrivacyCodeIdentity
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var verdict: PrivacyCodeIdentity?
    private var inFlight: DispatchGroup?

    init(timeout: TimeInterval, read: @escaping @Sendable () -> PrivacyCodeIdentity) {
        self.timeout = timeout
        self.read = read
    }

    func identity() -> PrivacyCodeIdentity? {
        lock.lock()
        if let verdict {
            lock.unlock()
            return verdict
        }
        let group: DispatchGroup
        if let inFlight {
            group = inFlight
        } else {
            group = DispatchGroup()
            group.enter()
            inFlight = group
            let read = self.read
            DispatchQueue.global(qos: .utility).async { [self] in
                let result = read()
                lock.lock()
                verdict = result
                inFlight = nil
                lock.unlock()
                group.leave()
            }
        }
        lock.unlock()
        guard group.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return verdict
    }
}

enum PrivacyCodeSignature {
    static func readSelf() -> PrivacyCodeIdentity {
        var dynamic: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &dynamic) == errSecSuccess, let dynamic else {
            return .unavailable
        }
        let signatureValid = SecCodeCheckValidity(dynamic, SecCSFlags(), nil) == errSecSuccess
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamic, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return PrivacyCodeIdentity(
                signatureValid: signatureValid,
                cdhashHex: "",
                teamID: "",
                signingIdentifier: "",
                grantedEntitlements: []
            )
        }
        // `<Security/SecCode.h>` kSecCSSigningInformation = 1 << 1.
        let signingInfo = SecCSFlags(rawValue: 1 << 1)
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, signingInfo, &information) == errSecSuccess,
              let information else {
            return PrivacyCodeIdentity(
                signatureValid: signatureValid,
                cdhashHex: "",
                teamID: "",
                signingIdentifier: "",
                grantedEntitlements: []
            )
        }
        let info = information as NSDictionary
        return PrivacyCodeIdentity(
            signatureValid: signatureValid,
            cdhashHex: cdhashHex(info),
            teamID: info[kSecCodeInfoTeamIdentifier as String] as? String ?? "",
            signingIdentifier: info[kSecCodeInfoIdentifier as String] as? String ?? "",
            grantedEntitlements: grantedEntitlements(info)
        )
    }

    private static func cdhashHex(_ info: NSDictionary) -> String {
        guard let data = info[kSecCodeInfoUnique as String] as? Data, data.count == 20 else { return "" }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    private static func grantedEntitlements(_ info: NSDictionary) -> Set<String> {
        guard let raw = info[kSecCodeInfoEntitlementsDict as String] as? NSDictionary else { return [] }
        var granted: Set<String> = []
        for case let key as String in raw.allKeys where entitlementGranted(raw[key]) {
            granted.insert(key)
        }
        return granted
    }

    private static func entitlementGranted(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return true
    }
}

private typealias PtraceFunction = @convention(c) (Int32, Int32, UnsafeMutableRawPointer?, Int32) -> Int32
private typealias CSOpsFunction = @convention(c) (Int32, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
private typealias CSRCheckFunction = @convention(c) (UInt32) -> Int32

private enum PrivacyDynamicSymbols {
    /// `<dlfcn.h>` RTLD_DEFAULT, the dlsym handle for already-loaded symbols.
    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

    static func ptrace() -> PtraceFunction? { load("ptrace", as: PtraceFunction.self) }
    static func csops() -> CSOpsFunction? { load("csops", as: CSOpsFunction.self) }
    static func csrCheck() -> CSRCheckFunction? { load("csr_check", as: CSRCheckFunction.self) }

    private static func load<T>(_ name: String, as type: T.Type) -> T? {
        guard let symbol = dlsym(rtldDefault, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
}

enum PrivacyPostureLiveSyscalls {
    static func disableCoreDumps() -> Bool {
        var limit = rlimit()
        limit.rlim_cur = 0
        limit.rlim_max = 0
        guard setrlimit(RLIMIT_CORE, &limit) == 0 else { return false }
        var readback = rlimit()
        guard getrlimit(RLIMIT_CORE, &readback) == 0 else { return false }
        return readback.rlim_cur == 0 && readback.rlim_max == 0
    }

    /// Opts the process out of macOS ReportCrash crash-report generation by
    /// clearing the task's `EXC_MASK_CRASH` (and best-effort
    /// `EXC_MASK_CORPSE_NOTIFY`) Mach exception ports. Only the serve process
    /// calls this via `PrivacyPostureSyscalls.live`.
    static func suppressCrashReports() -> Bool {
        let crashResult = task_set_exception_ports(
            mach_task_self_,
            exception_mask_t(EXC_MASK_CRASH),
            mach_port_t(MACH_PORT_NULL),
            exception_behavior_t(EXCEPTION_DEFAULT),
            thread_state_flavor_t(THREAD_STATE_NONE)
        )
        _ = task_set_exception_ports(
            mach_task_self_,
            exception_mask_t(EXC_MASK_CORPSE_NOTIFY),
            mach_port_t(MACH_PORT_NULL),
            exception_behavior_t(EXCEPTION_DEFAULT),
            thread_state_flavor_t(THREAD_STATE_NONE)
        )
        return crashResult == KERN_SUCCESS
    }

    /// `ptrace(PT_DENY_ATTACH, 0, 0, 0)`. Only the serve process calls this.
    static func ptraceDenyAttach() -> Bool {
        guard let fn = PrivacyDynamicSymbols.ptrace() else { return false }
        return fn(PrivacyPostureFlags.ptDenyAttach, 0, nil, 0) == 0
    }

    static func processIsTraced() -> Bool? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = mib.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sysctl(base, u_int(buffer.count), &info, &size, nil, 0)
        }
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == getpid() else {
            return nil
        }
        let flag = UInt32(truncatingIfNeeded: info.kp_proc.p_flag)
        return flag & PrivacyPostureFlags.pTraced != 0
    }

    static func codeSignStatus() -> UInt32? {
        guard let fn = PrivacyDynamicSymbols.csops() else { return nil }
        var flags: UInt32 = 0
        let rc = withUnsafeMutablePointer(to: &flags) { pointer -> Int32 in
            fn(
                getpid(),
                PrivacyPostureFlags.csOpsStatus,
                UnsafeMutableRawPointer(pointer),
                MemoryLayout<UInt32>.size
            )
        }
        guard rc == 0 else { return nil }
        return flags
    }

    static func csrCheck(mask: UInt32) -> Int32? {
        guard let fn = PrivacyDynamicSymbols.csrCheck() else { return nil }
        return fn(mask)
    }
}

/// Injectable `mlock` / `munlock` hooks for `PrivacyLockedBuffer`. Uses raw
/// address `UInt` values so the closures stay strictly `Sendable` across Swift
/// concurrency modes.
struct PrivacyMemoryLockHooks: Sendable {
    var lock: @Sendable (UInt, Int) -> Int32
    var unlock: @Sendable (UInt, Int) -> Int32

    static let live = PrivacyMemoryLockHooks(
        lock: { address, length in
            guard let pointer = UnsafeRawPointer(bitPattern: address) else { return -1 }
            return Darwin.mlock(pointer, length)
        },
        unlock: { address, length in
            guard let pointer = UnsafeRawPointer(bitPattern: address) else { return -1 }
            return Darwin.munlock(pointer, length)
        }
    )
}

/// Best-effort `mlock`-backed raw byte buffer that unconditionally zeroes its
/// storage with `memset_s` before releasing or unlocking memory.
///
/// Used on the SPEC-049 privacy path to keep decrypted request/response bytes
/// and derived key material out of swap when `RLIMIT_MEMLOCK` permits, while
/// degrading gracefully (never crashing, still zeroing with `memset_s`) when
/// `mlock` is unavailable or denied (for example, low `RLIMIT_MEMLOCK` in tests
/// or CI).
final class PrivacyLockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let hooks: PrivacyMemoryLockHooks
    private var storage: UnsafeMutableRawPointer?
    private var byteCount: Int
    private var locked: Bool

    var isMemoryLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return locked
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return byteCount
    }

    /// Allocates a locked (best-effort) buffer and copies `source` into it.
    /// Zeroes `source` in place with `memset_s` before returning.
    init(consuming source: inout Data, hooks: PrivacyMemoryLockHooks = .live) {
        self.hooks = hooks
        let length = source.count
        if length == 0 {
            self.storage = nil
            self.byteCount = 0
            self.locked = false
            return
        }
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: length,
            alignment: MemoryLayout<UInt8>.alignment
        )
        source.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                pointer.copyMemory(from: base, byteCount: length)
            }
        }
        Self.secureZero(&source)
        let mlockResult = hooks.lock(UInt(bitPattern: pointer), length)
        self.storage = pointer
        self.byteCount = length
        self.locked = mlockResult == 0
    }

    /// Allocates a locked (best-effort) buffer copying `source` without mutating it.
    init(copying source: Data, hooks: PrivacyMemoryLockHooks = .live) {
        self.hooks = hooks
        let length = source.count
        if length == 0 {
            self.storage = nil
            self.byteCount = 0
            self.locked = false
            return
        }
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: length,
            alignment: MemoryLayout<UInt8>.alignment
        )
        source.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                pointer.copyMemory(from: base, byteCount: length)
            }
        }
        let mlockResult = hooks.lock(UInt(bitPattern: pointer), length)
        self.storage = pointer
        self.byteCount = length
        self.locked = mlockResult == 0
    }

    deinit {
        zeroAndReleaseUnlocked()
    }

    /// Borrows the locked bytes as a non-owning `Data` for the duration of `body`.
    /// Callers must not let the borrowed `Data` escape `body`.
    func withBorrowedData<R>(_ body: (Data) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        guard let pointer = storage, byteCount > 0 else {
            return try body(Data())
        }
        let view = Data(bytesNoCopy: pointer, count: byteCount, deallocator: .none)
        return try body(view)
    }

    /// Borrows the raw byte buffer for the duration of `body`.
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        let buffer = UnsafeRawBufferPointer(start: storage, count: byteCount)
        return try body(buffer)
    }

    /// Unconditionally zeroes the buffer with `memset_s`, unlocks it if locked,
    /// and deallocates its storage. Safe to call more than once.
    func zeroAndRelease() {
        lock.lock()
        defer { lock.unlock() }
        zeroAndReleaseUnlocked()
    }

    private func zeroAndReleaseUnlocked() {
        guard let pointer = storage else { return }
        if byteCount > 0 {
            _ = Darwin.memset_s(pointer, byteCount, 0, byteCount)
            if locked {
                _ = hooks.unlock(UInt(bitPattern: pointer), byteCount)
            }
        }
        pointer.deallocate()
        storage = nil
        byteCount = 0
        locked = false
    }

    /// Overwrites a `Data` buffer's bytes in place using `memset_s`, preserving
    /// its length so callers can verify zeroization. Safe on empty `Data`.
    static func secureZero(_ data: inout Data) {
        let length = data.count
        guard length > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            _ = Darwin.memset_s(base, raw.count, 0, raw.count)
        }
    }
}
