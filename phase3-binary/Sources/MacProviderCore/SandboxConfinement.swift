import CryptoKit
import Darwin
import Foundation

/// Policy describing macOS Seatbelt (`sandbox-exec`) Tier 1 Confined ZDR sandboxing
/// for an inference worker (`malibu-engine`).
public struct SandboxConfinementPolicy: Sendable, Equatable {
    public let modelDirectory: URL
    public let socketDirectory: URL
    public let allowLoopbackHTTP: Bool

    public init(
        modelDirectory: URL,
        socketDirectory: URL,
        allowLoopbackHTTP: Bool = true
    ) {
        self.modelDirectory = modelDirectory.standardizedFileURL
        self.socketDirectory = socketDirectory.standardizedFileURL
        self.allowLoopbackHTTP = allowLoopbackHTTP
    }
}

public enum SandboxConfinementError: Error, LocalizedError, Equatable {
    case invalidPath(String)
    case weakenedProfile(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let reason):
            return "sandbox confinement invalid path: \(reason)"
        case .weakenedProfile(let reason):
            return "sandbox confinement weakened profile: \(reason)"
        }
    }
}

/// Renders, validates, and builds `/usr/bin/sandbox-exec` invocations for
/// Tier 1 Confined ZDR inference workers on macOS.
public enum SandboxConfinement {
    public static let sandboxExecPath = "/usr/bin/sandbox-exec"

    private static let disallowedBroadRoots: Set<String> = [
        "/", "/tmp", "/private/tmp", "/var", "/private/var", "/private/var/folders",
        "/private", "/Users", "/System", "/Library", "/etc", "/private/etc",
        "/usr", "/opt", "/Applications",
    ]

    /// Canonical default-deny Seatbelt profile matching `security/confinement/malibu-engine.sb`
    /// byte-for-byte. Socket directory writes are restricted to `(vnode-type SOCKET)` so
    /// compromised workers cannot persist regular files inside `SOCKET_DIR`.
    public static let canonicalSeatbeltProfile: String = """
(version 1)
(deny default)
(allow process-exec)
(allow process-fork)
(allow signal (target self))
(allow sysctl-read)
(allow mach-lookup
    (global-name "com.apple.SystemConfiguration.configd")
    (global-name "com.apple.CoreServices.coreservicesd")
    (global-name "com.apple.SecurityServer")
    (global-name "com.apple.MTLCompilerService")
    (global-name "com.apple.windowserver.active")
    (global-name-prefix "com.apple.metal")
    (global-name-prefix "com.apple.gpu"))
(allow iokit-open
    (iokit-user-client-class "AGXDeviceUserClient")
    (iokit-user-client-class "IOAccelerator")
    (iokit-user-client-class "IOSurfaceRootUserClient")
    (iokit-user-client-class "RootDomainUserClient"))
(allow file-read*
    (subpath "/System")
    (subpath "/usr/lib")
    (subpath "/usr/bin")
    (subpath "/bin")
    (subpath "/Library/Apple")
    (subpath "/private/var/db/dyld")
    (literal "/dev/null")
    (literal "/dev/zero")
    (literal "/dev/random")
    (literal "/dev/urandom")
    (literal "/dev/dtracehelper")
    (literal "/"))
(allow file-read-metadata)
(allow file-read* (subpath (param "MODEL_DIR")))
(allow file-read* (subpath (param "SOCKET_DIR")))
(allow file-write-create file-write-unlink
    (require-all (subpath (param "SOCKET_DIR")) (vnode-type SOCKET)))
(allow network-bind (local unix-socket (subpath (param "SOCKET_DIR"))))
(allow network-inbound (local unix-socket (subpath (param "SOCKET_DIR"))))
(allow network-outbound (remote unix-socket (subpath (param "SOCKET_DIR"))))
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(deny file-write* (subpath (param "MODEL_DIR")))
""" + "\n"

