import CryptoKit
import Foundation
import Security

/// Request context holding the sender HPKE state for response decryption.
public struct EHBPRequestContext: @unchecked Sendable {
    public let sender: HPKE.Sender
    public let requestEnc: Data

    public init(sender: HPKE.Sender, requestEnc: Data) {
        self.sender = sender
        self.requestEnc = requestEnc
    }
}

/// Serializable token allowing stateless response decryption after request upload.
public struct EHBPSessionRecoveryToken: Sendable, Codable {
    public let exportedSecret: Data
    public let requestEnc: Data

    public init(exportedSecret: Data, requestEnc: Data) {
        self.exportedSecret = exportedSecret
        self.requestEnc = requestEnc
    }

    enum CodingKeys: String, CodingKey {
        case exportedSecret
        case requestEnc
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(exportedSecret.ehbpHexString, forKey: .exportedSecret)
        try container.encode(requestEnc.ehbpHexString, forKey: .requestEnc)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let exportedSecretHex = try container.decode(String.self, forKey: .exportedSecret)
        guard let exportedSecretData = Data(ehbpHex: exportedSecretHex),
              exportedSecretData.count == EHBPConstants.exportLength else {
            throw DecodingError.dataCorruptedError(
                forKey: .exportedSecret,
                in: container,
                debugDescription: "invalid exportedSecret hex"
            )
        }
        self.exportedSecret = exportedSecretData

        let requestEncHex = try container.decode(String.self, forKey: .requestEnc)
        guard let requestEncData = Data(ehbpHex: requestEncHex),
              requestEncData.count == EHBPConstants.requestEncLength else {
            throw DecodingError.dataCorruptedError(
                forKey: .requestEnc,
                in: container,
                debugDescription: "invalid requestEnc hex"
            )
        }
        self.requestEnc = requestEncData
    }

    public init(json: Data) throws {
        do {
            self = try JSONDecoder().decode(EHBPSessionRecoveryToken.self, from: json)
        } catch let error as DecodingError {
            throw EHBPError(.invalidToken, "invalid session recovery token: \(error.ehbpBrief)")
        } catch {
            throw EHBPError(.invalidToken, "invalid session recovery token: \(error)")
        }
    }

    public func makeResponseDecryptor(
        responseNonce: Data,
        maxChunkLength: Int = EHBPConstants.maxChunkBytes
    ) throws -> EHBPResponseDecryptor {
        guard maxChunkLength > 0 else {
            throw EHBPError(.invalidInput, "maximum chunk length must be positive")
        }
        let keyMaterial = try ehbpDeriveResponseKeys(
            exportedSecret: exportedSecret,
            requestEnc: requestEnc,
            responseNonce: responseNonce
        )
        return EHBPResponseDecryptor(keyMaterial: keyMaterial, maxChunkLength: maxChunkLength)
    }
}

public func ehbpExtractSessionRecoveryToken(context: EHBPRequestContext) throws -> EHBPSessionRecoveryToken {
    let exportedSecret = try context.sender.exportSecret(
        context: Data(EHBPConstants.exportLabel.utf8),
        outputByteCount: EHBPConstants.exportLength
    )
    return EHBPSessionRecoveryToken(
        exportedSecret: exportedSecret.withUnsafeBytes { Data($0) },
        requestEnc: context.requestEnc
    )
}

public func ehbpDecryptResponseBody(
    token: EHBPSessionRecoveryToken,
    responseNonce: Data,
    encryptedData: Data,
    requireFrame: Bool = true,
    requireFinalFrame: Bool = false
) throws -> Data {
    var decryptor = try token.makeResponseDecryptor(responseNonce: responseNonce)
    decryptor.requiresFrame = requireFrame
    decryptor.requiresFinalFrame = requireFinalFrame
    var result = Data()
    for plaintext in try decryptor.push(encryptedData) {
        result.append(plaintext)
    }
    try decryptor.finish()
    return result
}

/// Client-facing EHBP server public identity (encrypts requests, derives response keys).
public final class EHBPIdentity: Sendable {
    public let keyID: UInt8
    public let publicKeyBytes: Data
    private let publicKey: Curve25519.KeyAgreement.PublicKey
    private let ciphersuite: HPKE.Ciphersuite

