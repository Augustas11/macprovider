import Darwin
import Foundation

/// SPEC-049 encoded posture response cap. Matches coordinator `MaxPrivacyPostureResponseBytes`.
private let maxPrivacyPostureResponseBytes = 8192

/// Creates `<state>/privacy` at mode 0700. `RelayBlindSecureDirectory` creates only the leaf,
/// so the privacy journal and the fixture SE file need this parent first.
enum PrivacyStateDirectory {
    static func prepare(stateRoot: URL) throws -> URL {
        let privacy = stateRoot.appendingPathComponent("privacy", isDirectory: true)
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: privacy.path) {
            try fileManager.createDirectory(
                at: privacy,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: privacy.path)
        let attributes = try fileManager.attributesOfItem(atPath: privacy.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        guard (mode & 0o777) == 0o700 else {
            throw RelayBlindProviderError.invalidConfiguration("privacy state directory mode")
        }
        return privacy
    }

    static func executionJournal(stateRoot: URL) throws -> URL {
        try prepare(stateRoot: stateRoot).appendingPathComponent("execution-journal", isDirectory: true)
    }
}

/// SPEC-049 posture signer. Sequence is in-memory and starts at 1.
/// A probe failure or decrypt-recheck failure stops responses and privacy-key advertisement
/// for this instance even if the process-global recheck flag is later cleared (R007/R017).
final class PrivacyPostureResponder: @unchecked Sendable {
    private let lock = NSLock()
    private let probe: any PrivacyPostureProbe
    private let seSigner: any SEBlobSigner
    private let seKeyBackend: String
    private let relayBlindRuntime: RelayBlindProviderRuntime
    private let providerID: String
    private let binaryVersion: String
    private let additionalEligibilityCheck: (@Sendable () -> Bool)?
    private var sequence: UInt64 = 0
    private var advertisingDisabled = false
    private var decryptFailureLatched = false
    private var hasAdvertisedKeys = false
    /// SPEC-049-R031: the outstanding rotation (nonce and the new identity
    /// public key it offered) and the last time a rotation was requested.
    private var pendingRotation: (nonce: String, identityPublicKey: String)?
    private var lastRotationRequest: Date?
    /// Minimum spacing between rotation requests on one process.
    static let rotationRequestInterval: TimeInterval = 600

    init(
        probe: any PrivacyPostureProbe,
        seSigner: any SEBlobSigner,
        seKeyBackend: String,
        relayBlindRuntime: RelayBlindProviderRuntime,
        providerID: String,
        binaryVersion: String,
        additionalEligibilityCheck: (@Sendable () -> Bool)? = nil
    ) {
        self.probe = probe
        self.seSigner = seSigner
        self.seKeyBackend = seKeyBackend
        self.relayBlindRuntime = relayBlindRuntime
        self.providerID = providerID
        self.binaryVersion = binaryVersion
        self.additionalEligibilityCheck = additionalEligibilityCheck
    }

    var isAdvertisingDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        noteDecryptRecheckLocked()
        return advertisingDisabled
    }

    /// Nil means omit `privacy_key_records`. An empty array is an honest empty advertisement.
    /// Once a failure latches after keys were advertised, this returns an explicit empty array so the
    /// coordinator revokes eligibility now rather than at posture max-age.
    func privacyKeyRecords(now: Date = Date()) -> [[String: Any]]? {
        lock.lock()
        defer { lock.unlock() }
        guard let observation = healthyObservationLocked() else { return latchedWithdrawalLocked() }
        do {
            switch try buildRecordsLocked(observation: observation, now: now) {
            case .disabled:
                return latchedWithdrawalLocked()
            case .ready(let records, _):
                hasAdvertisedKeys = true
                return records
            }
        } catch {
            return nil
        }
    }

