import CryptoKit
import Darwin
import Foundation
import Security

/// Peer identity verified by the kernel on an AF_UNIX socket via `LOCAL_PEERTOKEN`.
/// Never uses `LOCAL_PEERPID` (vulnerable to PID-reuse and execve TOCTOU).
public struct EnginePeerIdentity: Sendable, Equatable {
    public let uid: uid_t
    public let pid: pid_t
    public let teamID: String?
    public let signingIdentifier: String?
    public let cdhash: String?
    public let csFlags: UInt32
    public let isDeveloperIDSigned: Bool
    public let auditTokenBytes: Data

    public init(
        uid: uid_t,
        pid: pid_t,
        teamID: String?,
        signingIdentifier: String?,
        cdhash: String?,
        csFlags: UInt32,
        isDeveloperIDSigned: Bool,
        auditTokenBytes: Data = Data()
    ) {
        self.uid = uid
        self.pid = pid
        self.teamID = teamID
        self.signingIdentifier = signingIdentifier
        self.cdhash = cdhash
        self.csFlags = csFlags
        self.isDeveloperIDSigned = isDeveloperIDSigned
        self.auditTokenBytes = auditTokenBytes
    }
}

public enum EnginePeerSelfSigningMode: Sendable, Equatable {
    case developerID(teamID: String, cdhash: String?)
    case unsignedDev
    case signedSelfVerificationFailed(String)

    public var isDeveloperIDSigned: Bool {
        if case .developerID = self { return true }
        return false
    }

    public var teamID: String? {
        if case .developerID(let teamID, _) = self { return teamID }
        return nil
    }

    public var cdhash: String? {
        if case .developerID(_, let cdhash) = self { return cdhash }
        return nil
    }
}

public enum EnginePeerAuthError: Error, CustomStringConvertible, Equatable {
    case unsafeDirectory(String)
    case unsafeSocket(String)
    case auditTokenUnavailable
    case uidMismatch(expected: uid_t, actual: uid_t)
    case codeSignatureInvalid(String)
    case csFlagsRejected(UInt32)
    case nonceMismatch
    case nonceFileError(String)

    public var description: String {
        switch self {
        case .unsafeDirectory(let detail): return "Unsafe socket directory: \(detail)"
        case .unsafeSocket(let detail): return "Unsafe socket path: \(detail)"
        case .auditTokenUnavailable: return "Failed to retrieve kernel audit_token_t via LOCAL_PEERTOKEN"
        case .uidMismatch(let expected, let actual): return "Peer EUID \(actual) does not match \(expected)"
        case .codeSignatureInvalid(let detail): return "Peer code signature rejected: \(detail)"
        case .csFlagsRejected(let flags): return "Peer code-signing flags rejected: 0x\(String(flags, radix: 16))"
        case .nonceMismatch: return "Dev-mode ephemeral nonce mismatch"
        case .nonceFileError(let detail): return "Dev-mode nonce file error: \(detail)"
        }
    }
}

public enum EnginePeerSigningIdentifiers {
    public static let cli = "live.malibu.provider.cli"
    public static let engine = "live.malibu.provider.engine"
}

public enum EnginePeerAuthenticator {
    private static let solLocal: Int32 = 0
    private static let localPeerToken: Int32 = 0x006
    private static let csOpsStatus: UInt32 = 0
    private static let signingInformation: UInt32 = 1 << 1
    private static let dynamicInformation: UInt32 = 1 << 3

    // Required flags for signed Developer ID peers (matches PrivacyCodeBoundShared).
    private static let csValid: UInt32 = 0x0000_0001
    private static let csAdhoc: UInt32 = 0x0000_0002
    private static let csGetTaskAllow: UInt32 = 0x0000_0004
    private static let csHard: UInt32 = 0x0000_0100
    private static let csKill: UInt32 = 0x0000_0200
    private static let csRuntime: UInt32 = 0x0001_0000
    private static let csInvalidAllowed: UInt32 = 0x0000_0020
    private static let csDebugged: UInt32 = 0x1000_0000
    private static let csSigned: UInt32 = 0x2000_0000