    public init(publicKeyBytes: Data, keyID: UInt8 = 0) throws {
        guard publicKeyBytes.count == 32 else {
            throw EHBPError(.invalidKeyConfig, "public key must be 32 bytes, got \(publicKeyBytes.count)")
        }
        do {
            self.publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyBytes)
        } catch {
            throw EHBPError(.invalidKeyConfig, "invalid public key: \(error)")
        }
        self.keyID = keyID
        self.publicKeyBytes = publicKeyBytes
        self.ciphersuite = HPKE.Ciphersuite(
            kem: .Curve25519_HKDF_SHA256,
            kdf: .HKDF_SHA256,
            aead: .AES_GCM_256
        )
    }

    public convenience init(publicKeyHex: String) throws {
        guard let bytes = Data(ehbpHex: publicKeyHex) else {
            throw EHBPError(.invalidKeyConfig, "invalid public key hex")
        }
        try self.init(publicKeyBytes: bytes)
    }

    /// Parses the first key configuration from RFC 9458 `application/ohttp-keys`.
    public init(config: Data) throws {
        guard config.count >= 7 else {
            throw EHBPError(.invalidKeyConfig, "config too short")
        }
        var offset = 0
        let parsedKeyID = config[offset]
        offset += 1

        let kemId = UInt16(config[offset]) << 8 | UInt16(config[offset + 1])
        offset += 2
        guard kemId == EHBPHPKESuite.kem else {
            throw EHBPError(.unsupportedSuite, "unsupported KEM: 0x\(String(kemId, radix: 16))")
        }

        let publicKeySize = 32
        guard config.count >= offset + publicKeySize else {
            throw EHBPError(.invalidKeyConfig, "config too short for public key")
        }
        let keyBytes = config.subdata(in: offset..<(offset + publicKeySize))
        offset += publicKeySize

        guard config.count >= offset + 2 else {
            throw EHBPError(.invalidKeyConfig, "config too short for cipher suites length")
        }
        let suitesLen = Int(config[offset]) << 8 | Int(config[offset + 1])
        offset += 2

        guard suitesLen >= 4, config.count >= offset + 4 else {
            throw EHBPError(.invalidKeyConfig, "no cipher suites in config")
        }
        guard config.count >= offset + suitesLen else {
            throw EHBPError(.invalidKeyConfig, "truncated cipher suites")
        }
        guard suitesLen == 4 else {
            throw EHBPError(.unsupportedSuite, "expected exactly one cipher suite, got \(suitesLen / 4)")
        }

        let kdfId = UInt16(config[offset]) << 8 | UInt16(config[offset + 1])
        let aeadId = UInt16(config[offset + 2]) << 8 | UInt16(config[offset + 3])
        guard kdfId == EHBPHPKESuite.kdf else {
            throw EHBPError(.unsupportedSuite, "unsupported KDF: 0x\(String(kdfId, radix: 16))")
        }
        guard aeadId == EHBPHPKESuite.aead else {
            throw EHBPError(.unsupportedSuite, "unsupported AEAD: 0x\(String(aeadId, radix: 16))")
        }

        do {
            self.publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyBytes)
        } catch {
            throw EHBPError(.invalidKeyConfig, "invalid public key in config: \(error)")
        }
        self.keyID = parsedKeyID
        self.publicKeyBytes = keyBytes
        self.ciphersuite = HPKE.Ciphersuite(
            kem: .Curve25519_HKDF_SHA256,
            kdf: .HKDF_SHA256,
            aead: .AES_GCM_256
        )
    }

    public func marshalConfig() -> Data {
        Self.encodeConfig(keyID: keyID, publicKeyBytes: publicKeyBytes)
    }

    public var keyFingerprint: String {
        Self.fingerprint(of: marshalConfig())
    }

    public static func encodeConfig(keyID: UInt8, publicKeyBytes: Data) -> Data {
        var out = Data()
        out.reserveCapacity(37)
        out.append(keyID)
        var kemBE = EHBPHPKESuite.kem.bigEndian
        out.append(Data(bytes: &kemBE, count: 2))
        out.append(publicKeyBytes)
        var suitesLenBE = UInt16(4).bigEndian
        out.append(Data(bytes: &suitesLenBE, count: 2))
        var kdfBE = EHBPHPKESuite.kdf.bigEndian
        out.append(Data(bytes: &kdfBE, count: 2))
        var aeadBE = EHBPHPKESuite.aead.bigEndian
        out.append(Data(bytes: &aeadBE, count: 2))
        return out
    }

    public static func fingerprint(of configBytes: Data) -> String {
        let digest = SHA256.hash(data: configBytes)
        return Data(digest.prefix(8)).ehbpHexString
    }

    public func encryptRequest(body: Data) throws -> (encryptedBody: Data, context: EHBPRequestContext) {
        let encryptor = try makeRequestEncryptor()
        return (try encryptor.seal(body), encryptor.context)
    }

    public func makeRequestEncryptor() throws -> EHBPRequestEncryptor {
        let sender = try HPKE.Sender(
            recipientKey: publicKey,
            ciphersuite: ciphersuite,
            info: Data(EHBPConstants.hpkeRequestInfo.utf8)
        )
        return EHBPRequestEncryptor(sender: sender)
    }

    public func deriveResponseKeys(
        context: EHBPRequestContext,
        responseNonce: Data
    ) throws -> EHBPResponseKeyMaterial {
        let token = try ehbpExtractSessionRecoveryToken(context: context)
        return try ehbpDeriveResponseKeys(
            exportedSecret: token.exportedSecret,
            requestEnc: token.requestEnc,
            responseNonce: responseNonce
        )
    }
}