    /// Validates that a directory URL is a file URL, canonicalizes via `realpath`
    /// (walking up to the nearest existing ancestor when the leaf does not yet exist),
    /// rejects broad system roots, and rejects Seatbelt SBPL metacharacters.
    public static func validateSafePath(_ url: URL) throws -> String {
        guard url.isFileURL else {
            throw SandboxConfinementError.invalidPath("URL must be a file URL: \(url.absoluteString)")
        }
        let rawPath = url.standardizedFileURL.path
        guard rawPath.hasPrefix("/") else {
            throw SandboxConfinementError.invalidPath("path must be absolute: \(rawPath)")
        }
        for scalar in rawPath.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F
                || scalar == "\"" || scalar == "\\" || scalar == ";" || scalar == ")" || scalar == "(" {
                throw SandboxConfinementError.invalidPath("path contains disallowed SBPL character: \(rawPath)")
            }
        }

        var resolved = rawPath
        if let resolvedC = Darwin.realpath(rawPath, nil) {
            defer { free(resolvedC) }
            resolved = String(cString: resolvedC)
        } else {
            // Walk up to nearest existing ancestor to resolve /var -> /private/var symlinks
            var probe = URL(fileURLWithPath: rawPath)
            var tail: [String] = []
            while probe.path != "/" {
                if let ancC = Darwin.realpath(probe.path, nil) {
                    defer { free(ancC) }
                    var base = URL(fileURLWithPath: String(cString: ancC))
                    for comp in tail.reversed() {
                        base.appendPathComponent(comp)
                    }
                    resolved = base.standardizedFileURL.path
                    break
                }
                tail.append(probe.lastPathComponent)
                probe.deleteLastPathComponent()
            }
        }