    private static let requiredSignedFlags: UInt32 = csValid | csHard | csKill | csRuntime
    private static let forbiddenSignedFlags: UInt32 = csAdhoc | csGetTaskAllow | csInvalidAllowed | csDebugged
    private static let peerAuthQueue = DispatchQueue(
        label: "live.malibu.engine.peer-auth",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class SelfSigningModeCache: @unchecked Sendable {
        static let shared = SelfSigningModeCache()
        private let lock = NSLock()
        private var cached: EnginePeerSelfSigningMode?
        private var inFlight: DispatchGroup?

        func mode(timeoutSeconds: TimeInterval = 15) -> EnginePeerSelfSigningMode {
            lock.lock()
            if let cached {
                lock.unlock()
                return cached
            }
            let group: DispatchGroup
            if let inFlight {
                group = inFlight
            } else {
                group = DispatchGroup()
                group.enter()
                inFlight = group
                EnginePeerAuthenticator.peerAuthQueue.async { [self] in
                    let computed = EnginePeerAuthenticator.evaluateSelfSigningModeSync()
                    lock.lock()
                    cached = computed
                    inFlight = nil
                    lock.unlock()
                    group.leave()
                }
            }
            lock.unlock()
            guard group.wait(timeout: .now() + max(0.2, timeoutSeconds)) == .success else {
                // F-6: If kernel flags say signed hardened runtime and securityd stalled, fail closed.
                if EnginePeerAuthenticator.kernelIndicatesDeveloperIDSignedSelf() {
                    return .signedSelfVerificationFailed("self_signature_check_timed_out")
                }
                return .signedSelfVerificationFailed("self_signing_mode_timeout")
            }
            lock.lock()
            defer { lock.unlock() }
            return cached ?? .signedSelfVerificationFailed("self_signing_mode_unavailable")
        }
    }

    /// Reads the current process's kernel CS flags via `csops(getpid(), CS_OPS_STATUS, ...)`.
    public static func selfCSFlags() -> UInt32? {
        typealias CSOpsSelf = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else {
            return nil
        }
        let function = unsafeBitCast(symbol, to: CSOpsSelf.self)
        var flags: UInt32 = 0
        let rc = withUnsafeMutablePointer(to: &flags) { flagsPtr in
            function(getpid(), csOpsStatus, UnsafeMutableRawPointer(flagsPtr), MemoryLayout<UInt32>.size)
        }
        return rc == 0 ? flags : nil
    }

    private static func kernelIndicatesDeveloperIDSignedSelf() -> Bool {
        guard let flags = selfCSFlags() else { return false }
        return (flags & requiredSignedFlags) == requiredSignedFlags
            && (flags & forbiddenSignedFlags) == 0
    }

    private static func evaluateSelfSigningModeSync() -> EnginePeerSelfSigningMode {
        guard let flags = selfCSFlags() else {
            return .signedSelfVerificationFailed("csops_unavailable")
        }
        let kernelHardenedSigned = (flags & requiredSignedFlags) == requiredSignedFlags
            && (flags & forbiddenSignedFlags) == 0
        if kernelHardenedSigned {
            var selfCode: SecCode?
            guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode else {
                return .signedSelfVerificationFailed("seccode_copy_self_failed")
            }
            guard SecCodeCheckValidity(selfCode, SecCSFlags(), nil) == errSecSuccess else {
                return .signedSelfVerificationFailed("seccode_check_validity_failed")
            }
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
                  let staticCode else {
                return .signedSelfVerificationFailed("seccode_copy_static_failed")
            }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(
                staticCode,
                SecCSFlags(rawValue: signingInformation | dynamicInformation),
                &information
            ) == errSecSuccess,
                  let info = information as NSDictionary?,
                  let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
                  isValidTeamID(team) else {
                return .signedSelfVerificationFailed("seccode_team_identifier_missing_or_invalid")
            }
            let unique = (info[kSecCodeInfoUnique as String] as? Data)
                .map { $0.map { String(format: "%02x", $0) }.joined() }
            return .developerID(teamID: team, cdhash: unique)
        }

        // Check whether this binary carries a Developer ID Team ID or ad-hoc CodeDirectory flag
        // despite missing hardened runtime flags.
        var selfCode: SecCode?
        var observedTeamID: String?
        var observedStaticFlags: UInt32?
        if SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
               let staticCode {
                var information: CFDictionary?
                if SecCodeCopySigningInformation(
                    staticCode,
                    SecCSFlags(rawValue: signingInformation | dynamicInformation),
                    &information
                ) == errSecSuccess,
                   let info = information as NSDictionary? {
                    observedStaticFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value
                    if let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
                       isValidTeamID(team) {
                        observedTeamID = team
                    }
                }
            }
        }
        return classifyNonHardenedSelfSigningMode(
            kernelCSFlags: flags,
            staticCodeFlags: observedStaticFlags,
            observedTeamID: observedTeamID
        )
    }