public final class EHBPRequestEncryptor {
    public static let frameSize = 64 * 1024
    private var sender: HPKE.Sender
    public let context: EHBPRequestContext

    init(sender: HPKE.Sender) {
        self.sender = sender
        self.context = EHBPRequestContext(sender: sender, requestEnc: sender.encapsulatedKey)
    }

    public func seal(_ plaintext: Data) throws -> Data {
        var out = Data()
        var offset = plaintext.startIndex
        repeat {
            let end = min(offset + Self.frameSize, plaintext.endIndex)
            let encrypted = try sender.seal(plaintext[offset..<end])
            var lenBE = UInt32(encrypted.count).bigEndian
            out.append(Data(bytes: &lenBE, count: 4))
            out.append(encrypted)
            offset = end
        } while offset < plaintext.endIndex
        return out
    }
}

/// Per-request server response derivation material captured while decrypting the request.
public struct EHBPServerResponseContext: Sendable {
    public let exportedSecret: Data
    public let requestEnc: Data

    public func makeResponseEncryptor() throws -> (responseNonceHex: String, encryptor: EHBPResponseEncryptor) {
        var nonceBytes = Data(count: EHBPConstants.responseNonceLength)
        let status = nonceBytes.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw EHBPError(.hpkeSetupFailed, "SecRandomCopyBytes failed with OSStatus \(status)")
        }
        let km = try ehbpDeriveResponseKeys(
            exportedSecret: exportedSecret,
            requestEnc: requestEnc,
            responseNonce: nonceBytes
        )
        return (nonceBytes.ehbpHexString, EHBPResponseEncryptor(keyMaterial: km))
    }
}

/// Provider/server EHBP identity owning the X25519 private decapsulation key.
public final class EHBPServerIdentity: @unchecked Sendable {
    public let keyID: UInt8
    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private let ciphersuite: HPKE.Ciphersuite
    public let configBytes: Data
    public let keyFingerprint: String

    public init(privateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(), keyID: UInt8 = 0) {
        self.keyID = keyID
        self.privateKey = privateKey
        self.ciphersuite = HPKE.Ciphersuite(
            kem: .Curve25519_HKDF_SHA256,
            kdf: .HKDF_SHA256,
            aead: .AES_GCM_256
        )
        let pubBytes = privateKey.publicKey.rawRepresentation
        self.configBytes = EHBPIdentity.encodeConfig(keyID: keyID, publicKeyBytes: pubBytes)
        self.keyFingerprint = EHBPIdentity.fingerprint(of: self.configBytes)
    }

