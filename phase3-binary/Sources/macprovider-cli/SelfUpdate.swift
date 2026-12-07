import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import Security

struct LaunchdRestartFailure: Error, CustomStringConvertible {
    let error: Error
    let recoveryCommand: String

    var description: String {
        String(describing: error)
    }
}

private final class LaunchctlOutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// The anonymous api.github.com budget (60 requests per hour per source IP,
/// shared by every Mac behind one NAT) as last reported by GitHub (#2036).
/// Once a response says it is spent, this process sends no further GitHub API
/// request until the advertised reset, so periodic discovery never loops on it.
final class GitHubAPIRateLimit: @unchecked Sendable {
    static let shared = GitHubAPIRateLimit()
    /// Used when a spent budget carries no parsable reset time.
    static let defaultDeferral: TimeInterval = 3_600
    private let lock = NSLock()
    private var deferredUntil: Date?

    /// The reset time while the budget is known to be spent, else nil.
    func deferral(now: Date = Date()) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        guard let deferredUntil, deferredUntil > now else { return nil }
        return deferredUntil
    }

    func record(resetAt reset: Date) {
        lock.lock()
        deferredUntil = max(deferredUntil ?? reset, reset)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        deferredUntil = nil
        lock.unlock()
    }

    /// `UpdateError.gitHubRateLimited` for a 403/429 whose
    /// `x-ratelimit-remaining` is 0; nil for any other response. GitHub's
    /// window is one hour, so the reset is clamped into (now, now + 1h]: a
    /// response header can never suppress discovery for longer.
    static func error(for response: HTTPURLResponse, now: Date = Date()) -> UpdateError? {
        guard response.statusCode == 403 || response.statusCode == 429,
              response.value(forHTTPHeaderField: "x-ratelimit-remaining")?
                  .trimmingCharacters(in: .whitespaces) == "0"
        else {
            return nil
        }
        let resetAt = response.value(forHTTPHeaderField: "x-ratelimit-reset")
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            .map { Date(timeIntervalSince1970: $0) }
        return .gitHubRateLimited(resetAt: boundedReset(resetAt, now: now))
    }

    /// A reset inside (now, now + 1h]; a missing or past reset defers for
    /// the full window, a later one is cut to it.
    static func boundedReset(_ reset: Date?, now: Date = Date()) -> Date {
        let ceiling = now.addingTimeInterval(defaultDeferral)
        guard let reset, reset > now else { return ceiling }
        return min(reset, ceiling)
    }
}

struct LaunchctlCommandResult {
    let terminationStatus: Int32
    let output: String
}

private enum ReleaseSignatureEncoding {
    case der
    case canonicalBase64DER
}

struct SelfUpdate {
    static let defaultReleasesAPIURL = "https://api.github.com/repos/Augustas11/macprovider/releases/latest"
    /// Byte-identical copies of each GitHub release, for hosts that cannot
    /// reach GitHub (#1737). Only tag-addressed releases are read from here;
    /// the checksum signature, artifact index, code identity, and version
    /// checks stay the authority, so the mirror host is untrusted.
    static let releaseMirrorHost = "download.malibu.tech"
    static let releaseMirrorPathPrefix = "/releases/"
    static let maxReleaseMirrorMetadataBytes = 256 * 1_024
    /// Hard cap on one release asset (tarball, Malibu DMG) streamed from
    /// GitHub or the mirror before `checksums.txt.sig` can vouch for it
    /// (#2036). The largest asset is under 50 MB today.
    static let maxReleaseAssetBytes: Int64 = 256 * 1_024 * 1_024
    static let launchdLabel = "live.malibu.provider"
    static let engineLaunchdLabel = "live.malibu.engine"
    static let watchdogLaunchdLabel = "live.malibu.provider-watchdog"
    static let providerReloadLaunchdLabel = "\(launchdLabel)-compatibility-reload"
    static let legacyProviderReloadLaunchdLabelPrefix = "\(providerReloadLaunchdLabel)."
    static let legacyLaunchdLabel = "live.streamvc.macprovider"
    static let legacyWatchdogLaunchdLabel = "live.streamvc.macprovider-watchdog"
    // Eleven samples at the two-second poll interval prove 20 seconds of
    // uninterrupted health, exceeding launchd's observed ten-second retry
    // cadence for legacy `submit` jobs.
    static let localHealthRequiredConsecutiveSamples = 11
    static let staleLocalStatusEvictionDeadlineNanoseconds: UInt64 = 5_000_000_000
    struct StaleLocalStatusOwner: Equatable {
        let pid: pid_t
        let processStartMicroseconds: Int64
    }
    private enum StaleLocalStatusEvictionRace {
        case completed
        case timedOut
    }

    private final class StaleLocalStatusEvictionCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var race: StaleLocalStatusEvictionRace?
        private var continuation: CheckedContinuation<StaleLocalStatusEvictionRace, Never>?