    /// Classifies a binary that failed the hardened Developer ID check into `.unsignedDev` (ad-hoc
    /// or unsigned local dev build) or fail-closed `.signedSelfVerificationFailed`.
    /// On Apple Silicon macOS, linker-signed and `codesign -s -` binaries expose `kSecCodeSignatureAdhoc`
    /// (`0x2`) in `kSecCodeInfoFlags` even when kernel `csops(CS_OPS_STATUS)` clears bit `0x2`.
    internal static func classifyNonHardenedSelfSigningMode(
        kernelCSFlags: UInt32,
        staticCodeFlags: UInt32?,
        observedTeamID: String?
    ) -> EnginePeerSelfSigningMode {
        guard observedTeamID == nil else {
            return .signedSelfVerificationFailed("non_hardened_signed_binary_invalid")
        }
        let isAdhoc = (kernelCSFlags & csAdhoc) != 0 || ((staticCodeFlags ?? 0) & csAdhoc) != 0
        let isUnsigned = (kernelCSFlags & csSigned) == 0 && (kernelCSFlags & csValid) == 0
        if isAdhoc || isUnsigned {
            return .unsignedDev
        }
        return .signedSelfVerificationFailed("non_hardened_signed_binary_invalid")
    }

    /// Evaluates self signing mode once with a bounded timeout, failing closed if kernel flags indicate
    /// a hardened Developer ID binary whose `SecCodeCheckValidity` verification fails (F-6).
    public static func currentSelfSigningMode(
        localTeamIDOverride: String?? = nil,
        timeoutSeconds: TimeInterval = 15
    ) -> EnginePeerSelfSigningMode {
        if let override = localTeamIDOverride {
            if let team = override {
                guard isValidTeamID(team) else {
                    return .signedSelfVerificationFailed("invalid_local_team_id_override")
                }
                return .developerID(teamID: team, cdhash: ownCDHashHex())
            }
            return .unsignedDev
        }
        return SelfSigningModeCache.shared.mode(timeoutSeconds: timeoutSeconds)
    }

    /// Own Team ID from validated self signature; `nil` for unsigned or ad-hoc dev builds (and `nil` if failed).
    public static func ownTeamID() -> String? {
        currentSelfSigningMode().teamID
    }

