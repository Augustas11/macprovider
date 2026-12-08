import Darwin
import Foundation

/// Single canonical resolver for `macprovider-cli` across `Malibu.app`.
/// Enforces owner-private directory chains, regular non-symlink/non-hardlink
/// file checks, absence of extended ACLs, and strict Developer ID codesigning.
enum ProviderCLIResolver {
    typealias CodesignValidator = @Sendable (URL) -> Bool

    static func defaultCodesignValidator(_ url: URL) -> Bool {
        ReleaseSigningTrust.validateBinary(
            at: url,
            expectedIdentifier: ReleaseSigningTrust.cliSigningIdentifier
        )
    }

    /// Resolves a verified `macprovider-cli` executable using canonical precedence:
    /// 1. `#if DEBUG` `MALIBU_CLI_PATH`
    /// 2. `~/macprovider/macprovider-cli` (installed runtime)
    /// 3. `~/.local/bin/macprovider-cli` (optional, when `includeUserLocal == true`)
    /// 4. `<bundleURL>/Contents/MacOS/macprovider-cli` (legacy bundled fallback)
    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        includeUserLocal: Bool = true,
        codesignValidator: CodesignValidator = defaultCodesignValidator
    ) -> URL? {
        if let override = environment["MALIBU_CLI_PATH"], !override.isEmpty {
            #if DEBUG
            let url = URL(fileURLWithPath: override)
            if fileManager.isExecutableFile(atPath: url.path) {
                return url
            }
            #endif
        }

        let providerHome = homeDirectory.appendingPathComponent("macprovider/macprovider-cli")
        if isVerifiedExecutable(
            at: providerHome,
            fileManager: fileManager,
            requireOwnerPrivateChainUnder: homeDirectory,
            codesignValidator: codesignValidator
        ) {
            return providerHome
        }

        if includeUserLocal {
            let userLocal = homeDirectory.appendingPathComponent(".local/bin/macprovider-cli")
            if isVerifiedExecutable(
                at: userLocal,
                fileManager: fileManager,
                requireOwnerPrivateChainUnder: homeDirectory,
                codesignValidator: codesignValidator
            ) {
                return userLocal
            }
        }

        let bundled = bundleURL.appendingPathComponent("Contents/MacOS/macprovider-cli")
        if isVerifiedExecutable(
            at: bundled,
            fileManager: fileManager,
            requireOwnerPrivateChainUnder: nil,
            codesignValidator: codesignValidator
        ) {
            return bundled
        }

        return nil
    }

    static func isVerifiedExecutable(
        at url: URL,
        fileManager: FileManager = .default,
        requireOwnerPrivateChainUnder homeDirectory: URL?,
        codesignValidator: CodesignValidator = defaultCodesignValidator
    ) -> Bool {
        guard fileManager.isExecutableFile(atPath: url.path) else { return false }
        if let homeDirectory,
           !InstalledProviderMonitor.isSafePrivateDirectoryChain(
               url.deletingLastPathComponent(),
               under: homeDirectory
           ) {
            return false
        }
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              (info.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID)) == 0 else {
            return false
        }
        if homeDirectory != nil, info.st_uid != getuid() {
            return false
        }
        guard hasNoExtendedACL(atPath: url.path) else {
            return false
        }
        return codesignValidator(url)
    }

    static func hasNoExtendedACL(atPath path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT || errno == ENOTSUP
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) != 0
    }
}
