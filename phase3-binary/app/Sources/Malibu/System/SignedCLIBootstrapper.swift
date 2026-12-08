import CryptoKit
import Darwin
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
        case invalidFloor(String)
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
            case let .invalidFloor(floor):
                return "Invalid minimum supported Malibu CLI version floor: \(floor)"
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

    /// Canonical P-256 release signing public key (delegates to `ReleaseSigningTrust`).
    static var defaultReleasePublicKeyPEM: String { ReleaseSigningTrust.releasePublicKeyPEM }
    static var expectedTeamIdentifier: String { ReleaseSigningTrust.teamIdentifier }
    static var cliSigningIdentifier: String { ReleaseSigningTrust.cliSigningIdentifier }
    static var engineSigningIdentifier: String { ReleaseSigningTrust.engineSigningIdentifier }

    private static let githubDownloadBase = "https://github.com/MalibuAI/malibu-apple/releases/download"
    private static let mirrorDownloadBase = "https://download.malibu.tech/releases"

    private static let maxMetadataBytes = 256 * 1024
    private static let maxTarballBytes = 256 * 1024 * 1024

    private static let managedRootFiles = [
        "malibu-engine",
        "mlx.metallib",
        "compatibility-set.json",
        "THIRD-PARTY-NOTICES.txt",
    ]

    private static let managedFixedDirectories = [
        "catalog-release",
        "compatibility-set-local",
    ]

    private actor InstallSerializer {
        private var inFlight: Bool = false

        func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
            while inFlight {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(100))
            }
            inFlight = true
            defer { inFlight = false }
            return try await operation()
        }
    }

    private static let serializer = InstallSerializer()

    /// Ensures `~/macprovider/macprovider-cli` is installed, complete, and verified,
    /// downloading the latest signed `MalibuAI/malibu-apple` release if absent or incomplete.
    @discardableResult
    static func ensureInstalled(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleURL: URL = Bundle.main.bundleURL,
        publicKeyPEM: String = defaultReleasePublicKeyPEM,
        minimumVersion: String = minimumSupportedVersion,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher,
        codesignValidator: @escaping BinaryCodesignValidator = defaultCodesignValidator,
        onLogLine: @escaping @Sendable @MainActor (String) -> Void
    ) async throws -> URL {
        try await serializer.run {
            try Task.checkCancellation()
            let cliValidator: ProviderCLIResolver.CodesignValidator = { url in
                codesignValidator(url, cliSigningIdentifier)
            }
            if let existing = resolveCompleteInstalledCLI(
                homeDirectory: homeDirectory,
                bundleURL: bundleURL,
                codesignValidator: cliValidator
            ) {
                return existing
            }

            await onLogLine("[malibu-bootstrap] Discovering latest signed Malibu CLI release...")
            let candidateVersions = try await discoverCandidateVersions(
                minimumVersion: minimumVersion,
                fetcher: fetcher
            )

            var lastError: Swift.Error = Error.discoveryFailed("no downloadable release found")
            for (index, version) in candidateVersions.enumerated() {
                try Task.checkCancellation()
                let tag = "v\(version)"
                let tarballName = "macprovider-cli-\(tag)-darwin-arm64.tar.gz"
                await onLogLine("[malibu-bootstrap] Downloading signed release \(tag)...")
                do {
                    let checksumsData = try await downloadVerifiedChecksums(
                        tag: tag,
                        publicKeyPEM: publicKeyPEM,
                        fetcher: fetcher
                    )
                    let expectedSHA256 = try expectedDigest(for: tarballName, in: checksumsData)
                    let tarballData = try await downloadVerifiedTarball(
                        tag: tag,
                        filename: tarballName,
                        expectedSHA256: expectedSHA256,
                        fetcher: fetcher
                    )
                    await onLogLine("[malibu-bootstrap] Signature and SHA-256 verified. Extracting runtime...")
                    let installedCLI = try await extractAndInstallOffMain(
                        tarballData: tarballData,
                        homeDirectory: homeDirectory,
                        codesignValidator: codesignValidator
                    )
                    await onLogLine("[malibu-bootstrap] Installed signed Malibu runtime \(tag) at \(installedCLI.path).")
                    return installedCLI
                } catch let err as Error {
                    lastError = err
                    // If coordinator-recommended tag is 404 (not yet published to GitHub/mirror),
                    // try the next discovered candidate (e.g. GitHub releases/latest).
                    if case .downloadFailed = err, index + 1 < candidateVersions.count {
                        await onLogLine("[malibu-bootstrap] Assets for \(tag) unavailable; trying fallback release...")
                        continue
                    }
                    throw err
                }
            }
            throw lastError
        }
    }

    private static func resolveCompleteInstalledCLI(
        homeDirectory: URL,
        bundleURL: URL,
        codesignValidator: ProviderCLIResolver.CodesignValidator
    ) -> URL? {
        let installDir = homeDirectory.appendingPathComponent("macprovider", isDirectory: true)
        let installedCLI = installDir.appendingPathComponent("macprovider-cli")
        let metallib = installDir.appendingPathComponent("mlx.metallib")
        if ProviderCLIResolver.isVerifiedExecutable(
            at: installedCLI,
            requireOwnerPrivateChainUnder: homeDirectory,
            codesignValidator: codesignValidator
        ), FileManager.default.fileExists(atPath: metallib.path) {
            return installedCLI
        }
        let bundledCLI = bundleURL.appendingPathComponent("Contents/MacOS/macprovider-cli")
        let bundledMetallib = bundleURL.appendingPathComponent("Contents/MacOS/mlx.metallib")
        if ProviderCLIResolver.isVerifiedExecutable(
            at: bundledCLI,
            requireOwnerPrivateChainUnder: nil,
            codesignValidator: codesignValidator
        ), FileManager.default.fileExists(atPath: bundledMetallib.path) {
            return bundledCLI
        }
        return nil
    }

    static func discoverLatestVersion(
        minimumVersion: String = minimumSupportedVersion,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> String {
        let versions = try await discoverCandidateVersions(
            minimumVersion: minimumVersion,
            fetcher: fetcher
        )
        guard let first = versions.first else {
            throw Error.discoveryFailed("no release version discovered")
        }
        return first
    }

    static func discoverCandidateVersions(
        minimumVersion: String = minimumSupportedVersion,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> [String] {
        guard let normalizedFloor = ProviderCLIVersion.strictNormalize(minimumVersion) else {
            throw Error.invalidFloor(minimumVersion)
        }
        var results: [String] = []
        var floorError: Error?
        var anyHTTPResponse = false
        var allOffline = true
        var lastDetail = "no release sources responded"

        // 1. Coordinator /healthz recommended_binary_version
        do {
            let response = try await fetcher(LatestReleaseClient.coordinatorHealthzURL)
            anyHTTPResponse = true
            allOffline = false
            if (200...299).contains(response.statusCode) {
                if let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                   let raw = obj["recommended_binary_version"] as? String,
                   let normalized = ProviderCLIVersion.strictNormalize(raw) {
                    do {
                        try enforceMinimumFloor(version: normalized, floor: normalizedFloor)
                        results.append(normalized)
                    } catch let err as Error {
                        floorError = err
                    }
                } else {
                    lastDetail = "coordinator /healthz returned non-JSON or missing recommended_binary_version"
                }
            } else {
                lastDetail = "coordinator /healthz HTTP \(response.statusCode)"
            }
        } catch {
            if !isOfflineNetworkError(error) { allOffline = false }
            lastDetail = error.localizedDescription
        }

        // 2. GitHub Releases API latest (always queried if coordinator failed, was below floor, or as fallback)
        if results.isEmpty {
            do {
                let response = try await fetcher(LatestReleaseClient.gitHubLatestURL)
                anyHTTPResponse = true
                allOffline = false
                if (200...299).contains(response.statusCode) {
                    if let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                       let raw = obj["tag_name"] as? String,
                       let normalized = ProviderCLIVersion.strictNormalize(raw) {
                        try enforceMinimumFloor(version: normalized, floor: normalizedFloor)
                        if !results.contains(normalized) {
                            results.append(normalized)
                        }
                    } else {
                        lastDetail = "GitHub releases API returned non-JSON or missing tag_name"
                    }
                } else {
                    lastDetail = "GitHub releases API HTTP \(response.statusCode)"
                }
            } catch let err as Error {
                if floorError == nil { floorError = err }
            } catch {
                if !isOfflineNetworkError(error) { allOffline = false }
                lastDetail = error.localizedDescription
            }
        } else {
            // Best-effort secondary fallback in case coordinator is ahead of GitHub upload.
            if let response = try? await fetcher(LatestReleaseClient.gitHubLatestURL),
               (200...299).contains(response.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
               let raw = obj["tag_name"] as? String,
               let normalized = ProviderCLIVersion.strictNormalize(raw),
               ProviderCLIVersion.compare(normalized, normalizedFloor) != .ascending,
               !results.contains(normalized) {
                results.append(normalized)
            }
        }

        if !results.isEmpty {
            return results
        }
        if let floorError {
            throw floorError
        }
        if allOffline && !anyHTTPResponse {
            throw Error.offline
        }
        throw Error.discoveryFailed(lastDetail)
    }

    static func enforceMinimumFloor(version: String, floor: String) throws {
        guard let normalizedVersion = ProviderCLIVersion.strictNormalize(version) else {
            throw Error.discoveryFailed("invalid version \(version)")
        }
        guard let normalizedFloor = ProviderCLIVersion.strictNormalize(floor) else {
            throw Error.invalidFloor(floor)
        }
        if ProviderCLIVersion.compare(normalizedVersion, normalizedFloor) == .ascending {
            throw Error.versionBelowFloor(found: normalizedVersion, floor: normalizedFloor)
        }
    }

    static func validatedAssetURL(base: String, tag: String, filename: String) throws -> URL {
        guard tag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              filename.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil,
              !filename.contains(".."),
              let url = URL(string: "\(base)/\(tag)/\(filename)") else {
            throw Error.downloadFailed("invalid release asset path: \(tag)/\(filename)")
        }
        return url
    }

    static func downloadAsset(
        tag: String,
        filename: String,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> Data {
        let bases = [githubDownloadBase, mirrorDownloadBase]
        var anyHTTPResponse = false
        var allOffline = true
        var lastError = "all download sources failed"

        for base in bases {
            let url = try validatedAssetURL(base: base, tag: tag, filename: filename)
            do {
                let response = try await fetcher(url)
                anyHTTPResponse = true
                allOffline = false
                if (200...299).contains(response.statusCode) {
                    if response.data.isEmpty {
                        lastError = "\(url.host ?? "source") returned empty body"
                        continue
                    }
                    if looksLikeHTML(response.data) {
                        lastError = "\(url.host ?? "source") returned HTML error page"
                        continue
                    }
                    return response.data
                }
                lastError = "\(url.host ?? "source") HTTP \(response.statusCode)"
            } catch {
                if !isOfflineNetworkError(error) { allOffline = false }
                lastError = error.localizedDescription
            }
        }
        if allOffline && !anyHTTPResponse {
            throw Error.offline
        }
        throw Error.downloadFailed("\(filename): \(lastError)")
    }

    /// Downloads `(checksums.txt, checksums.txt.sig)` as a matched pair from the same source,
    /// falling back from GitHub to `download.malibu.tech` on HTTP, HTML, or transport failure.
    static func downloadVerifiedChecksums(
        tag: String,
        publicKeyPEM: String = defaultReleasePublicKeyPEM,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> Data {
        let bases = [githubDownloadBase, mirrorDownloadBase]
        var anyHTTPResponse = false
        var allOffline = true
        var lastSigError: Error?
        var lastDownloadError = "all download sources failed"

        for base in bases {
            let checksumsURL = try validatedAssetURL(base: base, tag: tag, filename: "checksums.txt")
            let sigURL = try validatedAssetURL(base: base, tag: tag, filename: "checksums.txt.sig")
            do {
                let csResp = try await fetcher(checksumsURL)
                let sigResp = try await fetcher(sigURL)
                anyHTTPResponse = true
                allOffline = false
                guard (200...299).contains(csResp.statusCode), !csResp.data.isEmpty, !looksLikeHTML(csResp.data) else {
                    lastDownloadError = "\(checksumsURL.host ?? "source") checksums HTTP \(csResp.statusCode)"
                    continue
                }
                guard (200...299).contains(sigResp.statusCode), !sigResp.data.isEmpty, !looksLikeHTML(sigResp.data) else {
                    lastDownloadError = "\(sigURL.host ?? "source") signature HTTP \(sigResp.statusCode)"
                    continue
                }
                do {
                    try verifyChecksumsSignature(
                        checksumsData: csResp.data,
                        signatureData: sigResp.data,
                        publicKeyPEM: publicKeyPEM
                    )
                    return csResp.data
                } catch let err as Error {
                    lastSigError = err
                    continue
                }
            } catch {
                if !isOfflineNetworkError(error) { allOffline = false }
                lastDownloadError = error.localizedDescription
            }
        }
        if let lastSigError {
            throw lastSigError
        }
        if allOffline && !anyHTTPResponse {
            throw Error.offline
        }
        throw Error.downloadFailed("checksums.txt: \(lastDownloadError)")
    }

    /// Downloads tarball from GitHub (or mirror fallback) and verifies SHA-256 against `expectedSHA256`.
    static func downloadVerifiedTarball(
        tag: String,
        filename: String,
        expectedSHA256: String,
        fetcher: @escaping HTTPFetcher = defaultHTTPFetcher
    ) async throws -> Data {
        let bases = [githubDownloadBase, mirrorDownloadBase]
        var anyHTTPResponse = false
        var allOffline = true
        var lastChecksumError: Error?
        var lastDownloadError = "all download sources failed"

        for base in bases {
            let url = try validatedAssetURL(base: base, tag: tag, filename: filename)
            do {
                let resp = try await fetcher(url)
                anyHTTPResponse = true
                allOffline = false
                guard (200...299).contains(resp.statusCode), !resp.data.isEmpty, !looksLikeHTML(resp.data) else {
                    lastDownloadError = "\(url.host ?? "source") HTTP \(resp.statusCode)"
                    continue
                }
                let actual = sha256Hex(of: resp.data)
                if actual == expectedSHA256 {
                    return resp.data
                }
                lastChecksumError = Error.checksumMismatch(expected: expectedSHA256, actual: actual)
            } catch {
                if !isOfflineNetworkError(error) { allOffline = false }
                lastDownloadError = error.localizedDescription
            }
        }
        if let lastChecksumError {
            throw lastChecksumError
        }
        if allOffline && !anyHTTPResponse {
            throw Error.offline
        }
        throw Error.downloadFailed("\(filename): \(lastDownloadError)")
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

        if (64...80).contains(signatureData.count),
           let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) {
            if publicKey.isValidSignature(parsed, for: checksumsData) {
                return
            }
            throw Error.signatureVerificationFailed("ECDSA P-256 signature rejected")
        }

        if let text = String(data: signatureData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let decoded = Data(base64Encoded: text),
            decoded.base64EncodedString() == text,
            (64...80).contains(decoded.count),
            let parsed = try? P256.Signing.ECDSASignature(derRepresentation: decoded) {
            if publicKey.isValidSignature(parsed, for: checksumsData) {
                return
            }
            throw Error.signatureVerificationFailed("ECDSA P-256 signature rejected")
        }

        throw Error.signatureVerificationFailed("malformed ECDSA signature encoding")
    }

    static func expectedDigest(for filename: String, in checksumsData: Data) throws -> String {
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("..") else {
            throw Error.signatureVerificationFailed("invalid asset filename")
        }
        guard let text = String(data: checksumsData, encoding: .utf8) else {
            throw Error.signatureVerificationFailed("checksums.txt is not valid UTF-8")
        }
        var matchedDigest: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let digest = String(parts[0]).lowercased()
            var candidateName = String(parts[1])
            if candidateName.hasPrefix("*") {
                candidateName.removeFirst()
            }
            if candidateName == filename || candidateName == "./\(filename)" {
                guard digest.count == 64,
                      digest.unicodeScalars.allSatisfy({
                          ("0"..."9").contains($0) || ("a"..."f").contains($0)
                      }) else {
                    throw Error.signatureVerificationFailed("malformed SHA-256 entry for \(filename)")
                }
                if matchedDigest != nil {
                    throw Error.signatureVerificationFailed("duplicate checksums.txt entries for \(filename)")
                }
                matchedDigest = digest
            }
        }
        guard let matchedDigest else {
            throw Error.signatureVerificationFailed("checksums.txt does not list \(filename)")
        }
        return matchedDigest
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractAndInstallOffMain(
        tarballData: Data,
        homeDirectory: URL,
        codesignValidator: @escaping BinaryCodesignValidator
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let installed = try extractAndInstall(
                        tarballData: tarballData,
                        homeDirectory: homeDirectory,
                        codesignValidator: codesignValidator
                    )
                    continuation.resume(returning: installed)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func extractAndInstall(
        tarballData: Data,
        homeDirectory: URL,
        codesignValidator: @escaping BinaryCodesignValidator = defaultCodesignValidator
    ) throws -> URL {
        let fm = FileManager.default
        let targetDir = homeDirectory.appendingPathComponent("macprovider", isDirectory: true)

        // Validate targetDir is safe and not a symlink before touching it.
        try ensureSafeTargetDirectory(targetDir, under: homeDirectory, fileManager: fm)

        // Stage on the same filesystem inside targetDir so rename() is atomic.
        let stagingRoot = targetDir.appendingPathComponent(".bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingRoot) }
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(stagingRoot.path, 0o700)

        let payloadDir = stagingRoot.appendingPathComponent("payload", isDirectory: true)
        let tarballURL = stagingRoot.appendingPathComponent("release.tar.gz")
        try fm.createDirectory(at: payloadDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        try tarballData.write(to: tarballURL, options: .atomic)

        // Pre-validate archive manifest before extracting any bytes.
        try prevalidateTarball(at: tarballURL)

        // Extract safely without preserving foreign owners, permissions, macOS metadata, or xattrs.
        let (_, errOut, exitCode) = try runBoundedProcess(
            executable: "/usr/bin/tar",
            arguments: [
                "-xzf", tarballURL.path,
                "-C", payloadDir.path,
                "--no-same-owner",
                "--no-same-permissions",
                "--no-mac-metadata",
                "--no-xattrs",
            ],
            timeoutSeconds: 60
        )
        guard exitCode == 0 else {
            throw Error.archiveUnsafe(errOut.isEmpty ? "tar exit \(exitCode)" : errOut)
        }

        // Validate extracted tree: no symlinks, no hardlinks, owner-only, non-group/world-writable.
        try verifySafeExtractedTree(under: payloadDir)
        clearQuarantineRecursively(under: payloadDir)

        let stagedCLI = payloadDir.appendingPathComponent("macprovider-cli")
        guard isRegularFile(at: stagedCLI) else {
            throw Error.archiveUnsafe("archive missing regular file macprovider-cli")
        }
        _ = Darwin.chmod(stagedCLI.path, 0o755)
        guard codesignValidator(stagedCLI, cliSigningIdentifier) else {
            throw Error.codesignVerificationFailed("macprovider-cli failed Developer ID verification")
        }

        let stagedEngine = payloadDir.appendingPathComponent("malibu-engine")
        if fm.fileExists(atPath: stagedEngine.path) {
            guard isRegularFile(at: stagedEngine) else {
                throw Error.archiveUnsafe("malibu-engine is not a regular file")
            }
            _ = Darwin.chmod(stagedEngine.path, 0o755)
            guard codesignValidator(stagedEngine, engineSigningIdentifier) else {
                throw Error.codesignVerificationFailed("malibu-engine failed Developer ID verification")
            }
        }

        // Install all supporting files and directories FIRST, then atomically rename macprovider-cli LAST.
        for file in managedRootFiles {
            let src = payloadDir.appendingPathComponent(file)
            guard isRegularFile(at: src) else { continue }
            let dst = targetDir.appendingPathComponent(file)
            try atomicReplaceItem(from: src, to: dst)
            if file == "malibu-engine" {
                _ = Darwin.chmod(dst.path, 0o755)
            }
        }

        // Install fixed directories + all top-level *.bundle directories dynamically.
        let topLevelEntries = try fm.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: [.isDirectoryKey])
        let dynamicBundles = topLevelEntries
            .filter { $0.pathExtension == "bundle" }
            .map(\.lastPathComponent)
        let directoriesToInstall = Array(Set(managedFixedDirectories + dynamicBundles)).sorted()
        for dir in directoriesToInstall {
            let src = payloadDir.appendingPathComponent(dir, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let dst = targetDir.appendingPathComponent(dir, isDirectory: true)
            try atomicReplaceItem(from: src, to: dst)
        }

        // Atomically move verified macprovider-cli into place LAST so resolveCLIBinary
        // never observes a half-installed runtime.
        let installedCLI = targetDir.appendingPathComponent("macprovider-cli")
        try atomicReplaceItem(from: stagedCLI, to: installedCLI)
        _ = Darwin.chmod(installedCLI.path, 0o755)
        _ = Darwin.removexattr(installedCLI.path, "com.apple.quarantine", XATTR_NOFOLLOW)

        guard isRegularFile(at: installedCLI),
              fm.isExecutableFile(atPath: installedCLI.path),
              codesignValidator(installedCLI, cliSigningIdentifier) else {
            throw Error.installFailed("macprovider-cli failed post-install verification")
        }
        return installedCLI
    }

    private static func ensureSafeTargetDirectory(
        _ targetDir: URL,
        under homeDirectory: URL,
        fileManager: FileManager
    ) throws {
        var info = stat()
        if Darwin.lstat(targetDir.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  (info.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                  InstalledProviderMonitor.isSafePrivateDirectoryChain(targetDir, under: homeDirectory) else {
                throw Error.installFailed("existing ~/macprovider directory failed owner-private safety checks")
            }
        } else {
            guard InstalledProviderMonitor.isSafePrivateDirectoryChain(homeDirectory, under: homeDirectory) else {
                throw Error.installFailed("home directory failed owner-private safety checks")
            }
            try fileManager.createDirectory(
                at: targetDir,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(targetDir.path, 0o700)
        }
    }

    private static func atomicReplaceItem(from src: URL, to dst: URL) throws {
        var dstInfo = stat()
        if Darwin.lstat(dst.path, &dstInfo) == 0, (dstInfo.st_mode & S_IFMT) == S_IFLNK {
            throw Error.installFailed("refusing to replace symlink at \(dst.lastPathComponent)")
        }
        var srcInfo = stat()
        let srcIsRegular = Darwin.lstat(src.path, &srcInfo) == 0 && (srcInfo.st_mode & S_IFMT) == S_IFREG
        if srcIsRegular {
            // POSIX rename atomically replaces regular files without inheriting stale destination ACLs.
            guard Darwin.rename(src.path, dst.path) == 0 else {
                throw Error.installFailed("rename failed for \(dst.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            return
        }
        if FileManager.default.fileExists(atPath: dst.path) {
            _ = try FileManager.default.replaceItemAt(dst, withItemAt: src, backupItemName: nil, options: [])
        } else {
            guard Darwin.rename(src.path, dst.path) == 0 else {
                throw Error.installFailed("rename failed for \(dst.lastPathComponent): \(String(cString: strerror(errno)))")
            }
        }
    }

    static func prevalidateTarball(at tarballURL: URL) throws {
        let (listOut, listErr, listCode) = try runBoundedProcess(
            executable: "/usr/bin/tar",
            arguments: ["-tzf", tarballURL.path],
            timeoutSeconds: 30
        )
        guard listCode == 0 else {
            throw Error.archiveUnsafe(listErr.isEmpty ? "tar -tzf exit \(listCode)" : listErr)
        }
        var seen = Set<String>()
        for rawLine in listOut.split(whereSeparator: \.isNewline) {
            let entry = String(rawLine)
            if entry.hasPrefix("/") {
                throw Error.archiveUnsafe("absolute path not permitted in release archive: \(entry)")
            }
            let components = entry.split(separator: "/")
            if components.contains("..") {
                throw Error.archiveUnsafe("parent traversal not permitted in release archive: \(entry)")
            }
            let normalized = entry.hasPrefix("./") ? String(entry.dropFirst(2)) : entry
            let trimmed = normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
            if !trimmed.isEmpty, trimmed != ".", !seen.insert(trimmed).inserted {
                throw Error.archiveUnsafe("duplicate entry in release archive: \(entry)")
            }
        }

        let (verboseOut, verboseErr, verboseCode) = try runBoundedProcess(
            executable: "/usr/bin/tar",
            arguments: ["-tvzf", tarballURL.path],
            timeoutSeconds: 30
        )
        guard verboseCode == 0 else {
            throw Error.archiveUnsafe(verboseErr.isEmpty ? "tar -tvzf exit \(verboseCode)" : verboseErr)
        }
        for rawLine in verboseOut.split(whereSeparator: \.isNewline) {
            guard let first = rawLine.first else { continue }
            if first != "-" && first != "d" {
                throw Error.archiveUnsafe("unsupported tar entry type '\(first)' in release archive")
            }
        }
    }

    static func verifySafeExtractedTree(under root: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            throw Error.archiveUnsafe("could not enumerate extracted archive")
        }
        let myUID = getuid()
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
            if fileType == S_IFREG && info.st_nlink != 1 {
                throw Error.archiveUnsafe("hardlink not permitted in release archive: \(item.lastPathComponent)")
            }
            if info.st_uid != myUID {
                throw Error.archiveUnsafe("unexpected owner in release archive: \(item.lastPathComponent)")
            }
            if (info.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID)) != 0 {
                throw Error.archiveUnsafe("unsafe permissions in release archive: \(item.lastPathComponent)")
            }
            if !ProviderCLIResolver.hasNoExtendedACL(atPath: item.path) {
                throw Error.archiveUnsafe("extended ACL not permitted in release archive: \(item.lastPathComponent)")
            }
        }
    }

    private static func clearQuarantineRecursively(under root: URL) {
        _ = Darwin.removexattr(root.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let item as URL in enumerator {
                _ = Darwin.removexattr(item.path, "com.apple.quarantine", XATTR_NOFOLLOW)
            }
        }
    }

    private static func isRegularFile(at url: URL) -> Bool {
        var info = stat()
        return Darwin.lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    private final class PipeBuffer: @unchecked Sendable {
        var data = Data()
    }

    private static func runBoundedProcess(
        executable: String,
        arguments: [String],
        timeoutSeconds: Int
    ) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outBox = PipeBuffer()
        let errBox = PipeBuffer()
        let group = DispatchGroup()
        let q = DispatchQueue.global(qos: .userInitiated)

        try process.run()
        let timeoutWork = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        q.asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeoutWork)

        group.enter()
        q.async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            try? outPipe.fileHandleForReading.close()
            group.leave()
        }
        group.enter()
        q.async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            try? errPipe.fileHandleForReading.close()
            group.leave()
        }
        process.waitUntilExit()
        timeoutWork.cancel()
        group.wait()

        let outText = String(data: outBox.data, encoding: .utf8) ?? ""
        let errText = String(data: errBox.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (outText, errText, process.terminationStatus)
    }

    private final class BoundedChunkSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let allowedExactHosts: Set<String> = [
            "coordinator.malibu.tech",
            "api.github.com",
            "github.com",
            "download.malibu.tech",
        ]
        private static let allowedHostSuffixes = [
            ".github.com",
            ".githubusercontent.com",
        ]

        private let maxBytes: Int
        private let lock = NSLock()
        private var statusCode: Int = 0
        private var buffer = Data()
        private var overflowError: Swift.Error?
        private var continuation: CheckedContinuation<HTTPResponse, Swift.Error>?

        init(maxBytes: Int, continuation: CheckedContinuation<HTTPResponse, Swift.Error>) {
            self.maxBytes = maxBytes
            self.continuation = continuation
        }

        private func finish(with result: Result<HTTPResponse, Swift.Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(),
                  (url.port == nil || url.port == 443),
                  Self.allowedExactHosts.contains(host) ||
                    Self.allowedHostSuffixes.contains(where: { host.hasSuffix($0) }) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            lock.lock()
            statusCode = status
            if response.expectedContentLength > 0, response.expectedContentLength > Int64(maxBytes) {
                overflowError = Error.downloadFailed("response exceeds \(maxBytes) byte limit")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(response.expectedContentLength), maxBytes))
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if buffer.count + data.count > maxBytes {
                overflowError = Error.downloadFailed("response exceeds \(maxBytes) byte limit")
                lock.unlock()
                dataTask.cancel()
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            defer { session.finishTasksAndInvalidate() }
            lock.lock()
            let overflow = overflowError
            let status = statusCode
            let data = buffer
            lock.unlock()

            if let overflow {
                finish(with: .failure(overflow))
            } else if let error {
                finish(with: .failure(error))
            } else {
                finish(with: .success(HTTPResponse(statusCode: status, data: data)))
            }
        }
    }

    static func defaultHTTPFetcher(_ url: URL) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("Malibu-App-Bootstrapper/1.0", forHTTPHeaderField: "User-Agent")

        let maxBytes = url.pathExtension == "gz" ? maxTarballBytes : maxMetadataBytes
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300

        return try await withCheckedThrowingContinuation { continuation in
            let delegate = BoundedChunkSessionDelegate(maxBytes: maxBytes, continuation: continuation)
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = session.dataTask(with: request)
            task.resume()
        }
    }

    static func defaultCodesignValidator(_ url: URL, expectedIdentifier: String) -> Bool {
        ReleaseSigningTrust.validateBinary(at: url, expectedIdentifier: expectedIdentifier)
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(256), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return false
        }
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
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
