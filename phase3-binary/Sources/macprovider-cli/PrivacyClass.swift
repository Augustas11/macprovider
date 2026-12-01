import CryptoKit
import Foundation

enum PrivacyClassConstants {
    static let v1 = "operator_constrained_beta_v1"
    static let assurance = "device_bound_self_attested_beta"
    static let responseEncryption = "buyer_provider_aead_v1"
    static let reservationVersion = "privacy-class-reservation-v1"
    static let responseVersion = "privacy-response-v1"
    static let finalVersion = "privacy-response-final-v1"
    static let postureVersion = "privacy-posture-v1"
    static let postureDomain = "macprovider/spec049/posture/v1"
    static let keyAttestationVersion = "privacy-key-attestation-v1"
    static let enrollmentVersion = "privacy-enrollment-v1"
    static let keyAttestationDomain = "macprovider/spec049/key-attestation/v1"
    static let keyRotationVersion = "privacy-key-rotation-v1"
    static let keyRotationDomain = "macprovider/spec049/key-rotation/v1"
    /// SPEC-049 §4.12 cap on one encoded `privacy_key_rotation` message.
    static let maxKeyRotationBytes = 16384
    static let responseKeyLabel = "macprovider/spec049/response/aead/v1"
    static let responseNoncePrefixLabel = "macprovider/spec049/response/nonce-prefix/v1"
    static let frameObject = "macprovider.privacy_frame"
    static let responseObject = "macprovider.privacy_response"
    static let runtimeSource = "native_mlx"
    static let seBackendFile = "file"
    static let seBackendKeychain = "keychain"
    static let finalStatusComplete = "complete"
    static let finalStatusError = "error"
    static let finalStatusCancelled = "cancelled"
    static let downgradeRejected = "privacy_class_downgrade_rejected"
    static let postureStale = "privacy_class_posture_stale"
    /// SPEC-049-R008. `expires_at_unix - not_before_unix` must stay within this.
    static let maxKeyLifetimeSeconds: Int64 = 3600
    static let maxKeyRecordDigests = 8
    static let maxIdentifierBytes = 128
}

enum PrivacyClassError: Error, Equatable, CustomStringConvertible {
    case invalidMaterial

    var description: String { "privacy_class_invalid_material" }
}

/// SPEC-041 transcript domain. Response HKDF uses it as the salt, with SPEC-049 labels.
private let privacyTranscriptDomain = "macprovider/spec041/relay-blind/transcript/v1"

struct PrivacyResponseSealer: Sendable {
    private let key: SymmetricKey
    private let noncePrefix: Data
    private let envelopeDigest: String
    private let kid: String
    private let requestID: String
    private let stream: Bool
    private(set) var nextSeq: UInt64

    init(sharedSecret: SharedSecret, aad: Data, envelopeDigest: String, kid: String, requestID: String, stream: Bool) throws {
        let derived = try Self.derive(sharedSecret: sharedSecret, aad: aad)
        try Self.validateContext(envelopeDigest: envelopeDigest, kid: kid, requestID: requestID)
        self.key = derived.key
        self.noncePrefix = derived.noncePrefix
        self.envelopeDigest = envelopeDigest
        self.kid = kid
        self.requestID = requestID
        self.stream = stream
        self.nextSeq = 0
    }

