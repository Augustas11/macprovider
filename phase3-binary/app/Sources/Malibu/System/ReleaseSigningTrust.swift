import CryptoKit
import Foundation
import Security

/// Single canonical owner for Malibu release signing trust constants and
/// strict Developer ID + Hardened Runtime binary code-signature verification.
enum ReleaseSigningTrust {
    /// Canonical P-256 release signing public key (`security/release-signing-public.pem`).
    static let releasePublicKeyPEM = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwwd0Vzj35OP8DlZU+0lUa8vI9gHK
    09J48LDizWScsH6rutnZLkKnGQ4X5Q8lT9L5mglF8Ba0DDoUXKrFfSAX4Q==
    -----END PUBLIC KEY-----
    """

    static let teamIdentifier = "YF7XNRJUG4"
    static let cliSigningIdentifier = "live.malibu.provider.cli"
    static let engineSigningIdentifier = "live.malibu.provider.engine"
    static let appSigningIdentifier = "tech.malibu.app"

    private static let csRuntimeFlag: UInt32 = 0x0001_0000
    private static let csGetTaskAllowFlag: UInt32 = 0x0000_0004
    private static let forbiddenEntitlements = [
        "com.apple.security.get-task-allow",
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.disable-library-validation",
    ]

    /// Strict Developer ID + Hardened Runtime + all-architectures verification for
    /// `macprovider-cli` and `malibu-engine` binaries.
    static func validateBinary(
        at url: URL,
        expectedIdentifier: String = cliSigningIdentifier
    ) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        let requirementString =
            "anchor apple generic and identifier \"\(expectedIdentifier)\" " +
            "and certificate 1[field.1.2.840.113635.100.6.2.6] exists " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists " +
            "and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        let validationFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(code, validationFlags, req) == errSecSuccess else {
            return false
        }
        var infoRef: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, infoFlags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let flagsNum = info[kSecCodeInfoFlags as String] as? NSNumber else {
            return false
        }
        let flags = flagsNum.uint32Value
        guard (flags & csRuntimeFlag) != 0,
              (flags & csGetTaskAllowFlag) == 0 else {
            return false
        }
        if let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] {
            for key in forbiddenEntitlements {
                if let boolVal = entitlements[key] as? Bool, boolVal {
                    return false
                }
            }
        }
        return true
    }
}
