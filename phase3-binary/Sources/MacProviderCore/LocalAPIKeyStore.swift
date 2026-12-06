import CryptoKit
import Darwin
import Foundation

/// Owner-only bearer key store for the user-facing local inference API
/// (`--local-only` / `local_only: true`). Stored at `~/.config/macprovider/local-api.key`
/// with mode 0600 so local coding tools (Claude Code, Codex, OpenCode, Cursor)
/// can authenticate to loopback without sending custom `X-MacProvider-Origin` headers.
public enum LocalAPIKeyStore {
    public static let defaultKeyPath = "~/.config/macprovider/local-api.key"
    public static let keyPrefix = "mlbu_local_"
    public static let minimumKeyLength = 32

    public enum StoreError: Error, CustomStringConvertible, Equatable {
        case invalidPath(String)
        case unsafeFile(String)
        case unreadable(String)
        case writeFailed(String)

        public var description: String {
            switch self {
            case .invalidPath(let path):
                return "Invalid local API key path: \(path)"
            case .unsafeFile(let reason):
                return "Refusing unsafe local API key file: \(reason)"
            case .unreadable(let reason):
                return "Unable to read local API key file: \(reason)"
            case .writeFailed(let reason):
                return "Unable to write local API key file: \(reason)"
            }
        }
    }

    public static func resolvedURL(path: String? = nil) -> URL {
        let raw = (path?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? defaultKeyPath
        let home = FileManager.default.homeDirectoryForCurrentUser
        if raw == "~" {
            return home.standardizedFileURL
        }
        if raw.hasPrefix("~/") {
            let suffix = String(raw.dropFirst(2))
            return home.appendingPathComponent(suffix).standardizedFileURL
        }
        return URL(fileURLWithPath: raw).standardizedFileURL
    }

    public static func generateKey() -> String {
        let key = SymmetricKey(size: .bits256)
        let hex = key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        return keyPrefix + hex
    }

    /// Loads an existing valid 0600 key or creates a new one atomically.
    public static func loadOrCreate(path: String? = nil) throws -> String {
        let url = resolvedURL(path: path)
        if let existing = try loadIfPresent(at: url) {
            return existing
        }
        let fresh = generateKey()
        try writeKey(fresh, to: url)
        return fresh
    }

    /// Loads an existing key if the file exists, validating regular-file ownership
    /// and strict permissions (no group/other access, no symlinks).
    public static func loadIfPresent(at url: URL) throws -> String? {
        let fd = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        if fd < 0 {
            if errno == ENOENT {
                return nil
            }
            if errno == ELOOP {
                throw StoreError.unsafeFile("symlink at \(url.path)")
            }
            throw StoreError.unreadable("\(url.path) (errno \(errno))")
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            throw StoreError.unreadable("fstat failed for \(url.path)")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError.unsafeFile("not a regular file at \(url.path)")
        }
        guard info.st_uid == getuid() else {
            throw StoreError.unsafeFile("wrong owner for \(url.path)")
        }
        guard (info.st_mode & (S_IRWXG | S_IRWXO)) == 0 else {
            throw StoreError.unsafeFile("permissions too broad on \(url.path); expected 0600")
        }
        guard info.st_nlink == 1 else {
            throw StoreError.unsafeFile("unexpected hardlink count on \(url.path)")
        }
        errno = 0
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw StoreError.unsafeFile("unexpected extended ACL on \(url.path)")
        } else if errno != 0 && errno != ENOENT {
            throw StoreError.unsafeFile("failed ACL check on \(url.path)")
        }
        guard info.st_size > 0, info.st_size <= 4096 else {
            throw StoreError.unreadable("unexpected size \(info.st_size) at \(url.path)")
        }

        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        let bytesRead = buffer.withUnsafeMutableBytes { storage in
            Darwin.read(fd, storage.baseAddress, storage.count)
        }
        guard bytesRead == Int(info.st_size),
              let raw = String(bytes: buffer, encoding: .utf8) else {
            throw StoreError.unreadable("failed to decode UTF-8 from \(url.path)")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidKey(trimmed) else {
            throw StoreError.unreadable("malformed local API key at \(url.path)")
        }
        return trimmed
    }

    public static func writeKey(_ key: String, to url: URL) throws {
        guard isValidKey(key) else {
            throw StoreError.writeFailed("key does not meet minimum format requirements")
        }
        let directory = url.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            do {
                try fm.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw StoreError.writeFailed("failed to create directory \(directory.path): \(error.localizedDescription)")
            }
        }
        var dirInfo = stat()
        guard Darwin.lstat(directory.path, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              dirInfo.st_uid == getuid() else {
            throw StoreError.unsafeFile("key directory \(directory.path) is not an owner-owned directory")
        }
        if (dirInfo.st_mode & (S_IRWXG | S_IRWXO)) != 0 {
            guard Darwin.chmod(directory.path, 0o700) == 0,
                  Darwin.lstat(directory.path, &dirInfo) == 0,
                  (dirInfo.st_mode & (S_IRWXG | S_IRWXO)) == 0 else {
                throw StoreError.unsafeFile("key directory \(directory.path) permissions must be 0700")
            }
        }

        let tempURL = directory.appendingPathComponent(".local-api.key.tmp.\(UUID().uuidString)")
        let payload = Data((key + "\n").utf8)
        let fd = tempURL.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw StoreError.writeFailed("failed to create temp key file (errno \(errno))")
        }
        var wroteAll = false
        defer {
            _ = Darwin.close(fd)
            if !wroteAll {
                try? fm.removeItem(at: tempURL)
            }
        }
        let written = payload.withUnsafeBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return -1 }
            return Darwin.write(fd, base, bytes.count)
        }
        guard written == payload.count, Darwin.fchmod(fd, 0o600) == 0 else {
            throw StoreError.writeFailed("failed to write key bytes (errno \(errno))")
        }
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            throw StoreError.writeFailed("failed to rename temp key file (errno \(errno))")
        }
        wroteAll = true
    }

    public static func isValidKey(_ key: String) -> Bool {
        guard key.utf8.count >= minimumKeyLength, key.utf8.count <= 256 else {
            return false
        }
        return key.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "_" || scalar == "-"
        }
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
