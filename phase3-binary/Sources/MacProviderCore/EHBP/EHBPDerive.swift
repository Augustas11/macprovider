import CryptoKit
import Foundation

/// Derived AES-256-GCM key material for response frames (EHBP SPEC Section 4.4.1).
public struct EHBPResponseKeyMaterial: Sendable {
    public let key: SymmetricKey
    public let nonceBase: Data

    public init(key: SymmetricKey, nonceBase: Data) {
        self.key = key
        self.nonceBase = nonceBase
    }
}

/// Canonical cross-SDK EHBP error codes (EHBP SPEC Section 5.5).
public enum EHBPErrorCode: String, Sendable {
    case invalidKeyConfig = "INVALID_KEY_CONFIG"
    case unsupportedSuite = "UNSUPPORTED_SUITE"
    case invalidEncapsulatedKey = "INVALID_ENCAPSULATED_KEY"
    case hpkeSetupFailed = "HPKE_SETUP_FAILED"
    case missingResponseNonce = "MISSING_RESPONSE_NONCE"
    case unexpectedRedirect = "UNEXPECTED_REDIRECT"
    case invalidResponseNonce = "INVALID_RESPONSE_NONCE"
    case duplicateResponseNonce = "DUPLICATE_RESPONSE_NONCE"
    case keyConfigMismatch = "KEY_CONFIG_MISMATCH"
    case framingTruncated = "FRAMING_TRUNCATED"
    case chunkTooLarge = "CHUNK_TOO_LARGE"
    case aeadDecryptFailed = "AEAD_DECRYPT_FAILED"
    case sequenceOverflow = "SEQUENCE_OVERFLOW"
    case invalidToken = "INVALID_TOKEN"
    case invalidInput = "INVALID_INPUT"
}

/// Typed EHBP error pairing a canonical code with an internal diagnostic message.
public struct EHBPError: Error, LocalizedError, Sendable {
    public let code: EHBPErrorCode?
    public let detail: String

    public init(_ code: EHBPErrorCode, _ detail: String) {
        self.code = code
        self.detail = detail
    }

    public static func network(_ detail: String) -> EHBPError {
        EHBPError(code: nil, detail: detail)
    }

    private init(code: EHBPErrorCode?, detail: String) {
        self.code = code
        self.detail = detail
    }

    public var errorDescription: String? {
        guard let code else { return detail }
        return "\(code.rawValue): \(detail)"
    }
}

/// Derives AES-256-GCM key material from exported secret, request enc, and response nonce.
public func ehbpDeriveResponseKeys(
    exportedSecret: Data,
    requestEnc: Data,
    responseNonce: Data
) throws -> EHBPResponseKeyMaterial {
    guard exportedSecret.count == EHBPConstants.exportLength else {
        throw EHBPError(.invalidInput, "exported secret must be \(EHBPConstants.exportLength) bytes, got \(exportedSecret.count)")
    }
    guard requestEnc.count == EHBPConstants.requestEncLength else {
        throw EHBPError(.invalidInput, "request enc must be \(EHBPConstants.requestEncLength) bytes, got \(requestEnc.count)")
    }
    guard responseNonce.count == EHBPConstants.responseNonceLength else {
        throw EHBPError(.invalidInput, "response nonce must be \(EHBPConstants.responseNonceLength) bytes, got \(responseNonce.count)")
    }

    var salt = Data()
    salt.reserveCapacity(requestEnc.count + responseNonce.count)
    salt.append(requestEnc)
    salt.append(responseNonce)

    let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: exportedSecret), salt: salt)
    let keyData = HKDF<SHA256>.expand(
        pseudoRandomKey: prk,
        info: Data(EHBPConstants.responseKeyLabel.utf8),
        outputByteCount: EHBPConstants.aes256KeyLength
    )
    let nonceKey = HKDF<SHA256>.expand(
        pseudoRandomKey: prk,
        info: Data(EHBPConstants.responseNonceLabel.utf8),
        outputByteCount: EHBPConstants.aesGCMNonceLength
    )

    return EHBPResponseKeyMaterial(
        key: keyData,
        nonceBase: nonceKey.withUnsafeBytes { Data($0) }
    )
}

/// Computes `nonceBase XOR seq` (64-bit big-endian XOR in the trailing 8 bytes).
public func ehbpComputeNonce(nonceBase: Data, seq: UInt64) -> Data {
    var nonce = Data(nonceBase)
    for i in 0..<8 {
        let byteIndex = EHBPConstants.aesGCMNonceLength - 1 - i
        nonce[byteIndex] ^= UInt8((seq >> (i * 8)) & 0xFF)
    }
    return nonce
}

public func ehbpEncryptChunk(
    keyMaterial: EHBPResponseKeyMaterial,
    seq: UInt64,
    plaintext: Data
) throws -> Data {
    let nonce = ehbpComputeNonce(nonceBase: keyMaterial.nonceBase, seq: seq)
    let sealedBox = try AES.GCM.seal(
        plaintext,
        using: keyMaterial.key,
        nonce: try AES.GCM.Nonce(data: nonce)
    )
    return sealedBox.ciphertext + sealedBox.tag
}

public func ehbpDecryptChunk(
    keyMaterial: EHBPResponseKeyMaterial,
    seq: UInt64,
    ciphertext: Data
) throws -> Data {
    let nonce = ehbpComputeNonce(nonceBase: keyMaterial.nonceBase, seq: seq)
    guard ciphertext.count >= 16 else {
        throw EHBPError(.aeadDecryptFailed, "ciphertext too short")
    }
    let tagStart = ciphertext.count - 16
    let encryptedData = ciphertext.prefix(tagStart)
    let tag = ciphertext.suffix(16)
    do {
        let sealedBox = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: nonce),
            ciphertext: encryptedData,
            tag: tag
        )
        return try AES.GCM.open(sealedBox, using: keyMaterial.key)
    } catch {
        throw EHBPError(.aeadDecryptFailed, "failed to decrypt chunk: \(error)")
    }
}

