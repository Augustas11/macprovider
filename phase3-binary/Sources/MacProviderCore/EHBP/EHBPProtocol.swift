import Foundation

/// Protocol constants for EHBP (Encrypted HTTP Body Protocol).
public enum EHBPProtocol {
    public static let encapsulatedKeyHeader = "Ehbp-Encapsulated-Key"
    public static let responseNonceHeader = "Ehbp-Response-Nonce"
    public static let keysMediaType = "application/ohttp-keys"
    public static let problemJSONMediaType = "application/problem+json"
    public static let keyConfigProblemType = "urn:ietf:params:ehbp:error:key-config"
    public static let maxProblemDetailsBytes = 64 * 1024
    public static let maxDiscoveryBytes = 64 * 1024
    public static let keysPath = "/.well-known/hpke-keys"
}

/// Pinned HPKE suite identifiers per EHBP SPEC Section 3.2.
public enum EHBPHPKESuite {
    public static let kem: UInt16 = 0x0020
    public static let kdf: UInt16 = 0x0001
    public static let aead: UInt16 = 0x0002
}

/// Cryptographic framing and key-schedule constants.
public enum EHBPConstants {
    public static let hpkeRequestInfo = "ehbp request"
    public static let exportLabel = "ehbp response"
    public static let exportLength = 32
    public static let responseNonceLength = 32
    public static let aes256KeyLength = 32
    public static let aesGCMNonceLength = 12
    public static let requestEncLength = 32
    public static let lengthPrefixBytes = 4
    public static let responseKeyLabel = "key"
    public static let responseNonceLabel = "nonce"
    public static let maxChunkBytes = 64 * 1024 * 1024
    public static let maxConsecutiveEmptyFrames = 100_000
}

public extension Data {
    /// Decodes a lowercase/uppercase hex string (without prefix assumption unless `0x`).
    init?(ehbpHex string: String) {
        let raw = string.hasPrefix("0x") ? String(string.dropFirst(2)) : string
        guard raw.count.isMultiple(of: 2) else { return nil }
        var out = Data()
        out.reserveCapacity(raw.count / 2)
        var idx = raw.startIndex
        while idx < raw.endIndex {
            let next = raw.index(idx, offsetBy: 2)
            guard let byte = UInt8(raw[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        self = out
    }

    /// Encodes bytes as lowercase hexadecimal.
    var ehbpHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
