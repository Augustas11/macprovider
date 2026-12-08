import CryptoKit
import DeviceCheck
import Foundation
import Security

// App Attest enrollment (and CDHash-bound key rotation across Malibu.app
// upgrades, issue #2563) per provider id. Malibu.app owns the App Attest key;
// the CLI carries the provider bearer (`app-attest challenge [--rotate]` /
// `app-attest submit`). Best effort: it never blocks provider start or
// serving, persists nothing until the coordinator confirms, and backs off
// between failed attempts across launches. It keeps the recorded key id and
// enrolled build fingerprint so the privacy attestor can assert with that same
// key and re-enroll automatically when the app upgrades (SPEC-049-R035).

protocol AppAttestKeyService: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

/// `DCAppAttestService`, used only on macOS 27 or later.
struct DeviceCheckAppAttestKeyService: AppAttestKeyService {
    static let minimumMajorVersion = 27

    var isSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: Self.minimumMajorVersion, minorVersion: 0, patchVersion: 0)
        ) && DCAppAttestService.shared.isSupported
    }

    func generateKey() async throws -> String {
        try await DCAppAttestService.shared.generateKey()
    }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
    }

    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash)
    }
}

struct AppAttestCLIResult: Sendable, Equatable {
    let stdout: Data
    let stderr: Data
    let status: Int32
}

/// Runs the provider CLI with `arguments`, writing `stdin` (if any) to its standard input.
typealias AppAttestCLIRunner = @Sendable (_ arguments: [String], _ stdin: Data?) async throws -> AppAttestCLIResult

/// Per-provider enrollment state: "done", the recorded key id, whether that
/// key turned out unusable, and the retry schedule. The key id is public: it
/// is the SHA-256 of the attested public key.
struct AppAttestEnrollmentStore: @unchecked Sendable {
    static let backoff: [TimeInterval] = [15 * 60, 60 * 60, 4 * 60 * 60, 12 * 60 * 60, 24 * 60 * 60]

    let defaults: UserDefaults

    func isDone(_ providerID: String) -> Bool {
        defaults.bool(forKey: key("done", providerID))
    }

    func nextAttempt(_ providerID: String) -> Date? {
        defaults.object(forKey: key("nextAttemptAt", providerID)) as? Date
    }

    func markDone(_ providerID: String, clearingBackoff: Bool = true) {
        defaults.set(true, forKey: key("done", providerID))
        guard clearingBackoff else { return }
        defaults.removeObject(forKey: key("failures", providerID))
        defaults.removeObject(forKey: key("nextAttemptAt", providerID))
    }

    /// The key id the coordinator recorded for providerID (standard base64
    /// of 32 bytes), or nil when it is not known yet.
    func keyID(_ providerID: String) -> String? {
        guard let value = defaults.string(forKey: key("keyID", providerID)), Self.validKeyID(value) else { return nil }
        return value
    }

    func setKeyID(_ keyID: String, for providerID: String) {
        guard Self.validKeyID(keyID) else { return }
        defaults.set(keyID, forKey: key("keyID", providerID))
    }

    /// The build fingerprint (signed CDHash, or bundle version fallback) for
    /// which the current key id was enrolled, or nil for pre-rotation records.
    func enrolledBuild(_ providerID: String) -> String? {
        guard let value = defaults.string(forKey: key("enrolledBuild", providerID)), !value.isEmpty else { return nil }
        return value
    }

    func setEnrolledBuild(_ fingerprint: String, for providerID: String) {
        guard !fingerprint.isEmpty else { return }
        defaults.set(fingerprint, forKey: key("enrolledBuild", providerID))
    }

    /// DCAppAttestService or Secure Enclave refused this key (DCError.invalidKey
    /// or CryptoTokenKit -3 / AKSError=-536362989 after a CDHash change). The
    /// attestor stops asserting with this key and enrollment rotates to a fresh
    /// key on the next cycle.
    func markKeyInvalid(_ keyID: String, for providerID: String) {
        defaults.set(keyID, forKey: key("invalidKeyID", providerID))
    }

    func clearInvalidKey(for providerID: String) {
        defaults.removeObject(forKey: key("invalidKeyID", providerID))
    }

    func isKeyInvalid(_ keyID: String, for providerID: String) -> Bool {
        defaults.string(forKey: key("invalidKeyID", providerID)) == keyID
    }

    static func validKeyID(_ value: String) -> Bool {
        guard let data = Data(base64Encoded: value) else { return false }
        return data.count == 32 && data.base64EncodedString() == value
    }

    func recordFailure(_ providerID: String, now: Date) {
        let failures = defaults.integer(forKey: key("failures", providerID))
        let delay = Self.backoff[min(failures, Self.backoff.count - 1)]
        defaults.set(failures + 1, forKey: key("failures", providerID))
        defaults.set(now.addingTimeInterval(delay), forKey: key("nextAttemptAt", providerID))
    }

