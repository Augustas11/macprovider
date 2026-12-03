import CryptoKit
import Darwin
import DeviceCheck
import Foundation
import Security

// SPEC-049-R035: Malibu.app's local attestor. It asserts, with the App Attest
// key SPEC-033 recorded for the provider, a code-bound statement
// for a posture the requesting process built, only after the kernel has
// identified that process as the team-signed, hardened, non-debugged
// provider runtime. It never sees request or response plaintext or any
// private key; everything it reads and writes is public.

/// What the kernel says about the requesting process.
struct PrivacyCodeBoundPeer: Equatable, Sendable {
    let teamID: String
    let signingIdentifier: String
    let cdhash: String
    let csFlags: UInt64
}

protocol PrivacyCodeBoundPeerInspecting: Sendable {
    /// The process the kernel's audit token names when it is valid code signed
    /// by teamID as the provider runtime, otherwise nil.
    func inspect(token: audit_token_t, teamID: String) -> PrivacyCodeBoundPeer?
}

/// Reads the peer from its kernel audit token (SPEC-049-R035 item 3).
struct KernelPrivacyCodeBoundPeerInspector: PrivacyCodeBoundPeerInspecting {
    /// `<sys/un.h>` SOL_LOCAL and LOCAL_PEERTOKEN.
    private static let solLocal: Int32 = 0
    private static let localPeerToken: Int32 = 0x006
    /// `<sys/codesign.h>` CS_OPS_STATUS.
    private static let csOpsStatus: UInt32 = 0
    /// `<Security/SecCode.h>` kSecCSSigningInformation and kSecCSDynamicInformation.
    private static let signingInformation: UInt32 = 1 << 1
    private static let dynamicInformation: UInt32 = 1 << 3

    /// The flags are read last: the kernel refuses a token whose process has
    /// since replaced its image, so the identity above is still that process's.
    func inspect(token: audit_token_t, teamID: String) -> PrivacyCodeBoundPeer? {
        guard let requirementText = Self.requirement(teamID: teamID),
              let code = Self.code(for: token),
              Self.satisfies(code, requirement: requirementText),
              let identity = Self.dynamicIdentity(code),
              let flags = Self.codeSigningFlags(token) else {
            return nil
        }
        return PrivacyCodeBoundPeer(teamID: identity.teamID, signingIdentifier: identity.identifier, cdhash: identity.cdhash, csFlags: UInt64(flags))
    }

    static func auditToken(socket fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let rc = withUnsafeMutablePointer(to: &token) { pointer in
            getsockopt(fd, solLocal, localPeerToken, UnsafeMutableRawPointer(pointer), &length)
        }
        guard rc == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return token
    }