    static func derive(sharedSecret: SharedSecret, aad: Data) throws -> (key: SymmetricKey, noncePrefix: Data) {
        var shared = sharedSecret.withUnsafeBytes { Data($0) }
        defer { PrivacyLockedBuffer.secureZero(&shared) }
        guard shared.count == 32 else { throw PrivacyClassError.invalidMaterial }
        var accumulator: UInt8 = 0
        for byte in shared { accumulator |= byte }
        guard accumulator != 0 else { throw PrivacyClassError.invalidMaterial }
        let transcript = Data(SHA256.hash(data: Data(privacyTranscriptDomain.utf8) + aad))
        let key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcript,
            sharedInfo: Data(PrivacyClassConstants.responseKeyLabel.utf8),
            outputByteCount: 32
        )
        let prefixKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcript,
            sharedInfo: Data(PrivacyClassConstants.responseNoncePrefixLabel.utf8),
            outputByteCount: 4
        )
        let noncePrefix = prefixKey.withUnsafeBytes { Data($0) }
        guard noncePrefix.count == 4 else { throw PrivacyClassError.invalidMaterial }
        return (key, noncePrefix)
    }

    /// `aad` is the envelope AAD. `envelopeDigest` and `kid` are canonical base64url text.
    static func frameAAD(envelopeDigest: String, kid: String, requestID: String, stream: Bool, seq: UInt64, final: Bool) -> Data {
        var framed = Data()
        framed.appendFramed(Data(PrivacyClassConstants.responseVersion.utf8))
        framed.appendFramed(Data(envelopeDigest.utf8))
        framed.appendFramed(Data(kid.utf8))
        framed.appendFramed(Data(requestID.utf8))
        framed.appendUnsigned64(stream ? 1 : 0)
        framed.appendUnsigned64(seq)
        framed.appendUnsigned64(final ? 1 : 0)
        return framed
    }

    /// SPEC-041-R003 v0.8.0 / SPEC-049-R014 v0.9.0 (H1): canonical request
    /// power-of-two bucket padding and response 256-byte bucket padding.
    static let requestPaddingMinBucketBytes = 256
    static let responsePaddingBucketBytes = 256
    static let responseFlushTickNanoseconds: UInt64 = 100_000_000 // 100 ms (TTFT added delay <= 100 ms)

    /// Seals one frame from a best-effort `mlock`-backed buffer and zeroes
    /// `plaintext` in place with `memset_s` before returning, including on failure.
    /// When `padded` is true (SPEC-049-R014 v0.9.0), the plaintext is wrapped in
    /// canonical 256-byte bucket `MPR1` padding before encryption.
    mutating func seal(_ plaintext: inout Data, final: Bool, padded: Bool = false) throws -> [String: Any] {
        defer { PrivacyLockedBuffer.secureZero(&plaintext) }
        var body: Data
        if padded {
            body = try PrivacyPayloadPadding.padResponse(plaintext, maxBytes: RelayBlindEnvelope.maxCiphertextBytes)
        } else {
            body = plaintext
        }
        let lockedBody = PrivacyLockedBuffer(consuming: &body)
        defer { lockedBody.zeroAndRelease() }
        guard lockedBody.count <= RelayBlindEnvelope.maxCiphertextBytes else {
            throw PrivacyClassError.invalidMaterial
        }
        guard nextSeq < (UInt64(1) << 32) else { throw PrivacyClassError.invalidMaterial }
        let seq = nextSeq
        var nonceBytes = Data()
        nonceBytes.reserveCapacity(12)
        nonceBytes.append(noncePrefix)
        nonceBytes.appendUnsigned64(seq)
        defer { PrivacyLockedBuffer.secureZero(&nonceBytes) }
        let nonce: AES.GCM.Nonce
        let box: AES.GCM.SealedBox
        do {
            nonce = try AES.GCM.Nonce(data: nonceBytes)
            box = try lockedBody.withBorrowedData { bodyView in
                try AES.GCM.seal(
                    bodyView,
                    using: key,
                    nonce: nonce,
                    authenticating: Self.frameAAD(
                        envelopeDigest: envelopeDigest,
                        kid: kid,
                        requestID: requestID,
                        stream: stream,
                        seq: seq,
                        final: final
                    )
                )
            }
        } catch {
            throw PrivacyClassError.invalidMaterial
        }
        var sealed = box.ciphertext
        sealed.append(box.tag)
        nextSeq = seq + 1
        return [
            "object": PrivacyClassConstants.frameObject,
            "version": PrivacyClassConstants.responseVersion,
            "seq": seq,
            "final": final,
            "ciphertext": RelayBlindBase64URL.encode(sealed),
        ]
    }

    private static func validateContext(envelopeDigest: String, kid: String, requestID: String) throws {
        guard (try? decodePrivacyFixed(envelopeDigest, count: 32)) != nil,
              (try? decodePrivacyFixed(kid, count: 16)) != nil,
              visiblePrivacyASCII(requestID, maxBytes: PrivacyClassConstants.maxIdentifierBytes) else {
            throw PrivacyClassError.invalidMaterial
        }
    }
}

struct PrivacyPostureStatement: Sendable, Equatable {
    let version: String
    let privacyClass: String
    let providerID: String
    let assignedSession: String
    let nonce: String
    let sequence: UInt64
    let issuedAtUnix: Int64
    let binaryVersion: String
    let codeCDHash: String
    let teamID: String
    let signingIdentifier: String
    let hardenedRuntime: Bool
    let libraryValidation: Bool
    let getTaskAllow: Bool
    let csDebugged: Bool
    let pTraced: Bool
    let ptDenyAttachApplied: Bool
    let coreDumpsDisabled: Bool
    let sipEnabled: Bool
    let runtimeSource: String
    let diagnosticEnvClear: Bool
    let kvDiskTierDisabled: Bool
    let seKeyBackend: String
    /// Framed in the given order. Must already be strictly ascending; framing does not sort.
    let privacyKeyRecordDigests: [String]