    private func key(_ field: String, _ providerID: String) -> String {
        "appAttestEnrollment.\(field).\(providerID)"
    }
}

struct AppAttestEnrollment: Sendable {
    enum Outcome: Equatable {
        case unsupported
        case alreadyDone
        case backingOff(until: Date)
        case recorded
        case alreadyRecorded
        case failed(String)
    }

    let keyService: any AppAttestKeyService
    let runCLI: AppAttestCLIRunner
    let store: AppAttestEnrollmentStore
    var now: @Sendable () -> Date = { Date() }
    var buildFingerprint: @Sendable () -> String? = { AppAttestEnrollment.currentBuildFingerprint() }

    static let live = AppAttestEnrollment(
        keyService: DeviceCheckAppAttestKeyService(),
        runCLI: AppAttestEnrollment.runProviderCLI,
        store: AppAttestEnrollmentStore(defaults: .standard)
    )

    /// Identifies the running Malibu.app build so an upgrade to a new CDHash
    /// triggers App Attest key rotation. Prefers the app's own validated code
    /// signing CDHash (which Apple binds CDHash-opt-in App Attest keys to) and
    /// falls back to CFBundleShortVersionString/CFBundleVersion when unsigned.
    static func currentBuildFingerprint(bundle: Bundle = .main) -> String? {
        if let cdhash = ownCDHash() {
            return "cdhash:\(cdhash)"
        }
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !short.isEmpty || !build.isEmpty else { return nil }
        return "version:\(short):\(build)"
    }

