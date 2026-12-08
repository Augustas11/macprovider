import CryptoKit
import Foundation
import Security

/// Downloads, cryptographically verifies, and atomically installs the signed
/// `macprovider-cli` + `malibu-engine` release payload into `~/macprovider`
/// when thin `Malibu.app` builds run on a Mac without the CLI installed yet.
enum SignedCLIBootstrapper {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case offline
        case discoveryFailed(String)
        case versionBelowFloor(found: String, floor: String)
        case downloadFailed(String)
        case signatureVerificationFailed(String)
        case checksumMismatch(expected: String, actual: String)
        case archiveUnsafe(String)
        case codesignVerificationFailed(String)
        case installFailed(String)

        var errorDescription: String? {
            switch self {
            case .offline:
                return "Connect to the internet once to download and verify Malibu's local inference runtime."
            case let .discoveryFailed(detail):
                return "Could not discover the latest signed Malibu CLI release: \(detail)"
            case let .versionBelowFloor(found, floor):
                return "Refusing to install Malibu CLI \(found) because it is older than minimum supported version \(floor)."
            case let .downloadFailed(detail):
                return "Could not download signed Malibu CLI release assets: \(detail)"
            case let .signatureVerificationFailed(detail):
                return "Signed Malibu CLI release signature verification failed: \(detail)"
            case let .checksumMismatch(expected, actual):
                return "Malibu CLI archive SHA-256 mismatch (expected \(expected), got \(actual))."
            case let .archiveUnsafe(detail):
                return "Malibu CLI archive failed safety validation: \(detail)"
            case let .codesignVerificationFailed(detail):
                return "Malibu CLI binary code signature check failed: \(detail)"
            case let .installFailed(detail):
                return "Could not install Malibu CLI payload: \(detail)"
            }
        }
    }

    struct HTTPResponse: Sendable {
        let statusCode: Int
        let data: Data
    }

    typealias HTTPFetcher = @Sendable (URL) async throws -> HTTPResponse
    typealias BinaryCodesignValidator = @Sendable (URL, String) -> Bool

    /// Minimum release version thin `Malibu.app` will ever bootstrap (anti-downgrade floor).
    static let minimumSupportedVersion = "1.8.328"

    /// Canonical P-256 release signing public key (`security/release-signing-public.pem`).
    static let defaultReleasePublicKeyPEM = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwwd0Vzj35OP8DlZU+0lUa8vI9gHK
    09J48LDizWScsH6rutnZLkKnGQ4X5Q8lT9L5mglF8Ba0DDoUXKrFfSAX4Q==
    -----END PUBLIC KEY-----
    """

    static let expectedTeamIdentifier = "YF7XNRJUG4"
    static let cliSigningIdentifier = "live.malibu.provider.cli"
    static let engineSigningIdentifier = "live.malibu.provider.engine"

    private static let coordinatorHealthzURL = URL(string: "https://coordinator.malibu.tech/healthz")!
    private static let githubLatestReleaseURL = URL(string: "https://api.github.com/repos/MalibuAI/malibu-apple/releases/latest")!
    private static let githubDownloadBase = "https://github.com/MalibuAI/malibu-apple/releases/download"
    private static let mirrorDownloadBase = "https://download.malibu.tech/releases"

    private static let managedRootFiles = [
        "macprovider-cli",
        "malibu-engine",
        "mlx.metallib",
        "compatibility-set.json",
        "THIRD-PARTY-NOTICES.txt",
    ]

    private static let managedDirectories = [
        "catalog-release",
        "compatibility-set-local",
        "mlx-swift_Cmlx.bundle",
        "swift-nio_NIOPosix.bundle",
    ]

    /// Ensures `~/macprovider/macprovider-cli` is installed and verified, downloading the
    /// latest signed `MalibuAI/malibu-apple` release if absent.
    @discardableResult
    static func ensureInstalled(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        publicKeyPEM: String = defaultReleasePublicKeyPEM,
        minimumVersion: String = minimumSupportedVersion,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher,
        codesignValidator: @escaping BinaryCodesignValidator = defaultCodesignValidator,
        onLogLine: @escaping @Sendable @MainActor (String) -> Void
    ) async throws -> URL {
        if let existing = LocalOnlySetupRunner.resolveCLIBinary(homeDirectory: homeDirectory) {
            return existing
        }

        await onLogLine("[malibu-bootstrap] Discovering latest signed Malibu CLI release...")
        let version = try await discoverLatestVersion(
            minimumVersion: minimumVersion,
            fetcher: fetcher
        )
        let tag = "v\(version)"
        let tarballName = "macprovider-cli-\(tag)-darwin-arm64.tar.gz"
        await onLogLine("[malibu-bootstrap] Downloading signed release \(tag)...")

        let checksumsData = try await downloadAsset(
            tag: tag,
            filename: "checksums.txt",
            fetcher: fetcher
        )
        let signatureData = try await downloadAsset(
            tag: tag,
            filename: "checksums.txt.sig",
            fetcher: fetcher
        )
        try verifyChecksumsSignature(
            checksumsData: checksumsData,
            signatureData: signatureData,
            publicKeyPEM: publicKeyPEM
        )

        let expectedSHA256 = try expectedDigest(for: tarballName, in: checksumsData)
        let tarballData = try await downloadAsset(
            tag: tag,
            filename: tarballName,
            fetcher: fetcher
        )
        let actualSHA256 = sha256Hex(of: tarballData)
        guard actualSHA256 == expectedSHA256 else {
            throw Error.checksumMismatch(expected: expectedSHA256, actual: actualSHA256)
        }

        await onLogLine("[malibu-bootstrap] Signature and SHA-256 verified. Extracting runtime...")
        let installedCLI = try extractAndInstall(
            tarballData: tarballData,
            homeDirectory: homeDirectory,
            codesignValidator: codesignValidator
        )
        await onLogLine("[malibu-bootstrap] Installed signed Malibu runtime \(tag) at \(installedCLI.path).")
        return installedCLI
    }

    static func discoverLatestVersion(
        minimumVersion: String = minimumSupportedVersion,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> String {
        var sawOffline = false
        var lastDetail = "no release sources responded"

        // 1. Coordinator /healthz recommended_binary_version
        do {
            let response = try await fetcher(coordinatorHealthzURL)
            if (200...299).contains(response.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
               let raw = obj["recommended_binary_version"] as? String,
               let normalized = ProviderCLIVersion.strictNormalize(raw) {
                try enforceMinimumFloor(version: normalized, floor: minimumVersion)
                return normalized
            }
            lastDetail = "coordinator /healthz HTTP \(response.statusCode)"
        } catch let err as Error {
            throw err
        } catch {
            if isOfflineNetworkError(error) { sawOffline = true }
            lastDetail = error.localizedDescription
        }

        // 2. GitHub Releases API latest
        do {
            let response = try await fetcher(githubLatestReleaseURL)
            if (200...299).contains(response.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
               let raw = obj["tag_name"] as? String,
               let normalized = ProviderCLIVersion.strictNormalize(raw) {
                try enforceMinimumFloor(version: normalized, floor: minimumVersion)
                return normalized
            }
            lastDetail = "GitHub releases API HTTP \(response.statusCode)"
        } catch let err as Error {
            throw err
        } catch {
            if isOfflineNetworkError(error) { sawOffline = true }
            lastDetail = error.localizedDescription
        }

        if sawOffline {
            throw Error.offline
        }
        throw Error.discoveryFailed(lastDetail)
    }

    static func enforceMinimumFloor(version: String, floor: String) throws {
        if ProviderCLIVersion.compare(version, floor) == .ascending {
            throw Error.versionBelowFloor(found: version, floor: floor)
        }
    }

    static func downloadAsset(
        tag: String,
        filename: String,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> Data {
        let candidates = [
            URL(string: "\(githubDownloadBase)/\(tag)/\(filename)")!,
            URL(string: "\(mirrorDownloadBase)/\(tag)/\(filename)")!,
        ]
        var sawOffline = false
        var lastError = "all download sources failed"
        for url in candidates {
            do {
                let response = try await fetcher(url)
                if (200...299).contains(response.statusCode), !response.data.isEmpty {
                    return response.data
                }
                lastError = "\(url.host ?? "source") HTTP \(response.statusCode)"
            } catch {
                if isOfflineNetworkError(error) { sawOffline = true }
                lastError = error.localizedDescription
            }
        }
        if sawOffline {
            throw Error.offline
        }
        throw Error.downloadFailed("\(filename): \(lastError)")
    }

    static func verifyChecksumsSignature(
        checksumsData: Data,
        signatureData: Data,
        publicKeyPEM: String = defaultReleasePublicKeyPEM
    ) throws {
        guard !checksumsData.isEmpty, !signatureData.isEmpty else {
            throw Error.signatureVerificationFailed("empty checksums or signature")
        }
        let publicKey: P256.Signing.PublicKey
        do {
            publicKey = try P256.Signing.PublicKey(pemRepresentation: publicKeyPEM)
        } catch {
            throw Error.signatureVerificationFailed("invalid release public key")
        }

        let derSignature: Data
        if let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) {
            if publicKey.isValidSignature(parsed, for: checksumsData) {
                return
            }
            throw Error.signatureVerificationFailed("ECDSA P-256 signature rejected")
        } else if let text = String(data: signatureData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let decoded = Data(base64Encoded: text) {
            derSignature = decoded
        } else {
            throw Error.signatureVerificationFailed("malformed ECDSA signature encoding")
        }

        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: derSignature),
              publicKey.isValidSignature(signature, for: checksumsData) else {
            throw Error.signatureVerificationFailed("ECDSA P-256 signature rejected")
        }
    }

    static func expectedDigest(for filename: String, in checksumsData: Data) throws -> String {
        guard let text = String(data: checksumsData, encoding: .utf8) else {
            throw Error.signatureVerificationFailed("checksums.txt is not valid UTF-8")
        }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            let digest = String(parts[0]).lowercased()
            let candidateName = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            let baseName = (candidateName as NSString).lastPathComponent
            if candidateName == filename || baseName == filename {
                guard digest.count == 64,
                      digest.unicodeScalars.allSatisfy({
                          ("0"..."9").contains($0) || ("a"..."f").contains($0)
                      }) else {
                    throw Error.signatureVerificationFailed("malformed SHA-256 entry for \(filename)")
                }
                return digest
            }
        }
        throw Error.signatureVerificationFailed("checksums.txt does not list \(filename)")
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func extractAndInstall(
        tarballData: Data,
        homeDirectory: URL,
        codesignValidator: @escaping BinaryCodesignValidator = defaultCodesignValidator
    ) throws -> URL {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("malibu-bootstrap-\(UUID().uuidString)", isDirectory: true)
        let payloadDir = stagingRoot.appendingPathComponent("payload", isDirectory: true)
        let tarballURL = stagingRoot.appendingPathComponent("release.tar.gz")
        try fm.createDirectory(
            at: payloadDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stagingRoot) }

        try tarballData.write(to: tarballURL, options: .atomic)

        let tar = Process()
        let errPipe = Pipe()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", tarballURL.path, "-C", payloadDir.path]
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = errPipe
        do {
            try tar.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            tar.waitUntilExit()
            guard tar.terminationStatus == 0 else {
                let msg = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "tar exit \(tar.terminationStatus)"
                throw Error.archiveUnsafe(msg)
            }
        } catch let err as Error {
            throw err
        } catch {
            throw Error.archiveUnsafe(error.localizedDescription)
        }

        // Reject any symbolic links or non-regular/non-directory entries in extracted tree.
        try verifyNoSymlinks(under: payloadDir)

        let stagedCLI = payloadDir.appendingPathComponent("macprovider-cli")
        guard fm.fileExists(atPath: stagedCLI.path) else {
            throw Error.archiveUnsafe("archive missing macprovider-cli")
        }
        _ = Darwin.chmod(stagedCLI.path, 0o755)
        guard codesignValidator(stagedCLI, cliSigningIdentifier) else {
            throw Error.codesignVerificationFailed("macprovider-cli failed Developer ID verification")
        }

        let stagedEngine = payloadDir.appendingPathComponent("malibu-engine")
        if fm.fileExists(atPath: stagedEngine.path) {
            _ = Darwin.chmod(stagedEngine.path, 0o755)
            guard codesignValidator(stagedEngine, engineSigningIdentifier) else {
                throw Error.codesignVerificationFailed("malibu-engine failed Developer ID verification")
            }
        }

        let targetDir = homeDirectory.appendingPathComponent("macprovider", isDirectory: true)
        try fm.createDirectory(
            at: targetDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(targetDir.path, 0o700)

        for file in managedRootFiles {
            let src = payloadDir.appendingPathComponent(file)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = targetDir.appendingPathComponent(file)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
            if file == "macprovider-cli" || file == "malibu-engine" {
                _ = Darwin.chmod(dst.path, 0o755)
            }
        }
        for dir in managedDirectories {
            let src = payloadDir.appendingPathComponent(dir, isDirectory: true)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = targetDir.appendingPathComponent(dir, isDirectory: true)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
        }

        let installedCLI = targetDir.appendingPathComponent("macprovider-cli")
        guard fm.isExecutableFile(atPath: installedCLI.path) else {
            throw Error.installFailed("macprovider-cli not executable after install")
        }
        return installedCLI
    }

    static func verifyNoSymlinks(under root: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            throw Error.archiveUnsafe("could not enumerate extracted archive")
        }
        for case let item as URL in enumerator {
            var info = stat()
            guard Darwin.lstat(item.path, &info) == 0 else {
                throw Error.archiveUnsafe("could not stat \(item.lastPathComponent)")
            }
            let fileType = info.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw Error.archiveUnsafe("symlink not permitted in release archive: \(item.lastPathComponent)")
            }
            if fileType != S_IFREG && fileType != S_IFDIR {
                throw Error.archiveUnsafe("unsupported entry type in release archive: \(item.lastPathComponent)")
            }
        }
    }

    static func defaultHTTPFetcher(_ url: URL) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Malibu-App-Bootstrapper/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return HTTPResponse(statusCode: status, data: data)
    }

    static func defaultCodesignValidator(_ url: URL, expectedIdentifier: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        let requirementString =
            "anchor apple generic and identifier \"\(expectedIdentifier)\" " +
            "and certificate leaf[subject.OU] = \"\(expectedTeamIdentifier)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        return SecStaticCodeCheckValidity(
            code,
            SecCSFlags(rawValue: kSecCSStrictValidate),
            req
        ) == errSecSuccess
    }

    private static func isOfflineNetworkError(_ error: Swift.Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        let offlineCodes: Set<Int> = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorDataNotAllowed,
        ]
        return offlineCodes.contains(nsError.code)
    }
}