    var wireObject: [String: Any] {
        [
            "version": version,
            "privacy_class": privacyClass,
            "provider_id": providerID,
            "assigned_session": assignedSession,
            "nonce": nonce,
            "sequence": sequence,
            "issued_at_unix": issuedAtUnix,
            "binary_version": binaryVersion,
            "code_cdhash": codeCDHash,
            "team_id": teamID,
            "signing_identifier": signingIdentifier,
            "hardened_runtime": hardenedRuntime,
            "library_validation": libraryValidation,
            "get_task_allow": getTaskAllow,
            "cs_debugged": csDebugged,
            "p_traced": pTraced,
            "pt_deny_attach_applied": ptDenyAttachApplied,
            "core_dumps_disabled": coreDumpsDisabled,
            "sip_enabled": sipEnabled,
            "runtime_source": runtimeSource,
            "diagnostic_env_clear": diagnosticEnvClear,
            "kv_disk_tier_disabled": kvDiskTierDisabled,
            "se_key_backend": seKeyBackend,
            "privacy_key_record_digests": privacyKeyRecordDigests,
        ]
    }

    /// SPEC-049-R006 booleans are not enforced. A failing posture still frames so the coordinator can quarantine it.
    func framing() throws -> Data {
        try validate()
        let nonceBytes = try decodePrivacyFixed(nonce, count: 32)
        var framed = Data()
        for value in [PrivacyClassConstants.postureDomain, version, privacyClass, providerID, assignedSession] {
            framed.appendFramed(Data(value.utf8))
        }
        framed.appendFramed(nonceBytes)
        framed.appendUnsigned64(sequence)
        framed.appendSigned64(issuedAtUnix)
        for value in [binaryVersion, codeCDHash, teamID, signingIdentifier] {
            framed.appendFramed(Data(value.utf8))
        }
        for flag in [hardenedRuntime, libraryValidation, getTaskAllow, csDebugged, pTraced, ptDenyAttachApplied, coreDumpsDisabled, sipEnabled] {
            framed.appendUnsigned64(flag ? 1 : 0)
        }
        framed.appendFramed(Data(runtimeSource.utf8))
        framed.appendUnsigned64(diagnosticEnvClear ? 1 : 0)
        framed.appendUnsigned64(kvDiskTierDisabled ? 1 : 0)
        framed.appendFramed(Data(seKeyBackend.utf8))
        guard privacyKeyRecordDigests.count <= Int(UInt32.max) else { throw PrivacyClassError.invalidMaterial }
        framed.appendUnsigned32(UInt32(privacyKeyRecordDigests.count))
        for digest in privacyKeyRecordDigests {
            framed.appendFramed(Data(digest.utf8))
        }
        return framed
    }

