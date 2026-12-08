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

    /// Validates that a directory path is absolute and free of Seatbelt SBPL
    /// metacharacters (`"`, `\`, newlines, control characters). Resolves symlinks
    /// via `realpath` when the path exists so macOS Seatbelt subpath rules match
    /// kernel-canonical paths (e.g. `/private/var/...` instead of `/var/...`).
    public static func validateSafePath(_ url: URL) throws -> String {
        let rawPath = url.standardizedFileURL.path
        let path: String
        if let resolvedC = Darwin.realpath(rawPath, nil) {
            defer { free(resolvedC) }
            path = String(cString: resolvedC)
        } else {
            path = rawPath
        }
        guard path.hasPrefix("/") else {
            throw SandboxConfinementError.invalidPath("path must be absolute: \(path)")
        }
        guard !path.isEmpty, path != "/" else {
            throw SandboxConfinementError.invalidPath("path must not be root '/'")
        }
        for scalar in path.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F
                || scalar == "\"" || scalar == "\\" || scalar == ";" || scalar == ")" || scalar == "(" {
                throw SandboxConfinementError.invalidPath("path contains disallowed SBPL character: \(path)")
            }
        }
        return path
    }

    /// Renders a default-deny Seatbelt SBPL profile matching `security/confinement/malibu-engine.sb`.
    public static func renderSeatbeltProfile(policy: SandboxConfinementPolicy) throws -> String {
        _ = try validateSafePath(policy.modelDirectory)
        _ = try validateSafePath(policy.socketDirectory)

        var lines: [String] = [
            "(version 1)",
            "(deny default)",
            "(allow process-exec)",
            "(allow process-fork)",
            "(allow signal (target self))",
            "(allow sysctl-read)",
            "(allow mach-lookup",
            "    (global-name \"com.apple.SystemConfiguration.configd\")",
            "    (global-name \"com.apple.CoreServices.coreservicesd\")",
            "    (global-name \"com.apple.SecurityServer\")",
            "    (global-name \"com.apple.MTLCompilerService\")",
            "    (global-name \"com.apple.windowserver.active\")",
            "    (global-name-prefix \"com.apple.metal\")",
            "    (global-name-prefix \"com.apple.gpu\"))",
            "(allow iokit-open",
            "    (iokit-user-client-class \"AGXDeviceUserClient\")",
            "    (iokit-user-client-class \"IOAccelerator\")",
            "    (iokit-user-client-class \"IOSurfaceRootUserClient\")",
            "    (iokit-user-client-class \"RootDomainUserClient\"))",
            "(allow file-read*",
            "    (subpath \"/System\")",
            "    (subpath \"/usr/lib\")",
            "    (subpath \"/usr/bin\")",
            "    (subpath \"/bin\")",
            "    (subpath \"/Library/Apple\")",
            "    (subpath \"/private/var/db/dyld\")",
            "    (subpath \"/dev\")",
            "    (literal \"/\"))",
            "(allow file-read-metadata)",
            "(allow file-read* (subpath (param \"MODEL_DIR\")))",
            "(allow file-read* file-write* (subpath (param \"SOCKET_DIR\")))",
            "(allow network-bind (local unix-socket (subpath (param \"SOCKET_DIR\"))))",
            "(allow network-inbound (local unix-socket (subpath (param \"SOCKET_DIR\"))))",
            "(allow network-outbound (remote unix-socket (subpath (param \"SOCKET_DIR\"))))",
            "(deny file-write* (subpath (param \"MODEL_DIR\")))",
        ]

        if policy.allowLoopbackHTTP {
            lines.append(contentsOf: [
                "(allow network-bind (local ip \"localhost:*\"))",
                "(allow network-inbound (local ip \"localhost:*\"))",
                "(allow network-outbound (remote ip \"localhost:*\"))",
            ])
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Validates that a Seatbelt profile is default-deny and contains no blanket
    /// filesystem write or outbound network allow rules.
    public static func validateSeatbeltProfile(_ profile: String) throws {
        let strippedLines = profile
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                if let semi = line.firstIndex(of: ";") {
                    return String(line[..<semi]).trimmingCharacters(in: .whitespaces)
                }
                return line.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
        let normalized = strippedLines.joined(separator: "\n")

        guard normalized.contains("(version 1)") else {
            throw SandboxConfinementError.weakenedProfile("missing (version 1)")
        }
        guard normalized.contains("(deny default)") else {
            throw SandboxConfinementError.weakenedProfile("profile must be default-deny via (deny default)")
        }
        let forbiddenPatterns = [
            "(allow default)",
            "(allow file-write*)",
            "(allow file-write* (subpath \"/\"))",
            "(allow network-outbound)",
            "(allow network*)",
        ]
        for forbidden in forbiddenPatterns {
            if normalized.contains(forbidden) {
                throw SandboxConfinementError.weakenedProfile("forbidden rule present: \(forbidden)")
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
        let modelPath = try validateSafePath(policy.modelDirectory)
        let socketPath = try validateSafePath(policy.socketDirectory)
        return [
            "-f", profileFilePath,
            "-D", "MODEL_DIR=\(modelPath)",
            "-D", "SOCKET_DIR=\(socketPath)",
            executablePath,
        ] + arguments
    }
}