    private static func ownCDHash() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode,
              SecCodeCheckValidity(selfCode, SecCSFlags(), nil) == errSecSuccess else {
            return nil
        }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: 1 << 1)
        guard SecCodeCopySigningInformation(unsafeBitCast(selfCode, to: SecStaticCode.self), flags, &information) == errSecSuccess,
              let info = information as NSDictionary?,
              let unique = info[kSecCodeInfoUnique as String] as? Data,
              unique.count == 20 else {
            return nil
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// True when this provider already has an enrolled App Attest key, but the
    /// running Malibu.app build fingerprint (CDHash/version) differs from the
    /// enrolled build (e.g., right after a Sparkle UI update). Used on startup
    /// to rotate before advertising readiness on attestor.sock / Mach v2 (#2735).
    func needsBuildRotation(providerID: String) -> Bool {
        guard keyService.isSupported else { return false }
        guard store.isDone(providerID), store.keyID(providerID) != nil else { return false }
        guard let currentBuild = buildFingerprint() else { return false }
        return store.enrolledBuild(providerID) != currentBuild
    }

    func run(providerID: String) async -> Outcome {
        guard keyService.isSupported else { return .unsupported }
        let currentKeyID = store.keyID(providerID)
        let keyInvalid = currentKeyID.map { store.isKeyInvalid($0, for: providerID) } ?? false
        let currentBuild = buildFingerprint()
        let buildChanged = currentBuild != nil && store.isDone(providerID) && currentKeyID != nil && store.enrolledBuild(providerID) != currentBuild
        let needsRotation = keyInvalid || buildChanged
        // Done means the key id is known, usable, and enrolled for the current
        // app build. A provider enrolled before the key id was kept asks once
        // more (with backoff) to learn it; a build upgrade or invalid key
        // triggers rotation.
        if store.isDone(providerID), currentKeyID != nil, !needsRotation { return .alreadyDone }
        if let next = store.nextAttempt(providerID), now() < next {
            return .backingOff(until: next)
        }
        do {
            let outcome = try await enroll(providerID: providerID, rotate: needsRotation)
            if store.keyID(providerID) == nil {
                // Recorded, but the key id is still unknown (an older
                // coordinator names none): keep growing the backoff.
                store.markDone(providerID, clearingBackoff: false)
                store.recordFailure(providerID, now: now())
            } else {
                if let currentBuild {
                    store.setEnrolledBuild(currentBuild, for: providerID)
                }
                store.markDone(providerID)
            }
            NSLog("[malibu] app_attest_enrollment outcome=%@ rotated=%@", String(describing: outcome), needsRotation ? "true" : "false")
            return outcome
        } catch {
            let reason = (error as? EnrollmentError)?.reason ?? "app_attest_\(type(of: error))"
            store.recordFailure(providerID, now: now())
            NSLog("[malibu] app_attest_enrollment failed reason=%@", reason)
            return .failed(reason)
        }
    }

    private struct EnrollmentError: Error {
        let reason: String
    }

    private func enroll(providerID: String, rotate: Bool) async throws -> Outcome {
        let challengeArgs = rotate ? ["app-attest", "challenge", "--rotate"] : ["app-attest", "challenge"]
        let challengeResult = try await runCLI(challengeArgs, nil)
        let challenge = try Self.response(challengeResult, step: "challenge", providerID: providerID)
        switch challenge["status"] as? String {
        case "already_recorded":
            if rotate {
                // An older coordinator ignored {"rotate":true}; back off
                // instead of tight-looping until the coordinator supports rotation.
                throw EnrollmentError(reason: "rotation_unsupported")
            }
            rememberRecordedKeyID(challenge, providerID: providerID)
            return .alreadyRecorded
        case "challenge":
            break
        default:
            throw EnrollmentError(reason: "challenge_unexpected_status")
        }
        guard let challengeB64 = challenge["challenge"] as? String, !challengeB64.isEmpty,
              let clientData = challenge["client_data"] as? String, !clientData.isEmpty
        else {
            throw EnrollmentError(reason: "challenge_malformed")
        }
        // clientDataHash covers the exact client_data bytes the coordinator sent.
        let clientDataHash = Data(SHA256.hash(data: Data(clientData.utf8)))
        let keyID: String
        let attestation: Data
        do {
            keyID = try await keyService.generateKey()
            attestation = try await keyService.attestKey(keyID, clientDataHash: clientDataHash)
        } catch {
            let code = (error as NSError).domain == DCError.errorDomain ? "\((error as NSError).code)" : "other"
            throw EnrollmentError(reason: "device_check_error_\(code)")
        }
        let submitResult = try await runCLI(
            ["app-attest", "submit", "--challenge", challengeB64, "--key-id", keyID],
            Data(attestation.base64EncodedString().utf8)
        )
        let submit = try Self.response(submitResult, step: "submit", providerID: providerID)
        switch submit["status"] as? String {
        case "recorded":
            store.setKeyID(keyID, for: providerID)
            store.clearInvalidKey(for: providerID)
            return .recorded
        case "already_recorded":
            rememberRecordedKeyID(submit, providerID: providerID)
            if rotate {
                throw EnrollmentError(reason: "rotation_rejected")
            }
            return .alreadyRecorded
        default:
            throw EnrollmentError(reason: "submit_unexpected_status")
        }
    }

    /// Keeps the key id an `already_recorded` answer names (SPEC-033
    /// §5.7.1). An older coordinator names none; the key id stays unknown.
    private func rememberRecordedKeyID(_ object: [String: Any], providerID: String) {
        if let keyID = object["key_id"] as? String {
            store.setKeyID(keyID, for: providerID)
        }
    }

    private static func response(
        _ result: AppAttestCLIResult,
        step: String,
        providerID: String
    ) throws -> [String: Any] {
        guard result.status == 0 else {
            throw EnrollmentError(reason: "\(step)_exit_\(result.status)")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: result.stdout)) as? [String: Any] else {
            throw EnrollmentError(reason: "\(step)_unparseable")
        }
        guard object["provider_id"] as? String == providerID else {
            throw EnrollmentError(reason: "\(step)_provider_mismatch")
        }
        return object
    }

    /// Spawns the same provider CLI the payout flow uses. The provider bearer
    /// stays in CLI custody; only public enrollment values cross argv/stdin.
    static let runProviderCLI: AppAttestCLIRunner = { arguments, stdin in
        try await runProcess(try CLIUpdateRunner.resolveExecutableURL(), arguments: arguments, stdin: stdin)
    }

    /// Runs `executable`, feeding `stdin` after launch and draining output,
    /// and kills it after `timeout` seconds.
    static func runProcess(
        _ executable: URL,
        arguments: [String],
        stdin: Data?,
        timeout: TimeInterval = 120
    ) async throws -> AppAttestCLIResult {
        if let stdin, stdin.count > 32 * 1024 {
            throw EnrollmentError(reason: "stdin_too_large")
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let input = Pipe()
                let output = Pipe()
                let errors = Pipe()
                // An early child exit must surface as EPIPE, never SIGPIPE.
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                process.standardInput = input
                process.standardOutput = output
                process.standardError = errors
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Launch first, then feed stdin concurrently with draining
                // stdout/stderr, so a full pipe can never block before the
                // child (and the timeout below) exist.
                let writer = input.fileHandleForWriting
                DispatchQueue.global(qos: .utility).async {
                    if let stdin {
                        try? writer.write(contentsOf: stdin)
                    }
                    try? writer.close()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    if process.isRunning { process.terminate() }
                }
                let stderr = StderrBox()
                let stderrRead = DispatchGroup()
                stderrRead.enter()
                DispatchQueue.global(qos: .utility).async {
                    stderr.data = errors.fileHandleForReading.readDataToEndOfFile()
                    stderrRead.leave()
                }
                let stdout = output.fileHandleForReading.readDataToEndOfFile()
                stderrRead.wait()
                process.waitUntilExit()
                continuation.resume(returning: AppAttestCLIResult(
                    stdout: stdout,
                    stderr: stderr.data,
                    status: process.terminationStatus
                ))
            }
        }
    }

    /// Written once by the reader before `DispatchGroup.leave`, read after `wait`.
    private final class StderrBox: @unchecked Sendable {
        var data = Data()
    }
}