    static func code(for token: audit_token_t) -> SecCode? {
        let tokenData = withUnsafeBytes(of: token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess else { return nil }
        return code
    }

    /// Dynamic validity against the requirement: the running code is valid
    /// now, not only its file.
    static func satisfies(_ code: SecCode, requirement text: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }

    static func dynamicIdentity(_ code: SecCode) -> (identifier: String, teamID: String, cdhash: String)? {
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

    /// `csops_audittoken(pid, CS_OPS_STATUS, ...)`, the kernel's current
    /// code-signing flags for exactly this process. Nil when unreadable.
    static func codeSigningFlags(_ token: audit_token_t) -> UInt32? {
        typealias CSOpsAuditToken = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<audit_token_t>?) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops_audittoken") else { return nil }
        let function = unsafeBitCast(symbol, to: CSOpsAuditToken.self)
        var flags: UInt32 = 0
        var mutableToken = token
        let pid = pid_t(bitPattern: token.val.5)
        let rc = withUnsafeMutablePointer(to: &flags) { flagsPointer in
            withUnsafeMutablePointer(to: &mutableToken) { tokenPointer in
                function(pid, csOpsStatus, UnsafeMutableRawPointer(flagsPointer), MemoryLayout<UInt32>.size, tokenPointer)
            }
        }
        return rc == 0 ? flags : nil
    }

    /// The runtime requirement, with the team restricted to its charset so a
    /// value can never change the requirement's grammar.
    static func requirement(teamID: String) -> String? {
        guard cbTeamID(teamID) else { return nil }
        return "anchor apple generic and identifier \"\(PrivacyCodeBoundConstants.runtimeSigningIdentifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// This app's own team, from its validated signature. Nil for an ad-hoc
    /// or unsigned build, which therefore never starts an attestor.
    static func ownTeamID() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode,
              SecCodeCheckValidity(selfCode, SecCSFlags(), nil) == errSecSuccess else {
            return nil
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(unsafeBitCast(selfCode, to: SecStaticCode.self), SecCSFlags(rawValue: signingInformation), &information) == errSecSuccess,
              let info = information as NSDictionary?,
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              identifier == "tech.malibu.app",
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              cbTeamID(team) else {
            return nil
        }
        return team
    }
}

/// The attestor's decision for one request, free of sockets so it can be
/// tested (SPEC-049-R035 items 1 and 3).
final class PrivacyCodeBoundAttestorCore: @unchecked Sendable {
    /// At most one assertion per this interval for each statement version.
    static let minimumInterval: TimeInterval = 1

    let teamID: String
    let keyService: any AppAttestKeyService
    let store: AppAttestEnrollmentStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var lastAssertion: [PrivacyCodeBoundStatementVersion: Date] = [:]
    /// An assertion that has not returned yet. DCAppAttestService calls
    /// cannot be cancelled, so a stalled one blocks new assertions instead of
    /// stacking them up.
    private var assertionInFlight = false
    private var onKeyInvalid: (@Sendable (String) -> Void)?

    init(
        teamID: String,
        keyService: any AppAttestKeyService,
        store: AppAttestEnrollmentStore,
        now: @escaping @Sendable () -> Date = { Date() },
        onKeyInvalid: (@Sendable (String) -> Void)? = nil
    ) {
        self.teamID = teamID
        self.keyService = keyService
        self.store = store
        self.now = now
        self.onKeyInvalid = onKeyInvalid
    }

    func setOnKeyInvalid(_ handler: (@Sendable (String) -> Void)?) {
        lock.withLock { onKeyInvalid = handler }
    }

    /// True when `generateAssertion` failed because the App Attest key is
    /// permanently unusable for the current binary: `DCError.invalidKey`, or
    /// `CryptoTokenKit Code=-3` / `AKSError=-536362989` (`kAKSReturnPolicyInvalid`)
    /// after a Malibu.app upgrade changes the signed CDHash (issue #2563).
    static func isUnusableKeyError(_ error: Error) -> Bool {
        var queue: [NSError] = [error as NSError]
        var visited = 0
        while !queue.isEmpty && visited < 16 {
            let current = queue.removeFirst()
            visited += 1
            if current.domain == DCError.errorDomain,
               current.code == DCError.Code.invalidKey.rawValue {
                return true
            }
            if current.domain == "CryptoTokenKit", current.code == -3 {
                return true
            }
            if current.code == -536_362_989 {
                return true
            }
            if current.localizedDescription.contains("AKSError=-536362989") {
                return true
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }
        return false
    }

    /// version is the one of the channel the request arrived on.
    func handle(_ object: [String: Any], peer: PrivacyCodeBoundPeer?, version: PrivacyCodeBoundStatementVersion = .v1) async -> PrivacyCodeBoundReply {
        guard keyService.isSupported else { return .unavailable(reason: "unsupported") }
        guard let request = try? PrivacyCodeBoundRequest(object: object) else {
            return .unavailable(reason: "invalid_request")
        }
        guard let peer,
              peer.teamID == teamID,
              peer.signingIdentifier == PrivacyCodeBoundConstants.runtimeSigningIdentifier,
              cbCDHash(peer.cdhash),
              PrivacyCodeBoundConstants.csFlagsAcceptable(peer.csFlags) else {
            return .unavailable(reason: "peer_rejected")
        }
        guard let keyID = store.keyID(request.providerID),
              let wireKeyID = PrivacyCodeBoundBase64URL.fromAppAttestKeyID(keyID) else {
            return .unavailable(reason: "no_key")
        }
        if store.isKeyInvalid(keyID, for: request.providerID) {
            return .unavailable(reason: "key_invalid")
        }
        let checkedAt = now()
        let admitted: Bool = lock.withLock {
            if assertionInFlight { return false }
            if let last = lastAssertion[version], checkedAt.timeIntervalSince(last) < Self.minimumInterval { return false }
            lastAssertion[version] = checkedAt
            assertionInFlight = true
            return true
        }
        guard admitted else { return .unavailable(reason: "rate_limited") }
        defer { lock.withLock { assertionInFlight = false } }
        let statement = PrivacyCodeBoundStatement(
            version: version,
            request: request,
            appAttestKeyID: wireKeyID,
            runtimeTeamID: peer.teamID,
            runtimeSigningIdentifier: peer.signingIdentifier,
            runtimeCDHash: peer.cdhash,
            runtimeCSFlags: peer.csFlags,
            checkedAtUnix: Int64(checkedAt.timeIntervalSince1970)
        )
        guard let framing = try? statement.framing() else { return .unavailable(reason: "invalid_request") }
        let clientDataHash = Data(SHA256.hash(data: framing))
        let assertion: Data
        do {
            assertion = try await keyService.generateAssertion(keyID, clientDataHash: clientDataHash)
        } catch {
            if Self.isUnusableKeyError(error) {
                let ns = error as NSError
                store.markKeyInvalid(keyID, for: request.providerID)
                let notify = lock.withLock { onKeyInvalid }
                notify?(request.providerID)
                NSLog("[malibu] privacy_code_bound_attestor key_invalid domain=%@ code=%ld", ns.domain, ns.code)
                return .unavailable(reason: "key_invalid")
            }
            return .unavailable(reason: "assertion_failed")
        }
        guard (1...PrivacyCodeBoundConstants.maxAssertionBytes).contains(assertion.count) else {
            return .unavailable(reason: "assertion_failed")
        }
        return .asserted(statement: statement, assertion: PrivacyCodeBoundBase64URL.encode(assertion))
    }
}

/// The attestor's two channels (SPEC-049 §4.13), each answering one request at
/// a time on its own queue: a Unix socket for v1 and a Mach service for v2.
final class PrivacyCodeBoundAttestorServer: @unchecked Sendable {
    private let core: PrivacyCodeBoundAttestorCore
    private let inspector: any PrivacyCodeBoundPeerInspecting
    private let socketURL: URL
    private let queue = DispatchQueue(label: "tech.malibu.privacy-code-bound-attestor")
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private let machServiceName: String?
    private let machQueue = DispatchQueue(label: "tech.malibu.privacy-code-bound-attestor.mach")
    private var machSource: DispatchSourceMachReceive?
    private var machFailureLogged = false
    /// The socket file this server bound, so stop() never removes another's.
    private var boundSocket: (device: dev_t, inode: ino_t)?

    init(core: PrivacyCodeBoundAttestorCore, inspector: any PrivacyCodeBoundPeerInspecting = KernelPrivacyCodeBoundPeerInspector(), socketURL: URL = PrivacyCodeBoundConstants.socketURL(), machServiceName: String? = nil) {
        self.core = core
        self.inspector = inspector
        self.socketURL = socketURL
        self.machServiceName = machServiceName
    }

    /// The live attestor, or nil where App Attest or a team signature is
    /// missing (macOS before 27, local and ad-hoc builds).
    static func live(store: AppAttestEnrollmentStore = AppAttestEnrollmentStore(defaults: .standard)) -> PrivacyCodeBoundAttestorServer? {
        let keyService = DeviceCheckAppAttestKeyService()
        guard keyService.isSupported, let teamID = KernelPrivacyCodeBoundPeerInspector.ownTeamID() else { return nil }
        return PrivacyCodeBoundAttestorServer(
            core: PrivacyCodeBoundAttestorCore(teamID: teamID, keyService: keyService, store: store),
            machServiceName: PrivacyCodeBoundMach.serviceName
        )
    }

    var isListening: Bool { lock.withLock { listenFD >= 0 } }
    var isMachServiceRunning: Bool { lock.withLock { machSource != nil } }

    func setOnKeyInvalid(_ handler: (@Sendable (String) -> Void)?) {
        core.setOnKeyInvalid(handler)
    }

    func start() throws {
        let bound: Int32? = try lock.withLock {
            guard listenFD < 0 else { return nil }
            try Self.prepareDirectory(socketURL.deletingLastPathComponent())
            listenFD = try Self.bindListener(at: socketURL)
            var info = stat()
            boundSocket = lstat(socketURL.path, &info) == 0 ? (info.st_dev, info.st_ino) : nil
            return listenFD
        }
        if let bound {
            queue.async { [weak self] in self?.acceptLoop(bound) }
        }
        startMachService()
    }

    /// Restores whichever channel is missing; does nothing when both run. Only
    /// a missing socket file is replaced, never one another app listens on.
    func ensureRunning() {
        var info = stat()
        if lstat(socketURL.path, &info) != 0, errno == ENOENT { stopSocket() }
        try? start()
    }

    /// Does nothing once the service runs. Until then the attestor still
    /// answers v1 requests, and the caller may try again.
    private func startMachService() {
        guard let name = machServiceName else { return }
        lock.withLock {
            guard machSource == nil else { return }
            guard let port = PrivacyCodeBoundMach.checkIn(name) else {
                if !machFailureLogged { NSLog("[malibu] privacy_code_bound_attestor v2 unavailable reason=mach_service") }
                machFailureLogged = true
                return
            }
            let source = DispatchSource.makeMachReceiveSource(port: port, queue: machQueue)
            source.setEventHandler { [weak self] in self?.serveMach(port) }
            source.setCancelHandler { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }
            machSource = source
            source.resume()
        }
    }

    private func serveMach(_ port: mach_port_t) {
        guard let message = PrivacyCodeBoundMach.receive(on: port, timeoutMilliseconds: 0) else { return }
        guard message.id == PrivacyCodeBoundMach.requestID, message.replyPort != 0 else {
            if message.replyPort != 0 { mach_port_deallocate(mach_task_self_, message.replyPort) }
            return
        }
        let peer = inspector.inspect(token: message.sender, teamID: core.teamID)
        let object = message.object
        let reply = Self.wait(timeout: 3) { [core] in await core.handle(object, peer: peer, version: .v2) }
        PrivacyCodeBoundMach.reply(reply.wireObject, to: message)
    }

    func stop() {
        lock.withLock {
            machSource?.cancel()
            machSource = nil
        }
        stopSocket()
    }

    private func stopSocket() {
        let (fd, bound) = lock.withLock {
            defer { listenFD = -1 }
            return (listenFD, boundSocket)
        }
        guard fd >= 0 else { return }
        // shutdown wakes the accept loop; close alone does not on Darwin.
        shutdown(fd, SHUT_RDWR)
        close(fd)
        // An updated app may already listen at the same path.
        var info = stat()
        if let bound, lstat(socketURL.path, &info) == 0, info.st_dev == bound.device, info.st_ino == bound.inode {
            unlink(socketURL.path)
        }
    }

    private func acceptLoop(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED, isListening { continue }
                return
            }
            serve(fd)
            close(fd)
        }
    }

    private func serve(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // The runtime gives up after 3 s, so nothing here waits longer: one
        // deadline for the request, one bounded wait for the assertion, one
        // for the reply. A slow or silent client cannot hold the queue.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              let object = try? PrivacyCodeBoundFrame.read(from: fd, deadline: .now() + 2) else { return }
        // The peer is read from the kernel after the request arrived, never
        // from the message.
        let peer = KernelPrivacyCodeBoundPeerInspector.auditToken(socket: fd).flatMap {
            inspector.inspect(token: $0, teamID: core.teamID)
        }
        let reply = Self.wait(timeout: 3) { [core] in await core.handle(object, peer: peer) }
        try? PrivacyCodeBoundFrame.write(reply.wireObject, to: fd, deadline: .now() + 1)
    }

    /// Bridges the async core to this dedicated, non-cooperative queue. A
    /// stalled assertion is answered unavailable after timeout; the core
    /// refuses new assertions until it returns.
    private static func wait(timeout: TimeInterval, _ operation: @escaping @Sendable () async -> PrivacyCodeBoundReply) -> PrivacyCodeBoundReply {
        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)
        Task {
            let reply = await operation()
            box.set(reply)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            return .unavailable(reason: "assertion_failed")
        }
        return box.get() ?? .unavailable(reason: "assertion_failed")
    }

    /// A 0700 directory owned by this user.
    static func prepareDirectory(_ url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o700 else {
            throw PrivacyCodeBoundWireError.invalid
        }
    }

    /// A 0600 listening socket. A stale socket from an earlier launch is
    /// removed only when it is this user's socket.
    static func bindListener(at url: URL) throws -> Int32 {
        var existing = stat()
        if lstat(url.path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK, existing.st_uid == getuid() else {
                throw PrivacyCodeBoundWireError.invalid
            }
            unlink(url.path)
        }
        var address = sockaddr_un()
        let pathBytes = Array(url.path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw PrivacyCodeBoundWireError.invalid }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PrivacyCodeBoundWireError.invalid }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() { raw[index] = byte }
        }
        let previous = umask(0o177)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previous)
        guard bound == 0, chmod(url.path, 0o600) == 0, listen(fd, 4) == 0 else {
            close(fd)
            unlink(url.path)
            throw PrivacyCodeBoundWireError.invalid
        }
        return fd
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PrivacyCodeBoundReply?

    func set(_ reply: PrivacyCodeBoundReply) { lock.withLock { value = reply } }
    func get() -> PrivacyCodeBoundReply? { lock.withLock { value } }
}