    /// SPEC-049 §4.10 enrollment claim: the public relay-blind identity and
    /// Secure Enclave keys the coordinator may enroll after a verified
    /// posture. Nil once advertising is latched off, so a failed host never
    /// asks to be enrolled.
    func enrollmentClaim() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        noteDecryptRecheckLocked()
        guard !advertisingDisabled else { return nil }
        let sePublicKey = seSigner.publicKeyRaw
        guard sePublicKey.count == 64 else { return nil }
        return [
            "version": PrivacyClassConstants.enrollmentVersion,
            "identity_public_key": relayBlindRuntime.identityPublicKeyBase64URL(),
            "se_public_key": sePublicKey.base64EncodedString(),
        ]
    }

    func respond(to challenge: [String: Any], assignedSession: String, now: Date = Date()) throws -> [String: Any]? {
        try respondWithCodeBound(to: challenge, assignedSession: assignedSession, now: now)?.response
    }

    /// `respond(to:)` plus the SPEC-049-R035 attestor request for exactly the
    /// posture it built: its digest and the keys that signed it.
    func respondWithCodeBound(to challenge: [String: Any], assignedSession: String, now: Date = Date()) throws -> PrivacyPostureReply? {
        try parseChallenge(challenge)
        guard privacyVisibleASCII(assignedSession, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              let nonce = challenge["nonce"] as? String else {
            throw PrivacyClassError.invalidMaterial
        }
        lock.lock()
        defer { lock.unlock() }
        guard let observation = healthyObservationLocked() else { return nil }
        let built = try buildRecordsLocked(observation: observation, now: now)
        let digests: [String]
        switch built {
        case .disabled:
            return nil
        case .ready(_, let values):
            digests = values
        }
        let statement = try nextStatementLocked(
            observation: observation,
            nonce: nonce,
            assignedSession: assignedSession,
            digests: digests,
            now: now
        )
        let framing = try statement.framing()
        guard seSigner.publicKeyRaw.count == 64 else { throw PrivacyClassError.invalidMaterial }
        let seSignature = RelayBlindBase64URL.encode(try seSigner.sign(framing))
        let identitySignature = try relayBlindRuntime.identitySignatureBase64URL(for: framing)
        let response: [String: Any] = [
            "type": "privacy_posture_response",
            "version": 1,
            "statement": statement.wireObject,
            "se_signature": seSignature,
            "identity_signature": identitySignature,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: response, options: [.withoutEscapingSlashes])
        guard encoded.count <= maxPrivacyPostureResponseBytes else { throw PrivacyClassError.invalidMaterial }
        return PrivacyPostureReply(
            response: response,
            codeBoundRequest: PrivacyCodeBoundRequest(
                statement: statement,
                framing: framing,
                sePublicKeyRaw: seSigner.publicKeyRaw,
                identityPublicKey: relayBlindRuntime.identityPublicKeyBase64URL()
            )
        )
    }

    /// SPEC-049-R031: asks for a rotation nonce when a staged identity key
    /// exists and the last request is at least `rotationRequestInterval` old. A coordinator without rotation support
    /// ignores the request, and the provider keeps its enrolled key.
    func rotationRequest(now: Date = Date()) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        noteDecryptRecheckLocked()
        guard !advertisingDisabled else { return nil }
        if let lastRotationRequest, now.timeIntervalSince(lastRotationRequest) < Self.rotationRequestInterval {
            return nil
        }
        let staged = try? relayBlindRuntime.stagedIdentity()
        guard staged != nil else { return nil }
        lastRotationRequest = now
        return ["type": "privacy_key_rotation_request", "version": 1]
    }

    /// Builds the signed `privacy_key_rotation` for a coordinator rotation
    /// challenge: a fresh posture bound by digest, signed by the enrolled
    /// Secure Enclave key, the current identity key, and the staged key.
    func respondToRotation(challenge: [String: Any], assignedSession: String, now: Date = Date()) throws -> [String: Any]? {
        guard Set(challenge.keys) == ["type", "version", "nonce", "issued_at_unix"],
              challenge["type"] as? String == "privacy_key_rotation_challenge",
              strictJSONInt64(challenge["version"]) == 1,
              let nonce = challenge["nonce"] as? String,
              strictJSONInt64(challenge["issued_at_unix"]) != nil,
              privacyVisibleASCII(assignedSession, maxBytes: PrivacyClassConstants.maxIdentifierBytes) else {
            throw PrivacyClassError.invalidMaterial
        }
        _ = try RelayBlindBase64URL.decode(nonce, exactCount: 32)
        lock.lock()
        defer { lock.unlock() }
        guard let observation = healthyObservationLocked(),
              let staged = try relayBlindRuntime.stagedIdentity() else {
            return nil
        }
        let digests: [String]
        switch try buildRecordsLocked(observation: observation, now: now) {
        case .disabled:
            return nil
        case .ready(_, let values):
            digests = values
        }
        let posture = try nextStatementLocked(
            observation: observation,
            nonce: nonce,
            assignedSession: assignedSession,
            digests: digests,
            now: now
        )
        let sePublicKey = seSigner.publicKeyRaw
        guard sePublicKey.count == 64 else { throw PrivacyClassError.invalidMaterial }
        let nextPublicKey = RelayBlindBase64URL.encode(staged.publicKey.rawRepresentation)
        let statement = PrivacyKeyRotationStatement(
            version: PrivacyClassConstants.keyRotationVersion,
            privacyClass: PrivacyClassConstants.v1,
            providerID: providerID,
            assignedSession: assignedSession,
            nonce: nonce,
            issuedAtUnix: Int64(now.timeIntervalSince1970),
            previousIdentityPublicKey: relayBlindRuntime.identityPublicKeyBase64URL(),
            identityPublicKey: nextPublicKey,
            sePublicKey: sePublicKey.base64EncodedString(),
            postureDigest: try posture.digest()
        )
        let framing = try statement.framing()
        let message: [String: Any] = [
            "type": "privacy_key_rotation",
            "version": 1,
            "statement": statement.wireObject,
            "posture": posture.wireObject,
            "se_signature": RelayBlindBase64URL.encode(try seSigner.sign(framing)),
            "previous_identity_signature": try relayBlindRuntime.identitySignatureBase64URL(for: framing),
            "identity_signature": RelayBlindBase64URL.encode(try staged.signature(for: framing)),
        ]
        let encoded = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        guard encoded.count <= PrivacyClassConstants.maxKeyRotationBytes else { throw PrivacyClassError.invalidMaterial }
        pendingRotation = (nonce, nextPublicKey)
        return message
    }

    /// Applies a `privacy_key_rotation_result`. Only an `accepted` result for
    /// the outstanding nonce switches the identity key; it returns true then,
    /// so the caller re-advertises under the new key. Anything else keeps the
    /// enrolled key.
    func applyRotationResult(_ result: [String: Any]) throws -> Bool {
        guard Set(result.keys) == ["type", "version", "nonce", "status", "reason"],
              result["type"] as? String == "privacy_key_rotation_result",
              strictJSONInt64(result["version"]) == 1,
              let nonce = result["nonce"] as? String,
              let status = result["status"] as? String,
              result["reason"] is String else {
            throw PrivacyClassError.invalidMaterial
        }
        lock.lock()
        defer { lock.unlock() }
        // A staged key the coordinator can never accept (pinned identity, or
        // a key already enrolled somewhere) is discarded instead of retried.
        if status == "rejected",
           let reason = result["reason"] as? String,
           reason == "rotation_key_in_use" || reason == "rotation_identity_pinned",
           nonce.isEmpty || nonce == pendingRotation?.nonce {
            pendingRotation = nil
            try relayBlindRuntime.discardStagedIdentity()
            return false
        }
        // The pending rotation stays until a promotion succeeds; a lost or
        // rejected result is retried by the next request, and the
        // coordinator acknowledges a retry of an accepted rotation.
        guard let pending = pendingRotation, status == "accepted", nonce == pending.nonce else { return false }
        try relayBlindRuntime.promoteStagedIdentity(expectedPublicKey: pending.identityPublicKey)
        pendingRotation = nil
        return true
    }

    /// The next posture statement. Sequence is strictly increasing per
    /// process across posture responses and rotations.
    private func nextStatementLocked(
        observation: PrivacyPostureObservation,
        nonce: String,
        assignedSession: String,
        digests: [String],
        now: Date
    ) throws -> PrivacyPostureStatement {
        guard sequence < UInt64.max else { throw PrivacyClassError.invalidMaterial }
        sequence += 1
        let issuedAt = Int64(now.timeIntervalSince1970)
        return PrivacyPostureStatement(
            version: PrivacyClassConstants.postureVersion,
            privacyClass: PrivacyClassConstants.v1,
            providerID: providerID,
            assignedSession: assignedSession,
            nonce: nonce,
            sequence: sequence,
            issuedAtUnix: issuedAt,
            binaryVersion: observation.binaryVersion,
            codeCDHash: observation.codeCDHash,
            teamID: observation.teamID,
            signingIdentifier: observation.signingIdentifier,
            hardenedRuntime: observation.hardenedRuntime,
            libraryValidation: observation.libraryValidation,
            getTaskAllow: observation.getTaskAllow,
            csDebugged: observation.csDebugged,
            pTraced: observation.pTraced,
            ptDenyAttachApplied: observation.ptDenyAttachApplied,
            coreDumpsDisabled: observation.coreDumpsDisabled,
            sipEnabled: observation.sipEnabled,
            runtimeSource: observation.runtimeSource,
            diagnosticEnvClear: observation.diagnosticEnvClear,
            kvDiskTierDisabled: observation.kvDiskTierDisabled,
            seKeyBackend: seKeyBackend,
            privacyKeyRecordDigests: digests
        )
    }

    private func latchedWithdrawalLocked() -> [[String: Any]]? {
        advertisingDisabled && hasAdvertisedKeys ? [] : nil
    }

    private func noteDecryptRecheckLocked() {
        if PrivacyRuntimeHardening.decryptRecheckFailed {
            decryptFailureLatched = true
            advertisingDisabled = true
        }
    }

    /// Calls `observe()`, which on the production probe runs `ptrace(PT_DENY_ATTACH)`.
    private func healthyObservationLocked() -> PrivacyPostureObservation? {
        noteDecryptRecheckLocked()
        if advertisingDisabled { return nil }
        let observation = probe.observe()
        // #2537: no signature verdict yet. Claim nothing, and do not latch:
        // the check is still running and a later observation gets its verdict.
        if observation.codeIdentityPending { return nil }
        if let additionalEligibilityCheck, !additionalEligibilityCheck() {
            advertisingDisabled = true
            return nil
        }
        if !postureAcceptable(observation) || probe.isTracedOrDebugged() {
            advertisingDisabled = true
            return nil
        }
        return observation
    }

    private func postureAcceptable(_ observation: PrivacyPostureObservation) -> Bool {
        observation.failureReasons.isEmpty
            && observation.hardenedRuntime
            && observation.libraryValidation
            && !observation.getTaskAllow
            && !observation.csDebugged
            && !observation.pTraced
            && observation.ptDenyAttachApplied
            && observation.coreDumpsDisabled
            && observation.sipEnabled
            && observation.diagnosticEnvClear
            && observation.kvDiskTierDisabled
            && observation.runtimeSource == PrivacyClassConstants.runtimeSource
            && observation.binaryVersion == binaryVersion
    }

    private enum BuiltRecords {
        case ready([[String: Any]], digests: [String])
        case disabled
    }

    private func buildRecordsLocked(observation: PrivacyPostureObservation, now: Date) throws -> BuiltRecords {
        let records = try relayBlindRuntime.advertisedRecords(now: now)
        if records.count > PrivacyClassConstants.maxKeyRecordDigests {
            advertisingDisabled = true
            return .disabled
        }
        let sorted = records.sorted {
            $0.keyRecordDigest.utf8.lexicographicallyPrecedes($1.keyRecordDigest.utf8)
        }
        var wire: [[String: Any]] = []
        var digests: [String] = []
        wire.reserveCapacity(sorted.count)
        digests.reserveCapacity(sorted.count)
        for record in sorted {
            let attestation = PrivacyKeyAttestation(
                version: PrivacyClassConstants.keyAttestationVersion,
                keyRecordDigest: record.keyRecordDigest,
                privacyClass: PrivacyClassConstants.v1,
                assurance: PrivacyClassConstants.assurance,
                binaryVersion: observation.binaryVersion,
                codeCDHash: observation.codeCDHash,
                notBeforeUnix: record.notBeforeUnix,
                expiresAtUnix: record.expiresAtUnix
            )
            let signature = try relayBlindRuntime.identitySignatureBase64URL(for: try attestation.framing())
            wire.append([
                "key_record": record.wireObject,
                "privacy_key_attestation": attestation.wireObject,
                "signature": signature,
            ])
            digests.append(record.keyRecordDigest)
        }
        return .ready(wire, digests: digests)
    }

    private func parseChallenge(_ object: [String: Any]) throws {
        guard Set(object.keys) == ["type", "version", "nonce", "issued_at_unix"],
              object["type"] as? String == "privacy_posture_challenge",
              strictJSONInt64(object["version"]) == 1,
              let nonce = object["nonce"] as? String,
              strictJSONInt64(object["issued_at_unix"]) != nil else {
            throw PrivacyClassError.invalidMaterial
        }
        _ = try RelayBlindBase64URL.decode(nonce, exactCount: 32)
    }
}