        func complete(_ newRace: StaleLocalStatusEvictionRace) {
            lock.lock()
            guard race == nil else {
                lock.unlock()
                return
            }
            race = newRace
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: newRace)
        }

        func wait() async -> StaleLocalStatusEvictionRace {
            await withCheckedContinuation { waiting in
                lock.lock()
                if let race {
                    lock.unlock()
                    waiting.resume(returning: race)
                    return
                }
                continuation = waiting
                lock.unlock()
            }
        }
    }
    static let stagedCLIPreflightArguments = ["--version"]
    static let currentSigningInformationFlags = SecCSFlags(
        rawValue: kSecCSSigningInformation
    )
    static let currentCodeValidityFlags = SecCSFlags(rawValue: kSecCSStrictValidate)
    // Pearl prereleases ship several times a day and push transports off a
    // single listing page, so discovery pages in GitHub listing order with a hard page
    // bound and a per-page byte cap (SPEC-020-R001).
    static let releaseDiscoveryPageSize = 100
    static let maxReleaseDiscoveryPages = 10
    static let maxReleaseDiscoveryListingBytes = 16 * 1_024 * 1_024
    static let maxReleaseDiscoveryHeadBytes = 64 * 1_024
    static let maxReleaseDiscoverySignatureBytes = 4 * 1_024
    static let checksumPublicKeyPEM = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwwd0Vzj35OP8DlZU+0lUa8vI9gHK
    09J48LDizWScsH6rutnZLkKnGQ4X5Q8lT9L5mglF8Ba0DDoUXKrFfSAX4Q==
    -----END PUBLIC KEY-----
    """

    private let currentVersion: String
    private let releasesAPIURL: String
    private let releaseMirrorEnabled: Bool
    /// The configured coordinator's `/healthz`, used only when GitHub release
    /// discovery cannot be reached (#1737).
    private let coordinatorHealthzURL: URL?
    private let session: URLSession
    private let drainBeforeReplace: (() async throws -> Void)?
    private let replaceBinary: ((URL) throws -> Void)?
    private let rollbackReplacement: (() throws -> Void)?
    private let restartLaunchd: (() throws -> Void)?
    private let postRestartReadiness: (() async -> Bool)?
    private let providerID: String?
    private let markerStore: AutoUpdateMarkerStore
    private let lifecycleStateStore: ProviderLifecycleStateStore
    private let lifecycleLeaseStore: ProviderLifecycleLeaseStore
    private let malibuBundleStager: ((URL, URL, CompatibilitySetManifest, URL) throws -> URL)?
    private let stagedCLIValidator: ((URL) throws -> Void)?
    private let currentBinaryURL: (() -> URL?)?
    private let gitHubRateLimit: GitHubAPIRateLimit
    private let releaseSigningPublicKeyPEM: String

    init(
        currentVersion: String,
        releasesAPIURL: String?,
        releaseMirrorEnabled: Bool? = nil,
        coordinatorURL: String? = nil,
        session: URLSession = .shared,
        markerStore: AutoUpdateMarkerStore = AutoUpdateMarkerStore(),
        drainBeforeReplace: (() async throws -> Void)? = nil,
        replaceBinary: ((URL) throws -> Void)? = nil,
        rollbackReplacement: (() throws -> Void)? = nil,
        restartLaunchd: (() throws -> Void)? = nil,
        postRestartReadiness: (() async -> Bool)? = nil,
        providerID: String? = nil,
        lifecycleStateStore: ProviderLifecycleStateStore = ProviderLifecycleStateStore(),
        lifecycleLeaseStore: ProviderLifecycleLeaseStore = ProviderLifecycleLeaseStore(),
        malibuBundleStager: ((URL, URL, CompatibilitySetManifest, URL) throws -> URL)? = nil,
        stagedCLIValidator: ((URL) throws -> Void)? = nil,
        currentBinaryURL: (() -> URL?)? = nil,
        gitHubRateLimit: GitHubAPIRateLimit? = nil,
        releaseSigningPublicKeyPEM: String = SelfUpdate.checksumPublicKeyPEM
    ) {
        self.releaseSigningPublicKeyPEM = releaseSigningPublicKeyPEM
        // The process-wide deferral belongs to the process-wide transport; an
        // injected session (tests, custom transports) gets its own.
        self.gitHubRateLimit = gitHubRateLimit
            ?? (session === URLSession.shared ? .shared : GitHubAPIRateLimit())
        self.currentVersion = currentVersion
        self.releasesAPIURL = releasesAPIURL ?? Self.defaultReleasesAPIURL
        // The mirror only carries the default repository's releases; a fork
        // or staging releases API never falls through to it (SPEC-003-R003).
        self.releaseMirrorEnabled = releaseMirrorEnabled
            ?? ((releasesAPIURL ?? Self.defaultReleasesAPIURL) == Self.defaultReleasesAPIURL)
        self.coordinatorHealthzURL = DoctorRunner.healthzURL(coordinatorURL: coordinatorURL)
        self.session = session
        self.markerStore = markerStore
        self.drainBeforeReplace = drainBeforeReplace
        self.replaceBinary = replaceBinary
        self.rollbackReplacement = rollbackReplacement
        self.restartLaunchd = restartLaunchd
        self.postRestartReadiness = postRestartReadiness
        self.providerID = providerID
        self.lifecycleStateStore = lifecycleStateStore
        self.lifecycleLeaseStore = lifecycleLeaseStore
        self.malibuBundleStager = malibuBundleStager
        self.stagedCLIValidator = stagedCLIValidator
        self.currentBinaryURL = currentBinaryURL
    }

    func run(checkOnly: Bool) async throws {
        // Repair stale PATH regular-file entrypoints before set discovery so
        // sibling compatibility-set.json is reachable via symlink resolution
        // (#616 / #610 physical matrix J1/J4).
        _ = try markerStore.ensurePathEntrypointMatchesInstallAuthority()
        let head: SignedReleaseDiscoveryHead
        do {
            head = try await discoverSignedReleaseHead()
        } catch let discoveryError {
            guard Self.discoveryFailureAllowsCoordinatorFallback(discoveryError),
                  !Task.isCancelled,
                  releaseMirrorEnabled,
                  coordinatorHealthzURL != nil
            else {
                try Self.reportDeferredCheckOrThrow(discoveryError, checkOnly: checkOnly)
                return
            }
            let target: String
            do {
                target = try await coordinatorAdvertisedReleaseVersion()
            } catch {
                // The coordinator was only a fallback; the GitHub failure is
                // the cause the user can act on.
                FileHandle.standardError.write(Data(
                    "The coordinator-advertised release is also unavailable: \(error)\n".utf8
                ))
                try Self.reportDeferredCheckOrThrow(discoveryError, checkOnly: checkOnly)
                return
            }
            FileHandle.standardError.write(Data(
                "GitHub release discovery is unreachable (\(discoveryError)); using the coordinator-advertised release v\(target) from the release mirror.\n".utf8
            ))
            try await runCoordinatorAdvertised(target: target, checkOnly: checkOnly)
            return
        }
        try await run(checkOnly: checkOnly, head: head)
    }

    /// Only a transport failure or a non-404 HTTP status falls back. A
    /// replayed, equivocating, expired, or invalid discovery head is a
    /// security signal and is never bypassed.
    static func discoveryFailureAllowsCoordinatorFallback(_ error: Error) -> Bool {
        if case UpdateError.gitHubRateLimited = error {
            return true
        }
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if case UpdateError.httpStatus(let status) = error {
            return status != 404
        }
        return false
    }

    /// A spent anonymous GitHub budget is not a failed check (#2036): `--check`
    /// reports when it can run again and succeeds. A mutating update still
    /// fails, with the same deferral in its error. Any other error rethrows.
    static func reportDeferredCheckOrThrow(_ error: Error, checkOnly: Bool) throws {
        guard checkOnly, case UpdateError.gitHubRateLimited = error else {
            throw error
        }
        print(String(describing: error))
    }

    /// The coordinator's advertised `recommended_binary_version`, read from its own
    /// TLS endpoint. It names the release to install; the release bytes are
    /// still accepted only through the signed checksum, artifact index,
    /// version, and code-identity checks.
    func coordinatorAdvertisedReleaseVersion() async throws -> String {
        guard let url = coordinatorHealthzURL else {
            throw UpdateError.invalidURL("coordinator /healthz")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
        let (data, response) = try await boundedData(
            for: request,
            maximumBytes: 64 * 1_024,
            oversized: .invalidReleaseVersion("coordinator advertised no release")
        )
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let advertised = object["recommended_binary_version"] as? String,
              !advertised.isEmpty
        else {
            throw UpdateError.invalidReleaseVersion("coordinator advertised no release")
        }
        return try Self.validateReleaseTag(advertised)
    }

    private func runCoordinatorAdvertised(target: String, checkOnly: Bool) async throws {
        let installedReleaseVersion = (try? installedCompatibilitySetReleaseVersion()) ?? currentVersion
        guard Self.compareSemver(installedReleaseVersion, target) == .orderedAscending else {
            print("Already up to date (v\(installedReleaseVersion))")
            return
        }
        try Self.requireTargetAllowedBySignedPolicy(target, policy: markerStore.effectivePolicy())
        if checkOnly {
            // The advertisement only names the tag: report it only once that
            // release's checksums.txt verifies under the pinned release key.
            try await verifyMirroredChecksumSignature(tag: "v\(target)", publicKeyPEM: releaseSigningPublicKeyPEM)
            print("Update available: v\(installedReleaseVersion) -> v\(target)")
            return
        }
        let release = try await resolveReleaseByTags(normalizedTarget: target)
        let prepared = try await prepareValidatedUpdate(from: release)
        defer { prepared.cleanup() }
        try await applyValidatedUpdate(
            newBinary: prepared.newBinary,
            stagedMalibuApp: prepared.stagedMalibuApp,
            targetVersion: prepared.compatibilityManifest.providerCLIVersion,
            compatibilityManifest: prepared.compatibilityManifest,
            authorityMode: nil,
            discoveryHead: nil
        )
        try await persistSignedPolicyIfPresent(prepared.signedPolicy)
        print(
            "Update complete. Restart malibu-cli to use provider CLI "
                + "v\(prepared.compatibilityManifest.providerCLIVersion)."
        )
    }

    private func run(checkOnly: Bool, head: SignedReleaseDiscoveryHead) async throws {
        try await markerStore.updateSignedPolicy(
            minimum: head.signedPolicyMinimum,
            revoked: head.signedPolicyRevoked
        )
        let latest = head.targetVersion
        let installedReleaseVersion = (try? installedCompatibilitySetReleaseVersion()) ?? currentVersion
        let comparison = Self.compareSemver(installedReleaseVersion, latest)

        if comparison != .orderedAscending {
            _ = try markerStore.ensurePathEntrypointMatchesInstallAuthority()
            print("Already up to date (v\(installedReleaseVersion))")
            return
        }

        try Self.requireTargetAllowedBySignedPolicy(latest, policy: markerStore.effectivePolicy())

        if checkOnly {
            print("Update available: v\(installedReleaseVersion) -> v\(latest)")
            return
        }

        let release = try await resolveReleaseByTags(normalizedTarget: latest)
        let prepared = try await prepareValidatedUpdate(
            from: release,
            expectedArtifactIndexSHA256: head.targetArtifactIndexSHA256
        )
        defer { prepared.cleanup() }
        try Self.requireDiscoveryHead(head, matches: prepared)
        try await applyValidatedUpdate(
            newBinary: prepared.newBinary,
            stagedMalibuApp: prepared.stagedMalibuApp,
            targetVersion: prepared.compatibilityManifest.providerCLIVersion,
            compatibilityManifest: prepared.compatibilityManifest,
            authorityMode: "signed_release",
            discoveryHead: head
        )
        try await persistSignedPolicyIfPresent(prepared.signedPolicy)
        print(
            "Update complete. Restart malibu-cli to use provider CLI "
                + "v\(prepared.compatibilityManifest.providerCLIVersion)."
        )
    }

    func runByTag(tag: String) async throws {
        let target = try Self.validateReleaseTag(tag)
        try Self.requireTargetAllowedBySignedPolicy(target, policy: markerStore.effectivePolicy())
        let release = try await releaseByTag(tag)
        let prepared = try await prepareValidatedUpdate(from: release)
        defer { prepared.cleanup() }
        try await applyValidatedUpdate(
            newBinary: prepared.newBinary,
            stagedMalibuApp: prepared.stagedMalibuApp,
            targetVersion: prepared.compatibilityManifest.providerCLIVersion,
            compatibilityManifest: prepared.compatibilityManifest,
            authorityMode: nil,
            discoveryHead: nil
        )
        try await persistSignedPolicyIfPresent(prepared.signedPolicy)
    }

    func runAcceptanceCandidate(
        from directory: URL,
        tag: String,
        expectedCommit: String,
        expectedControlCommit: String,
        expectedRunID: String,
        expectedRunAttempt: Int
    ) async throws {
        _ = try markerStore.ensurePathEntrypointMatchesInstallAuthority()
        let target = try Self.validateReleaseTag(tag)
        let installedReleaseVersion = try installedCompatibilitySetReleaseVersion()
        guard Self.compareSemver(installedReleaseVersion, target) == .orderedAscending else {
            _ = try markerStore.ensurePathEntrypointMatchesInstallAuthority()
            throw UpdateError.acceptanceCandidateNotNewer(
                current: installedReleaseVersion,
                target: target
            )
        }
        let prepared = try prepareValidatedUpdate(
            fromAcceptanceDirectory: directory,
            tag: tag,
            expectedCommit: expectedCommit,
            expectedControlCommit: expectedControlCommit,
            expectedRunID: expectedRunID,
            expectedRunAttempt: expectedRunAttempt
        )
        defer { prepared.cleanup() }
        try await applyPreparedAcceptanceCandidate(
            prepared: prepared,
            discoveryHeadLoader: {
                try await acceptanceDiscoveryHeadIfPresent(prepared: prepared)
            }
        )
        print(
            "Acceptance candidate v\(target) applied with provider CLI "
                + "v\(prepared.compatibilityManifest.providerCLIVersion). Restart malibu-cli."
        )
    }

    func applyPreparedAcceptanceCandidate(
        prepared: PreparedSelfUpdate,
        discoveryHeadLoader: () async throws -> SignedReleaseDiscoveryHead?
    ) async throws {
        try Self.requireAcceptanceProviderVersion(
            current: currentVersion,
            target: prepared.compatibilityManifest.providerCLIVersion
        )
        let discoveryHead = try await discoveryHeadLoader()
        try Self.requireTargetAllowedBySignedPolicy(
            prepared.compatibilityManifest.providerCLIVersion,
            policy: markerStore.effectivePolicy()
        )
        try await applyValidatedUpdate(
            newBinary: prepared.newBinary,
            stagedMalibuApp: prepared.stagedMalibuApp,
            targetVersion: prepared.compatibilityManifest.providerCLIVersion,
            compatibilityManifest: prepared.compatibilityManifest,
            authorityMode: discoveryHead == nil ? nil : "signed_release",
            discoveryHead: discoveryHead
        )
    }

    private func installedCompatibilitySetReleaseVersion() throws -> String {
        let launched = Bundle.main.executableURL
        let canonical = markerStore.resolveCanonicalInstallBinary(launchedExecutableURL: launched)
        if let installed = CompatibilitySetManifest.loadInstalledPreferringInstallAuthority(
            launchedExecutableURL: launched,
            canonicalBinaryURL: canonical,
            expectedVersion: currentVersion,
            allowProviderVersionMismatch: true
        ) {
            return installed.version
        }
        return currentVersion
    }

    func resolveReleaseByTags(normalizedTarget: String) async throws -> GitHubRelease {
        let release: GitHubRelease
        do {
            release = try await releaseByTag("v\(normalizedTarget)")
        } catch UpdateError.releaseNotFound {
            release = try await releaseByTag(normalizedTarget)
        }
        // The release object must name the requested tag: a replayed object
        // for another (older) signed release must never stand in for it.
        guard (try? Self.validateReleaseTag(release.tagName)) == normalizedTarget else {
            throw UpdateError.invalidReleaseVersion(release.tagName)
        }
        return release
    }

    func prepareValidatedUpdate(
        from release: GitHubRelease,
        expectedArtifactIndexSHA256: String? = nil
    ) async throws -> PreparedSelfUpdate {
        let targetVersion = try Self.validateReleaseTag(release.tagName)
        let canonicalTarballName = "macprovider-cli-\(release.tagName)-darwin-arm64.tar.gz"
        let canonicalMalibuDMGName = "Malibu-\(release.tagName).dmg"
        guard let tarball = release.assets.first(where: { $0.name == canonicalTarballName }),
              let artifactIndex = release.assets.first(where: { $0.name == CompatibilityArtifactIndex.fileName }),
              let checksums = release.assets.first(where: { $0.name == "checksums.txt" }),
              let checksumsSignature = release.assets.first(where: { $0.name == "checksums.txt.sig" })
        else {
            throw UpdateError.missingAsset
        }
        let malibuDMG = release.assets.first(where: { $0.name == canonicalMalibuDMGName })

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            try validateDownloadURL(tarball.browserDownloadURL)
            if let malibuDMG {
                try validateDownloadURL(malibuDMG.browserDownloadURL)
            }
            try validateDownloadURL(artifactIndex.browserDownloadURL)
            try validateDownloadURL(checksums.browserDownloadURL)
            try validateDownloadURL(checksumsSignature.browserDownloadURL)

            let tarballURL = tempDir.appendingPathComponent(tarball.name)
            let malibuDMGURL = malibuDMG.map { tempDir.appendingPathComponent($0.name) }
            let artifactIndexURL = tempDir.appendingPathComponent(artifactIndex.name)
            let checksumsURL = tempDir.appendingPathComponent(checksums.name)
            let checksumsSignatureURL = tempDir.appendingPathComponent(checksumsSignature.name)
            let metadataCap = Int64(Self.maxReleaseMirrorMetadataBytes)
            try await download(from: checksums.browserDownloadURL, to: checksumsURL, maximumBytes: metadataCap)
            try await download(
                from: checksumsSignature.browserDownloadURL,
                to: checksumsSignatureURL,
                maximumBytes: metadataCap
            )
            try verifyChecksumSignature(checksumsURL: checksumsURL, signatureURL: checksumsSignatureURL, tempDir: tempDir)
            let checksumsText = try String(contentsOf: checksumsURL, encoding: .utf8)
            let expectedSHA = try Self.expectedSHA256(for: tarball.name, in: checksumsText)
            let expectedMalibuSHA = try malibuDMG.map { try Self.expectedSHA256(for: $0.name, in: checksumsText) }
            let expectedArtifactIndexSHA = try Self.expectedSHA256(for: artifactIndex.name, in: checksumsText)
            try await download(from: artifactIndex.browserDownloadURL, to: artifactIndexURL, maximumBytes: metadataCap)
            let actualArtifactIndexSHA = try Self.sha256(file: artifactIndexURL)
            guard actualArtifactIndexSHA.lowercased() == expectedArtifactIndexSHA.lowercased() else {
                throw UpdateError.checksumMismatch(
                    expected: expectedArtifactIndexSHA,
                    actual: actualArtifactIndexSHA
                )
            }
            if let expectedArtifactIndexSHA256,
               actualArtifactIndexSHA.lowercased() != expectedArtifactIndexSHA256.lowercased() {
                throw UpdateError.compatibilityArtifactIndexInvalid("discovery_head_digest_mismatch")
            }
            // Required release assets may reach their cap before checksums.txt vouches
            // for them, so reserve space for each downloaded large asset up front (#2036).
            let largeAssetCount = Int64(malibuDMG == nil ? 1 : 2)
            try validateFreeSpace(
                for: tempDir,
                requiredForKnownTarballAt: nil,
                minimum: largeAssetCount * Self.maxReleaseAssetBytes + 512 * 1_024 * 1_024
            )
            try await download(from: tarball.browserDownloadURL, to: tarballURL, maximumBytes: Self.maxReleaseAssetBytes)
            if let malibuDMG, let malibuDMGURL {
                try await download(from: malibuDMG.browserDownloadURL, to: malibuDMGURL, maximumBytes: Self.maxReleaseAssetBytes)
            }
            return try prepareValidatedUpdateAssets(
                assetNames: release.assets.map(\.name),
                tempDir: tempDir,
                tarballURL: tarballURL,
                malibuDMGURL: malibuDMGURL,
                artifactIndexURL: artifactIndexURL,
                checksumsText: checksumsText,
                expectedTarballSHA: expectedSHA,
                expectedMalibuSHA: expectedMalibuSHA,
                signedPolicy: release.signedPolicy,
                targetVersion: targetVersion,
                actualArtifactIndexSHA256: actualArtifactIndexSHA
            )
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    func prepareValidatedUpdate(
        fromAcceptanceDirectory directory: URL,
        tag: String,
        expectedCommit: String,
        expectedControlCommit: String,
        expectedRunID: String,
        expectedRunAttempt: Int
    ) throws -> PreparedSelfUpdate {
        let targetVersion = try Self.validateReleaseTag(tag)
        let assetNames = try Self.validatedAcceptanceAssetNames(in: directory)
        let tarballName = "macprovider-cli-\(tag)-darwin-arm64.tar.gz"
        let malibuDMGName = "Malibu-\(tag).dmg"
        let requiredNames = [
            tarballName,
            CompatibilityArtifactIndex.fileName,
            "checksums.txt",
            AcceptanceCandidateMetadata.fileName,
            AcceptanceCandidateMetadata.signatureFileName,
        ]
        guard requiredNames.allSatisfy(assetNames.contains),
              !assetNames.contains("checksums.txt.sig")
        else {
            throw UpdateError.missingAsset
        }
        let hasMalibuDMG = assetNames.contains(malibuDMGName)
        let hasDiscoveryHead = assetNames.contains(SignedReleaseDiscoveryHead.assetName)
        let hasDiscoverySignature = assetNames.contains(SignedReleaseDiscoveryHead.signatureAssetName)
        guard hasDiscoveryHead == hasDiscoverySignature else {
            throw UpdateError.discoveryHeadInvalid("acceptance_asset_pair")
        }
        var copiedNames = requiredNames
        if hasMalibuDMG {
            copiedNames.append(malibuDMGName)
        }
        if hasDiscoveryHead {
            copiedNames.append(SignedReleaseDiscoveryHead.assetName)
            copiedNames.append(SignedReleaseDiscoveryHead.signatureAssetName)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-acceptance-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            for name in copiedNames {
                try FileManager.default.copyItem(
                    at: directory.appendingPathComponent(name),
                    to: tempDir.appendingPathComponent(name)
                )
            }
            let tarballURL = tempDir.appendingPathComponent(tarballName)
            let malibuDMGURL = hasMalibuDMG ? tempDir.appendingPathComponent(malibuDMGName) : nil
            let artifactIndexURL = tempDir.appendingPathComponent(CompatibilityArtifactIndex.fileName)
            let checksumsURL = tempDir.appendingPathComponent("checksums.txt")
            let metadataURL = tempDir.appendingPathComponent(AcceptanceCandidateMetadata.fileName)
            let metadataSignatureURL = tempDir.appendingPathComponent(AcceptanceCandidateMetadata.signatureFileName)
            let metadataData = try Data(contentsOf: metadataURL)
            try verifyReleaseSignature(
                payload: AcceptanceCandidateMetadata.signaturePayload(metadata: metadataData),
                signatureURL: metadataSignatureURL,
                publicKeyPEM: AcceptanceCandidateMetadata.signingPublicKeyPEM,
                signatureEncoding: .canonicalBase64DER,
                failure: .acceptanceMetadataSignatureInvalid
            )
            let checksumsData = try Data(contentsOf: checksumsURL)
            let acceptanceMetadata = try AcceptanceCandidateMetadata.loadValidated(
                metadata: metadataData,
                checksums: checksumsData,
                expectedTag: tag,
                expectedCandidateCommit: expectedCommit,
                expectedControlCommit: expectedControlCommit,
                expectedRunID: expectedRunID,
                expectedRunAttempt: expectedRunAttempt
            )
            let checksumsText = try String(contentsOf: checksumsURL, encoding: .utf8)
            let expectedArtifactIndexSHA = try Self.expectedSHA256(
                for: CompatibilityArtifactIndex.fileName,
                in: checksumsText
            )
            let actualArtifactIndexSHA = try Self.sha256(file: artifactIndexURL)
            guard actualArtifactIndexSHA.lowercased() == expectedArtifactIndexSHA.lowercased() else {
                throw UpdateError.checksumMismatch(
                    expected: expectedArtifactIndexSHA,
                    actual: actualArtifactIndexSHA
                )
            }
            return try prepareValidatedUpdateAssets(
                assetNames: assetNames,
                tempDir: tempDir,
                tarballURL: tarballURL,
                malibuDMGURL: malibuDMGURL,
                artifactIndexURL: artifactIndexURL,
                checksumsText: checksumsText,
                expectedTarballSHA: Self.expectedSHA256(for: tarballName, in: checksumsText),
                expectedMalibuSHA: hasMalibuDMG ? try Self.expectedSHA256(for: malibuDMGName, in: checksumsText) : nil,
                signedPolicy: nil,
                targetVersion: targetVersion,
                actualArtifactIndexSHA256: actualArtifactIndexSHA,
                expectedCompatibilitySetID: acceptanceMetadata.compatibilitySetID,
                allowIndependentProviderVersion: true
            )
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    private func acceptanceDiscoveryHeadIfPresent(
        prepared: PreparedSelfUpdate,
        now: Date = Date()
    ) async throws -> SignedReleaseDiscoveryHead? {
        let headURL = prepared.tempDir.appendingPathComponent(SignedReleaseDiscoveryHead.assetName)
        let signatureURL = prepared.tempDir.appendingPathComponent(SignedReleaseDiscoveryHead.signatureAssetName)
        let hasDiscoveryHead = FileManager.default.fileExists(atPath: headURL.path)
        let hasDiscoverySignature = FileManager.default.fileExists(atPath: signatureURL.path)
        guard hasDiscoveryHead || hasDiscoverySignature else { return nil }
        guard hasDiscoveryHead && hasDiscoverySignature else {
            throw UpdateError.discoveryHeadInvalid("acceptance_asset_pair")
        }
        let head = try SignedReleaseDiscoveryHead.loadVerified(
            headData: Data(contentsOf: headURL),
            signatureData: Data(contentsOf: signatureURL),
            now: now
        )
        try Self.requireDiscoveryHead(head, matches: prepared)
        try markerStore.acceptDiscoveryHead(head)
        try await markerStore.updateSignedPolicy(
            minimum: head.signedPolicyMinimum,
            revoked: head.signedPolicyRevoked
        )
        return head
    }

    private func prepareValidatedUpdateAssets(
        assetNames: [String],
        tempDir: URL,
        tarballURL: URL,
        malibuDMGURL: URL?,
        artifactIndexURL: URL,
        checksumsText: String,
        expectedTarballSHA: String,
        expectedMalibuSHA: String?,
        signedPolicy: GitHubSignedPolicy?,
        targetVersion: String,
        actualArtifactIndexSHA256: String,
        expectedCompatibilitySetID: String? = nil,
        allowIndependentProviderVersion: Bool = false
    ) throws -> PreparedSelfUpdate {
        try validateFreeSpace(for: tempDir, requiredForKnownTarballAt: tarballURL)
        let actualSHA = try Self.sha256(file: tarballURL)
        guard actualSHA.lowercased() == expectedTarballSHA.lowercased() else {
            throw UpdateError.checksumMismatch(expected: expectedTarballSHA, actual: actualSHA)
        }
        if let malibuDMGURL, let expectedMalibuSHA {
            let actualMalibuSHA = try Self.sha256(file: malibuDMGURL)
            guard actualMalibuSHA.lowercased() == expectedMalibuSHA.lowercased() else {
                throw UpdateError.checksumMismatch(expected: expectedMalibuSHA, actual: actualMalibuSHA)
            }
        }

        let extractDir = tempDir.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try validateTarball(tarballURL)
        try runProcess("/usr/bin/tar", arguments: ["-xzf", tarballURL.path, "-C", extractDir.path])
        try Self.validateExtractedTree(extractDir)
        let newBinary = try Self.findBinary(in: extractDir)
        try ProviderReleasePayloadTransaction.validateReleasePayload(
            at: newBinary.deletingLastPathComponent(),
            newBinary: newBinary
        )
        let compatibilityManifest = try CompatibilitySetManifest.loadValidated(
            from: newBinary.deletingLastPathComponent(),
            expectedProviderVersion: allowIndependentProviderVersion ? nil : targetVersion
        )
        let artifactIndex = try CompatibilityArtifactIndex.loadValidated(
            from: artifactIndexURL,
            compatibilityManifest: compatibilityManifest,
            checksumsText: checksumsText,
            releaseAssetNames: assetNames
        )
        if let expectedCompatibilitySetID,
           artifactIndex.compatibilitySetID != expectedCompatibilitySetID
        {
            throw UpdateError.acceptanceMetadataInvalid("artifact_index_identity")
        }

        if let stagedCLIValidator {
            try stagedCLIValidator(newBinary)
        } else {
            try validateStagedCLIIdentity(newBinary)
        }
        let stagedVersionOutput = try processOutput(
            newBinary.path,
            arguments: Self.stagedCLIPreflightArguments
        )
        try Self.requireStagedBinaryVersion(
            stagedVersionOutput,
            targetVersion: compatibilityManifest.providerCLIVersion
        )
        let stagedEngineBinary = newBinary.deletingLastPathComponent().appendingPathComponent("malibu-engine")
        let hasStagedEngineBinary = FileManager.default.fileExists(atPath: stagedEngineBinary.path)
        if compatibilityManifest.includesMalibuEngine {
            guard hasStagedEngineBinary else {
                throw UpdateError.missingReleaseResource("malibu-engine")
            }
        } else if hasStagedEngineBinary {
            throw UpdateError.compatibilityManifestInvalid("stage_a_unexpected_malibu_engine")
        }
        if markerStore.hasActiveSplitEngineInstallation(),
           !compatibilityManifest.includesMalibuEngine
        {
            throw UpdateError.compatibilityManifestInvalid("split_engine_stage_a_downgrade_disallowed")
        }
        if hasStagedEngineBinary {
            if stagedCLIValidator == nil {
                try validateStagedBinaryIdentity(stagedEngineBinary, identifier: "live.malibu.provider.engine")
            }
            if compatibilityManifest.includesMalibuEngine || stagedCLIValidator == nil {
                let engineVersionOutput = try processOutput(stagedEngineBinary.path, arguments: ["--version"])
                let expectedEngineVersion = compatibilityManifest.malibuEngineVersion ?? compatibilityManifest.providerCLIVersion
                try Self.requireStagedBinaryVersion(engineVersionOutput, targetVersion: expectedEngineVersion)
            }
        }
        let stagedMalibuApp: URL? = if compatibilityManifest.malibuAppVersion != nil, let malibuDMGURL {
            if let malibuBundleStager {
                try malibuBundleStager(malibuDMGURL, tempDir, compatibilityManifest, newBinary)
            } else {
                try stageValidatedMalibuApp(
                    from: malibuDMGURL,
                    in: tempDir,
                    compatibilityManifest: compatibilityManifest,
                    newBinary: newBinary
                )
            }
        } else {
            nil
        }
        return PreparedSelfUpdate(
            tempDir: tempDir,
            newBinary: newBinary,
            stagedMalibuApp: stagedMalibuApp,
            signedPolicy: signedPolicy,
            compatibilityManifest: compatibilityManifest,
            artifactIndexSHA256: actualArtifactIndexSHA256
        )
    }

    func downloadReleaseFileForTest(from url: URL, to destination: URL, maximumBytes: Int64) async throws {
        try await download(from: url, to: destination, maximumBytes: maximumBytes)
    }

    func applyValidatedUpdateForTest(newBinary: URL) async throws {
        try await applyValidatedUpdate(
            newBinary: newBinary,
            stagedMalibuApp: nil,
            targetVersion: "1.2.1",
            compatibilityManifest: nil
        )
    }

    func persistSignedPolicyIfPresent(_ signedPolicy: GitHubSignedPolicy?) async throws {
        guard let signedPolicy else { return }
        try await markerStore.updateSignedPolicy(minimum: signedPolicy.minimum, revoked: signedPolicy.revoked)
    }

    func resolvedReleasesAPIURLForTest() -> String {
        releasesAPIURL
    }

    static func requireDiscoveryHead(
        _ head: SignedReleaseDiscoveryHead,
        matches prepared: PreparedSelfUpdate
    ) throws {
        guard prepared.compatibilityManifest.version == head.targetVersion,
              prepared.compatibilityManifest.compatibilitySetID == head.targetCompatibilitySetID,
              prepared.artifactIndexSHA256.lowercased() == head.targetArtifactIndexSHA256.lowercased(),
              prepared.compatibilityManifest.envelopeSHA256.range(
                  of: #"^[0-9a-f]{64}$"#,
                  options: .regularExpression
              ) != nil
        else {
            throw UpdateError.discoveryHeadInvalid("target_identity_mismatch")
        }
    }

    static func targetRejectedBySignedPolicy(
        _ target: String,
        policy: (minimum: String?, revoked: Set<String>)
    ) -> Bool {
        if let minimum = policy.minimum,
           Self.compareSemver(target, minimum) == .orderedAscending {
            return true
        }
        return policy.revoked.contains(target)
    }

    static func requireTargetAllowedBySignedPolicy(
        _ target: String,
        policy: (minimum: String?, revoked: Set<String>)
    ) throws {
        if targetRejectedBySignedPolicy(target, policy: policy) {
            throw UpdateError.targetRevokedOrBelowMinimum
        }
    }

    static func releaseSigningPublicKeyPEMForTest() -> String {
        checksumPublicKeyPEM
    }

    /// The newest release for `status` display. A configured coordinator's
    /// advertisement is asked first on every call (it is not rate limited),
    /// so a cached GitHub value or deferral never masks it. Only GitHub's
    /// latest release is cached: for an hour, or a spent anonymous budget
    /// until its (bounded) reset, so repeated `status` calls never re-spend
    /// it (#2036).
    func latestVersionCached(
        cacheURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/macprovider/latest-release.json"),
        now: Date = Date()
    ) async throws -> String {
        if coordinatorHealthzURL != nil, let advertised = try? await coordinatorAdvertisedReleaseVersion() {
            return advertised
        }
        let cachedObject = (try? Data(contentsOf: cacheURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let object = cachedObject,
           let fetchedAt = object["fetched_at"] as? TimeInterval,
           now.timeIntervalSince1970 - fetchedAt < 3600,
           let version = object["version"] as? String
        {
            return version
        }
        if let object = cachedObject,
           let deferredUntil = object["deferred_until"] as? TimeInterval,
           deferredUntil > now.timeIntervalSince1970
        {
            throw UpdateError.gitHubRateLimited(
                resetAt: GitHubAPIRateLimit.boundedReset(Date(timeIntervalSince1970: deferredUntil), now: now)
            )
        }
        if let object = cachedObject,
           let failedAt = object["failed_at"] as? TimeInterval,
           (0 ..< Self.latestReleaseFailureBackoff).contains(now.timeIntervalSince1970 - failedAt)
        {
            throw UpdateError.httpStatus(503)
        }

        let version: String
        do {
            version = try Self.validateReleaseTag(try await latestRelease().tagName)
        } catch UpdateError.gitHubRateLimited(let resetAt) {
            let bounded = GitHubAPIRateLimit.boundedReset(resetAt, now: now)
            Self.writeLatestReleaseCache(["deferred_until": bounded.timeIntervalSince1970], to: cacheURL)
            throw UpdateError.gitHubRateLimited(resetAt: bounded)
        } catch {
            // Any other failure backs off too, so repeated `status` calls
            // never hammer an unreachable GitHub.
            Self.writeLatestReleaseCache(["failed_at": now.timeIntervalSince1970], to: cacheURL)
            throw error
        }
        Self.writeLatestReleaseCache([
            "fetched_at": now.timeIntervalSince1970,
            "version": version,
        ], to: cacheURL)
        return version
    }

    static let latestReleaseFailureBackoff: TimeInterval = 600

    private static func writeLatestReleaseCache(_ payload: [String: Any], to cacheURL: URL) {
        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private func latestRelease() async throws -> GitHubRelease {
        guard let url = URL(string: releasesAPIURL) else {
            throw UpdateError.invalidURL(releasesAPIURL)
        }
        try validateReleaseAPIURL(url)
        var request = URLRequest(url: url)
        request.addValue("application/vnd.github+json", forHTTPHeaderField: "accept")
        request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
        let (data, response) = try await gitHubAPIData(
            for: request,
            maximumBytes: Self.maxReleaseMirrorMetadataBytes,
            oversized: .untrustedReleaseAPIURL(url.absoluteString)
        )
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    /// Every api.github.com request goes through here (#2036). While the
    /// anonymous budget is known to be spent it fails fast without a request;
    /// a 403/429 with `x-ratelimit-remaining: 0` records the reset and throws
    /// `gitHubRateLimited`. There is no retry: callers fall back instead.
    private func gitHubAPIData(
        for request: URLRequest,
        maximumBytes: Int,
        oversized: UpdateError
    ) async throws -> (Data, URLResponse) {
        if let deferredUntil = gitHubRateLimit.deferral() {
            throw UpdateError.gitHubRateLimited(resetAt: deferredUntil)
        }
        let (data, response) = try await boundedData(for: request, maximumBytes: maximumBytes, oversized: oversized)
        if let http = response as? HTTPURLResponse, let limited = GitHubAPIRateLimit.error(for: http) {
            if case .gitHubRateLimited(let resetAt?) = limited {
                gitHubRateLimit.record(resetAt: resetAt)
            }
            throw limited
        }
        return (data, response)
    }

    /// Verify `<tag>/checksums.txt` against `checksums.txt.sig` under the
    /// pinned release key, read from the release mirror and, when the mirror
    /// cannot serve them, from GitHub Releases downloads (not the API). A
    /// signature that does not verify fails closed and is never retried
    /// against the other host.
    func verifyMirroredChecksumSignature(
        tag: String,
        publicKeyPEM: String = SelfUpdate.checksumPublicKeyPEM
    ) async throws {
        // Only the default repository is mirrored (SPEC-003-R003).
        guard releaseMirrorEnabled else {
            throw UpdateError.untrustedReleaseAPIURL(releasesAPIURL)
        }
        let gitHubDownload = "https://github.com/Augustas11/macprovider/releases/download/\(tag)/"
        guard let gitHubChecksums = URL(string: gitHubDownload + "checksums.txt"),
              let gitHubSignature = URL(string: gitHubDownload + "checksums.txt.sig")
        else {
            throw UpdateError.invalidReleaseVersion(tag)
        }
        let sources = [
            (try Self.releaseMirrorURL(tag: tag, file: "checksums.txt"),
             try Self.releaseMirrorURL(tag: tag, file: "checksums.txt.sig")),
            (gitHubChecksums, gitHubSignature),
        ]
        var lastError: Error = UpdateError.missingAsset
        for (checksumsURL, signatureURL) in sources {
            let checksums: Data
            let signature: Data
            do {
                checksums = try await boundedReleaseFile(checksumsURL)
                signature = try await boundedReleaseFile(signatureURL)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                lastError = error
                continue
            }
            guard let publicKey = try? P256.Signing.PublicKey(pemRepresentation: publicKeyPEM),
                  let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature),
                  publicKey.isValidSignature(parsed, for: SHA256.hash(data: checksums))
            else {
                throw UpdateError.checksumSignatureInvalid
            }
            return
        }
        throw lastError
    }

    private func boundedReleaseFile(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
        let (data, response) = try await boundedData(
            for: request,
            maximumBytes: Self.maxReleaseMirrorMetadataBytes,
            oversized: .untrustedDownloadURL(url.absoluteString)
        )
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty else {
            throw UpdateError.untrustedDownloadURL(url.absoluteString)
        }
        return data
    }

    func discoverSignedReleaseHead(now: Date = Date()) async throws -> SignedReleaseDiscoveryHead {
        let releases = try await releaseDiscoveryTransports()
        guard let release = releases.compactMap({ candidate -> (GitHubRelease, UInt64)? in
            guard let sequence = SignedReleaseDiscoveryHead.transportSequence(from: candidate.tagName) else {
                return nil
            }
            return (candidate, sequence)
        }).max(by: { $0.1 < $1.1 }) else {
            throw UpdateError.discoveryHeadInvalid("transport_absent")
        }
        guard release.0.isDraft == false,
              release.0.isPrerelease == true,
              release.0.isImmutable == true
        else {
            throw UpdateError.discoveryHeadInvalid("transport_not_immutable")
        }
        let headAssets = release.0.assets.filter { $0.name == SignedReleaseDiscoveryHead.assetName }
        let signatureAssets = release.0.assets.filter { $0.name == SignedReleaseDiscoveryHead.signatureAssetName }
        guard headAssets.count == 1,
              signatureAssets.count == 1,
              let headAsset = headAssets.first,
              let signatureAsset = signatureAssets.first
        else {
            throw UpdateError.missingAsset
        }
        try validateDownloadURL(headAsset.browserDownloadURL)
        try validateDownloadURL(signatureAsset.browserDownloadURL)
        let (headData, headResponse) = try await boundedData(
            for: URLRequest(url: headAsset.browserDownloadURL),
            maximumBytes: Self.maxReleaseDiscoveryHeadBytes,
            oversized: .discoveryHeadInvalid("transport_head_oversized")
        )
        if let http = headResponse as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        let (signatureData, signatureResponse) = try await boundedData(
            for: URLRequest(url: signatureAsset.browserDownloadURL),
            maximumBytes: Self.maxReleaseDiscoverySignatureBytes,
            oversized: .discoveryHeadInvalid("transport_signature_oversized")
        )
        if let http = signatureResponse as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        let head = try SignedReleaseDiscoveryHead.loadVerified(
            headData: headData,
            signatureData: signatureData,
            now: now
        )
        try Self.requireAppendOnlyDiscoveryTransport(
            transportTag: release.0.tagName,
            transportSequence: release.1,
            head: head
        )
        try markerStore.acceptDiscoveryHead(head)
        return head
    }

    static func requireAppendOnlyDiscoveryTransport(
        transportTag: String,
        transportSequence: UInt64,
        head: SignedReleaseDiscoveryHead
    ) throws {
        guard SignedReleaseDiscoveryHead.transportSequence(from: transportTag) == transportSequence,
              transportSequence == head.releaseSequence
        else {
            throw UpdateError.discoveryHeadInvalid("transport_sequence_mismatch")
        }
    }

    /// Returns the well-formed transports from the first listing page that
    /// contains any, or an empty array once the listing or page bound ends.
    /// The listing is an unsigned locator only; the signed head decides.
    private func releaseDiscoveryTransports() async throws -> [GitHubRelease] {
        guard var components = URLComponents(string: releasesAPIURL) else {
            throw UpdateError.invalidURL(releasesAPIURL)
        }
        if components.path.hasSuffix("/releases/latest") {
            components.path = String(components.path.dropLast("/latest".count))
        } else if components.path.contains("/releases/tags/") {
            components.path = String(components.path.split(separator: "/").dropLast(2).joined(separator: "/"))
            if !components.path.hasPrefix("/") { components.path = "/" + components.path }
        }
        for page in 1 ... Self.maxReleaseDiscoveryPages {
            components.queryItems = [
                URLQueryItem(name: "per_page", value: String(Self.releaseDiscoveryPageSize)),
                URLQueryItem(name: "page", value: String(page)),
            ]
            guard let url = components.url else {
                throw UpdateError.invalidURL(releasesAPIURL)
            }
            try validateReleaseAPIURL(url)
            var request = URLRequest(url: url)
            request.addValue("application/vnd.github+json", forHTTPHeaderField: "accept")
            request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
            let (data, response) = try await gitHubAPIData(
                for: request,
                maximumBytes: Self.maxReleaseDiscoveryListingBytes,
                oversized: .discoveryHeadInvalid("transport_listing_oversized")
            )
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                throw UpdateError.httpStatus(http.statusCode)
            }
            let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
            let transports = releases.filter {
                SignedReleaseDiscoveryHead.transportSequence(from: $0.tagName) != nil
            }
            if !transports.isEmpty {
                return transports
            }
            if releases.count < Self.releaseDiscoveryPageSize {
                break
            }
        }
        return []
    }

    /// GitHub first. When GitHub cannot answer (transport failure or any
    /// status but 404), read the same tag from the release mirror. A GitHub
    /// 404 stays authoritative for "no such tag", and a mirror miss rethrows
    /// the GitHub error so callers see the same failures as before.
    private func releaseByTag(_ tag: String) async throws -> GitHubRelease {
        do {
            return try await gitHubReleaseByTag(tag)
        } catch UpdateError.releaseNotFound {
            throw UpdateError.releaseNotFound
        } catch {
            guard releaseMirrorEnabled, !Task.isCancelled, !(error is CancellationError) else {
                throw error
            }
            if let mirrored = try? await mirroredReleaseByTag(tag) {
                return mirrored
            }
            throw error
        }
    }

    private func gitHubReleaseByTag(_ tag: String) async throws -> GitHubRelease {
        guard let url = releaseTagURL(tag: tag) else {
            throw UpdateError.invalidURL(releasesAPIURL)
        }
        try validateReleaseAPIURL(url)
        var request = URLRequest(url: url)
        request.addValue("application/vnd.github+json", forHTTPHeaderField: "accept")
        request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
        let (data, response) = try await gitHubAPIData(
            for: request,
            maximumBytes: Self.maxReleaseMirrorMetadataBytes,
            oversized: .untrustedReleaseAPIURL(url.absoluteString)
        )
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 {
                throw UpdateError.releaseNotFound
            }
            if !(200 ..< 300).contains(http.statusCode) {
                throw UpdateError.httpStatus(http.statusCode)
            }
        }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    /// `https://download.malibu.tech/releases/index/<tag>.json`: the GitHub
    /// release object with every asset URL under `/releases/<tag>/`. The index
    /// lives outside the tag directory because a release may itself carry an
    /// asset named `release.json` (SPEC-003-R004).
    private func mirroredReleaseByTag(_ tag: String) async throws -> GitHubRelease {
        let url = try Self.releaseMirrorIndexURL(tag: tag)
        var request = URLRequest(url: url)
        request.addValue("macprovider-cli/\(currentVersion)", forHTTPHeaderField: "user-agent")
        request.timeoutInterval = 30
        let (data, response) = try await boundedData(
            for: request,
            maximumBytes: Self.maxReleaseMirrorMetadataBytes,
            oversized: .untrustedDownloadURL(url.absoluteString)
        )
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard release.tagName == tag else {
            throw UpdateError.invalidReleaseVersion(release.tagName)
        }
        let directory = try Self.releaseMirrorURL(tag: tag, file: nil).path
        for asset in release.assets {
            guard !asset.name.isEmpty,
                  !asset.name.contains("/"),
                  asset.name != "..",
                  asset.browserDownloadURL.scheme?.lowercased() == "https",
                  asset.browserDownloadURL.host?.lowercased() == Self.releaseMirrorHost,
                  asset.browserDownloadURL.path == directory + "/" + asset.name
            else {
                throw UpdateError.untrustedDownloadURL(asset.browserDownloadURL.absoluteString)
            }
        }
        return release
    }

    static func releaseMirrorIndexURL(tag: String) throws -> URL {
        _ = try validateReleaseTag(tag)
        guard !tag.contains("/"), !tag.contains("..") else {
            throw UpdateError.invalidReleaseVersion(tag)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = releaseMirrorHost
        components.path = releaseMirrorPathPrefix + "index/" + tag + ".json"
        guard let url = components.url else {
            throw UpdateError.invalidURL(components.path)
        }
        return url
    }

    static func releaseMirrorURL(tag: String, file: String?) throws -> URL {
        _ = try validateReleaseTag(tag)
        guard !tag.contains("/"), !tag.contains(".."), file.map({ !$0.contains("/") && $0 != ".." }) ?? true else {
            throw UpdateError.invalidReleaseVersion(tag)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = releaseMirrorHost
        components.path = releaseMirrorPathPrefix + tag + (file.map { "/" + $0 } ?? "")
        guard let url = components.url else {
            throw UpdateError.invalidURL(components.path)
        }
        return url
    }

    private func releaseTagURL(tag: String) -> URL? {
        guard var components = URLComponents(string: releasesAPIURL) else {
            return nil
        }
        let escapedTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        if components.path.hasSuffix("/releases/latest") {
            components.path = String(components.path.dropLast("/latest".count)) + "/tags/\(escapedTag)"
        } else if components.path.contains("/releases/tags/") {
            let prefix = components.path.split(separator: "/").dropLast().joined(separator: "/")
            components.path = "/" + prefix + "/\(escapedTag)"
        } else {
            components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/tags/\(escapedTag)"
            if !components.path.hasPrefix("/") {
                components.path = "/" + components.path
            }
        }
        return components.url
    }

    private var redirectPolicy: ReleaseRedirectPolicy {
        releaseMirrorEnabled ? .withMirror : .withoutMirror
    }

    /// Reads one untrusted response body under a hard byte cap (#2036). A
    /// declared length over `maximumBytes` is refused before the body, and the
    /// task is cancelled the moment the streamed bytes pass it, so an oversized
    /// response is never buffered. A non-2xx response returns an empty body for
    /// the caller's status handling. Redirects may not leave HTTPS.
    private func boundedData(
        for request: URLRequest,
        maximumBytes: Int,
        oversized: UpdateError
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectPolicy)
        guard let requested = request.url,
              ReleaseRedirectPolicy.allows(from: requested, to: response.url, mirrorAllowed: releaseMirrorEnabled)
        else {
            bytes.task.cancel()
            throw UpdateError.untrustedDownloadURL(response.url?.absoluteString ?? "")
        }
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            bytes.task.cancel()
            return (Data(), response)
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            bytes.task.cancel()
            throw oversized
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else {
                bytes.task.cancel()
                throw oversized
            }
            data.append(byte)
        }
        return (data, response)
    }

    /// Streams one release file to `destination` under a hard byte cap
    /// (#2036). A declared length over `maximumBytes` is refused before the
    /// body, and the transfer is cancelled the moment the streamed bytes pass
    /// it. A failed or oversized download leaves no file behind.
    private func download(from url: URL, to destination: URL, maximumBytes: Int64) async throws {
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? FileManager.default.removeItem(at: partial)
        do {
            let (bytes, response) = try await session.bytes(
                for: URLRequest(url: url),
                delegate: redirectPolicy
            )
            guard ReleaseRedirectPolicy.allows(from: url, to: response.url, mirrorAllowed: releaseMirrorEnabled) else {
                bytes.task.cancel()
                throw UpdateError.untrustedDownloadURL(response.url?.absoluteString ?? url.absoluteString)
            }
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                bytes.task.cancel()
                throw UpdateError.httpStatus(http.statusCode)
            }
            guard response.expectedContentLength <= maximumBytes else {
                bytes.task.cancel()
                throw UpdateError.downloadTooLarge(url.lastPathComponent, limit: maximumBytes)
            }
            guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
                bytes.task.cancel()
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            let chunkSize = 64 * 1_024
            var chunk = Data()
            chunk.reserveCapacity(chunkSize)
            var received: Int64 = 0
            for try await byte in bytes {
                received += 1
                guard received <= maximumBytes else {
                    bytes.task.cancel()
                    throw UpdateError.downloadTooLarge(url.lastPathComponent, limit: maximumBytes)
                }
                chunk.append(byte)
                if chunk.count == chunkSize {
                    try handle.write(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            try handle.write(contentsOf: chunk)
            try handle.close()
            try FileManager.default.moveItem(at: partial, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private func applyValidatedUpdate(
        newBinary: URL,
        stagedMalibuApp: URL?,
        targetVersion: String,
        compatibilityManifest: CompatibilitySetManifest?,
        authorityMode: String? = nil,
        discoveryHead: SignedReleaseDiscoveryHead? = nil
    ) async throws {
        let lifecycleOperationID = "self-update:\(UUID().uuidString.lowercased())"
        var maintenanceLease: ProviderLifecycleLeaseRecord?
        var startupHandoffPrepared = false
        var updateLock: AutoUpdateLock?
        var previousContinuousBatching: AutoUpdateContinuousBatchingPreservationSnapshot?
        defer { withExtendedLifetime(updateLock) {} }
        let includeMalibuApp = compatibilityManifest?.malibuAppVersion != nil
        if replaceBinary == nil {
            updateLock = try markerStore.acquireLock()
            try fenceProviderReloadJobsIfLaunchdInstalled()
            if includeMalibuApp,
               try markerStore.preflightInstalledMalibuAppReplacement() != nil,
               stagedMalibuApp == nil {
                throw UpdateError.missingReleaseResource("signed Malibu.app")
            }
            previousContinuousBatching = try await currentContinuousBatchingPreservationSnapshot()
            maintenanceLease = try lifecycleLeaseStore.acquire(
                kind: .maintenance,
                operationID: lifecycleOperationID,
                duration: TimeInterval(compatibilityManifest?.maintenanceLeaseSeconds ?? 10 * 60)
            )
            _ = try lifecycleStateStore.transition(
                to: .updateInProgress,
                reasonCode: "signed_compatibility_set_validated",
                writer: .updater,
                compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                operationID: lifecycleOperationID
            )
        }
        defer {
            if let maintenanceLease, !startupHandoffPrepared {
                _ = try? lifecycleLeaseStore.clear(ifLeaseID: maintenanceLease.leaseID)
            }
        }
        if let drainBeforeReplace {
            try await drainBeforeReplace()
        }

        var pendingMarker: AutoUpdatePendingMarker?
        let current = replaceBinary == nil
            ? (currentBinaryURL?() ?? markerStore.resolveCanonicalInstallBinary(
                launchedExecutableURL: Bundle.main.executableURL
            ))
            : nil
        if replaceBinary == nil {
            guard let current else { throw UpdateError.currentBinaryUnknown }
            let updateID = UUID().uuidString.lowercased()
            let marker = try markerStore.preserveReleaseRollbackBackup(
                binaryURL: current,
                updateID: updateID,
                targetVersion: targetVersion,
                previousVersion: currentVersion,
                commitOwner: "self_update",
                targetCompatibilitySetID: compatibilityManifest?.compatibilitySetID,
                targetCompatibilitySetSHA256: compatibilityManifest?.envelopeSHA256,
                discoveryHeadSequence: discoveryHead?.releaseSequence,
                discoveryHeadSHA256: discoveryHead?.digest,
                updateAuthorityMode: authorityMode,
                readinessTimeoutSeconds: compatibilityManifest?.readinessTimeoutSeconds ?? 300,
                previousContinuousBatching: previousContinuousBatching,
                includeMalibuApp: includeMalibuApp
            )
            do {
                try markerStore.writePending(marker)
                pendingMarker = marker
            } catch {
                markerStore.removeRollbackBackups(marker)
                markerStore.clearPendingAndLock(target: nil)
                throw error
            }
        }

        let preEngineFingerprint = (replaceBinary == nil)
            ? current.flatMap {
                Self.engineReloadFingerprint(
                    installDirectory: $0.deletingLastPathComponent(),
                    homeDirectory: markerStore.homeDirectory
                )
            }
            : nil
        do {
            if let replaceBinary {
                try replaceBinary(newBinary)
            } else if let current {
                try markerStore.activateReleasePayload(
                    from: newBinary.deletingLastPathComponent(),
                    newBinary: newBinary,
                    to: current,
                    stagedMalibuApp: stagedMalibuApp,
                    rollbackMarker: pendingMarker,
                    includeMalibuApp: includeMalibuApp
                )
            }
        } catch {
            do {
                if replaceBinary == nil {
                    _ = try lifecycleStateStore.transition(
                        to: .rollbackInProgress,
                        reasonCode: "update_activation_failed",
                        writer: .updater,
                        compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                        operationID: lifecycleOperationID
                    )
                }
                try restoreAppliedUpdate(pendingMarker)
            } catch let rollbackError {
                throw UpdateError.activationFailedRollbackFailed(
                    update: String(describing: error),
                    rollback: String(describing: rollbackError)
                )
            }
            throw error
        }
        var preparedHandoffInputs: (providerID: String, targetSHA256: String)?
        if maintenanceLease != nil, let current {
            do {
                guard let providerID = providerID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !providerID.isEmpty else {
                    throw ProviderLifecycleLeaseError.invalidHandoffField("provider_id")
                }
                preparedHandoffInputs = (
                    providerID: providerID,
                    targetSHA256: try AutoUpdateMarkerStore.sha256(file: current)
                )
            } catch {
                try restoreAppliedUpdate(pendingMarker)
                throw error
            }
        }
        let needsEngineReload: Bool = {
            guard replaceBinary == nil, let current else { return true }
            let postEngineFingerprint = Self.engineReloadFingerprint(
                installDirectory: current.deletingLastPathComponent(),
                homeDirectory: markerStore.homeDirectory
            )
            return Self.shouldReloadEngineAfterActivation(
                preFingerprint: preEngineFingerprint,
                postFingerprint: postEngineFingerprint,
                homeDirectory: markerStore.homeDirectory
            )
        }()
        let preReloadedEngineForRestart = restartLaunchd == nil
            && replaceBinary == nil
            && Self.hasInstalledProviderLaunchdPlist()
            && needsEngineReload
        if preReloadedEngineForRestart {
            let leaseDuration = TimeInterval(max(60, compatibilityManifest?.maintenanceLeaseSeconds ?? 10 * 60))
            let readinessTimeout = compatibilityManifest?.readinessTimeoutSeconds ?? 300
            let lease = maintenanceLease
            let leaseStoreForRenewal = lifecycleLeaseStore
            let markerBox = PendingMarkerBox(pendingMarker)
            let storeForRenewal = markerStore
            let renewalTask: Task<Void, Never>? = (lease != nil || pendingMarker != nil) ? Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if Task.isCancelled { break }
                    if let activeLease = lease {
                        _ = try? leaseStoreForRenewal.renew(leaseID: activeLease.leaseID, duration: leaseDuration)
                    }
                    markerBox.extend(store: storeForRenewal, readinessTimeoutSeconds: readinessTimeout)
                }
            } : nil
            let homeDir = markerStore.homeDirectory
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Self.reloadRestoredEngineLaunchdIfNeeded(homeDirectory: homeDir)
                }.value
                renewalTask?.cancel()
                await renewalTask?.value
                if let lease {
                    _ = try? lifecycleLeaseStore.renew(leaseID: lease.leaseID, duration: leaseDuration)
                }
                if let latestMarker = markerBox.current() {
                    pendingMarker = try markerStore.extendPendingDeadline(
                        latestMarker,
                        readinessTimeoutSeconds: readinessTimeout
                    )
                }
            } catch let restartError {
                renewalTask?.cancel()
                await renewalTask?.value
                if let latestMarker = markerBox.current() {
                    pendingMarker = latestMarker
                }
                do {
                    _ = try lifecycleStateStore.transition(
                        to: .rollbackInProgress,
                        reasonCode: "updated_service_restart_failed",
                        writer: .updater,
                        compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                        operationID: lifecycleOperationID
                    )
                    try restoreAppliedUpdate(pendingMarker, reloadLaunchdJobs: rollbackReplacement == nil)
                    if let maintenanceLease {
                        _ = try? lifecycleLeaseStore.clear(ifLeaseID: maintenanceLease.leaseID)
                    }
                    startupHandoffPrepared = false
                } catch let rollbackError {
                    throw UpdateError.restartFailedRollbackFailed(
                        restart: String(describing: restartError),
                        rollback: String(describing: rollbackError)
                    )
                }
                throw UpdateError.restartFailedRollbackRestored(
                    restart: String(describing: restartError),
                    recoveryCommand: restartRecoveryCommand()
                )
            }
        }
        if let lease = maintenanceLease, let current, let preparedHandoffInputs {
            do {
                _ = try lifecycleLeaseStore.prepareStartupHandoff(
                    maintenanceLeaseID: lease.leaseID,
                    operationID: lifecycleOperationID,
                    providerID: preparedHandoffInputs.providerID,
                    serviceIdentity: Self.launchdLabel,
                    targetExecutablePath: current.path,
                    targetExecutableSHA256: preparedHandoffInputs.targetSHA256,
                    handoffDuration: 60,
                    startupLeaseDuration: TimeInterval(compatibilityManifest?.readinessTimeoutSeconds ?? 300)
                )
                startupHandoffPrepared = true
            } catch {
                try restoreAppliedUpdate(pendingMarker, reloadLaunchdJobs: preReloadedEngineForRestart)
                throw error
            }
        }
        if replaceBinary == nil, let current {
            await Self.evictStaleLocalStatusOwnerIfManaged(
                targetVersion: targetVersion,
                expectedExecutablePath: current.path
            )
        }
        do {
            if let restartLaunchd {
                try restartLaunchd()
            } else {
                try restartLaunchdIfInstalled(reloadEngine: !preReloadedEngineForRestart && needsEngineReload)
            }
        } catch let restartError {
            do {
                if replaceBinary == nil {
                    _ = try lifecycleStateStore.transition(
                        to: .rollbackInProgress,
                        reasonCode: "updated_service_restart_failed",
                        writer: .updater,
                        compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                        operationID: lifecycleOperationID
                    )
                }
                try restoreAppliedUpdate(pendingMarker, reloadLaunchdJobs: rollbackReplacement == nil)
                if let maintenanceLease {
                    _ = try? lifecycleLeaseStore.clear(ifLeaseID: maintenanceLease.leaseID)
                }
                startupHandoffPrepared = false
            } catch let rollbackError {
                throw UpdateError.restartFailedRollbackFailed(
                    restart: String(describing: restartError),
                    rollback: String(describing: rollbackError)
                )
            }

            throw UpdateError.restartFailedRollbackRestored(
                restart: String(describing: restartError),
                recoveryCommand: restartRecoveryCommand()
            )
        }
        let readiness = if let postRestartReadiness {
            (ready: await postRestartReadiness(), failureReason: nil as String?)
        } else {
            await Self.waitForLocalHealthIfManaged(
                targetVersion: targetVersion,
                expectedCompatibilitySetID: compatibilityManifest?.compatibilitySetID,
                expectedCompatibilitySetSHA256: compatibilityManifest?.envelopeSHA256,
                previousContinuousBatching: pendingMarker?.previousContinuousBatching,
                timeout: TimeInterval(compatibilityManifest?.readinessTimeoutSeconds ?? 90)
            )
        }
        let ready = readiness.ready
        guard ready else {
            let rollbackReasonCode = readiness.failureReason ?? "buyer_serving_readiness_timeout"
            do {
                if replaceBinary == nil {
                    _ = try lifecycleStateStore.transition(
                        to: .rollbackInProgress,
                        reasonCode: rollbackReasonCode,
                        writer: .updater,
                        compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                        operationID: lifecycleOperationID
                    )
                }
                try restoreAppliedUpdate(pendingMarker, reloadLaunchdJobs: true)
                if let maintenanceLease {
                    _ = try? lifecycleLeaseStore.clear(ifLeaseID: maintenanceLease.leaseID)
                }
                startupHandoffPrepared = false
            } catch let rollbackError {
                throw UpdateError.restartFailedRollbackFailed(
                    restart: "buyer-serving readiness timeout",
                    rollback: String(describing: rollbackError)
                )
            }
            throw UpdateError.restartFailedRollbackRestored(
                restart: rollbackReasonCode,
                recoveryCommand: restartRecoveryCommand()
            )
        }
        if let pendingMarker {
            try markerStore.completeSuccessfulUpdate(pendingMarker)
            try markerStore.finalizeSuccessfulUpdate(pendingMarker)
        }
        if replaceBinary == nil {
            _ = try lifecycleStateStore.transition(
                to: .servingBuyers,
                reasonCode: "updated_compatibility_set_locally_healthy",
                writer: .updater,
                compatibilitySetID: compatibilityManifest?.compatibilitySetID,
                operationID: lifecycleOperationID
            )
        }
    }

    private func restoreAppliedUpdate(
        _ pendingMarker: AutoUpdatePendingMarker?,
        reloadLaunchdJobs: Bool = false
    ) throws {
        if let rollbackReplacement {
            try rollbackReplacement()
            if reloadLaunchdJobs, let restartLaunchd {
                try restartLaunchd()
            }
            return
        }
        try fenceProviderReloadJobsIfLaunchdInstalled()
        guard let pendingMarker else {
            throw UpdateError.rollbackUnavailable
        }
        let home = markerStore.homeDirectory
        let shouldReloadEngineBeforeDeadlineBump = reloadLaunchdJobs && restartLaunchd == nil
        let restored = try markerStore.restoreBackupAwaitingPreviousReadiness(
            pendingMarker,
            beforeMarkAwaitingReadiness: {
                if shouldReloadEngineBeforeDeadlineBump {
                    try Self.reloadRestoredEngineLaunchdIfNeeded(homeDirectory: home)
                }
            }
        )
        if reloadLaunchdJobs {
            if let restartLaunchd {
                try restartLaunchd()
            } else {
                try restartLaunchdIfInstalled(reloadEngine: false)
            }
        }
        if restored.transactionState == nil {
            markerStore.clearPendingAndLock(target: nil)
            markerStore.removeRollbackBackups(pendingMarker)
        }
    }

    private static func waitForLocalHealthIfManaged(
        targetVersion: String,
        expectedCompatibilitySetID: String?,
        expectedCompatibilitySetSHA256: String?,
        previousContinuousBatching: AutoUpdateContinuousBatchingPreservationSnapshot?,
        timeout: TimeInterval = 90
    ) async -> (ready: Bool, failureReason: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let hasProviderPlist = [
            launchdLabel,
            legacyLaunchdLabel,
        ].contains { label in
            FileManager.default.fileExists(
                atPath: launchAgents.appendingPathComponent("\(label).plist").path
            )
        }
        guard hasProviderPlist else { return (previousContinuousBatching == nil, nil) }
        let config = try? ConfigLoader.load(cli: CLIOverrides())
        guard let port = config?.port else { return (false, nil) }
        let deadline = Date().addingTimeInterval(timeout)
        var consecutiveHealthySamples = 0
        var stableInstanceKey: String?
        var failureReason: String?
        while Date() < deadline {
            let status = try? await LocalStatusClient.fetch(port: port)
            if let instanceKey = localHealthyTargetInstanceKey(
                status,
                targetVersion: targetVersion,
                expectedCompatibilitySetID: expectedCompatibilitySetID,
                expectedCompatibilitySetSHA256: expectedCompatibilitySetSHA256,
                previousContinuousBatching: previousContinuousBatching
            ) {
                if stableInstanceKey == instanceKey {
                    consecutiveHealthySamples += 1
                } else {
                    stableInstanceKey = instanceKey
                    consecutiveHealthySamples = 1
                }
                if consecutiveHealthySamples >= localHealthRequiredConsecutiveSamples {
                    return (true, nil)
                }
            } else {
                if let reason = AutoUpdateContinuousBatchingPreservationGate.failureEventReason(
                    by: status,
                    previous: previousContinuousBatching
                ) {
                    failureReason = reason
                }
                stableInstanceKey = nil
                consecutiveHealthySamples = 0
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return (false, failureReason)
    }

    static func localHealthyTargetInstanceKey(
        _ status: [String: Any]?,
        targetVersion: String,
        expectedCompatibilitySetID: String?,
        expectedCompatibilitySetSHA256: String?,
        previousContinuousBatching: AutoUpdateContinuousBatchingPreservationSnapshot? = nil
    ) -> String? {
        guard let status,
              status["binary_version"] as? String == targetVersion,
              expectedCompatibilitySetID == nil
                || status["compatibility_set_id"] as? String == expectedCompatibilitySetID,
              expectedCompatibilitySetSHA256 == nil
                || status["compatibility_set_sha256"] as? String == expectedCompatibilitySetSHA256,
              let health = status["status"] as? String,
              ["ready", "busy", "degraded"].contains(health),
              let serviceInstance = status["service_instance"] as? [String: Any],
              let instanceID = serviceInstance["instance_id"] as? String,
              !instanceID.isEmpty,
              let pid = serviceInstance["pid"] as? Int,
              pid > 0
        else {
            return nil
        }
        guard AutoUpdateContinuousBatchingPreservationGate.isSatisfied(
            by: status,
            previous: previousContinuousBatching
        ) else {
            return nil
        }
        return "\(pid):\(instanceID)"
    }

    private func currentContinuousBatchingPreservationSnapshot() async throws -> AutoUpdateContinuousBatchingPreservationSnapshot? {
        guard replaceBinary == nil else {
            return nil
        }
        guard Self.providerLaunchAgentInstalled() else {
            return nil
        }
        let config = try ConfigLoader.load(cli: CLIOverrides())
        let status = try await LocalStatusClient.fetch(port: config.port)
        guard AutoUpdateContinuousBatchingPreservationGate.statusHasContinuousBatchingBlock(status) else {
            throw UpdateError.processFailed("local-continuous-batching-status", 1)
        }
        return AutoUpdateContinuousBatchingPreservationGate.protectedSnapshot(from: status)
    }

    private static func providerLaunchAgentInstalled() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return [
            launchdLabel,
            legacyLaunchdLabel,
        ].contains { label in
            FileManager.default.fileExists(
                atPath: launchAgents.appendingPathComponent("\(label).plist").path
            )
        }
    }

    static func staleLocalStatusOwnerPIDToTerminate(
        _ status: [String: Any]?,
        targetVersion: String,
        expectedExecutablePath: String,
        currentProcessID: pid_t,
        executablePath: (pid_t) -> String?
    ) -> pid_t? {
        guard let status,
              let binaryVersion = status["binary_version"] as? String,
              binaryVersion != targetVersion,
              let serviceInstance = status["service_instance"] as? [String: Any],
              serviceInstance["role"] as? String == "serve",
              let pid = serviceInstance["pid"] as? Int,
              pid > 0,
              pid != Int(currentProcessID),
              executablePath(pid_t(pid)) == expectedExecutablePath
        else {
            return nil
        }
        return pid_t(pid)
    }

    static func staleLocalStatusOwnerToTerminate(
        _ status: [String: Any]?,
        targetVersion: String,
        expectedExecutablePath: String,
        currentProcessID: pid_t,
        executablePath: (pid_t) -> String?,
        processStartMicroseconds: (pid_t) -> Int64?
    ) -> StaleLocalStatusOwner? {
        guard let pid = staleLocalStatusOwnerPIDToTerminate(
            status,
            targetVersion: targetVersion,
            expectedExecutablePath: expectedExecutablePath,
            currentProcessID: currentProcessID,
            executablePath: executablePath
        ),
              let processStart = processStartMicroseconds(pid),
              processStart > 0
        else {
            return nil
        }
        return StaleLocalStatusOwner(pid: pid, processStartMicroseconds: processStart)
    }

    static func evictStaleLocalStatusOwnerIfManaged(
        targetVersion: String,
        expectedExecutablePath: String,
        environment: ProviderLifecycleLeaseEnvironment = .live,
        terminate: @escaping @Sendable (pid_t, Int32) -> Int32 = { pid, signal in Darwin.kill(pid, signal) },
        fetchStatus: @escaping @Sendable (Int) async throws -> [String: Any] = { port in
            try await LocalStatusClient.fetch(port: port)
        },
        sleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        },
        evictionDeadlineNanoseconds: UInt64 = SelfUpdate.staleLocalStatusEvictionDeadlineNanoseconds
    ) async {
        let config = try? ConfigLoader.load(cli: CLIOverrides())
        guard let port = config?.port else { return }
        await runStaleLocalStatusEvictionWithDeadline(evictionDeadlineNanoseconds) {
            let status = try? await fetchStatus(port)
            _ = try? await evictStaleLocalStatusOwner(
                status,
                targetVersion: targetVersion,
                expectedExecutablePath: expectedExecutablePath,
                currentProcessID: environment.processID(),
                launchdServiceProcessID: environment.launchdServiceProcessID,
                executablePath: environment.executablePath,
                processStartMicroseconds: environment.processStartMicroseconds,
                refreshStatus: { try? await fetchStatus(port) },
                terminate: terminate,
                sleep: sleep
            )
        }
    }

    private static func runStaleLocalStatusEvictionWithDeadline(
        _ timeoutNanoseconds: UInt64,
        operation: @escaping @Sendable () async -> Void
    ) async {
        guard timeoutNanoseconds > 0 else { return }
        let completion = StaleLocalStatusEvictionCompletion()
        let operationTask = Task {
            await operation()
            completion.complete(.completed)
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                completion.complete(.timedOut)
            } catch {
                return
            }
        }
        _ = await completion.wait()
        operationTask.cancel()
        timeoutTask.cancel()
    }

    static func evictStaleLocalStatusOwner(
        _ status: [String: Any]?,
        targetVersion: String,
        expectedExecutablePath: String,
        currentProcessID: pid_t,
        launchdServiceProcessID: @escaping (String) -> pid_t?,
        executablePath: @escaping (pid_t) -> String?,
        processStartMicroseconds: @escaping (pid_t) -> Int64?,
        refreshStatus: @escaping () async -> [String: Any]?,
        terminate: (pid_t, Int32) -> Int32,
        sleep: @escaping (UInt64) async -> Void,
        terminationPolls: Int = 40,
        killPolls: Int = 12
    ) async throws -> pid_t? {
        guard let staleOwner = staleLocalStatusOwnerToTerminate(
            status,
            targetVersion: targetVersion,
            expectedExecutablePath: expectedExecutablePath,
            currentProcessID: currentProcessID,
            executablePath: executablePath,
            processStartMicroseconds: processStartMicroseconds
        ) else {
            return nil
        }
        guard let launchdServiceLabel = launchdManagedLabel(
            for: staleOwner,
            launchdServiceProcessID: launchdServiceProcessID
        ) else {
            return nil
        }

        guard !Task.isCancelled else { return nil }
        try signalStaleLocalStatusOwner(
            staleOwner,
            launchdServiceLabel: launchdServiceLabel,
            signal: SIGTERM,
            operation: "terminate stale provider status owner",
            expectedExecutablePath: expectedExecutablePath,
            launchdServiceProcessID: launchdServiceProcessID,
            executablePath: executablePath,
            processStartMicroseconds: processStartMicroseconds,
            terminate: terminate
        )
        if await waitForStaleLocalStatusOwnerExit(
            staleOwner,
            targetVersion: targetVersion,
            expectedExecutablePath: expectedExecutablePath,
            currentProcessID: currentProcessID,
            launchdServiceLabel: launchdServiceLabel,
            launchdServiceProcessID: launchdServiceProcessID,
            executablePath: executablePath,
            processStartMicroseconds: processStartMicroseconds,
            refreshStatus: refreshStatus,
            terminate: terminate,
            sleep: sleep,
            attempts: terminationPolls
        ) {
            return staleOwner.pid
        }

        guard !Task.isCancelled else { return nil }
        try signalStaleLocalStatusOwner(
            staleOwner,
            launchdServiceLabel: launchdServiceLabel,
            signal: SIGKILL,
            operation: "kill stale provider status owner",
            expectedExecutablePath: expectedExecutablePath,
            launchdServiceProcessID: launchdServiceProcessID,
            executablePath: executablePath,
            processStartMicroseconds: processStartMicroseconds,
            terminate: terminate
        )
        if await waitForStaleLocalStatusOwnerExit(
            staleOwner,
            targetVersion: targetVersion,
            expectedExecutablePath: expectedExecutablePath,
            currentProcessID: currentProcessID,
            launchdServiceLabel: launchdServiceLabel,
            launchdServiceProcessID: launchdServiceProcessID,
            executablePath: executablePath,
            processStartMicroseconds: processStartMicroseconds,
            refreshStatus: refreshStatus,
            terminate: terminate,
            sleep: sleep,
            attempts: killPolls
        ) {
            return staleOwner.pid
        }

        throw UpdateError.processFailed("kill stale provider status owner timeout", ETIMEDOUT)
    }

    private static func launchdManagedLabel(
        for owner: StaleLocalStatusOwner,
        launchdServiceProcessID: (String) -> pid_t?
    ) -> String? {
        [
            launchdLabel,
            legacyLaunchdLabel,
        ].first { label in
            launchdServiceProcessID(label) == owner.pid
        }
    }

    private static func signalStaleLocalStatusOwner(
        _ owner: StaleLocalStatusOwner,
        launchdServiceLabel: String,
        signal: Int32,
        operation: String,
        expectedExecutablePath: String,
        launchdServiceProcessID: (String) -> pid_t?,
        executablePath: (pid_t) -> String?,
        processStartMicroseconds: (pid_t) -> Int64?,
        terminate: (pid_t, Int32) -> Int32
    ) throws {
        guard launchdServiceProcessID(launchdServiceLabel) == owner.pid,
              executablePath(owner.pid) == expectedExecutablePath,
              processStartMicroseconds(owner.pid) == owner.processStartMicroseconds
        else {
            return
        }
        guard terminate(owner.pid, signal) == 0 || errno == ESRCH else {
            throw UpdateError.processFailed(operation, errno)
        }
    }

    private static func waitForStaleLocalStatusOwnerExit(
        _ owner: StaleLocalStatusOwner,
        targetVersion: String,
        expectedExecutablePath: String,
        currentProcessID: pid_t,
        launchdServiceLabel: String,
        launchdServiceProcessID: @escaping (String) -> pid_t?,
        executablePath: @escaping (pid_t) -> String?,
        processStartMicroseconds: @escaping (pid_t) -> Int64?,
        refreshStatus: @escaping () async -> [String: Any]?,
        terminate: (pid_t, Int32) -> Int32,
        sleep: @escaping (UInt64) async -> Void,
        attempts: Int
    ) async -> Bool {
        for _ in 0 ..< attempts {
            if launchdServiceProcessID(launchdServiceLabel) != owner.pid
                || executablePath(owner.pid) != expectedExecutablePath
                || processStartMicroseconds(owner.pid) != owner.processStartMicroseconds {
                return true
            }
            if terminate(owner.pid, 0) != 0 && errno == ESRCH {
                return true
            }
            if let refreshed = await refreshStatus(),
               staleLocalStatusOwnerToTerminate(
                refreshed,
                targetVersion: targetVersion,
                expectedExecutablePath: expectedExecutablePath,
                currentProcessID: currentProcessID,
                executablePath: executablePath,
                processStartMicroseconds: processStartMicroseconds
               ) != owner {
                return true
            }
            await sleep(250_000_000)
        }
        return false
    }

    static func hasInstalledProviderLaunchdPlist(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let launchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return [
            Self.launchdLabel,
            Self.legacyLaunchdLabel,
        ].contains { label in
            FileManager.default.fileExists(
                atPath: launchAgents.appendingPathComponent("\(label).plist").path
            )
        }
    }

    private func restartLaunchdIfInstalled(reloadEngine: Bool = true) throws {
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        guard Self.hasInstalledProviderLaunchdPlist(homeDirectory: homeDirectory) else {
            return
        }
        do {
            try Self.reloadCompatibilityLaunchdJobs(
                homeDirectory: homeDirectory,
                serviceLoaded: launchctlServiceLoaded,
                servicePresent: Self.launchctlServicePresent,
                loadedServiceLabels: Self.launchctlServiceLabels,
                runLaunchctl: { arguments, allowFailure in
                    _ = try Self.runLaunchctlCommand(
                        arguments: arguments,
                        allowFailure: allowFailure
                    )
                },
                reloadEngine: reloadEngine
            )
        } catch {
            throw LaunchdRestartFailure(
                error: error,
                recoveryCommand: Self.launchdRestartRecoveryCommand(homeDirectory: homeDirectory)
            )
        }
    }

    private func fenceProviderReloadJobsIfLaunchdInstalled() throws {
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        let launchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let hasProviderPlist = [
            Self.launchdLabel,
            Self.legacyLaunchdLabel,
        ].contains { label in
            FileManager.default.fileExists(
                atPath: launchAgents.appendingPathComponent("\(label).plist").path
            )
        }
        guard hasProviderPlist else {
            return
        }
        try Self.fenceProviderReloadLaunchdJobs(
            homeDirectory: homeDirectory,
            servicePresent: Self.launchctlServicePresent,
            loadedServiceLabels: Self.launchctlServiceLabels,
            runLaunchctl: { arguments, allowFailure in
                _ = try Self.runLaunchctlCommand(
                    arguments: arguments,
                    allowFailure: allowFailure
                )
            }
        )
    }

    private func restartRecoveryCommand() -> String {
        Self.launchdRestartRecoveryCommand()
    }

    private func runProcess(_ executable: String, arguments: [String], allowFailure: Bool = false) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        if !allowFailure, process.terminationStatus != 0 {
            throw UpdateError.processFailed(executable, process.terminationStatus)
        }
    }

    private func launchctlServiceLoaded(label: String) throws -> Bool {
        try Self.launchctlServiceLoadedOrThrow(label: label)
    }

    static func launchdReloadArguments(
        label: String,
        serviceLoaded: Bool,
        uid: uid_t = getuid(),
        plistPath: String
    ) -> [[String]] {
        let domain = "gui/\(uid)"
        if serviceLoaded {
            return [
                ["bootout", "\(domain)/\(label)"],
                ["bootstrap", domain, plistPath],
            ]
        }
        return [["bootstrap", domain, plistPath]]
    }

    private final class PendingMarkerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var marker: AutoUpdatePendingMarker?

        init(_ marker: AutoUpdatePendingMarker?) {
            self.marker = marker
        }

        func current() -> AutoUpdatePendingMarker? {
            lock.lock()
            defer { lock.unlock() }
            return marker
        }

        func extend(store: AutoUpdateMarkerStore, readinessTimeoutSeconds: Int) {
            lock.lock()
            let current = marker
            lock.unlock()
            guard let current,
                  let updated = try? store.extendPendingDeadline(
                      current,
                      readinessTimeoutSeconds: readinessTimeoutSeconds
                  ) else {
                return
            }
            lock.lock()
            marker = updated
            lock.unlock()
        }
    }

    static func engineSocketURL(homeDirectory: URL) -> URL {
        let launchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let providerPlist = launchAgents.appendingPathComponent("\(launchdLabel).plist")
        var socketURL = homeDirectory.appendingPathComponent("Library/Application Support/macprovider/engine/engine.sock")
        if let data = try? Data(contentsOf: providerPlist),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let args = plist["ProgramArguments"] as? [String],
           let idx = args.firstIndex(of: "--engine-socket"),
           idx + 1 < args.count {
            let raw = (args[idx + 1] as NSString).expandingTildeInPath
            if !raw.isEmpty {
                socketURL = URL(fileURLWithPath: raw)
            }
        }
        return socketURL
    }

    static func isEngineSocketReady(homeDirectory: URL) -> Bool {
        canConnectUnixSocket(path: engineSocketURL(homeDirectory: homeDirectory).path)
    }

    static func engineReloadFingerprint(
        installDirectory: URL,
        homeDirectory: URL
    ) -> String? {
        let fm = FileManager.default
        let markerStore = AutoUpdateMarkerStore(homeDirectory: homeDirectory, fileManager: fm)
        func fileDigestOrAbsent(_ url: URL) -> String? {
            guard fm.fileExists(atPath: url.path) else { return "absent" }
            return try? AutoUpdateMarkerStore.sha256(file: url)
        }
        let enginePlist = homeDirectory
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(engineLaunchdLabel).plist")
        guard let engineDigest = fileDigestOrAbsent(installDirectory.appendingPathComponent("malibu-engine")),
              let metallibDigest = fileDigestOrAbsent(installDirectory.appendingPathComponent("mlx.metallib")),
              let plistDigest = fileDigestOrAbsent(enginePlist),
              let entries = try? fm.contentsOfDirectory(
                  at: installDirectory,
                  includingPropertiesForKeys: nil,
                  options: []
              ) else {
            return nil
        }
        var lines = [
            "engine:\(engineDigest)",
            "metallib:\(metallibDigest)",
            "plist:\(plistDigest)",
        ]
        for bundle in entries.filter({ $0.lastPathComponent.hasSuffix(".bundle") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let digest = try? markerStore.releaseTreeSHA256(bundle) else {
                return nil
            }
            lines.append("bundle:\(bundle.lastPathComponent):\(digest)")
        }
        return lines.joined(separator: "\n")
    }

    static func shouldReloadEngineAfterActivation(
        preFingerprint: String?,
        postFingerprint: String?,
        homeDirectory: URL,
        serviceLoaded: (String) throws -> Bool = { try SelfUpdate.launchctlServiceLoadedOrThrow(label: $0) },
        socketReady: (URL) -> Bool = { SelfUpdate.isEngineSocketReady(homeDirectory: $0) }
    ) -> Bool {
        guard let preFingerprint, let postFingerprint, preFingerprint == postFingerprint else {
            return true
        }
        let enginePlist = homeDirectory
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(engineLaunchdLabel).plist")
        let loaded = (try? serviceLoaded(engineLaunchdLabel)) == true
        if !FileManager.default.fileExists(atPath: enginePlist.path) {
            // Stage A -> Stage A still requires cleanup if an orphan engine job remained loaded.
            return loaded
        }
        return !(loaded && socketReady(homeDirectory))
    }

    static func defaultWaitForEngineSocket(
        homeDirectory: URL,
        uid: uid_t = getuid(),
        timeoutSeconds: TimeInterval = 900,
        serviceLoaded: (String) throws -> Bool = { try SelfUpdate.launchctlServiceLoadedOrThrow(label: $0) }
    ) throws {
        let socketURL = engineSocketURL(homeDirectory: homeDirectory)
        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        while Date() < deadline {
            if canConnectUnixSocket(path: socketURL.path) {
                return
            }
            if (try? serviceLoaded(engineLaunchdLabel)) != true {
                throw UpdateError.processFailed("wait_for_engine_socket \(socketURL.path) (service_not_loaded)", 1)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if canConnectUnixSocket(path: socketURL.path) {
            return
        }
        throw UpdateError.processFailed("wait_for_engine_socket \(socketURL.path) (timeout)", 1)
    }

    private static func canConnectUnixSocket(path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
            return false
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        _ = path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, buf.count - 1)
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }

    static func bootstrapEngineLaunchdIfNeeded(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid(),
        serviceLoaded: (String) throws -> Bool = { try SelfUpdate.launchctlServiceLoadedOrThrow(label: $0) },
        servicePresent: (String) throws -> Bool = SelfUpdate.launchctlServicePresent,
        runLaunchctl: ([String], Bool) throws -> Void = { arguments, allowFailure in
            _ = try SelfUpdate.runLaunchctlCommand(arguments: arguments, allowFailure: allowFailure)
        }
    ) throws -> Bool {
        let enginePlist = homeDirectory
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(engineLaunchdLabel).plist")
        let domain = "gui/\(uid)"
        if FileManager.default.fileExists(atPath: enginePlist.path) {
            if try servicePresent(engineLaunchdLabel) {
                try fenceLaunchdServiceIfPresent(
                    label: engineLaunchdLabel,
                    uid: uid,
                    servicePresent: servicePresent,
                    runLaunchctl: runLaunchctl
                )
            } else if (try? serviceLoaded(engineLaunchdLabel)) == true {
                try runLaunchctl(["bootout", "\(domain)/\(engineLaunchdLabel)"], true)
            }
            try runLaunchctl(["bootstrap", domain, enginePlist.path], false)
            return true
        } else if (try? servicePresent(engineLaunchdLabel)) == true {
            try fenceLaunchdServiceIfPresent(
                label: engineLaunchdLabel,
                uid: uid,
                servicePresent: servicePresent,
                runLaunchctl: runLaunchctl
            )
        } else if (try? serviceLoaded(engineLaunchdLabel)) == true {
            try runLaunchctl(["bootout", "\(domain)/\(engineLaunchdLabel)"], true)
        }
        return false
    }

    static func waitForBootstrappedEngineSocket(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid(),
        serviceLoaded: (String) throws -> Bool = { try SelfUpdate.launchctlServiceLoadedOrThrow(label: $0) },
        waitForEngineSocket: ((URL, uid_t) throws -> Void)? = nil
    ) throws {
        if let waitForEngineSocket {
            try waitForEngineSocket(homeDirectory, uid)
        } else {
            try defaultWaitForEngineSocket(homeDirectory: homeDirectory, uid: uid, serviceLoaded: serviceLoaded)
        }
    }

    static func reloadRestoredEngineLaunchdIfNeeded(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid(),
        serviceLoaded: (String) throws -> Bool = { try SelfUpdate.launchctlServiceLoadedOrThrow(label: $0) },
        servicePresent: (String) throws -> Bool = SelfUpdate.launchctlServicePresent,
        runLaunchctl: ([String], Bool) throws -> Void = { arguments, allowFailure in
            _ = try SelfUpdate.runLaunchctlCommand(arguments: arguments, allowFailure: allowFailure)
        },
        waitForEngineSocket: ((URL, uid_t) throws -> Void)? = nil
    ) throws {
        if try bootstrapEngineLaunchdIfNeeded(
            homeDirectory: homeDirectory,
            uid: uid,
            serviceLoaded: serviceLoaded,
            servicePresent: servicePresent,
            runLaunchctl: runLaunchctl
        ) {
            try waitForBootstrappedEngineSocket(
                homeDirectory: homeDirectory,
                uid: uid,
                serviceLoaded: serviceLoaded,
                waitForEngineSocket: waitForEngineSocket
            )
        }
    }

    static func reloadCompatibilityLaunchdJobs(
        homeDirectory: URL,
        uid: uid_t = getuid(),
        serviceLoaded: (String) throws -> Bool,
        servicePresent: (String) throws -> Bool,
        loadedServiceLabels: () throws -> [String],
        runLaunchctl: ([String], Bool) throws -> Void,
        waitForEngineSocket: ((URL, uid_t) throws -> Void)? = nil,
        reloadEngine: Bool = true
    ) throws {
        let launchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let watchdogPlist = launchAgents.appendingPathComponent("\(watchdogLaunchdLabel).plist")
        let providerPlist = launchAgents.appendingPathComponent("\(launchdLabel).plist")
        let enginePlist = launchAgents.appendingPathComponent("\(engineLaunchdLabel).plist")
        let providerReloadPlist = launchAgents.appendingPathComponent(
            "\(providerReloadLaunchdLabel).plist"
        )
        let domain = "gui/\(uid)"
        try fenceProviderReloadLaunchdJobs(
            homeDirectory: homeDirectory,
            uid: uid,
            servicePresent: servicePresent,
            loadedServiceLabels: loadedServiceLabels,
            runLaunchctl: runLaunchctl
        )
        for plist in [watchdogPlist, providerPlist]
            where !FileManager.default.fileExists(atPath: plist.path) {
            throw UpdateError.missingReleaseResource(plist.lastPathComponent)
        }
        try writeProviderReloadLaunchAgent(
            to: providerReloadPlist,
            providerPlistPath: providerPlist.path,
            uid: uid
        )

        try fenceLaunchdServiceIfPresent(
            label: legacyWatchdogLaunchdLabel,
            uid: uid,
            servicePresent: servicePresent,
            runLaunchctl: runLaunchctl
        )
        // Reload the companion liveness watchdog synchronously while the provider is
        // still alive. The provider must be reloaded by an independent
        // one-shot launchd job because booting out its own service terminates
        // this process before it can issue the matching bootstrap.
        for arguments in launchdReloadArguments(
            label: watchdogLaunchdLabel,
            serviceLoaded: try serviceLoaded(watchdogLaunchdLabel),
            uid: uid,
            plistPath: watchdogPlist.path
        ) {
            do {
                try runLaunchctl(arguments, false)
            } catch {
                try? removeLaunchdHelperIfPresent(providerReloadPlist)
                throw error
            }
        }
        if reloadEngine {
            if FileManager.default.fileExists(atPath: enginePlist.path) {
                do {
                    if try servicePresent(engineLaunchdLabel) {
                        try fenceLaunchdServiceIfPresent(
                            label: engineLaunchdLabel,
                            uid: uid,
                            servicePresent: servicePresent,
                            runLaunchctl: runLaunchctl
                        )
                    } else if try serviceLoaded(engineLaunchdLabel) {
                        try runLaunchctl(["bootout", "\(domain)/\(engineLaunchdLabel)"], false)
                    }
                    try runLaunchctl(["bootstrap", domain, enginePlist.path], false)
                    if let waitForEngineSocket {
                        try waitForEngineSocket(homeDirectory, uid)
                    } else {
                        try defaultWaitForEngineSocket(homeDirectory: homeDirectory, uid: uid, serviceLoaded: serviceLoaded)
                    }
                } catch {
                    try? removeLaunchdHelperIfPresent(providerReloadPlist)
                    throw error
                }
            } else if try servicePresent(engineLaunchdLabel) {
                do {
                    try fenceLaunchdServiceIfPresent(
                        label: engineLaunchdLabel,
                        uid: uid,
                        servicePresent: servicePresent,
                        runLaunchctl: runLaunchctl
                    )
                } catch {
                    try? removeLaunchdHelperIfPresent(providerReloadPlist)
                    throw error
                }
            }
        }
        do {
            try runLaunchctl(["bootstrap", domain, providerReloadPlist.path], false)
        } catch let bootstrapError {
            do {
                try fenceProviderReloadLaunchdJobs(
                    homeDirectory: homeDirectory,
                    uid: uid,
                    servicePresent: servicePresent,
                    loadedServiceLabels: loadedServiceLabels,
                    runLaunchctl: runLaunchctl
                )
            } catch let cleanupError {
                throw UpdateError.launchdReloadHelperCleanupFailed(
                    bootstrap: String(describing: bootstrapError),
                    cleanup: String(describing: cleanupError)
                )
            }
            throw bootstrapError
        }
    }

    static func fenceLaunchdServiceIfPresent(
        label: String,
        uid: uid_t = getuid(),
        servicePresent: (String) throws -> Bool,
        runLaunchctl: ([String], Bool) throws -> Void,
        removalMaxChecks: Int = 100,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws {
        guard removalMaxChecks > 0 else {
            throw UpdateError.processFailed("launchd service absence check", EINVAL)
        }
        guard try servicePresent(label) else {
            return
        }
        let domain = "gui/\(uid)"
        try runLaunchctl(["bootout", "\(domain)/\(label)"], true)
        var absent = false
        for attempt in 0 ..< removalMaxChecks {
            if try !servicePresent(label) {
                absent = true
                break
            }
            if attempt + 1 < removalMaxChecks {
                sleep(0.1)
            }
        }
        guard absent else {
            throw UpdateError.processFailed("fence launchd service \(label)", EBUSY)
        }
    }

    static func fenceProviderReloadLaunchdJobs(
        homeDirectory: URL,
        uid: uid_t = getuid(),
        servicePresent: (String) throws -> Bool,
        loadedServiceLabels: () throws -> [String],
        runLaunchctl: ([String], Bool) throws -> Void,
        removalMaxChecks: Int = 100,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws {
        guard removalMaxChecks > 0 else {
            throw UpdateError.processFailed("provider reload helper absence check", EINVAL)
        }
        let domain = "gui/\(uid)"
        let loadedLabels = try loadedServiceLabels()
        let staleReloadLabels = loadedLabels.filter {
            $0 == providerReloadLaunchdLabel || isLegacyProviderReloadLabel($0)
        }
        var labelsToFence = staleReloadLabels
        if !labelsToFence.contains(providerReloadLaunchdLabel) {
            labelsToFence.append(providerReloadLaunchdLabel)
        }
        for label in labelsToFence {
            try runLaunchctl(
                ["bootout", "\(domain)/\(label)"],
                true
            )
            var absent = false
            for attempt in 0 ..< removalMaxChecks {
                if try !servicePresent(label) {
                    absent = true
                    break
                }
                if attempt + 1 < removalMaxChecks {
                    sleep(0.1)
                }
            }
            guard absent else {
                throw UpdateError.processFailed("fence provider reload launch agent", EBUSY)
            }
        }
        let launchAgents = homeDirectory.appendingPathComponent(
            "Library/LaunchAgents",
            isDirectory: true
        )
        try removeLaunchdHelperIfPresent(
            launchAgents.appendingPathComponent("\(providerReloadLaunchdLabel).plist")
        )
    }

    static func providerReloadLaunchAgentData(
        providerPlistPath: String,
        helperPlistPath: String,
        uid: uid_t = getuid(),
        launchctlPath: String = "/bin/launchctl",
        sleepPath: String = "/bin/sleep",
        commandSleepPath: String = "/bin/sleep",
        providerRemovalMaxChecks: Int = 100,
        commandTimeoutChecks: Int = 50,
        commandTerminateGraceChecks: Int = 5
    ) throws -> Data {
        guard providerRemovalMaxChecks > 0,
              commandTimeoutChecks > 0,
              commandTerminateGraceChecks > 0 else {
            throw UpdateError.processFailed("provider reload absence check", EINVAL)
        }
        let domain = "gui/\(uid)"
        let target = "\(domain)/\(launchdLabel)"
        let legacyTarget = "\(domain)/\(legacyLaunchdLabel)"
        let helperTarget = "\(domain)/\(providerReloadLaunchdLabel)"
        let launchctl = shellQuote(launchctlPath)
        let sleep = shellQuote(sleepPath)
        let commandSleep = shellQuote(commandSleepPath)
        let runBounded = """
        run_bounded() { \
        "$@" & command_pid=$!; command_check=0; \
        while /bin/kill -0 "$command_pid" >/dev/null 2>&1; do \
        if [ "$command_check" -ge \(commandTimeoutChecks) ]; then \
        /bin/kill -TERM "$command_pid" >/dev/null 2>&1 || true; grace_check=0; \
        while /bin/kill -0 "$command_pid" >/dev/null 2>&1 && [ "$grace_check" -lt \(commandTerminateGraceChecks) ]; do \
        \(commandSleep) 0.1; grace_check=$((grace_check + 1)); done; \
        /bin/kill -KILL "$command_pid" >/dev/null 2>&1 || true; \
        wait "$command_pid" >/dev/null 2>&1 || true; return 124; fi; \
        \(commandSleep) 0.1; command_check=$((command_check + 1)); done; \
        if wait "$command_pid"; then return 0; else return $?; fi; }
        """
        let waitForProviderRemoval = """
        wait_for_absence() { target="$1"; provider_absent=0; attempt=0; while [ "$attempt" -lt \(providerRemovalMaxChecks) ]; do \
        if output=$(run_bounded \(launchctl) print "$target" 2>&1); then status=0; else status=$?; fi; \
        if [ "$status" -eq 113 ]; then case "$output" in *"Could not find service"*) provider_absent=1; break ;; *) exit "$status" ;; esac; \
        elif [ "$status" -ne 0 ]; then exit "$status"; fi; \
        attempt=$((attempt + 1)); if [ "$attempt" -lt \(providerRemovalMaxChecks) ]; then \(sleep) 0.1; fi; \
        done; [ "$provider_absent" -eq 1 ] || exit 75; }
        bootout_and_wait_absent() { target="$1"; \
        if run_bounded \(launchctl) bootout "$target" >/dev/null 2>&1; then :; else status=$?; [ "$status" -ne 124 ] || exit "$status"; fi; \
        wait_for_absence "$target"; }
        """
        let script = [
            "set -eu",
            "cleanup() { /bin/rm -f \(shellQuote(helperPlistPath)) >/dev/null 2>&1 || true; }",
            "trap cleanup EXIT HUP INT TERM",
            runBounded,
            waitForProviderRemoval,
            "bootout_and_wait_absent \(shellQuote(legacyTarget))",
            "bootout_and_wait_absent \(shellQuote(target))",
            "run_bounded \(launchctl) bootstrap \(shellQuote(domain)) \(shellQuote(providerPlistPath))",
            "/bin/rm -f \(shellQuote(helperPlistPath))",
            "trap - EXIT HUP INT TERM",
            "if run_bounded \(launchctl) bootout \(shellQuote(helperTarget)) >/dev/null 2>&1; then :; else status=$?; [ \"$status\" -ne 124 ] || exit \"$status\"; fi",
        ].joined(separator: "; ")
        let propertyList: [String: Any] = [
            "Label": providerReloadLaunchdLabel,
            "ProgramArguments": ["/bin/sh", "-c", script],
            "RunAtLoad": true,
            "KeepAlive": false,
            "LaunchOnlyOnce": true,
            "ProcessType": "Background",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: propertyList,
            format: .xml,
            options: 0
        )
    }

    static func launchctlServiceLabels() throws -> [String] {
        let result = try runLaunchctlCommand(arguments: ["list"])
        guard result.terminationStatus == 0 else {
            throw UpdateError.processFailed("/bin/launchctl list", result.terminationStatus)
        }
        return launchctlServiceLabels(from: result.output)
    }

    static func launchctlServicePresent(label: String) throws -> Bool {
        let target = launchdServiceTarget(label: label)
        let result = try runLaunchctlCommand(arguments: ["print", target], allowFailure: true)
        if result.terminationStatus == 0 {
            return true
        }
        if result.terminationStatus == 113,
           result.output.contains("Could not find service") {
            return false
        }
        throw UpdateError.processFailed(
            "/bin/launchctl print \(target)",
            result.terminationStatus
        )
    }

    static func launchctlServiceLoaded(
        label: String,
        executablePath: String = "/bin/launchctl",
        timeout: TimeInterval = 5
    ) -> Bool {
        (try? launchctlServiceLoadedOrThrow(
            label: label,
            executablePath: executablePath,
            timeout: timeout
        )) == true
    }

    static func launchctlServiceLoadedOrThrow(
        label: String,
        executablePath: String = "/bin/launchctl",
        timeout: TimeInterval = 5
    ) throws -> Bool {
        let target = launchdServiceTarget(label: label)
        let result = try runLaunchctlCommand(
            arguments: ["print", target],
            allowFailure: true,
            executablePath: executablePath,
            timeout: timeout
        )
        if result.terminationStatus == 113,
           result.output.contains("Could not find service") {
            return false
        }
        guard result.terminationStatus == 0 else {
            throw UpdateError.processFailed(
                "\(executablePath) print \(target)",
                result.terminationStatus
            )
        }
        return !result.output.lowercased().contains("disabled = true")
    }

    static func runLaunchctlCommand(
        arguments: [String],
        allowFailure: Bool = false,
        executablePath: String = "/bin/launchctl",
        timeout: TimeInterval = 5,
        terminateGrace: TimeInterval = 0.5
    ) throws -> LaunchctlCommandResult {
        guard executablePath.hasPrefix("/"), timeout > 0, timeout.isFinite,
              terminateGrace >= 0, terminateGrace.isFinite else {
            throw UpdateError.processFailed("bounded launchctl runner arguments", EINVAL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let combinedOutput = Pipe()
        process.standardOutput = combinedOutput
        process.standardError = combinedOutput
        let termination = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in termination.signal() }
        try process.run()

        let accumulator = LaunchctlOutputAccumulator()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { drainGroup.leave() }
            let handle = combinedOutput.fileHandleForReading
            while true {
                do {
                    guard let chunk = try handle.read(upToCount: 64 * 1024),
                          !chunk.isEmpty else {
                        return
                    }
                    accumulator.append(chunk)
                } catch {
                    return
                }
            }
        }

        let timeoutMilliseconds = max(1, Int((timeout * 1_000).rounded(.up)))
        if termination.wait(timeout: .now() + .milliseconds(timeoutMilliseconds)) == .timedOut {
            process.terminate()
            let graceMilliseconds = max(1, Int((terminateGrace * 1_000).rounded(.up)))
            if termination.wait(timeout: .now() + .milliseconds(graceMilliseconds)) == .timedOut {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = termination.wait(timeout: .now() + .milliseconds(graceMilliseconds))
            }
            combinedOutput.fileHandleForReading.closeFile()
            _ = drainGroup.wait(timeout: .now() + .milliseconds(graceMilliseconds))
            throw UpdateError.processTimedOut(
                "\(executablePath) \(arguments.joined(separator: " "))",
                timeout
            )
        }

        if drainGroup.wait(timeout: .now() + .seconds(1)) == .timedOut {
            combinedOutput.fileHandleForReading.closeFile()
            throw UpdateError.processTimedOut(
                "\(executablePath) \(arguments.joined(separator: " ")) output drain",
                1
            )
        }
        let result = LaunchctlCommandResult(
            terminationStatus: process.terminationStatus,
            output: String(decoding: accumulator.snapshot(), as: UTF8.self)
        )
        if !allowFailure, result.terminationStatus != 0 {
            throw UpdateError.processFailed(
                "\(executablePath) \(arguments.joined(separator: " "))",
                result.terminationStatus
            )
        }
        return result
    }

    static func launchctlServiceLabels(from output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields.last != "Label" else { return nil }
            return String(fields.last!)
        }
    }

    static func isLegacyProviderReloadLabel(_ label: String) -> Bool {
        guard label.hasPrefix(legacyProviderReloadLaunchdLabelPrefix) else {
            return false
        }
        let suffix = label.dropFirst(legacyProviderReloadLaunchdLabelPrefix.count)
        let groups = suffix.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else {
            return false
        }
        return groups.joined().allSatisfy {
            ("0" ... "9").contains($0) || ("a" ... "f").contains($0)
        }
    }

    private static func writeProviderReloadLaunchAgent(
        to helperPlist: URL,
        providerPlistPath: String,
        uid: uid_t
    ) throws {
        let data = try providerReloadLaunchAgentData(
            providerPlistPath: providerPlistPath,
            helperPlistPath: helperPlist.path,
            uid: uid
        )
        let temporary = helperPlist.deletingLastPathComponent().appendingPathComponent(
            ".\(helperPlist.lastPathComponent).tmp-\(UUID().uuidString.lowercased())"
        )
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw UpdateError.processFailed("create provider reload launch agent", errno)
        }
        var descriptorOpen = true
        defer {
            if descriptorOpen {
                close(fd)
            }
            try? FileManager.default.removeItem(at: temporary)
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(
                    fd,
                    bytes.baseAddress!.advanced(by: offset),
                    bytes.count - offset
                )
                guard count > 0 else {
                    throw UpdateError.processFailed(
                        "write provider reload launch agent",
                        errno
                    )
                }
                offset += count
            }
        }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else {
            throw UpdateError.processFailed("sync provider reload launch agent", errno)
        }
        guard close(fd) == 0 else {
            descriptorOpen = false
            throw UpdateError.processFailed("close provider reload launch agent", errno)
        }
        descriptorOpen = false
        guard rename(temporary.path, helperPlist.path) == 0 else {
            throw UpdateError.processFailed("activate provider reload launch agent", errno)
        }
        let directoryFD = open(helperPlist.deletingLastPathComponent().path, O_RDONLY)
        if directoryFD >= 0 {
            _ = fsync(directoryFD)
            close(directoryFD)
        }
    }

    private static func removeLaunchdHelperIfPresent(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT {
            throw UpdateError.processFailed("remove provider reload launch agent", errno)
        }
    }

    static func launchdRestartRecoveryCommand(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid()
    ) -> String {
        let launchAgents = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let domain = "gui/\(uid)"
        return [watchdogLaunchdLabel, launchdLabel].map { label in
            let plist = launchAgents.appendingPathComponent("\(label).plist").path
            return "launchctl bootout \(domain)/\(label) || true; launchctl bootstrap \(domain) \(plist)"
        }.joined(separator: "; ")
    }

    private static func launchdServiceTarget(label: String = launchdLabel, uid: uid_t = getuid()) -> String {
        "gui/\(uid)/\(label)"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private func stageValidatedMalibuApp(
        from dmg: URL,
        in tempDirectory: URL,
        compatibilityManifest: CompatibilitySetManifest,
        newBinary: URL
    ) throws -> URL {
        let mountPoint = tempDirectory.appendingPathComponent("malibu-dmg", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mountPoint,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try runProcess(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-readonly", "-nobrowse", "-mountpoint", mountPoint.path, dmg.path]
        )
        defer {
            try? runProcess(
                "/usr/bin/hdiutil",
                arguments: ["detach", "-force", mountPoint.path],
                allowFailure: true
            )
        }

        let source = mountPoint.appendingPathComponent("Malibu.app", isDirectory: true)
        var sourceInfo = stat()
        guard lstat(source.path, &sourceInfo) == 0,
              (sourceInfo.st_mode & S_IFMT) == S_IFDIR,
              (sourceInfo.st_mode & S_IFMT) != S_IFLNK
        else {
            throw UpdateError.malibuBundleInvalid("dmg_missing_bundle")
        }
        let staged = tempDirectory.appendingPathComponent("Malibu.app", isDirectory: true)
        try runProcess("/usr/bin/ditto", arguments: [source.path, staged.path])
        try Self.validateStagedMalibuBundle(
            staged,
            compatibilityManifest: compatibilityManifest,
            newBinary: newBinary
        )
        try validateMalibuCodeIdentity(staged)
        try runProcess("/usr/bin/codesign", arguments: ["--verify", "--strict", "--deep", staged.path])
        try runProcess("/usr/bin/xcrun", arguments: ["stapler", "validate", staged.path])
        try runProcess("/usr/sbin/spctl", arguments: ["-a", "-t", "exec", staged.path])
        return staged
    }

    private func validateMalibuCodeIdentity(_ app: URL) throws {
        let teamID: String
        do {
            teamID = try currentSigningTeamID()
        } catch {
            throw UpdateError.malibuBundleInvalid("running_cli_team_id_unavailable")
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode
        else {
            throw UpdateError.malibuBundleInvalid("code_object_unavailable")
        }
        let requirementText = "identifier \"tech.malibu.app\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(
                staticCode,
                SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                requirement
              ) == errSecSuccess
        else {
            throw UpdateError.malibuBundleInvalid("signature_or_team_id_mismatch")
        }
    }

    private func validateStagedCLIIdentity(_ binary: URL) throws {
        try validateStagedBinaryIdentity(binary, identifier: "live.malibu.provider.cli")
    }

    private func validateStagedBinaryIdentity(_ binary: URL, identifier: String) throws {
        let teamID: String
        do {
            teamID = try currentSigningTeamID()
        } catch {
            throw UpdateError.stagedCLIIdentityInvalid("running_cli_team_id_unavailable")
        }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode
        else {
            throw UpdateError.stagedCLIIdentityInvalid("code_object_unavailable")
        }
        let requirementText = "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(
                  staticCode,
                  SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                  requirement
              ) == errSecSuccess
        else {
            throw UpdateError.stagedCLIIdentityInvalid("signature_identifier_or_team_id_mismatch")
        }
    }

    typealias CodeValidityChecker = (
        SecCode,
        SecCSFlags,
        SecRequirement?
    ) -> OSStatus
    typealias StaticCodeCopier = (
        SecCode,
        SecCSFlags,
        UnsafeMutablePointer<SecStaticCode?>
    ) -> OSStatus
    typealias SigningInformationCopier = (
        SecStaticCode,
        SecCSFlags,
        UnsafeMutablePointer<CFDictionary?>
    ) -> OSStatus

    static func signingTeamID(
        for currentCode: SecCode,
        checkValidity: CodeValidityChecker = { code, flags, requirement in
            SecCodeCheckValidity(code, flags, requirement)
        },
        copyStaticCode: StaticCodeCopier = { code, flags, staticCode in
            SecCodeCopyStaticCode(code, flags, staticCode)
        },
        copySigningInformation: SigningInformationCopier = { code, flags, information in
            SecCodeCopySigningInformation(code, flags, information)
        }
    ) throws -> String {
        guard checkValidity(
            currentCode,
            Self.currentCodeValidityFlags,
            nil
        ) == errSecSuccess else {
            throw UpdateError.stagedCLIIdentityInvalid("running_cli_signing_identity_invalid")
        }
        var currentStaticCode: SecStaticCode?
        guard copyStaticCode(currentCode, [], &currentStaticCode) == errSecSuccess,
              let currentStaticCode
        else {
            throw UpdateError.stagedCLIIdentityInvalid("running_cli_static_identity_unavailable")
        }
        var signingInfo: CFDictionary?
        guard copySigningInformation(
            currentStaticCode,
            Self.currentSigningInformationFlags,
            &signingInfo
        ) == errSecSuccess,
              let info = signingInfo as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              teamID.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil
        else {
            throw UpdateError.stagedCLIIdentityInvalid("running_cli_team_id_unavailable")
        }
        return teamID
    }

    private func currentSigningTeamID() throws -> String {
        var currentCode: SecCode?
        guard SecCodeCopySelf([], &currentCode) == errSecSuccess,
              let currentCode
        else {
            throw UpdateError.stagedCLIIdentityInvalid("running_cli_signing_identity_unavailable")
        }
        return try Self.signingTeamID(for: currentCode)
    }

    static func validateStagedMalibuBundleForTest(
        _ app: URL,
        compatibilityManifest: CompatibilitySetManifest,
        newBinary: URL
    ) throws {
        try validateStagedMalibuBundle(
            app,
            compatibilityManifest: compatibilityManifest,
            newBinary: newBinary
        )
    }

    private static func validateStagedMalibuBundle(
        _ app: URL,
        compatibilityManifest: CompatibilitySetManifest,
        newBinary: URL
    ) throws {
        var rootInfo = stat()
        guard lstat(app.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              (rootInfo.st_mode & S_IFMT) != S_IFLNK,
              rootInfo.st_uid == getuid(),
              (rootInfo.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else {
            throw UpdateError.malibuBundleInvalid("bundle_root_invalid")
        }
        let resolvedRoot = app.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        guard let enumerator = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) else {
            throw UpdateError.malibuBundleInvalid("bundle_enumeration_failed")
        }
        for case let entry as URL in enumerator {
            var info = stat()
            guard lstat(entry.path, &info) == 0,
                  info.st_uid == getuid(),
                  (info.st_mode & (S_IWGRP | S_IWOTH)) == 0
            else {
                throw UpdateError.malibuBundleInvalid("bundle_entry_invalid")
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                break
            case S_IFREG:
                guard info.st_nlink == 1 else {
                    throw UpdateError.malibuBundleInvalid("bundle_hardlink")
                }
            case S_IFLNK:
                guard entry.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPrefix) else {
                    throw UpdateError.malibuBundleInvalid("bundle_symlink_escape")
                }
            default:
                throw UpdateError.malibuBundleInvalid("bundle_entry_type")
            }
        }

        let infoURL = app.appendingPathComponent("Contents/Info.plist")
        guard let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: infoURL),
            format: nil
        ) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "tech.malibu.app",
              let expectedMalibuVersion = compatibilityManifest.malibuAppVersion,
              info["CFBundleShortVersionString"] as? String == expectedMalibuVersion
        else {
            throw UpdateError.malibuBundleInvalid("bundle_identity_or_version_mismatch")
        }
        let embeddedManifest = app.appendingPathComponent(
            "Contents/Resources/\(CompatibilitySetManifest.fileName)"
        )
        let payloadManifest = newBinary.deletingLastPathComponent()
            .appendingPathComponent(CompatibilitySetManifest.fileName)
        guard try Data(contentsOf: embeddedManifest) == Data(contentsOf: payloadManifest) else {
            throw UpdateError.malibuBundleInvalid("embedded_manifest_mismatch")
        }
        let embeddedCLI = app.appendingPathComponent("Contents/MacOS/macprovider-cli")
        guard try sha256(file: embeddedCLI) == sha256(file: newBinary) else {
            throw UpdateError.malibuBundleInvalid("embedded_cli_mismatch")
        }
        let embeddedEngine = app.appendingPathComponent("Contents/MacOS/malibu-engine")
        if compatibilityManifest.includesMalibuEngine {
            let stagedEngine = newBinary.deletingLastPathComponent().appendingPathComponent("malibu-engine")
            guard FileManager.default.fileExists(atPath: embeddedEngine.path),
                  FileManager.default.fileExists(atPath: stagedEngine.path),
                  try sha256(file: embeddedEngine) == sha256(file: stagedEngine)
            else {
                throw UpdateError.malibuBundleInvalid("embedded_engine_mismatch")
            }
        } else if FileManager.default.fileExists(atPath: embeddedEngine.path) {
            throw UpdateError.malibuBundleInvalid("embedded_engine_unexpected")
        }
    }

    private func validateDownloadURL(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            throw UpdateError.untrustedDownloadURL(url.absoluteString)
        }
        if releaseMirrorEnabled,
           host == Self.releaseMirrorHost,
           url.port == nil,
           url.path.hasPrefix(Self.releaseMirrorPathPrefix),
           !url.path.contains("/../")
        {
            return
        }
        guard host == "github.com" || host.hasSuffix(".github.com") || host == "objects.githubusercontent.com" else {
            throw UpdateError.untrustedDownloadURL(url.absoluteString)
        }
    }

    private func validateReleaseAPIURL(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), host == "api.github.com" else {
            throw UpdateError.untrustedReleaseAPIURL(url.absoluteString)
        }
    }

    private func validateTarball(_ url: URL) throws {
        let listing = try processOutput("/usr/bin/tar", arguments: ["-tzf", url.path])
        let verboseListing = try processOutput("/usr/bin/tar", arguments: ["-tvzf", url.path])
        for line in verboseListing.split(separator: "\n") {
            guard let type = line.utf8.first, type == 0x2D || type == 0x64 else {
                throw UpdateError.unsafeArchiveEntry(String(line))
            }
        }
        var normalizedEntries = Set<String>()
        for rawEntry in listing.split(separator: "\n").map(String.init) {
            let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            if entry.hasPrefix("/") || entry == ".." || entry.hasPrefix("../") || entry.contains("/../") {
                throw UpdateError.unsafeArchiveEntry(entry)
            }
            let normalized = (entry as NSString).standardizingPath
            guard normalized != ".", !normalized.hasPrefix("../"), normalized != "..",
                  normalizedEntries.insert(normalized).inserted
            else {
                throw UpdateError.unsafeArchiveEntry(entry)
            }
        }
    }

    static func validateExtractedTreeForTest(_ root: URL) throws {
        try validateExtractedTree(root)
    }

    static func validatedAcceptanceAssetNames(in directory: URL) throws -> [String] {
        let canonical = directory.standardizedFileURL
        guard canonical.path.hasPrefix("/"),
              canonical.resolvingSymlinksInPath().standardizedFileURL.path == canonical.path
        else {
            throw UpdateError.unsafeAcceptanceDirectory("path_not_canonical")
        }
        var rootInfo = stat()
        guard lstat(canonical.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              (rootInfo.st_mode & S_IFMT) != S_IFLNK,
              rootInfo.st_uid == getuid(),
              (rootInfo.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else {
            throw UpdateError.unsafeAcceptanceDirectory("directory_permissions_or_owner")
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: canonical,
            includingPropertiesForKeys: nil
        )
        guard !entries.isEmpty, entries.count <= 64 else {
            throw UpdateError.unsafeAcceptanceDirectory("asset_count")
        }
        var names: [String] = []
        var totalBytes: Int64 = 0
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.range(
                of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,255}$"#,
                options: .regularExpression
            ) != nil else {
                throw UpdateError.unsafeAcceptanceDirectory("asset_name")
            }
            var info = stat()
            guard lstat(entry.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_mode & S_IFMT) != S_IFLNK,
                  info.st_uid == getuid(),
                  info.st_nlink == 1,
                  (info.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                  info.st_size >= 0
            else {
                throw UpdateError.unsafeAcceptanceDirectory("asset_permissions_or_type")
            }
            guard totalBytes <= 8 * 1_024 * 1_024 * 1_024 - info.st_size else {
                throw UpdateError.unsafeAcceptanceDirectory("asset_bytes")
            }
            totalBytes += info.st_size
            names.append(name)
        }
        return names.sorted()
    }

    private static func validateExtractedTree(_ root: URL) throws {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw UpdateError.unsafeArchiveEntry(root.path)
        }
        for case let entry as URL in enumerator {
            var info = stat()
            guard lstat(entry.path, &info) == 0,
                  info.st_uid == getuid(),
                  (info.st_mode & (S_IWGRP | S_IWOTH)) == 0
            else { throw UpdateError.unsafeArchiveEntry(entry.path) }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else {
                throw UpdateError.unsafeArchiveEntry(entry.path)
            }
            if type == S_IFREG, info.st_nlink != 1 {
                throw UpdateError.unsafeArchiveEntry(entry.path)
            }
        }
    }

    private func validateFreeSpace(
        for directory: URL,
        requiredForKnownTarballAt tarball: URL?,
        minimum: Int64 = 512 * 1024 * 1024
    ) throws {
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let tarballSize = tarball.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value } ?? 0
        let required = max(minimum, tarballSize * 3)
        guard free >= required else {
            throw UpdateError.insufficientDiskSpace(required: required, available: free)
        }
    }

    private func verifyChecksumSignature(checksumsURL: URL, signatureURL: URL, tempDir _: URL) throws {
        let checksums: Data
        do {
            checksums = try Data(contentsOf: checksumsURL)
        } catch {
            throw UpdateError.checksumSignatureInvalid
        }
        try verifyReleaseSignature(
            payload: checksums,
            signatureURL: signatureURL,
            publicKeyPEM: Self.checksumPublicKeyPEM,
            signatureEncoding: .der,
            failure: .checksumSignatureInvalid
        )
    }

    private func verifyReleaseSignature(
        payload: Data,
        signatureURL: URL,
        publicKeyPEM: String,
        signatureEncoding: ReleaseSignatureEncoding,
        failure: UpdateError
    ) throws {
        do {
            let publicKey = try P256.Signing.PublicKey(pemRepresentation: publicKeyPEM)
            let signatureBytes: Data
            switch signatureEncoding {
            case .der:
                signatureBytes = try Data(contentsOf: signatureURL)
            case .canonicalBase64DER:
                let encodedWithNewline = try Data(contentsOf: signatureURL)
                guard encodedWithNewline.last == 0x0a else { throw failure }
                let encoded = Data(encodedWithNewline.dropLast())
                guard !encoded.isEmpty,
                      !encoded.contains(0x0a),
                      let decoded = Data(base64Encoded: encoded),
                      decoded.count >= 64,
                      decoded.count <= 80,
                      Data(decoded.base64EncodedString().utf8) == encoded
                else { throw failure }
                signatureBytes = decoded
            }
            let signature = try P256.Signing.ECDSASignature(derRepresentation: signatureBytes)
            let digest = SHA256.hash(data: payload)
            guard publicKey.isValidSignature(signature, for: digest) else { throw failure }
        } catch {
            throw failure
        }
    }

    private func processOutput(_ executable: String, arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.processFailed(executable, process.terminationStatus)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    static func compareSemver(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 }
        for index in 0 ..< max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    static func validateReleaseTag(_ tag: String) throws -> String {
        guard tag.range(of: #"^v?[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
            throw UpdateError.invalidReleaseVersion(tag)
        }
        do {
            return try AutoUpdateRecommendation.validate(tag).normalized
        } catch {
            throw UpdateError.invalidReleaseVersion(tag)
        }
    }

    static func requireStagedBinaryVersion(_ output: String, targetVersion: String) throws {
        let exact = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged: String
        do {
            staged = try validateReleaseTag(exact)
        } catch {
            throw UpdateError.stagedVersionMismatch(expected: targetVersion, actual: exact)
        }
        guard staged == targetVersion else {
            throw UpdateError.stagedVersionMismatch(expected: targetVersion, actual: staged)
        }
    }

    static func requireAcceptanceProviderVersion(current: String, target: String) throws {
        let normalizedCurrent = try validateReleaseTag(current)
        let normalizedTarget = try validateReleaseTag(target)
        guard compareSemver(normalizedCurrent, normalizedTarget) != .orderedDescending else {
            throw UpdateError.acceptanceProviderDowngrade(
                current: normalizedCurrent,
                target: normalizedTarget
            )
        }
    }

    private static func expectedSHA256(for filename: String, in text: String) throws -> String {
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if parts.count >= 2, parts[1] == filename, parts[0].range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil {
                return parts[0]
            }
        }
        throw UpdateError.checksumMissing(filename)
    }

    private static func sha256(file: URL) throws -> String {
        let data = try Data(contentsOf: file)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func findBinary(in directory: URL) throws -> URL {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isExecutableKey]) else {
            throw UpdateError.missingExtractedBinary
        }
        var matches: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "macprovider-cli" {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isExecutableKey])
            if values.isSymbolicLink == false, values.isRegularFile == true, values.isExecutable == true {
                matches.append(url)
            }
        }
        guard matches.count == 1, let match = matches.first else {
            throw UpdateError.missingExtractedBinary
        }
        return match
    }
}

struct ProviderReleasePayloadTransaction {
    let currentBinary: URL
    let installDirectory: URL
    let backupDirectory: URL
    let markerStore: AutoUpdateMarkerStore
    private let fileManager: FileManager

    init(
        currentBinary: URL,
        markerStore: AutoUpdateMarkerStore,
        fileManager: FileManager = .default
    ) throws {
        self.currentBinary = currentBinary
        installDirectory = currentBinary.deletingLastPathComponent()
        backupDirectory = installDirectory.appendingPathComponent(
            ".macprovider-cli.manual-rollback-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        self.markerStore = markerStore
        self.fileManager = fileManager

        try markerStore.validateTrustedBinaryDirectory(installDirectory)
        try fileManager.createDirectory(
            at: backupDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            let currentEntries = try Self.ownedEntries(in: installDirectory, fileManager: fileManager)
            guard currentEntries.contains(where: { $0.standardizedFileURL == currentBinary.standardizedFileURL }) else {
                throw UpdateError.missingReleaseResource("installed macprovider-cli")
            }
            for entry in currentEntries {
                try fileManager.copyItem(
                    at: entry,
                    to: backupDirectory.appendingPathComponent(entry.lastPathComponent, isDirectory: entry.hasDirectoryPath)
                )
            }
        } catch {
            try? fileManager.removeItem(at: backupDirectory)
            throw error
        }
    }

    static func validateReleasePayload(
        at payloadDirectory: URL,
        newBinary: URL,
        fileManager: FileManager = .default
    ) throws {
        _ = try validatedPayloadEntries(
            in: payloadDirectory,
            newBinary: newBinary,
            fileManager: fileManager
        )
    }

    func activate(from payloadDirectory: URL, newBinary: URL) throws {
        let entries = try Self.validatedPayloadEntries(
            in: payloadDirectory,
            newBinary: newBinary,
            fileManager: fileManager
        )

        let stagingDirectory = installDirectory.appendingPathComponent(
            ".macprovider-cli.activation-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: stagingDirectory) }

        for entry in entries {
            try fileManager.copyItem(
                at: entry,
                to: stagingDirectory.appendingPathComponent(entry.lastPathComponent, isDirectory: entry.hasDirectoryPath)
            )
        }

        try removeCurrentResources()
        for entry in try Self.ownedEntries(in: stagingDirectory, fileManager: fileManager)
            where entry.lastPathComponent != "macprovider-cli"
        {
            let destination = installDirectory.appendingPathComponent(entry.lastPathComponent, isDirectory: entry.hasDirectoryPath)
            if entry.lastPathComponent == "malibu-engine" {
                try markerStore.atomicCopyNoFollow(from: entry, to: destination, mode: 0o755)
            } else {
                try fileManager.moveItem(
                    at: entry,
                    to: destination
                )
            }
        }
        try markerStore.atomicCopyNoFollow(
            from: stagingDirectory.appendingPathComponent("macprovider-cli"),
            to: currentBinary,
            mode: 0o755
        )
    }

    func restore() throws {
        try removeCurrentResources()
        let backupEntries = try Self.ownedEntries(in: backupDirectory, fileManager: fileManager)
        for entry in backupEntries where entry.lastPathComponent != "macprovider-cli" {
            let destination = installDirectory.appendingPathComponent(entry.lastPathComponent, isDirectory: entry.hasDirectoryPath)
            if entry.lastPathComponent == "malibu-engine" {
                try markerStore.atomicCopyNoFollow(from: entry, to: destination, mode: 0o755)
            } else {
                try fileManager.copyItem(
                    at: entry,
                    to: destination
                )
            }
        }
        let backupBinary = backupDirectory.appendingPathComponent("macprovider-cli")
        guard fileManager.fileExists(atPath: backupBinary.path) else {
            throw UpdateError.missingReleaseResource("rollback macprovider-cli")
        }
        let attributes = try fileManager.attributesOfItem(atPath: backupBinary.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        try markerStore.atomicCopyNoFollow(from: backupBinary, to: currentBinary, mode: mode)
    }

    func cleanup() {
        try? fileManager.removeItem(at: backupDirectory)
    }

    private func removeCurrentResources() throws {
        for entry in try Self.ownedEntries(in: installDirectory, fileManager: fileManager)
            where entry.lastPathComponent != "macprovider-cli"
        {
            try fileManager.removeItem(at: entry)
        }
    }

    private static func validatedPayloadEntries(
        in directory: URL,
        newBinary: URL,
        fileManager: FileManager
    ) throws -> [URL] {
        let entries = try ownedEntries(in: directory, fileManager: fileManager)
        guard entries.contains(where: { $0.standardizedFileURL == newBinary.standardizedFileURL }) else {
            throw UpdateError.missingReleaseResource("macprovider-cli")
        }
        guard entries.contains(where: { $0.lastPathComponent == "mlx.metallib" }) else {
            throw UpdateError.missingReleaseResource("mlx.metallib")
        }
        guard entries.contains(where: { $0.lastPathComponent == CompatibilitySetManifest.fileName }) else {
            throw UpdateError.missingReleaseResource(CompatibilitySetManifest.fileName)
        }
        guard let localArtifacts = entries.first(where: {
            $0.lastPathComponent == CompatibilitySetManifest.localArtifactDirectoryName
        }) else {
            throw UpdateError.missingReleaseResource(CompatibilitySetManifest.localArtifactDirectoryName)
        }
        guard entries.contains(where: { $0.pathExtension == "bundle" }) else {
            throw UpdateError.missingReleaseResource("SwiftPM resource bundle")
        }
        guard let catalogDirectory = entries.first(where: { $0.lastPathComponent == "catalog-release" }) else {
            throw UpdateError.missingReleaseResource("catalog-release")
        }
        for requiredName in [
            "release.json",
            "trusted-keys.json",
            "tier2-catalog.json",
            "autotune-candidates.json",
            "autotune-candidates.json.sig",
            "demand-rank.json",
            "demand-rank.json.sig",
            "rate-card.json",
            "rate-card.json.sig",
        ] {
            let requiredURL = catalogDirectory.appendingPathComponent(requiredName)
            let values = try requiredURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw UpdateError.missingReleaseResource("catalog-release/\(requiredName)")
            }
        }
        let stageALocalArtifacts = Set([
            "install.sh",
            "provider-launch-agent.plist.template",
            "updater-rollback.json",
            "watchdog-launch-agent.plist.template",
            "watchdog.sh",
        ])
        let stageBLocalArtifacts = stageALocalArtifacts.union(["engine-launch-agent.plist.template"])
        let actualLocalArtifacts = try Set(fileManager.contentsOfDirectory(atPath: localArtifacts.path))
        let hasEngineBinary = entries.contains(where: { $0.lastPathComponent == "malibu-engine" })
        let manifestURL = directory.appendingPathComponent(CompatibilitySetManifest.fileName)
        let manifestDeclaresEngine: Bool = {
            guard let data = try? Data(contentsOf: manifestURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let signed = obj["signed"] as? [String: Any],
                  let components = signed["components"] as? [String: Any]
            else { return false }
            return components["malibu_engine"] != nil
        }()
        let isStageB = actualLocalArtifacts == stageBLocalArtifacts
        guard (actualLocalArtifacts == stageALocalArtifacts && !hasEngineBinary && !manifestDeclaresEngine)
                || (isStageB && hasEngineBinary && manifestDeclaresEngine)
        else {
            throw UpdateError.missingReleaseResource("compatibility-set-local members")
        }
        return entries
    }

    private static func ownedEntries(in directory: URL, fileManager: FileManager) throws -> [URL] {
        try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).filter { entry in
            let name = entry.lastPathComponent
            guard name == "macprovider-cli"
                    || name == "malibu-engine"
                    || name == "mlx.metallib"
                    || name == "THIRD-PARTY-NOTICES.txt"
                    || name == CompatibilitySetManifest.fileName
                    || name == CompatibilitySetManifest.localArtifactDirectoryName
                    || name == "catalog-release"
                    || entry.pathExtension == "bundle"
            else {
                return false
            }
            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true
            else {
                return false
            }
            if entry.pathExtension == "bundle"
                || name == "catalog-release"
                || name == CompatibilitySetManifest.localArtifactDirectoryName
            {
                return values.isDirectory == true
            }
            return values.isRegularFile == true
        }
    }
}

struct PreparedSelfUpdate {
    let tempDir: URL
    let newBinary: URL
    let stagedMalibuApp: URL?
    let signedPolicy: GitHubSignedPolicy?
    let compatibilityManifest: CompatibilitySetManifest
    let artifactIndexSHA256: String

    func cleanup() {
        try? FileManager.default.removeItem(at: tempDir)
    }
}

struct GitHubRelease: Decodable {
    let tagName: String
    let assets: [GitHubAsset]
    let body: String?
    let signedPolicy: GitHubSignedPolicy?
    let isDraft: Bool?
    let isPrerelease: Bool?
    let isImmutable: Bool?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
        case body
        case isDraft = "draft"
        case isPrerelease = "prerelease"
        case isImmutable = "immutable"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try container.decode(String.self, forKey: .tagName)
        assets = try container.decode([GitHubAsset].self, forKey: .assets)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        isDraft = try container.decodeIfPresent(Bool.self, forKey: .isDraft)
        isPrerelease = try container.decodeIfPresent(Bool.self, forKey: .isPrerelease)
        isImmutable = try container.decodeIfPresent(Bool.self, forKey: .isImmutable)
        // Release JSON/body metadata is not covered by checksums.txt.sig.
        // Persisting policy from those unsigned fields would let a tampered
        // release response change local trust state before signature proof.
        // Keep the decoded shape for future signed-policy plumbing, but drop
        // unsigned metadata on read.
        signedPolicy = nil
    }
}

struct GitHubSignedPolicy: Equatable {
    let minimum: String?
    let revoked: [String]
}

struct GitHubAsset: Decodable {
    let name: String
    let browserDownloadURL: URL

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

/// Redirect policy for every untrusted release read (#2036): a request that
/// started on HTTPS may only be redirected over HTTPS on the default port, to
/// its own host or to a release download host (GitHub, its asset CDN, and the
/// Malibu mirror when the mirror is in use). Release hosts are untrusted
/// transport; a redirect must not turn them into a probe of other endpoints.
final class ReleaseRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    static let withMirror = ReleaseRedirectPolicy(mirrorAllowed: true)
    static let withoutMirror = ReleaseRedirectPolicy(mirrorAllowed: false)

    let mirrorAllowed: Bool

    init(mirrorAllowed: Bool) {
        self.mirrorAllowed = mirrorAllowed
    }

    static func allows(from original: URL, to target: URL?, mirrorAllowed: Bool) -> Bool {
        guard original.scheme?.lowercased() == "https" else { return true }
        guard let target,
              target.scheme?.lowercased() == "https",
              target.port == nil || target.port == 443,
              let host = target.host?.lowercased()
        else {
            return false
        }
        return host == original.host?.lowercased()
            || host == "github.com"
            || host.hasSuffix(".github.com")
            || host.hasSuffix(".githubusercontent.com")
            || (mirrorAllowed && host == SelfUpdate.releaseMirrorHost)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url,
              Self.allows(from: original, to: request.url, mirrorAllowed: mirrorAllowed)
        else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum UpdateError: Error, CustomStringConvertible {
    case invalidURL(String)
    case httpStatus(Int)
    case releaseNotFound
    case missingAsset
    case invalidReleaseVersion(String)
    case stagedVersionMismatch(expected: String, actual: String)
    case checksumMissing(String)
    case checksumMismatch(expected: String, actual: String)
    case checksumSignatureInvalid
    case acceptanceMetadataSignatureInvalid
    case acceptanceMetadataInvalid(String)
    case missingExtractedBinary
    case currentBinaryUnknown
    case processFailed(String, Int32)
    case processTimedOut(String, TimeInterval)
    case renameFailed(Int32)
    case untrustedDownloadURL(String)
    case downloadTooLarge(String, limit: Int64)
    case untrustedReleaseAPIURL(String)
    case unsafeArchiveEntry(String)
    case insufficientDiskSpace(required: Int64, available: Int64)
    case missingReleaseResource(String)
    case malibuBundleInvalid(String)
    case compatibilityManifestInvalid(String)
    case compatibilityManifestVersionMismatch(expected: String, actual: String)
    case compatibilityArtifactIndexInvalid(String)
    case discoveryHeadInvalid(String)
    case discoveryHeadReplay
    case discoveryHeadEquivocation
    case discoveryHeadExpired
    case gitHubRateLimited(resetAt: Date?)
    case targetRevokedOrBelowMinimum
    case unsafeAcceptanceDirectory(String)
    case acceptanceCandidateNotNewer(current: String, target: String)
    case acceptanceProviderDowngrade(current: String, target: String)
    case stagedCLIIdentityInvalid(String)
    case rollbackUnavailable
    case activationFailedRollbackFailed(update: String, rollback: String)
    case restartFailedRollbackRestored(restart: String, recoveryCommand: String)
    case restartFailedRollbackFailed(restart: String, rollback: String)
    case launchdReloadHelperCleanupFailed(bootstrap: String, cleanup: String)

    var description: String {
        switch self {
        case .invalidURL(let url):
            return "Invalid release API URL: \(url)"
        case .httpStatus(let status):
            return "GitHub API returned HTTP \(status)"
        case .releaseNotFound:
            return "GitHub release tag not found"
        case .missingAsset:
            return "Release is missing the canonical tag-bound darwin-arm64 tarball, Malibu DMG, compatibility artifact index, checksums.txt, or checksums.txt.sig"
        case .invalidReleaseVersion(let version):
            return "Release tag is not strict semantic version: \(version)"
        case let .stagedVersionMismatch(expected, actual):
            return "Signed release payload version mismatch: expected \(expected), staged binary reported \(actual)"
        case .checksumMissing(let filename):
            return "checksums.txt does not contain \(filename)"
        case let .checksumMismatch(expected, actual):
            return "Checksum mismatch: expected \(expected), got \(actual)"
        case .checksumSignatureInvalid:
            return "checksums.txt signature verification failed"
        case .acceptanceMetadataSignatureInvalid:
            return "Acceptance-candidate metadata signature verification failed"
        case .acceptanceMetadataInvalid(let reason):
            return "Acceptance-candidate metadata is invalid: \(reason)"
        case .missingExtractedBinary:
            return "Downloaded archive does not contain macprovider-cli"
        case .currentBinaryUnknown:
            return "Unable to locate the running binary path"
        case let .processFailed(executable, status):
            return "\(executable) exited with status \(status)"
        case let .processTimedOut(executable, timeout):
            return "\(executable) timed out after \(timeout) seconds"
        case .renameFailed(let errnoValue):
            return "Atomic binary replacement failed with errno \(errnoValue)"
        case .untrustedDownloadURL(let url):
            return "Untrusted release asset URL: \(url)"
        case let .downloadTooLarge(name, limit):
            return "Release download \(name) exceeds the \(limit)-byte cap"
        case .untrustedReleaseAPIURL(let url):
            return "Untrusted release API URL: \(url)"
        case .unsafeArchiveEntry(let entry):
            return "Release archive contains unsafe entry: \(entry)"
        case let .insufficientDiskSpace(required, available):
            return "Insufficient disk space: required \(required), available \(available)"
        case .missingReleaseResource(let resource):
            return "Release payload is missing required resource: \(resource)"
        case .malibuBundleInvalid(let reason):
            return "Signed Malibu bundle validation failed: \(reason)"
        case .compatibilityManifestInvalid(let reason):
            return "Signed compatibility-set manifest is invalid: \(reason)"
        case let .compatibilityManifestVersionMismatch(expected, actual):
            return "Compatibility-set version mismatch: expected \(expected), got \(actual)"
        case .compatibilityArtifactIndexInvalid(let reason):
            return "Signed compatibility artifact index is invalid: \(reason)"
        case .discoveryHeadInvalid(let reason):
            return "Signed release discovery head is invalid: \(reason)"
        case .discoveryHeadReplay:
            return "Signed release discovery head replayed an older sequence"
        case .discoveryHeadEquivocation:
            return "Signed release discovery head changed digest at the accepted sequence"
        case .discoveryHeadExpired:
            return "Signed release discovery head is expired or not yet valid"
        case .gitHubRateLimited(let resetAt):
            let until = resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "the GitHub API rate-limit reset"
            return "Update check deferred until \(until): the anonymous GitHub API rate limit (60 requests per hour per IP, shared by every Mac on this network) is spent"
        case .targetRevokedOrBelowMinimum:
            return "Target release is revoked or below the signed minimum"
        case .unsafeAcceptanceDirectory(let reason):
            return "Acceptance-candidate directory is unsafe: \(reason)"
        case let .acceptanceCandidateNotNewer(current, target):
            return "Acceptance candidate must advance the installed version: current \(current), target \(target)"
        case let .acceptanceProviderDowngrade(current, target):
            return "Acceptance candidate must not downgrade the provider CLI outside emergency rollback: current \(current), target \(target)"
        case .stagedCLIIdentityInvalid(let reason):
            return "Signed provider CLI validation failed: \(reason)"
        case .rollbackUnavailable:
            return "rollback_failed: no rollback mechanism is available for the applied update"
        case let .activationFailedRollbackFailed(update, rollback):
            return "rollback_failed: update activation failed (\(update)) and rollback failed (\(rollback))"
        case let .restartFailedRollbackRestored(restart, recoveryCommand):
            return "rollback_restored: restart failed (\(restart)); previous provider release restored. If needed, run: \(recoveryCommand)"
        case let .restartFailedRollbackFailed(restart, rollback):
            return "rollback_failed: restart failed (\(restart)) and rollback failed (\(rollback))"
        case let .launchdReloadHelperCleanupFailed(bootstrap, cleanup):
            return "launchd reload helper bootstrap failed (\(bootstrap)) and helper cleanup failed (\(cleanup))"
        }
    }
}

struct LocalStatusClient {
    static func fetch(port: Int, timeoutSeconds: TimeInterval = 5.0) async throws -> [String: Any] {
        let url = URL(string: "http://127.0.0.1:\(port)/v1/status")!
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UpdateError.processFailed("status-json", 1)
        }
        return object
    }
}

struct LocalStatusFormatter {
    static func format(
        _ status: [String: Any],
        latestVersion: String? = nil,
        ownerLogin: String? = nil,
        donorMode: Bool = false,
        staleRecommendationSince: Date? = nil,
        configPath: String? = nil,
        advanced: Bool = false,
        coordinatorURL: String? = nil,
        sustainedBenchmarks: [BenchmarkPayload] = [],
        contextWarnings: [String] = []
    ) -> String {
        guard advanced else {
            return publicFormat(
                status,
                latestVersion: latestVersion,
                ownerLogin: ownerLogin,
                donorMode: donorMode,
                staleRecommendationSince: staleRecommendationSince
            )
        }
        return advancedFormat(
            status,
            latestVersion: latestVersion,
            ownerLogin: ownerLogin,
            donorMode: donorMode,
            staleRecommendationSince: staleRecommendationSince,
            configPath: configPath,
            coordinatorURL: coordinatorURL,
            sustainedBenchmarks: sustainedBenchmarks,
            contextWarnings: contextWarnings
        )
    }

    private static func publicFormat(
        _ status: [String: Any],
        latestVersion: String?,
        ownerLogin: String?,
        donorMode: Bool,
        staleRecommendationSince: Date?
    ) -> String {
        let coordinator = status["coordinator"] as? [String: Any] ?? [:]
        let lifecycle = status["lifecycle"] as? [String: Any] ?? [:]
        let lifecycleState = string(lifecycle["state"])
        let lifecycleReason = string(lifecycle["reason_code"])
        let version = status["binary_version"] as? String ?? CoordinatorClient.binaryVersion
        let providerID = string(status["provider_id"])
        let model = string(status["model"])
        let localState = string(status["status"])
        let networkState = string(status["network_state"])
        let connected = (coordinator["connected"] as? Bool) == true
        let modelLoaded = (status["model_loaded"] as? Bool) ?? ["ready", "busy", "degraded"].contains(localState)
        let title: String
        let nextStep: String?

        if donorMode || networkState == "local_donor" {
            title = "Provider is running locally"
            nextStep = "Open Malibu when you are ready to join the network."
        } else if networkState == "buyer_serving" && modelLoaded && !["draining", "unavailable"].contains(localState) {
            title = "Provider is ready"
            nextStep = nil
        } else if lifecycleReason == "autotune_evidence_required" {
            title = "Pending hardware verification"
            nextStep = "Run `malibu-cli autotune --recommend --freshness-check --require-hardware-evidence` while online. Recently submitted evidence may still be awaiting operator approval."
        } else if lifecycleReason == "autotune_evidence_invalid"
            || lifecycleReason == "autotune_evidence_binary_version_mismatch"
            || lifecycleReason == "autotune_model_cap_exceeded"
        {
            title = "Not eligible: admission evidence failed"
            nextStep = "Run `malibu-cli autotune --recommend --recover-hardware-admission` while online."
        } else if lifecycleState == "catalog_incompatible",
                  lifecycleReason == "catalog_incompatible",
                  !["catalog_update_required", "compatibility_update_required"].contains(networkState) {
            // #1705: a catalog document rollover, not a software problem. The
            // provider re-fetches the signed catalog in-process.
            title = "Catalog refresh needed"
            nextStep = "The provider refreshes the catalog automatically; if this persists, restart the provider."
        } else if lifecycleState == "catalog_incompatible"
            || lifecycleReason == "autotune_model_uncatalogued"
            || ["catalog_update_required", "compatibility_update_required"].contains(networkState) {
            title = "This Mac is not currently eligible"
            nextStep = lifecycleReason == "autotune_model_uncatalogued"
                ? "Run `malibu-cli autotune --recommend --recover-hardware-admission` while online."
                : "Run `malibu-cli update`, or choose a catalog-supported model."
        } else if networkState == "not_buyer_serving" {
            title = "Customer availability is temporarily interrupted"
            nextStep = "Keep Malibu open while the coordinator refreshes this Mac's routing status."
        } else if !modelLoaded || ["draining", "unavailable"].contains(localState) {
            title = "Model is preparing"
            nextStep = "Keep this Mac awake while preparation completes."
        } else if !connected {
            title = "Provider is connecting"
            nextStep = "Check this Mac's internet connection."
        } else {
            title = "Waiting for network approval"
            nextStep = "No action is needed while approval completes."
        }

        let owner = ownerLogin.map { "@\($0)" } ?? "Not linked"
        let update: String
        if let latestVersion,
           SelfUpdate.compareSemver(version, latestVersion) == .orderedAscending {
            update = "v\(version) · v\(latestVersion) available"
        } else if latestVersion != nil {
            update = "v\(version) · up to date"
        } else {
            update = "v\(version) · update status unavailable"
        }
        let recommendation = staleRecommendationSince == nil
            ? ""
            : "\nRecommendation: Refresh with `malibu-cli autotune --recommend`."
        let verificationTier = string(status["verification_tier"])
        let tierLine = verificationTier.isEmpty ? "" : "\nVerification tier: \(verificationTier)"
        var probedParams: [String] = []
        if let probed = status["probed_capabilities"] as? [[String: Any]],
           let first = probed.first,
           let params = first["params"] as? [String], !params.isEmpty {
            probedParams = params
        }
        let probedLine = probedParams.isEmpty ? "" : "\nProbed capabilities: \(probedParams.joined(separator: ", "))"
        let tokenScope = string(coordinator["token_scope"])
        let scopeLine = tokenScope.isEmpty ? "" : "\nToken scope: \(tokenScope)"
        let action = nextStep.map { "\nNext step: \($0)" } ?? ""

        return """
        macprovider-cli v\(version)

        \(title)
        Provider: \(providerID)
        Owner: \(owner)
        Model: \(model)\(warmModelsLines(status, advanced: false))\(tierLine)\(probedLine)\(scopeLine)
        Provider software: \(update)
        Requests: \(status["requests_total"] ?? 0) served, \(status["errors_total"] ?? 0) errors\(recommendation)\(action)

        Advanced diagnostics: malibu-cli status --advanced
        """
    }

    /// The models this Mac keeps loaded side by side, primary first, one
    /// line each. Empty when it serves one model, so that output is unchanged.
    static func warmModelsLines(_ status: [String: Any], advanced: Bool) -> String {
        guard let entries = status["warm_models"] as? [[String: Any]], entries.count > 1 else { return "" }
        let indent = advanced ? "  " : ""
        let lines = entries.map { entry -> String in
            let state = string(entry["state"])
            var details: [String] = []
            if entry["primary"] as? Bool == true { details.append(advanced ? "primary" : "main") }
            if advanced {
                details.append(state)
                if let total = entry["slots_total"] as? Int, let free = entry["slots_free"] as? Int {
                    details.append("\(free) of \(total) slots free")
                }
            } else {
                details.append(["warm": "ready", "loading": "loading", "evicting": "unloading"][state] ?? state)
            }
            return "\n\(indent)  \(string(entry["model_id"])) (\(details.joined(separator: ", ")))"
        }
        return "\n\(indent)Loaded models:" + lines.joined()
    }

    private static func advancedFormat(
        _ status: [String: Any],
        latestVersion: String?,
        ownerLogin: String?,
        donorMode: Bool,
        staleRecommendationSince: Date?,
        configPath: String?,
        coordinatorURL: String?,
        sustainedBenchmarks: [BenchmarkPayload],
        contextWarnings: [String]
    ) -> String {
        let capacity = status["capacity"] as? [String: Any] ?? [:]
        let coordinator = status["coordinator"] as? [String: Any] ?? [:]
        let catalog = status["catalog"] as? [String: Any] ?? [:]
        let admissionIdentity = status["admission_identity"] as? [String: Any] ?? [:]
        let version = status["binary_version"] as? String ?? CoordinatorClient.binaryVersion
        let uptime = humanDuration(status["uptime_s"] as? Int ?? 0)
        let connected = (coordinator["connected"] as? Bool) == true ? "yes" : "no"
        let ownerLine = ownerLogin.map { "\($0) (github.com/\($0))" } ?? "(unclaimed — run `malibu-cli claim`)"
        let latestLine: String
        if let latestVersion {
            let comparison = SelfUpdate.compareSemver(version, latestVersion)
            latestLine = comparison == .orderedAscending
                ? "v\(latestVersion) (run 'malibu-cli update' to upgrade)"
                : "v\(latestVersion)"
        } else {
            latestLine = "unknown (run 'malibu-cli update --check')"
        }
        let donorBadge = donorMode ? " DONOR MODE" : ""
        let staleBlock = staleRecommendationSince.map {
            "\nRecommendation stale: recommendation inputs changed since \(ISO8601DateFormatter.autotuneInternet.string(from: $0)).\nRun: malibu-cli autotune --recommend\n"
        } ?? ""
        let providerID = string(status["provider_id"])
        let recoveryCommand: String = {
            guard let configPath else { return "malibu-cli credentials recover-admission-identity --config <config> --expected-provider-id \(shellQuote(providerID))" }
            return "malibu-cli credentials recover-admission-identity --config \(shellQuote(configPath)) --expected-provider-id \(shellQuote(providerID))"
        }()
        let admissionState = string(admissionIdentity["state"])
        let admissionAction: String
        switch admissionState {
        case "recovery_pending":
            admissionAction = "Submit POST /admin/provider-admission-identity/recover, obtain second-operator approval, then run: \(recoveryCommand) --activate"
        case "degraded_previous_key", "missing", "recovery_required":
            admissionAction = "Run: \(recoveryCommand) --incident-id <incident_id> --reason <reason>"
        default:
            admissionAction = string(admissionIdentity["recovery_action"])
        }

        return """
        macprovider-cli v\(version)

        Local:
          Provider ID:  \(string(status["provider_id"]))
          Owner: \(ownerLine)
          Model:       \(string(status["model"]))\(donorBadge)\(warmModelsLines(status, advanced: true))
          Status:      \(string(status["status"]))
          Uptime:      \(uptime)
          Requests:    \(status["requests_total"] ?? 0) served, \(status["errors_total"] ?? 0) errors
          Active WS:   \(status["active_request_id_count"] ?? 0) request_ids
          RAM:         \(capacity["ram_gb"] ?? 0) GB (\(string(capacity["ram_tier"])))
          Context cap: \(capacity["max_context_tokens"] ?? 0) tokens\(contextSourceSuffix(status))\(contextWarnings.map { "\n  \($0)" }.joined())

        \(readinessBlock(status))

        \(throughputBlock(status, sustainedBenchmarks: sustainedBenchmarks))

        Coordinator:
          URL:         \(configuredCoordinatorURL(coordinatorURL))
          Connected:   \(connected)
          Session:     \(string(coordinator["session"]))
          Tier:        \(string(coordinator["tier"]))
          Recommended: \(string(coordinator["recommended_binary_version"]))

        Catalog:
          Network:     \(string(status["network_state"]))
          Trust:       \(string(catalog["state"]))
          Release:     \(string(catalog["release_id"]))
          Signer:      \(string(catalog["signer_key_id"]))
          Digest:      \(string(catalog["digest"]))

        Admission identity:
          Source:      \(string(admissionIdentity["source"]))
          State:       \(admissionState)
          Current:     \(string(admissionIdentity["public_key_sha256"]))
          Pending:     \(string(admissionIdentity["pending_public_key_sha256"]))
          Previous:    \(string(admissionIdentity["previous_public_key_sha256"]))
          Previous until: \(string(admissionIdentity["previous_valid_until"]))
          Coordinator: generation=\(string(admissionIdentity["coordinator_generation"])) role=\(string(admissionIdentity["coordinator_key_role"])) key=\(string(admissionIdentity["coordinator_public_key_sha256"]))
          Error:       \(string(admissionIdentity["transition_error"]))
          Action:      \(admissionAction)

        Update:
          Current:     v\(version)
          Latest:      \(latestLine)
        \(staleBlock)
        """
    }

    private static func advertises(_ capability: String, in status: [String: Any]) -> Bool {
        let contract = status["local_status_contract"] as? [String: Any]
        return (contract?["capabilities"] as? [String])?.contains(capability) == true
    }

    private static func contextSourceSuffix(_ status: [String: Any]) -> String {
        guard advertises("capacity_provenance_v1", in: status),
              let raw = (status["capacity"] as? [String: Any])?["max_context_source"] as? String
        else { return "" }
        return " (source: \(maxContextSourceLabel(raw)))"
    }

    static func maxContextSourceLabel(_ raw: String) -> String {
        switch MaxContextSource(rawValue: raw) {
        case .operatorConfig: return "config.yaml max_context_override"
        case .environment: return "MACPROVIDER_MAX_CONTEXT_OVERRIDE"
        case .cliFlag: return "--max-context flag"
        case .ramTierDefault: return "RAM-tier default"
        case .draftClamp: return "draft-model clamp"
        // Also a warm switch's recompute for its target, which adopts nothing.
        case .recommendationAdoption: return "recommendation for the served model (adoption or model switch)"
        case .recommendationApply: return "config.yaml max_context_override written by an autotune recommendation"
        case nil: return raw
        }
    }

    /// Each readiness layer with its own reason, so a "not serving" answer
    /// names the layer that is holding it (#1689).
    private static func readinessBlock(_ status: [String: Any]) -> String {
        let localState = string(status["status"])
        let modelLoaded = (status["model_loaded"] as? Bool)
            ?? ["ready", "busy", "degraded"].contains(localState)
        var localReasons = [modelLoaded ? "model loaded" : "model not loaded"]
        if let reason = (status["lifecycle"] as? [String: Any])?["reason_code"] as? String {
            localReasons.append("reason \(reason)")
        }
        let coordinator = status["coordinator"] as? [String: Any] ?? [:]
        let coordinatorLine: String
        if (coordinator["connected"] as? Bool) == true {
            coordinatorLine = "connected (tier \(string(coordinator["tier"])), session \(string(coordinator["session"])))"
        } else {
            coordinatorLine = "not connected"
        }
        var networkLine = string(status["network_state"])
        if let hold = status["buyer_serving_hold"] as? String {
            networkLine += " (hold: \(hold)"
            switch CoordinatorReadinessClient.BuyerServingHold(rawValue: hold) {
            case .modelAdmissionPending:
                networkLine += " — model admission pending; buyers are routed once the network settles this model"
            case .catalogMaterialMissing:
                networkLine += " — catalog material missing for this model — buyers cannot be routed until the network catalog includes it"
            case nil:
                break
            }
            networkLine += ")"
        }
        let catalog = status["catalog"] as? [String: Any] ?? [:]
        return """
        Readiness:
          Local inference: \(localState) (\(localReasons.joined(separator: "; ")))
          Coordinator:     \(coordinatorLine)
          Network:         \(networkLine)
          Catalog trust:   \(string(catalog["state"]))
        """
    }

    /// Labels `throughput_tps_estimate` as the short startup probe it is and
    /// sets it beside the stored sustained benchmark for the served model.
    private static func throughputBlock(_ status: [String: Any], sustainedBenchmarks: [BenchmarkPayload]) -> String {
        let capacity = status["capacity"] as? [String: Any] ?? [:]
        let servedModel = status["model"] as? String
        let probeTPS = (capacity["throughput_tps_estimate"] as? NSNumber)?.doubleValue ?? 0
        var lines = ["Throughput:"]
        var probeMatchesServedModel = true
        if advertises("capacity_provenance_v1", in: status) {
            if capacity["throughput_source"] as? String == "startup_probe" {
                let maxTokens = string(capacity["throughput_probe_max_tokens"])
                let probeModel = capacity["throughput_probe_model"] as? String
                lines.append("  Startup probe: \(tps(probeTPS)) tok/s (\(maxTokens)-token probe on \(probeModel ?? "<unknown>"); not a sustained benchmark)")
                if let probeModel, let servedModel, probeModel != servedModel {
                    probeMatchesServedModel = false
                    lines.append("  Startup probe is stale: it ran on \(probeModel), but \(servedModel) is served now.")
                }
            } else {
                lines.append("  Startup probe: not run")
                probeMatchesServedModel = false
            }
        } else {
            lines.append("  Startup probe: \(tps(probeTPS)) tok/s (not a sustained benchmark)")
        }
        let benchmark = servedModel.flatMap { model in
            sustainedBenchmarks
                .filter { $0.modelID == model || $0.modelKey == model || $0.modelArtifactPath == model }
                .max { $0.generatedAt < $1.generatedAt }
        }
        if let benchmark {
            lines.append("  Sustained benchmark: \(tps(benchmark.sustainedTPS)) tok/s (benchmark \(benchmark.benchmarkID ?? "<unknown>"), \(benchmark.generatedAt))")
            if probeMatchesServedModel, probeTPS < benchmark.sustainedTPS * 0.5 {
                lines.append("  Warning: the startup probe (\(tps(probeTPS)) tok/s) is under 50% of the sustained benchmark; it understates this Mac's capacity.")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func tps(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// The URL the status command's own config names, stripped of userinfo,
    /// query, and fragment. `/v1/status` does not report a coordinator URL.
    private static func configuredCoordinatorURL(_ raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "(not configured)"
        }
        guard var components = URLComponents(string: raw), components.host != nil else {
            return "(configured, unparseable)"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return "\(components.string ?? "(configured, unparseable)") (from config)"
    }

    private static func string(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "<unknown>" }
        return String(describing: value)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func humanDuration(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m \(seconds % 60)s"
    }
}

enum OwnerFileReader {
    static func githubLogin(configPath: String) -> String? {
        let claimURLFile = ClaimURLFile(configPath: configPath)
        guard let body = try? String(contentsOf: claimURLFile.ownerURL, encoding: .utf8) else {
            return nil
        }
        for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == "github_login" {
                let login = String(parts[1])
                return isValidGitHubLogin(login) ? login : nil
            }
        }
        return nil
    }

    private static func isValidGitHubLogin(_ login: String) -> Bool {
        guard (1...39).contains(login.utf8.count),
              !login.hasPrefix("-"),
              !login.hasSuffix("-")
        else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        return login.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