    private func validate() throws {
        guard version == PrivacyClassConstants.postureVersion,
              privacyClass == PrivacyClassConstants.v1,
              runtimeSource == PrivacyClassConstants.runtimeSource,
              visiblePrivacyASCII(providerID, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              visiblePrivacyASCII(assignedSession, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              (try? decodePrivacyFixed(nonce, count: 32)) != nil,
              visiblePrivacyASCII(binaryVersion, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              validPrivacyCDHash(codeCDHash),
              validPrivacyTeamID(teamID),
              visiblePrivacyASCII(signingIdentifier, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              seKeyBackend == PrivacyClassConstants.seBackendFile || seKeyBackend == PrivacyClassConstants.seBackendKeychain,
              validPrivacyDigestSet(privacyKeyRecordDigests) else {
            throw PrivacyClassError.invalidMaterial
        }
    }
}

extension PrivacyPostureStatement {
    /// SPEC-049 §4.12 `posture_digest`: base64url SHA-256 of the posture framing.
    func digest() throws -> String {
        RelayBlindBase64URL.encode(Data(SHA256.hash(data: try framing())))
    }
}

/// SPEC-049 §4.12 `privacy-key-rotation-v1` statement. The enrolled Secure
/// Enclave key, the enrolled identity key, and the new identity key each sign
/// its framing; the framing binds the full posture through `postureDigest`.
struct PrivacyKeyRotationStatement: Sendable, Equatable {
    let version: String
    let privacyClass: String
    let providerID: String
    let assignedSession: String
    let nonce: String
    let issuedAtUnix: Int64
    let previousIdentityPublicKey: String
    let identityPublicKey: String
    let sePublicKey: String
    let postureDigest: String

    var wireObject: [String: Any] {
        [
            "version": version,
            "privacy_class": privacyClass,
            "provider_id": providerID,
            "assigned_session": assignedSession,
            "nonce": nonce,
            "issued_at_unix": issuedAtUnix,
            "previous_identity_public_key": previousIdentityPublicKey,
            "identity_public_key": identityPublicKey,
            "se_public_key": sePublicKey,
            "posture_digest": postureDigest,
        ]
    }

    func framing() throws -> Data {
        try validate()
        let nonceBytes = try decodePrivacyFixed(nonce, count: 32)
        var framed = Data()
        for value in [PrivacyClassConstants.keyRotationDomain, version, privacyClass, providerID, assignedSession] {
            framed.appendFramed(Data(value.utf8))
        }
        framed.appendFramed(nonceBytes)
        framed.appendSigned64(issuedAtUnix)
        for value in [previousIdentityPublicKey, identityPublicKey, sePublicKey, postureDigest] {
            framed.appendFramed(Data(value.utf8))
        }
        return framed
    }

    private func validate() throws {
        guard version == PrivacyClassConstants.keyRotationVersion,
              privacyClass == PrivacyClassConstants.v1,
              visiblePrivacyASCII(providerID, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              visiblePrivacyASCII(assignedSession, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              (try? decodePrivacyFixed(nonce, count: 32)) != nil,
              (try? decodePrivacyFixed(previousIdentityPublicKey, count: 32)) != nil,
              (try? decodePrivacyFixed(identityPublicKey, count: 32)) != nil,
              previousIdentityPublicKey != identityPublicKey,
              Data(base64Encoded: sePublicKey)?.count == 64,
              Data(base64Encoded: sePublicKey)?.base64EncodedString() == sePublicKey,
              (try? decodePrivacyFixed(postureDigest, count: 32)) != nil else {
            throw PrivacyClassError.invalidMaterial
        }
    }
}

struct PrivacyKeyAttestation: Sendable, Equatable {
    let version: String
    let keyRecordDigest: String
    let privacyClass: String
    let assurance: String
    let binaryVersion: String
    let codeCDHash: String
    let notBeforeUnix: Int64
    let expiresAtUnix: Int64

    var wireObject: [String: Any] {
        [
            "version": version,
            "key_record_digest": keyRecordDigest,
            "privacy_class": privacyClass,
            "assurance": assurance,
            "binary_version": binaryVersion,
            "code_cdhash": codeCDHash,
            "not_before_unix": notBeforeUnix,
            "expires_at_unix": expiresAtUnix,
        ]
    }

    func framing() throws -> Data {
        try validate()
        var framed = Data()
        for value in [PrivacyClassConstants.keyAttestationDomain, version, keyRecordDigest, privacyClass, assurance, binaryVersion, codeCDHash] {
            framed.appendFramed(Data(value.utf8))
        }
        framed.appendSigned64(notBeforeUnix)
        framed.appendSigned64(expiresAtUnix)
        return framed
    }

    func sign(identityKey: Curve25519.Signing.PrivateKey) throws -> Data {
        try identityKey.signature(for: framing())
    }

    private func validate() throws {
        guard version == PrivacyClassConstants.keyAttestationVersion,
              privacyClass == PrivacyClassConstants.v1,
              assurance == PrivacyClassConstants.assurance,
              (try? decodePrivacyFixed(keyRecordDigest, count: 32)) != nil,
              visiblePrivacyASCII(binaryVersion, maxBytes: PrivacyClassConstants.maxIdentifierBytes),
              validPrivacyCDHash(codeCDHash),
              notBeforeUnix >= 0,
              expiresAtUnix > notBeforeUnix,
              expiresAtUnix - notBeforeUnix <= PrivacyClassConstants.maxKeyLifetimeSeconds else {
            throw PrivacyClassError.invalidMaterial
        }
    }
}

private func decodePrivacyFixed(_ text: String, count: Int) throws -> Data {
    do {
        return try RelayBlindBase64URL.decode(text, exactCount: count)
    } catch {
        throw PrivacyClassError.invalidMaterial
    }
}

private func visiblePrivacyASCII(_ value: String, maxBytes: Int) -> Bool {
    let bytes = Array(value.utf8)
    return !bytes.isEmpty && bytes.count <= maxBytes && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
}

private func validPrivacyCDHash(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard bytes.count == 40 else { return false }
    return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

private func validPrivacyTeamID(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard bytes.count == 10 else { return false }
    return bytes.allSatisfy { ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x30 && $0 <= 0x39) }
}

private func validPrivacyDigestSet(_ values: [String]) -> Bool {
    guard values.count <= PrivacyClassConstants.maxKeyRecordDigests else { return false }
    for (index, value) in values.enumerated() {
        guard (try? decodePrivacyFixed(value, count: 32)) != nil else { return false }
        if index > 0 && value <= values[index - 1] { return false }
    }
    return true
}

/// SPEC-041-R003 v0.8.0 / SPEC-049-R014 v0.9.0 (H1): canonical payload padding
/// shared byte-for-byte with Go `relayblind/padding.go`.
/// - Requests: `"MPD1"` || u32be(len) || plaintext || 0x00* padded to power-of-two bucket (min 256 B).
/// - Responses: `"MPR1"` || u32be(len) || plaintext || 0x00* padded to 256-byte bucket (min 256 B).
enum PrivacyPayloadPadding {
    private static let requestMagic = Data([0x4d, 0x50, 0x44, 0x31])  // "MPD1"
    private static let responseMagic = Data([0x4d, 0x50, 0x52, 0x31]) // "MPR1"
    private static let headerBytes = 8

    static func padRequest(_ plaintext: Data, maxBytes: Int = RelayBlindEnvelope.maxCiphertextBytes) throws -> Data {
        let needed = headerBytes + plaintext.count
        guard needed <= maxBytes else { throw PrivacyClassError.invalidMaterial }
        var bucket = PrivacyResponseSealer.requestPaddingMinBucketBytes
        while bucket < needed {
            let next = bucket &<< 1
            if next <= 0 || next > maxBytes {
                bucket = maxBytes
                break
            }
            bucket = next
        }
        if bucket > maxBytes { bucket = maxBytes }
        return encodeCanonical(magic: requestMagic, plaintext: plaintext, targetLength: bucket)
    }

    static func unpadRequest(_ padded: Data) throws -> Data {
        guard padded.count >= 4, padded.prefix(4) == requestMagic else {
            return padded
        }
        return try decodeCanonical(padded, magic: requestMagic)
    }

    static func padResponse(_ plaintext: Data, maxBytes: Int = RelayBlindEnvelope.maxCiphertextBytes) throws -> Data {
        let needed = headerBytes + plaintext.count
        guard needed <= maxBytes else { throw PrivacyClassError.invalidMaterial }
        let step = PrivacyResponseSealer.responsePaddingBucketBytes
        var bucket = ((needed + step - 1) / step) * step
        if bucket < step { bucket = step }
        if bucket > maxBytes { bucket = maxBytes }
        return encodeCanonical(magic: responseMagic, plaintext: plaintext, targetLength: bucket)
    }

    static func unpadResponse(_ padded: Data) throws -> Data {
        guard padded.count >= 4, padded.prefix(4) == responseMagic else {
            return padded
        }
        return try decodeCanonical(padded, magic: responseMagic)
    }

    private static func encodeCanonical(magic: Data, plaintext: Data, targetLength: Int) -> Data {
        var out = Data(capacity: targetLength)
        out.append(magic)
        var lenBE = UInt32(plaintext.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(plaintext)
        if targetLength > out.count {
            out.append(Data(repeating: 0, count: targetLength - out.count))
        }
        return out
    }

    private static func decodeCanonical(_ padded: Data, magic: Data) throws -> Data {
        guard padded.count >= headerBytes, padded.prefix(4) == magic else {
            throw PrivacyClassError.invalidMaterial
        }
        let b0 = UInt32(padded[padded.startIndex + 4]) << 24
        let b1 = UInt32(padded[padded.startIndex + 5]) << 16
        let b2 = UInt32(padded[padded.startIndex + 6]) << 8
        let b3 = UInt32(padded[padded.startIndex + 7])
        let len = Int(b0 | b1 | b2 | b3)
        guard len >= 0, headerBytes + len <= padded.count else {
            throw PrivacyClassError.invalidMaterial
        }
        let padStart = padded.startIndex + headerBytes + len
        for idx in padStart..<padded.endIndex {
            if padded[idx] != 0 {
                throw PrivacyClassError.invalidMaterial
            }
        }
        return Data(padded[(padded.startIndex + headerBytes)..<padStart])
    }
}
