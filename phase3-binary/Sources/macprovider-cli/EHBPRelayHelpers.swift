import CryptoKit
import Foundation
import MacProviderCore

/// Wire helpers for `body_encoding == "ehbp-v1"` end-to-end encrypted WebSocket inference.
///
/// Coordinator-visible frames remain strictly ciphertext:
/// - Request `body`: `"ehbp1:<encapKeyHex>:<family>:<base64(ehbpFramedCiphertext)>"`
/// - Response chunk 0 `data`: `"ehbp1:<responseNonceHex>:<base64(ehbpFrame0)>"`
/// - Subsequent response chunk `data`: `"ehbp1c:<base64(ehbpFrameN)>"`
enum EHBPWSEncoding {
    static let encodingName = "ehbp-v1"
    static let requestPrefix = "ehbp1:"
    static let continuationPrefix = "ehbp1c:"

    static let errorKeyMismatch = "error_ehbp_key_mismatch"
    static let errorInvalidRequest = "error_invalid_request"

    struct DecodedRequest {
        let family: String
        let chatRequestBody: Data
        let endpointAdapter: RelayBlindEndpointAdapter?
        let responseContext: EHBPServerResponseContext
    }

    static func decodeAndDecryptRequest(
        body: String,
        identity: EHBPServerIdentity,
        maxPlaintextBytes: Int
    ) throws -> DecodedRequest {
        let parts = body.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "ehbp1" else {
            throw EHBPError(.invalidInput, "malformed ehbp-v1 request envelope")
        }
        let encapHex = String(parts[1])
        let rawFamily = parts[2].isEmpty ? "chat_completions" : String(parts[2])
        switch rawFamily {
        case "chat_completions", "responses", "messages":
            break
        default:
            throw EHBPError(.invalidInput, "unsupported ehbp-v1 endpoint family")
        }
        guard let encryptedBody = Data(base64Encoded: String(parts[3])), !encryptedBody.isEmpty else {
            throw EHBPError(.framingTruncated, "invalid base64 ehbp-v1 request payload")
        }
        let result = try identity.decryptFullRequest(
            encapsulatedKeyHeaderValues: [encapHex],
            encryptedBody: encryptedBody,
            maxPlaintextBytes: maxPlaintextBytes
        )
        let adapter = try RelayBlindEndpointAdapter.make(
            family: rawFamily,
            body: result.plaintext,
            privacyClass: true
        )
        let chatBody = adapter?.chatRequestBody ?? result.plaintext
        return DecodedRequest(
            family: rawFamily,
            chatRequestBody: chatBody,
            endpointAdapter: adapter,
            responseContext: result.responseContext
        )
    }

    static func wsErrorCode(for error: Error) -> String {
        if let ehbpErr = error as? EHBPError, let code = ehbpErr.code {
            switch code {
            case .keyConfigMismatch, .invalidKeyConfig, .unsupportedSuite:
                return errorKeyMismatch
            default:
                return errorInvalidRequest
            }
        }
        return errorInvalidRequest
    }
}

/// Serializes response frames for one EHBP WS inference stream and emits the response
/// nonce prefix once on the first sealed frame so coordinator/gateway can return `Ehbp-Response-Nonce`.
final class EHBPWSResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    let responseNonceHex: String
    private let endpointAdapter: RelayBlindEndpointAdapter?
    private var requestPlaintext: Data
    private var encryptor: EHBPResponseEncryptor
    private var outputHasher = SHA256()
    private var emittedHeader = false
    static let ssePaddingBucketBytes = 256
    static let settlementOutputPrefix = "ehbp-output-sha256:"

    init(
        responseContext: EHBPServerResponseContext,
        endpointAdapter: RelayBlindEndpointAdapter?,
        requestPlaintext: Data = Data()
    ) throws {
        let setup = try responseContext.makeResponseEncryptor()
        self.responseNonceHex = setup.responseNonceHex
        self.endpointAdapter = endpointAdapter
        self.requestPlaintext = requestPlaintext
        self.encryptor = setup.encryptor
    }

    func sealStreamWireString(_ wire: String) throws -> String? {
        let payload: Data
        if let endpointAdapter {
            let translated = endpointAdapter.translateStream(wire)
            guard !translated.isEmpty else { return nil }
            payload = Self.padSSEBucket(Data(translated.utf8))
        } else {
            payload = Self.padSSEBucket(Data(wire.utf8))
        }
        return try sealData(payload)
    }

    /// Pads an SSE event frame to a 256-byte boundary using a valid SSE comment
    /// (`: <spaces>\n`) so encrypted chunk lengths do not leak per-token sizes.
    static func padSSEBucket(_ raw: Data) -> Data {
        guard !raw.isEmpty else { return raw }
        let rem = raw.count % ssePaddingBucketBytes
        guard rem != 0 else { return raw }
        var padNeeded = ssePaddingBucketBytes - rem
        if padNeeded < 3 {
            padNeeded += ssePaddingBucketBytes
        }
        var out = Data(capacity: raw.count + padNeeded)
        out.append(raw)
        out.append(0x3A) // ':'
        if padNeeded > 2 {
            out.append(Data(repeating: 0x20, count: padNeeded - 2))
        }
        out.append(0x0A) // '\n'
        return out
    }

    func sealNonStreamResponse(_ wire: String) throws -> [String] {
        let payload: Data
        if let endpointAdapter {
            payload = try endpointAdapter.translateResponse(Data(wire.utf8))
        } else {
            payload = Data(wire.utf8)
        }
        var frames: [String] = []
        if let bodyFrame = try sealData(payload) {
            frames.append(bodyFrame)
        }
        if let finishFrame = try finishWireString() {
            frames.append(finishFrame)
        }
        return frames
    }

    func sealData(_ data: Data) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        let frame = try encryptor.sealFrame(data)
        guard !frame.isEmpty else { return nil }
        return formatLocked(frame)
    }

    func clearRequestBody() {
        lock.lock()
        if !requestPlaintext.isEmpty {
            requestPlaintext.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, buf.count > 0 {
                    _ = memset(base, 0, buf.count)
                }
            }
            requestPlaintext.removeAll(keepingCapacity: false)
        }
        lock.unlock()
        endpointAdapter?.clearRequestBody()
    }

    func finishWireString() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = try encryptor.finish(), !frame.isEmpty else { return nil }
        return formatLocked(frame)
    }

    func hasEmittedHeader() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return emittedHeader
    }

    /// Returns the deterministic ASCII settlement output string committing to
    /// the SHA-256 of every sealed EHBP ciphertext frame emitted on the wire.
    /// Both provider and coordinator compute this identical value without
    /// exposing plaintext to the coordinator.
    func settlementOutputContent() -> String {
        lock.lock()
        let digest = outputHasher.finalize()
        lock.unlock()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return Self.settlementOutputPrefix + hex
    }

    private func formatLocked(_ frame: Data) -> String {
        outputHasher.update(data: frame)
        let encoded = frame.base64EncodedString()
        if !emittedHeader {
            emittedHeader = true
            return "\(EHBPWSEncoding.requestPrefix)\(responseNonceHex):\(encoded)"
        }
        return "\(EHBPWSEncoding.continuationPrefix)\(encoded)"
    }
}