    public static func ownCDHashHex() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: signingInformation | dynamicInformation),
            &information
        ) == errSecSuccess,
              let info = information as NSDictionary?,
              let unique = info[kSecCodeInfoUnique as String] as? Data,
              !unique.isEmpty else {
            return nil
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidTeamID(_ teamID: String) -> Bool {
        teamID.count == 10 && teamID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Reads `audit_token_t` from a connected AF_UNIX socket via `LOCAL_PEERTOKEN`.
    public static func auditToken(socket fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let rc = withUnsafeMutablePointer(to: &token) { pointer in
            getsockopt(fd, solLocal, localPeerToken, UnsafeMutableRawPointer(pointer), &length)
        }
        guard rc == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return nil
        }
        return token
    }

    public static func auditTokenData(_ token: audit_token_t) -> Data {
        withUnsafeBytes(of: token) { Data($0) }
    }

    /// Inspects and authenticates the peer on a connected AF_UNIX descriptor.
    public static func verifyConnectedPeer(
        socketFD: Int32,
        expectedSignedIdentifier: String,
        expectedEUID: uid_t = geteuid(),
        localTeamIDOverride: String?? = nil
    ) throws -> EnginePeerIdentity {
        guard let token = auditToken(socket: socketFD) else {
            throw EnginePeerAuthError.auditTokenUnavailable
        }
        return try verifyAuditToken(
            token,
            expectedSignedIdentifier: expectedSignedIdentifier,
            expectedEUID: expectedEUID,
            localTeamIDOverride: localTeamIDOverride
        )
    }

    /// Verifies `audit_token_t` off any caller event loop with a bounded timeout (F-7).
    public static func verifyAuditTokenOffLoop(
        _ token: audit_token_t,
        expectedSignedIdentifier: String,
        expectedEUID: uid_t = geteuid(),
        localTeamIDOverride: String?? = nil,
        timeoutSeconds: TimeInterval = 10,
        completion: @escaping @Sendable (Result<EnginePeerIdentity, Error>) -> Void
    ) {
        let latch = AuthCompletionLatch()
        let timeoutWork = DispatchWorkItem {
            if latch.claim() {
                completion(.failure(EnginePeerAuthError.codeSignatureInvalid("peer verification timed out")))
            }
        }
        peerAuthQueue.asyncAfter(deadline: .now() + max(0.1, timeoutSeconds), execute: timeoutWork)
        peerAuthQueue.async {
            let result: Result<EnginePeerIdentity, Error>
            do {
                let identity = try verifyAuditToken(
                    token,
                    expectedSignedIdentifier: expectedSignedIdentifier,
                    expectedEUID: expectedEUID,
                    localTeamIDOverride: localTeamIDOverride
                )
                result = .success(identity)
            } catch {
                result = .failure(error)
            }
            timeoutWork.cancel()
            if latch.claim() {
                completion(result)
            }
        }
    }

    /// Async wrapper running `SecCodeCheckValidity` off-loop with a bounded timeout (F-7).
    public static func verifyAuditTokenAsync(
        _ token: audit_token_t,
        expectedSignedIdentifier: String,
        expectedEUID: uid_t = geteuid(),
        localTeamIDOverride: String?? = nil,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> EnginePeerIdentity {
        try await withCheckedThrowingContinuation { continuation in
            verifyAuditTokenOffLoop(
                token,
                expectedSignedIdentifier: expectedSignedIdentifier,
                expectedEUID: expectedEUID,
                localTeamIDOverride: localTeamIDOverride,
                timeoutSeconds: timeoutSeconds
            ) { result in
                continuation.resume(with: result)
            }
        }
    }

    public static func verifyAuditToken(
        _ token: audit_token_t,
        expectedSignedIdentifier: String,
        expectedEUID: uid_t = geteuid(),
        localTeamIDOverride: String?? = nil
    ) throws -> EnginePeerIdentity {
        let peerEUID = uid_t(bitPattern: Int32(bitPattern: token.val.1))
        guard peerEUID == expectedEUID else {
            throw EnginePeerAuthError.uidMismatch(expected: expectedEUID, actual: peerEUID)
        }
        let pid = pid_t(bitPattern: token.val.5)
        let rawTokenBytes = auditTokenData(token)

        let mode = currentSelfSigningMode(localTeamIDOverride: localTeamIDOverride)
        switch mode {
        case .signedSelfVerificationFailed(let reason):
            throw EnginePeerAuthError.codeSignatureInvalid("self verification failed (\(reason))")
        case .developerID(let teamID, _):
            guard isValidTeamID(teamID) else {
                throw EnginePeerAuthError.codeSignatureInvalid("invalid local team ID")
            }
            let requirementText = "anchor apple generic and identifier \"\(expectedSignedIdentifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
            guard let code = secCode(for: token),
                  satisfies(code, requirement: requirementText),
                  let identity = dynamicIdentity(code) else {
                throw EnginePeerAuthError.codeSignatureInvalid("peer did not satisfy \(expectedSignedIdentifier) requirement")
            }
            // Check csops_audittoken LAST: the kernel rejects tokens whose process replaced its image.
            guard let flags = codeSigningFlags(token) else {
                throw EnginePeerAuthError.codeSignatureInvalid("csops_audittoken unavailable")
            }
            guard (flags & requiredSignedFlags) == requiredSignedFlags,
                  (flags & forbiddenSignedFlags) == 0 else {
                throw EnginePeerAuthError.csFlagsRejected(flags)
            }
            return EnginePeerIdentity(
                uid: peerEUID,
                pid: pid,
                teamID: identity.teamID,
                signingIdentifier: identity.identifier,
                cdhash: identity.cdhash,
                csFlags: flags,
                isDeveloperIDSigned: true,
                auditTokenBytes: rawTokenBytes
            )
        case .unsignedDev:
            // Unsigned / ad-hoc local dev build fallback: EUID verified via LOCAL_PEERTOKEN.
            // Caller MUST also enforce the 0600 file ephemeral nonce + challenge-response exchange.
            let flags = codeSigningFlags(token) ?? 0
            return EnginePeerIdentity(
                uid: peerEUID,
                pid: pid,
                teamID: nil,
                signingIdentifier: nil,
                cdhash: nil,
                csFlags: flags,
                isDeveloperIDSigned: false,
                auditTokenBytes: rawTokenBytes
            )
        }
    }

    /// Generates cryptographically random lowercase hex bytes.
    public static func generateRandomHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: max(1, byteCount))
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if rc == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Computes domain-separated HMAC-SHA256 binding both PIDs, protocol version, and both nonces.
    public static func computeHandshakeMAC(
        keyMaterial: Data,
        serverChallengeHex: String,
        clientNonceHex: String,
        cliPID: Int,
        enginePID: Int,
        protocolVersion: Int
    ) -> String {
        let key = SymmetricKey(data: keyMaterial)
        let message = Data("malibu.engine.ipc.auth.v2\n\(protocolVersion)\n\(cliPID)\n\(enginePID)\n\(clientNonceHex)\n\(serverChallengeHex)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Key material for signed Developer ID IPC challenge-response, binding client & server CDHashes + Team ID + challenge.
    public static func signedHandshakeKeyMaterial(
        teamID: String,
        clientCDHashHex: String?,
        engineCDHashHex: String?,
        serverChallengeHex: String
    ) -> Data {
        let joined = "\(teamID)|\(clientCDHashHex ?? "")|\(engineCDHashHex ?? "")|\(serverChallengeHex)"
        return Data(SHA256.hash(data: Data(joined.utf8)))
    }

    /// Ensures the socket parent directory exists with strict 0700 ownership and no symlinks.
    /// F-10: Never chmods a pre-existing directory; refuses pre-existing non-0700 directories cleanly.
    public static func preparePrivateSocketDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        var existingStat = stat()
        let existed = directory.path.withCString { lstat($0, &existingStat) == 0 }
        if !existed {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let fd = directory.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw EnginePeerAuthError.unsafeDirectory("open failed for \(directory.path) (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw EnginePeerAuthError.unsafeDirectory("fstat failed for \(directory.path)")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw EnginePeerAuthError.unsafeDirectory("\(directory.path) is not a directory")
        }
        guard st.st_uid == geteuid() else {
            throw EnginePeerAuthError.unsafeDirectory("\(directory.path) owner mismatch")
        }
        if (st.st_mode & 0o777) != 0o700 {
            if !existed {
                guard Darwin.fchmod(fd, 0o700) == 0 else {
                    throw EnginePeerAuthError.unsafeDirectory("fchmod failed for \(directory.path) (errno \(errno))")
                }
            } else {
                throw EnginePeerAuthError.unsafeDirectory("\(directory.path) pre-existed with non-0700 permissions")
            }
        }
        try verifyPrivateDirectory(directory)
    }

    public static func verifyPrivateDirectory(_ directory: URL) throws {
        let fd = directory.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw EnginePeerAuthError.unsafeDirectory("open failed for \(directory.path) (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw EnginePeerAuthError.unsafeDirectory("fstat failed for \(directory.path)")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw EnginePeerAuthError.unsafeDirectory("\(directory.path) is not a directory")
        }
        guard st.st_uid == geteuid() else {
            throw EnginePeerAuthError.unsafeDirectory("\(directory.path) owner mismatch")
        }
        guard (st.st_mode & 0o777) == 0o700 else {
            throw EnginePeerAuthError.unsafeDirectory("\(directory.path) permissions must be 0700")
        }
    }

    /// Quarantine-renames and removes a stale Unix socket only if not actively listening.
    public static func reclaimStaleSocketIfSafe(at socketURL: URL) throws {
        let parent = socketURL.deletingLastPathComponent()
        try verifyPrivateDirectory(parent)
        let dirFD = parent.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard dirFD >= 0 else {
            throw EnginePeerAuthError.unsafeDirectory("open failed for \(parent.path)")
        }
        defer { _ = Darwin.close(dirFD) }

        var info = stat()
        let rc = socketURL.lastPathComponent.withCString { name in
            fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW)
        }
        if rc != 0 {
            if errno == ENOENT { return }
            throw EnginePeerAuthError.unsafeSocket("fstatat failed for \(socketURL.path) (errno \(errno))")
        }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else {
            throw EnginePeerAuthError.unsafeSocket("\(socketURL.path) exists and is not a socket")
        }
        guard info.st_uid == geteuid() else {
            throw EnginePeerAuthError.unsafeSocket("\(socketURL.path) owner mismatch")
        }
        if canConnectToUnixSocket(path: socketURL.path) {
            throw EnginePeerAuthError.unsafeSocket("active malibu-engine already listening at \(socketURL.path)")
        }
        let quarantineName = ".stale-engine-sock-\(UUID().uuidString.lowercased())"
        let renameRC = socketURL.lastPathComponent.withCString { oldName in
            quarantineName.withCString { newName in
                renameatx_np(dirFD, oldName, dirFD, newName, UInt32(RENAME_EXCL))
            }
        }
        guard renameRC == 0 else {
            throw EnginePeerAuthError.unsafeSocket("failed to quarantine stale socket \(socketURL.path) (errno \(errno))")
        }
        _ = quarantineName.withCString { unlinkat(dirFD, $0, 0) }
    }

    public static func tightenSocketPermissions(at socketURL: URL) throws {
        guard chmod(socketURL.path, 0o600) == 0 else {
            throw EnginePeerAuthError.unsafeSocket("chmod 0600 failed on \(socketURL.path) (errno \(errno))")
        }
    }

    // MARK: - Dev-mode ephemeral 0600 nonce (never env/argv)

    public static func generateAndWriteEphemeralNonce(to nonceURL: URL) throws -> String {
        try preparePrivateSocketDirectory(nonceURL.deletingLastPathComponent())
        let bytes = SymmetricKey(size: .bits256)
        let hex = bytes.withUnsafeBytes { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
        let tempURL = nonceURL.deletingLastPathComponent()
            .appendingPathComponent(".engine-nonce-\(UUID().uuidString.lowercased())")
        let data = Data(hex.utf8)
        let fd = tempURL.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw EnginePeerAuthError.nonceFileError("open failed (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }
        let written = data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return Darwin.write(fd, base, ptr.count)
        }
        guard written == data.count else {
            _ = unlink(tempURL.path)
            throw EnginePeerAuthError.nonceFileError("short write")
        }
        guard chmod(tempURL.path, 0o600) == 0,
              rename(tempURL.path, nonceURL.path) == 0 else {
            _ = unlink(tempURL.path)
            throw EnginePeerAuthError.nonceFileError("atomic rename failed (errno \(errno))")
        }
        return hex
    }

    public static func readEphemeralNonce(at nonceURL: URL) throws -> String {
        try verifyPrivateDirectory(nonceURL.deletingLastPathComponent())
        let fd = nonceURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw EnginePeerAuthError.nonceFileError("open failed at \(nonceURL.path) (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              st.st_size == 64 else {
            throw EnginePeerAuthError.nonceFileError("invalid metadata/permissions on \(nonceURL.path)")
        }
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = buffer.withUnsafeMutableBytes { ptr in
            Darwin.read(fd, ptr.baseAddress, 64)
        }
        guard n == 64, let hex = String(bytes: buffer, encoding: .utf8) else {
            throw EnginePeerAuthError.nonceFileError("short read")
        }
        return hex
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    // MARK: - Private Security Helpers

    private static func canConnectToUnixSocket(path: String) -> Bool {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }

    private static func secCode(for token: audit_token_t) -> SecCode? {
        let tokenData = withUnsafeBytes(of: token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess else {
            return nil
        }
        return code
    }

    private static func satisfies(_ code: SecCode, requirement text: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }

    private static func dynamicIdentity(_ code: SecCode) -> (identifier: String, teamID: String, cdhash: String)? {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: signingInformation | dynamicInformation)
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &information) == errSecSuccess,
              let info = information as NSDictionary?,
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              let unique = info[kSecCodeInfoUnique as String] as? Data,
              unique.count == 20 else {
            return nil
        }
        return (identifier, team, unique.map { String(format: "%02x", $0) }.joined())
    }

    private static func codeSigningFlags(_ token: audit_token_t) -> UInt32? {
        typealias CSOpsAuditToken = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<audit_token_t>?) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops_audittoken") else {
            return nil
        }
        let function = unsafeBitCast(symbol, to: CSOpsAuditToken.self)
        var flags: UInt32 = 0
        var mutableToken = token
        let pid = pid_t(bitPattern: token.val.5)
        let rc = withUnsafeMutablePointer(to: &flags) { flagsPtr in
            withUnsafeMutablePointer(to: &mutableToken) { tokenPtr in
                function(pid, csOpsStatus, UnsafeMutableRawPointer(flagsPtr), MemoryLayout<UInt32>.size, tokenPtr)
            }
        }
        return rc == 0 ? flags : nil
    }
}

private final class AuthCompletionLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