private func privacyVisibleASCII(_ value: String, maxBytes: Int) -> Bool {
    let bytes = Array(value.utf8)
    return !bytes.isEmpty && bytes.count <= maxBytes && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
}

private func strictJSONInt64(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let text = number.stringValue
    guard !text.contains("."), !text.lowercased().contains("e") else { return nil }
    return Int64(text)
}

#if MACPROVIDER_TEST_FIXTURES
// SPEC-049 fixture seams: debug/test builds only. A release CLI cannot reach them.

/// All-green fixture probe. `codeCDHash` defaults to a 40-hex stand-in for the plan token `f1x7`,
/// which is not lowercase hex and cannot be signed under SPEC-049 §4.3.
struct FixturePrivacyPostureProbe: PrivacyPostureProbe {
    static let defaultCodeCDHash = "f1a7" + String(repeating: "0", count: 36)
    // SPEC-049 team ids are exactly 10 of A-Z and 0-9. "FIXTURE0001" is 11.
    static let teamID = "FIXTURE001"
    static let signingIdentifier = "live.malibu.provider.cli"

    var traced: Bool
    var codeCDHash: String
    var binaryVersion: String

    func observe() -> PrivacyPostureObservation {
        PrivacyPostureObservation(
            hardenedRuntime: true,
            libraryValidation: true,
            getTaskAllow: false,
            csDebugged: traced,
            pTraced: traced,
            ptDenyAttachApplied: true,
            coreDumpsDisabled: true,
            sipEnabled: true,
            diagnosticEnvClear: true,
            kvDiskTierDisabled: true,
            runtimeSource: PrivacyClassConstants.runtimeSource,
            codeCDHash: codeCDHash,
            teamID: Self.teamID,
            signingIdentifier: Self.signingIdentifier,
            binaryVersion: binaryVersion,
            failureReasons: traced ? ["p_traced"] : []
        )
    }