        guard !disallowedBroadRoots.contains(resolved) else {
            throw SandboxConfinementError.invalidPath("path must not be a broad system root: \(resolved)")
        }
        for scalar in resolved.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F
                || scalar == "\"" || scalar == "\\" || scalar == ";" || scalar == ")" || scalar == "(" {
                throw SandboxConfinementError.invalidPath("resolved path contains disallowed SBPL character: \(resolved)")
            }
        }
        return resolved
    }

    /// Validates that `modelDirectory` and `socketDirectory` are disjoint (neither
    /// equals nor contains the other).
    public static func validatePolicy(_ policy: SandboxConfinementPolicy) throws -> (modelPath: String, socketPath: String) {
        let modelPath = try validateSafePath(policy.modelDirectory)
        let socketPath = try validateSafePath(policy.socketDirectory)
        if modelPath == socketPath
            || modelPath.hasPrefix(socketPath + "/")
            || socketPath.hasPrefix(modelPath + "/") {
            throw SandboxConfinementError.invalidPath("modelDirectory and socketDirectory must be disjoint")
        }
        return (modelPath, socketPath)
    }

    /// Renders a default-deny Seatbelt SBPL profile matching `security/confinement/malibu-engine.sb`.
    public static func renderSeatbeltProfile(policy: SandboxConfinementPolicy) throws -> String {
        _ = try validatePolicy(policy)
        if policy.allowLoopbackHTTP {
            return canonicalSeatbeltProfile
        }
        return canonicalSeatbeltProfile
            .replacingOccurrences(of: "(allow network-bind (local ip \"localhost:*\"))\n", with: "")
            .replacingOccurrences(of: "(allow network-inbound (local ip \"localhost:*\"))\n", with: "")
    }

    // Minimal S-expression AST for structural SBPL validation (immune to whitespace,
    // multiline wrapping, comment-inside-string tricks, and equivalent-rule bypasses).
    private indirect enum SExpr {
        case atom(String)
        case string(String)
        case list([SExpr])
    }

    private static func parseSBPL(_ source: String) throws -> [SExpr] {
        var tokens: [(kind: String, value: String)] = []
        let scalars = Array(source.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                i += 1
            } else if c == ";" {
                while i < scalars.count && scalars[i] != "\n" { i += 1 }
            } else if c == "(" {
                tokens.append(("(", "("))
                i += 1
            } else if c == ")" {
                tokens.append((")", ")"))
                i += 1
            } else if c == "\"" {
                i += 1
                var s = ""
                while i < scalars.count && scalars[i] != "\"" {
                    if scalars[i] == "\\" && i + 1 < scalars.count {
                        i += 1
                    }
                    s.unicodeScalars.append(scalars[i])
                    i += 1
                }
                guard i < scalars.count else {
                    throw SandboxConfinementError.weakenedProfile("unterminated string literal in SBPL")
                }
                i += 1
                tokens.append(("str", s))
            } else {
                var a = ""
                while i < scalars.count {
                    let ch = scalars[i]
                    if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "(" || ch == ")" || ch == ";" || ch == "\"" {
                        break
                    }
                    a.unicodeScalars.append(ch)
                    i += 1
                }
                tokens.append(("atom", a))
            }
        }

        var idx = 0
        func parseOne() throws -> SExpr {
            guard idx < tokens.count else {
                throw SandboxConfinementError.weakenedProfile("unexpected EOF in SBPL")
            }
            let tok = tokens[idx]
            idx += 1
            if tok.kind == "atom" { return .atom(tok.value) }
            if tok.kind == "str" { return .string(tok.value) }
            if tok.kind == "(" {
                var items: [SExpr] = []
                while idx < tokens.count && tokens[idx].kind != ")" {
                    items.append(try parseOne())
                }
                guard idx < tokens.count else {
                    throw SandboxConfinementError.weakenedProfile("unclosed '(' in SBPL")
                }
                idx += 1
                return .list(items)
            }
            throw SandboxConfinementError.weakenedProfile("unexpected ')' in SBPL")
        }

        var forms: [SExpr] = []
        while idx < tokens.count {
            forms.append(try parseOne())
        }
        return forms
    }

    private static func containsString(_ expr: SExpr, matching pred: (String) -> Bool) -> Bool {
        switch expr {
        case .string(let s): return pred(s)
        case .atom(let a): return pred(a)
        case .list(let items): return items.contains { containsString($0, matching: pred) }
        }
    }

    private static func isExactSocketSubpathRequireAll(_ expr: SExpr) -> Bool {
        // Must be strictly (require-all <child1> <child2> ...) with NO require-any/require-not,
        // containing direct children (vnode-type SOCKET) and (subpath (param "SOCKET_DIR")).
        guard case .list(let items) = expr,
              let head = items.first,
              case .atom("require-all") = head else {
            return false
        }
        let children = Array(items.dropFirst())
        guard !children.isEmpty else { return false }

        // Reject any nested require-any or require-not inside require-all
        for child in children {
            if containsString(child, matching: { $0 == "require-any" || $0 == "require-not" }) {
                return false
            }
        }

        let hasVnodeSocket = children.contains { child in
            guard case .list(let c) = child,
                  c.count == 2,
                  case .atom("vnode-type") = c[0],
                  case .atom("SOCKET") = c[1] else {
                return false
            }
            return true
        }
        let hasSocketDirSubpath = children.contains { child in
            guard case .list(let c) = child,
                  c.count == 2,
                  case .atom("subpath") = c[0],
                  case .list(let p) = c[1],
                  p.count == 2,
                  case .atom("param") = p[0],
                  case .string("SOCKET_DIR") = p[1] else {
                return false
            }
            return true
        }
        return hasVnodeSocket && hasSocketDirSubpath
    }

    private static func isSafeNetworkFilter(_ expr: SExpr) -> Bool {
        if containsString(expr, matching: { $0 == "require-any" || $0 == "require-not" || $0 == "*:*" }) {
            return false
        }
        let isUnix = containsString(expr) { $0 == "unix-socket" }
        let isLocalhost = containsString(expr) { $0.hasPrefix("localhost:") }
        return isUnix || isLocalhost
    }

    /// Structurally validates an SBPL profile via S-expression parsing:
    /// - First two top-level forms must be `(version 1)` and `(deny default)`
    /// - Forbids `(import ...)` and `(allow default)`
    /// - Forbids blanket `file*`, `file-ioctl`, `network*`, and all `file-write*` rules
    ///   except `file-write-create` / `file-write-unlink` strictly gated by
    ///   `(require-all (subpath (param "SOCKET_DIR")) (vnode-type SOCKET))`
    /// - Ensures every `allow network-*` rule is scoped strictly to `unix-socket` or `localhost:*`
    public static func validateSeatbeltProfile(_ profile: String) throws {
        let forms = try parseSBPL(profile)
        guard forms.count >= 2 else {
            throw SandboxConfinementError.weakenedProfile("profile must begin with (version 1) and (deny default)")
        }
        guard case .list(let vForm) = forms[0],
              vForm.count == 2,
              case .atom("version") = vForm[0],
              case .atom("1") = vForm[1] else {
            throw SandboxConfinementError.weakenedProfile("first form must be (version 1)")
        }
        guard case .list(let dForm) = forms[1],
              dForm.count == 2,
              case .atom("deny") = dForm[0],
              case .atom("default") = dForm[1] else {
            throw SandboxConfinementError.weakenedProfile("second form must be (deny default)")
        }

        for form in forms {
            guard case .list(let items) = form, let head = items.first, case .atom(let op) = head else {
                continue
            }
            if op == "import" {
                throw SandboxConfinementError.weakenedProfile("forbidden (import ...) directive")
            }
            if op != "allow" { continue }

            let ruleOps = items.dropFirst().compactMap { item -> String? in
                if case .atom(let a) = item { return a }
                return nil
            }
            let filters = items.dropFirst().filter {
                if case .list = $0 { return true }
                return false
            }

            for rop in ruleOps {
                if rop == "default" || rop == "file*" || rop == "file-ioctl" || rop == "network*" {
                    throw SandboxConfinementError.weakenedProfile("forbidden allow rule: \(rop)")
                }
                if rop == "file-write-create" || rop == "file-write-unlink" {
                    // Must have at least one filter, and EVERY filter must be an exact
                    // (require-all ... (vnode-type SOCKET) ... (subpath (param "SOCKET_DIR")) ...).
                    guard !filters.isEmpty, filters.allSatisfy(isExactSocketSubpathRequireAll) else {
                        throw SandboxConfinementError.weakenedProfile(
                            "\(rop) must be strictly gated by (require-all (subpath (param \"SOCKET_DIR\")) (vnode-type SOCKET))"
                        )
                    }
                } else if rop.hasPrefix("file-write") {
                    throw SandboxConfinementError.weakenedProfile("forbidden file-write rule: \(rop)")
                }
                if rop.hasPrefix("network-") {
                    guard !filters.isEmpty, filters.allSatisfy(isSafeNetworkFilter) else {
                        throw SandboxConfinementError.weakenedProfile("\(rop) must target unix-socket or localhost:* only")
                    }
                }
            }
        }
    }

    /// Returns the lowercase 64-hex SHA-256 digest of a Seatbelt profile string.
    public static func profileSHA256(_ profile: String) -> String {
        let digest = SHA256.hash(data: Data(profile.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Builds the `/usr/bin/sandbox-exec` argument list to launch `executablePath`
    /// under `profileFilePath` with pinned `MODEL_DIR` and `SOCKET_DIR` parameters.
    public static func sandboxExecArguments(
        executablePath: String,
        arguments: [String],
        policy: SandboxConfinementPolicy,
        profileFilePath: String
    ) throws -> [String] {
        let (modelPath, socketPath) = try validatePolicy(policy)
        guard executablePath.hasPrefix("/") else {
            throw SandboxConfinementError.invalidPath("executablePath must be absolute: \(executablePath)")
        }
        guard profileFilePath.hasPrefix("/") else {
            throw SandboxConfinementError.invalidPath("profileFilePath must be absolute: \(profileFilePath)")
        }
        return [
            "-f", profileFilePath,
            "-D", "MODEL_DIR=\(modelPath)",
            "-D", "SOCKET_DIR=\(socketPath)",
            executablePath,
        ] + arguments
    }
}