    public convenience init(privateKeyBytes: Data, keyID: UInt8 = 0) throws {
        guard privateKeyBytes.count == 32 else {
            throw EHBPError(.invalidInput, "private key must be 32 bytes, got \(privateKeyBytes.count)")
        }
        let pk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyBytes)
        self.init(privateKey: pk, keyID: keyID)
    }

    public var publicKeyBytes: Data {
        privateKey.publicKey.rawRepresentation
    }

    public var publicIdentity: EHBPIdentity {
        try! EHBPIdentity(publicKeyBytes: publicKeyBytes, keyID: keyID)
    }

    /// Authenticates and decrypts every chunk of an encrypted request body BEFORE inference executes.
    public func decryptFullRequest(
        encapsulatedKeyHeaderValues: [String],
        encryptedBody: Data,
        maxPlaintextBytes: Int = 32 * 1024 * 1024
    ) throws -> (plaintext: Data, responseContext: EHBPServerResponseContext) {
        guard !encapsulatedKeyHeaderValues.isEmpty else {
            throw EHBPError(.invalidEncapsulatedKey, "missing \(EHBPProtocol.encapsulatedKeyHeader) header")
        }
        guard encapsulatedKeyHeaderValues.count == 1 else {
            throw EHBPError(.invalidEncapsulatedKey, "duplicate \(EHBPProtocol.encapsulatedKeyHeader) header")
        }
        guard let encapKey = Data(ehbpHex: encapsulatedKeyHeaderValues[0]),
              encapKey.count == EHBPConstants.requestEncLength else {
            throw EHBPError(.invalidEncapsulatedKey, "invalid encapsulated key header")
        }
        guard !encryptedBody.isEmpty else {
            throw EHBPError(.framingTruncated, "encrypted request has no frame")
        }

        var recipient: HPKE.Recipient
        do {
            recipient = try HPKE.Recipient(
                privateKey: privateKey,
                ciphersuite: ciphersuite,
                info: Data(EHBPConstants.hpkeRequestInfo.utf8),
                encapsulatedKey: encapKey
            )
        } catch {
            throw EHBPError(.keyConfigMismatch, "failed to decapsulate HPKE request: \(error)")
        }

        var plaintext = Data()
        var offset = encryptedBody.startIndex
        var openedAnyFrame = false
        var hasPayload = false
        var consecutiveEmpty = 0

        while offset < encryptedBody.endIndex {
            guard encryptedBody.endIndex - offset >= 4 else {
                throw EHBPError(.framingTruncated, "truncated request chunk length prefix")
            }
            let chunkLen =
                Int(encryptedBody[offset]) << 24 |
                Int(encryptedBody[offset + 1]) << 16 |
                Int(encryptedBody[offset + 2]) << 8 |
                Int(encryptedBody[offset + 3])
            offset += 4

            if chunkLen == 0 {
                consecutiveEmpty += 1
                if consecutiveEmpty > EHBPConstants.maxConsecutiveEmptyFrames {
                    throw EHBPError(.framingTruncated, "excessive empty frames")
                }
                continue
            }
            if chunkLen > EHBPConstants.maxChunkBytes {
                throw EHBPError(.chunkTooLarge, "encrypted request chunk exceeds 64 MiB")
            }
            guard encryptedBody.endIndex - offset >= chunkLen else {
                throw EHBPError(.framingTruncated, "truncated encrypted request chunk")
            }
            let ciphertextSlice = encryptedBody[offset..<(offset + chunkLen)]
            offset += chunkLen

            let openedChunk: Data
            do {
                openedChunk = try recipient.open(ciphertextSlice)
            } catch {
                if openedAnyFrame {
                    throw EHBPError(.aeadDecryptFailed, "failed to decrypt trailing request chunk: \(error)")
                }
                throw EHBPError(.keyConfigMismatch, "failed to decrypt initial request chunk: \(error)")
            }
            openedAnyFrame = true
            consecutiveEmpty = 0
            if !openedChunk.isEmpty {
                guard plaintext.count + openedChunk.count <= maxPlaintextBytes else {
                    throw EHBPError(.chunkTooLarge, "decrypted request exceeds maximum body limit")
                }
                plaintext.append(openedChunk)
                hasPayload = true
            }
        }

        guard hasPayload else {
            throw EHBPError(.framingTruncated, "encrypted request ended before any plaintext")
        }

        let exportedSecret = try recipient.exportSecret(
            context: Data(EHBPConstants.exportLabel.utf8),
            outputByteCount: EHBPConstants.exportLength
        )
        let ctx = EHBPServerResponseContext(
            exportedSecret: exportedSecret.withUnsafeBytes { Data($0) },
            requestEnc: encapKey
        )
        return (plaintext, ctx)
    }
}

private extension DecodingError {
    var ehbpBrief: String {
        switch self {
        case .keyNotFound(let key, _):
            return "missing \(key.stringValue)"
        case .dataCorrupted(let context):
            return context.debugDescription
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? "expected JSON object" : "wrong type for \(path)"
        @unknown default:
            return String(describing: self)
        }
    }
}