/// Incremental server-side encryptor for sealing framed EHBP response chunks.
public struct EHBPResponseEncryptor: Sendable {
    private let keyMaterial: EHBPResponseKeyMaterial
    private var sequence: UInt64 = 0
    private var wroteFrame = false
    private var finished = false

    public init(keyMaterial: EHBPResponseKeyMaterial) {
        self.keyMaterial = keyMaterial
    }

    /// Encrypts and frames a response chunk (`4B big-endian len || ciphertext || tag`).
    public mutating func sealFrame(_ plaintext: Data) throws -> Data {
        guard !plaintext.isEmpty else { return Data() }
        return try sealRaw(plaintext)
    }

    /// Emits a final authenticated empty-plaintext frame so clients can detect
    /// premature stream truncation by an intermediary relay.
    public mutating func finish() throws -> Data? {
        guard !finished else { return nil }
        finished = true
        return try sealRaw(Data())
    }

    private mutating func sealRaw(_ plaintext: Data) throws -> Data {
        guard sequence < UInt64.max else {
            throw EHBPError(.sequenceOverflow, "response chunk sequence overflow")
        }
        let sealed = try ehbpEncryptChunk(keyMaterial: keyMaterial, seq: sequence, plaintext: plaintext)
        sequence += 1
        wroteFrame = true
        var lenBE = UInt32(sealed.count).bigEndian
        var frame = Data(bytes: &lenBE, count: 4)
        frame.append(sealed)
        return frame
    }
}

/// Incremental client-side decryptor for framed EHBP response streams.
public struct EHBPResponseDecryptor: Sendable {
    private let keyMaterial: EHBPResponseKeyMaterial
    private let maxChunkLength: Int
    private var buffer = [UInt8]()
    private var readOffset = 0
    private var sequence: UInt64
    private var authenticated = false
    private var sawFinalFrame = false
    private var consecutiveEmptyFrames = 0

    public var requiresFrame = true
    public var requiresFinalFrame = false

    public init(
        keyMaterial: EHBPResponseKeyMaterial,
        maxChunkLength: Int = EHBPConstants.maxChunkBytes,
        initialSequence: UInt64 = 0
    ) {
        self.keyMaterial = keyMaterial
        self.maxChunkLength = maxChunkLength
        self.sequence = initialSequence
    }

    public mutating func push(_ data: Data) throws -> [Data] {
        buffer.append(contentsOf: data)
        defer { compactReadBytes() }
        var plaintext = [Data]()
        while let opened = try decryptNextChunk() {
            if !opened.isEmpty {
                plaintext.append(opened)
            }
        }
        return plaintext
    }

    public mutating func push(_ byte: UInt8) throws -> Data? {
        buffer.append(byte)
        defer { compactReadBytes() }
        guard let opened = try decryptNextChunk(), !opened.isEmpty else { return nil }
        return opened
    }

    private mutating func decryptNextChunk() throws -> Data? {
        if sawFinalFrame {
            if buffer.count > readOffset {
                throw EHBPError(.framingTruncated, "unexpected trailing data after authenticated end-of-stream frame")
            }
            return nil
        }
        let prefixBytes = EHBPConstants.lengthPrefixBytes
        while buffer.count - readOffset >= prefixBytes {
            let chunkLength =
                Int(buffer[readOffset]) << 24 |
                Int(buffer[readOffset + 1]) << 16 |
                Int(buffer[readOffset + 2]) << 8 |
                Int(buffer[readOffset + 3])
            let ciphertextStart = readOffset + prefixBytes

            if chunkLength == 0 {
                readOffset = ciphertextStart
                consecutiveEmptyFrames += 1
                if consecutiveEmptyFrames > EHBPConstants.maxConsecutiveEmptyFrames {
                    throw EHBPError(.framingTruncated, "excessive empty frames")
                }
                continue
            }
            if chunkLength > maxChunkLength {
                throw EHBPError(.chunkTooLarge, "response chunk exceeds maximum allowed size")
            }
            guard buffer.count - ciphertextStart >= chunkLength else {
                return nil
            }
            guard sequence < UInt64.max else {
                throw EHBPError(.sequenceOverflow, "response chunk sequence overflow")
            }

            let frameEnd = ciphertextStart + chunkLength
            let ciphertext = Data(buffer[ciphertextStart..<frameEnd])
            let opened = try ehbpDecryptChunk(keyMaterial: keyMaterial, seq: sequence, ciphertext: ciphertext)
            readOffset = frameEnd
            sequence += 1
            consecutiveEmptyFrames = 0
            authenticated = true
            if opened.isEmpty {
                sawFinalFrame = true
            }
            return opened
        }
        return nil
    }

    private mutating func compactReadBytes() {
        guard readOffset > 0 else { return }
        buffer.removeFirst(readOffset)
        readOffset = 0
    }

    public func finish() throws {
        guard buffer.count == readOffset else {
            throw EHBPError(.framingTruncated, "truncated encrypted response chunk")
        }
        guard authenticated || !requiresFrame else {
            throw EHBPError(.framingTruncated, "response ended before any authenticated chunk")
        }
        guard sawFinalFrame || !requiresFinalFrame else {
            throw EHBPError(.framingTruncated, "response stream truncated before authenticated end-of-stream frame")
        }
    }
}