    func isTracedOrDebugged() -> Bool { traced }
}

enum FixturePrivacySEKey {
    static let fileName = "se-p256.raw"

    static func loadOrCreate(stateRoot: URL) throws -> SELivenessTestSigning {
        let privacy = try PrivacyStateDirectory.prepare(stateRoot: stateRoot)
        let url = privacy.appendingPathComponent(fileName)
        if var existing = try readSEBlob(url) {
            defer { existing.resetBytes(in: 0..<existing.count) }
            return try SELivenessTestSigning.load(externalPrivateRepresentation: existing)
        }
        let created = try SELivenessTestSigning.generate()
        var blob = try created.externalPrivateRepresentation()
        defer { blob.resetBytes(in: 0..<blob.count) }
        do {
            try writeExclusiveSEBlob(url, data: blob)
        } catch PrivacySEFileError.alreadyExists {
            var raced = try readSEBlob(url) ?? Data()
            defer { raced.resetBytes(in: 0..<raced.count) }
            guard !raced.isEmpty else { throw PrivacySEFileError.unavailable }
            return try SELivenessTestSigning.load(externalPrivateRepresentation: raced)
        }
        return created
    }
}

private enum PrivacySEFileError: Error {
    case unavailable
    case alreadyExists
}

func privacyFixtureCDHash(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard bytes.count == 40 else { return false }
    return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

private func readSEBlob(_ url: URL) throws -> Data? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
    if fd < 0 {
        if errno == ENOENT { return nil }
        throw PrivacySEFileError.unavailable
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw PrivacySEFileError.unavailable }
    guard (info.st_mode & S_IFMT) == S_IFREG,
          info.st_uid == getuid(),
          (info.st_mode & 0o777) == 0o600,
          info.st_size >= 1,
          info.st_size <= 512 else {
        throw PrivacySEFileError.unavailable
    }
    let size = Int(info.st_size)
    var data = Data(count: size)
    let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, size) }
    guard count == size else { throw PrivacySEFileError.unavailable }
    return data
}

private func writeExclusiveSEBlob(_ url: URL, data: Data) throws {
    guard (1...512).contains(data.count) else { throw PrivacySEFileError.unavailable }
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    if fd < 0 {
        if errno == EEXIST { throw PrivacySEFileError.alreadyExists }
        throw PrivacySEFileError.unavailable
    }
    var success = false
    defer {
        close(fd)
        if !success { unlink(url.path) }
    }
    guard fchmod(fd, 0o600) == 0 else { throw PrivacySEFileError.unavailable }
    var written = 0
    while written < data.count {
        let count = data.withUnsafeBytes { raw in
            write(fd, raw.baseAddress!.advanced(by: written), data.count - written)
        }
        guard count > 0 else { throw PrivacySEFileError.unavailable }
        written += count
    }
    var info = stat()
    guard fstat(fd, &info) == 0,
          (info.st_mode & S_IFMT) == S_IFREG,
          info.st_uid == getuid(),
          (info.st_mode & 0o777) == 0o600,
          fsync(fd) == 0 else {
        throw PrivacySEFileError.unavailable
    }
    success = true
}
#endif
