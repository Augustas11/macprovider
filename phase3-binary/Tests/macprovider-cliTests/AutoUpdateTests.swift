import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacProviderCore
@testable import MacProviderCLILib

final class AutoUpdateTests: XCTestCase {
    private static func inactiveContinuousBatchingLocalStatus() -> [String: Any] {
        [
            "model": "mlx-community/Test-Model",
            "model_hash": String(repeating: "a", count: 64),
            "model_hash_algorithm": ModelArtifactIdentity.snapshotManifestV1,
            "continuous_batching": [
                "active": false,
                "mode": "off",
                "paged_kv_decision": "not_attached",
            ],
        ]
    }

    private static func protectedContinuousBatchingLocalStatus() -> [String: Any] {
        [
            "model": "mlx-community/Test-Model",
            "model_hash": String(repeating: "a", count: 64),
            "model_hash_algorithm": ModelArtifactIdentity.snapshotManifestV1,
            "continuous_batching": [
                "active": true,
                "mode": "canary",
                "cache_class": "mixed",
                "paged_kv_decision": "attached",
                "policy": [
                    "load_status": ContinuousBatchingPolicyLoadStatus.liveVerified.rawValue,
                    "authorized": true,
                    "local_proof_result": "passed",
                    "tuple_sha256": String(repeating: "b", count: 64),
                    "decision_reason": "authorized",
                    "emergency_off_override": false,
                    "release_id": "published-previous",
                ],
            ],
        ]
    }

    func testAutoUpdaterServiceLoadedProbeFailsClosedOnTimeoutAndUnknownStatus() {
        let started = Date()
        XCTAssertFalse(AutoUpdater.launchctlServiceLoaded(
            label: SelfUpdate.launchdLabel,
            executablePath: "/usr/bin/yes",
            timeout: 0.05
        ))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertFalse(AutoUpdater.launchctlServiceLoaded(
            label: SelfUpdate.launchdLabel,
            executablePath: "/usr/bin/false",
            timeout: 0.5
        ))
    }

    func testDefaultRollbackObserverFollowsCLIStartupRecoveryNotWatchdog() {
        let key = "MACPROVIDER_ROLLBACK_OBSERVER_TEST_AVAILABLE"
        let previous = getenv(key).map { String(cString: $0) }
        unsetenv(key)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertTrue(AutoUpdater.defaultRollbackObserverAvailable(
            launchdProviderAvailable: { true }
        ))
        XCTAssertFalse(AutoUpdater.defaultRollbackObserverAvailable(
            launchdProviderAvailable: { false }
        ))
    }

    func testFailureClassEnumMatchesSpecR65() {
        XCTAssertEqual(AutoUpdateFailureClass.allCases.map(\.rawValue), [
            "rollback_observer_unavailable",
            "target_release_not_found",
            "release_asset_missing",
            "recommended_version_invalid",
            "version_too_long",
            "version_component_too_long",
            "autoupdate_already_pending",
            "orphaned_pending_marker",
            "orphaned_success_sentinel",
            "rollback_backup_corrupt",
            "target_revoked_or_below_minimum",
            "signature_invalid",
            "checksum_mismatch",
            "release_payload_incomplete",
            "self_test_failed",
            "drain_timeout",
            "trust_state_lost",
            "post_start_crash",
            "post_start_health_failed",
            "post_start_network_unavailable",
            "post_start_network_not_ready",
            "rollback_target_disallowed",
            "discovery_head_replay",
            "discovery_head_equivocation",
            "discovery_head_expired",
            "insufficient_disk_space",
            "event_payload_too_large",
            "other",
        ])
    }

    func testRecommendedVersionValidationNormalizesAndRejectsOversize() throws {
        XCTAssertEqual(try AutoUpdateRecommendation.validate("v1.7.0").normalized, "1.7.0")
        XCTAssertEqual(try AutoUpdateRecommendation.validate("V1.7.0").normalized, "1.7.0")
        XCTAssertThrowsError(try AutoUpdateRecommendation.validate("1.7")) { error in
            XCTAssertEqual(error as? AutoUpdateValidationError, .invalid)
        }
        XCTAssertThrowsError(try AutoUpdateRecommendation.validate("1.123456789.0")) { error in
            XCTAssertEqual(error as? AutoUpdateValidationError, .componentTooLong)
        }
        let oversized = "v" + String(repeating: "1", count: 40) + ".2.3"
        XCTAssertThrowsError(try AutoUpdateRecommendation.validate(oversized)) { error in
            guard case let AutoUpdateValidationError.versionTooLong(sha)? = error as? AutoUpdateValidationError else {
                return XCTFail("expected versionTooLong, got \(error)")
            }
            XCTAssertEqual(sha.count, 64)
            XCTAssertEqual(sha, AutoUpdateEvent.sha256Hex(oversized))
        }
    }

    func testEventPayloadDropsOptionalFieldsBeforeFallback() {
        let event = AutoUpdateEvent(
            updateID: UUID().uuidString.lowercased(),
            currentVersion: "1.6.1",
            targetVersion: "1.7.0",
            phase: .download,
            outcome: .failure,
            reason: String(repeating: "reason", count: 1200),
            attempt: 2,
            failureClass: .targetReleaseNotFound,
            extraMetadata: ["blob": String(repeating: "x", count: 5000)],
            attemptHistory: [String(repeating: "y", count: 5000)],
            releaseURL: "https://github.com/Augustas11/macprovider/releases/download/v1.7.0/a.tar.gz?token=secret"
        )
        let object = event.wireObject()
        let data = try! JSONSerialization.data(withJSONObject: object, options: [])
        XCTAssertLessThanOrEqual(data.count, AutoUpdateEvent.maxWireBytes)
        XCTAssertNil(object["extra_metadata"])
        XCTAssertNil(object["attempt_history"])
        XCTAssertNil(object["release_url"])
        XCTAssertFalse(String(data: data, encoding: .utf8)!.contains("token=secret"))
    }

    func testEventPayloadTooLargeFallsBackToMinimalStablePayload() {
        let event = AutoUpdateEvent(
            updateID: UUID().uuidString.lowercased(),
            currentVersion: String(repeating: "1", count: 5000),
            targetVersion: "1.7.0",
            phase: .rollback,
            outcome: .failure,
            reason: String(repeating: "oversized", count: 1200),
            attempt: 1,
            failureClass: .orphanedPendingMarker,
            inflightRequests: 42,
            recommendedBinaryVersionSHA256: String(repeating: "a", count: 5000),
            extraMetadata: ["blob": String(repeating: "x", count: 5000)],
            attemptHistory: [String(repeating: "y", count: 5000)],
            releaseURL: "https://github.com/Augustas11/macprovider/releases/download/v1.7.0/a.tar.gz?token=secret"
        )

        let object = event.wireObject()
        let data = try! JSONSerialization.data(withJSONObject: object, options: [])

        XCTAssertLessThanOrEqual(data.count, AutoUpdateEvent.maxWireBytes)
        XCTAssertEqual(object["reason"] as? String, "event_payload_too_large")
        XCTAssertEqual(object["failure_class"] as? String, AutoUpdateFailureClass.eventPayloadTooLarge.rawValue)
        XCTAssertNil(object["extra_metadata"])
        XCTAssertNil(object["attempt_history"])
        XCTAssertNil(object["release_url"])
        XCTAssertNil(object["inflight_requests"])
        XCTAssertNil(object["recommended_binary_version_sha256"])
    }

    func testAutoupdateOptOutReadsLegacyAndSpecSources() throws {
        let yaml = """
        coordinator_url: wss://example.invalid/ws/provider
        autoupdate:
          enabled: false
        auto_update_enabled: true
        """
        let config = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml }
        )
        XCTAssertFalse(AutoUpdateConfig.enabled(config))

        let env = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_AUTOUPDATE": "off"],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertFalse(AutoUpdateConfig.enabled(env))
    }

    func testCooldownBackoffIsKeyedByTargetAndFailureClass() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        store.recordCooldown(target: "1.7.0", failureClass: .targetReleaseNotFound)
        let first = try XCTUnwrap(store.cooldown(target: "1.7.0", failureClass: .targetReleaseNotFound))
        XCTAssertEqual(first.attempt, 1)
        XCTAssertGreaterThan(first.until.timeIntervalSinceNow, 250)
        XCTAssertNil(store.cooldown(target: "1.7.0", failureClass: .signatureInvalid))
        XCTAssertEqual(store.activeCooldown(target: "1.7.0")?.failureClass, .targetReleaseNotFound)
        store.recordCooldown(target: "1.7.0", failureClass: .targetReleaseNotFound)
        let second = try XCTUnwrap(store.cooldown(target: "1.7.0", failureClass: .targetReleaseNotFound))
        XCTAssertEqual(second.attempt, 2)
        XCTAssertGreaterThan(second.until.timeIntervalSince(first.until), 250)
        store.recordCooldown(target: "1.7.0", failureClass: .targetReleaseNotFound)
        let third = try XCTUnwrap(store.cooldown(target: "1.7.0", failureClass: .targetReleaseNotFound))
        XCTAssertEqual(third.attempt, 3)
        XCTAssertGreaterThan(third.until.timeIntervalSinceNow, 1_000)
        store.recordCooldown(target: "1.7.0", failureClass: .targetReleaseNotFound)
        let fourth = try XCTUnwrap(store.cooldown(target: "1.7.0", failureClass: .targetReleaseNotFound))
        XCTAssertEqual(fourth.attempt, 4)
        XCTAssertLessThan(fourth.until.timeIntervalSinceNow, 3_700)
    }

    func testSuccessCleanupLeavesSentinelUntilFinalize() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        _ = try store.acquireLock()
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        let backup = binaryDir.appendingPathComponent(".macprovider-cli.rollback-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        try Data("new".utf8).write(to: binary)
        try Data("old".utf8).write(to: backup)
        let marker = AutoUpdatePendingMarker(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0",
            targetPath: binary.path,
            backupPath: backup.path,
            size: 3,
            mode: 0o755,
            sha256: AutoUpdateEvent.sha256Hex("old"),
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(from: Date().addingTimeInterval(300))
        )
        try store.writePending(marker)

        XCTAssertFalse(store.updateLockIsLive())
        XCTAssertThrowsError(try store.acquireLock()) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .transactionPending)
        }

        try store.completeSuccessfulUpdate(marker)

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.successSentinelPath(binaryURL: binary, updateID: marker.updateID).path))

        try store.finalizeSuccessfulUpdate(marker)

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.successSentinelPath(binaryURL: binary, updateID: marker.updateID).path))
    }

    func testProviderMutationOuterLockSerializesSwiftMutators() throws {
        let fixture = try TempHome()
        let first = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let second = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let lock = try first.acquireLock()

        XCTAssertTrue(second.updateLockIsLive())
        XCTAssertThrowsError(try second.acquireLock()) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .lockContended)
        }
        withExtendedLifetime(lock) {}
    }

    func testProviderMutationLocksAreNormalizedToExactPrivateMode() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let lock = try store.acquireLock()

        for path in [store.installerLockURL.path, store.lockURL.path] {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o600)
            XCTAssertEqual(info.st_nlink, 1)
        }
        withExtendedLifetime(lock) {}
    }

    func testInnerProviderMutationLockRejectsHardlinkFIFOAndReadableMode() throws {
        enum UnsafeLockKind: String, CaseIterable {
            case hardlink
            case fifo
            case readable
        }

        for kind in UnsafeLockKind.allCases {
            let fixture = try TempHome()
            let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
            var initial: AutoUpdateLock? = try store.acquireLock()
            initial = nil
            try FileManager.default.removeItem(at: store.lockURL)

            switch kind {
            case .hardlink:
                let source = store.root.appendingPathComponent("lock-source")
                try Data().write(to: source)
                XCTAssertEqual(link(source.path, store.lockURL.path), 0)
            case .fifo:
                XCTAssertEqual(mkfifo(store.lockURL.path, 0o600), 0)
            case .readable:
                try Data().write(to: store.lockURL)
                XCTAssertEqual(chmod(store.lockURL.path, 0o644), 0)
            }

            XCTAssertTrue(store.updateLockIsLive(), "\(kind.rawValue) lock must fail closed")
            XCTAssertThrowsError(try store.acquireLock(), "\(kind.rawValue) lock must be rejected") { error in
                XCTAssertEqual(
                    error as? AutoUpdateMarkerError,
                    .trustedRootInvalid("provider_mutation_inner_lock_invalid")
                )
            }
        }
    }

    func testOuterProviderMutationLockRejectsReadableMode() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        var initial: AutoUpdateLock? = try store.acquireLock()
        initial = nil
        XCTAssertEqual(chmod(store.installerLockURL.path, 0o644), 0)

        XCTAssertThrowsError(try store.acquireLock()) { error in
            XCTAssertEqual(
                error as? AutoUpdateMarkerError,
                .trustedRootInvalid("provider_mutation_outer_lock_invalid")
            )
        }
    }

    func testRecoveryCommitHoldsStableOuterAndInnerLockDomain() throws {
        let fixture = try TempHome()
        let first = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let second = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, _, backup) = try makePendingMarkerFixture(
            store: first,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        var before = stat()
        XCTAssertEqual(lstat(first.lockURL.path, &before), 0)

        var held: AutoUpdateLock? = try first.acquireRecoveryLock()
        XCTAssertThrowsError(try second.acquireRecoveryLock()) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .lockContended)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))

        held = nil
        let committer = try second.acquireRecoveryLock()
        let current = try XCTUnwrap(second.readPending())
        XCTAssertEqual(current, marker)
        try second.completeSuccessfulUpdate(current)
        try second.finalizeSuccessfulUpdate(current)
        withExtendedLifetime(committer) {}

        var after = stat()
        XCTAssertEqual(lstat(first.lockURL.path, &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testLiveInstallerOwnerFencesMutationAndRecoveryAfterHelperSIGKILL() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            installerOwnerLiveOverride: { true }
        )

        XCTAssertTrue(store.updateLockIsLive())
        XCTAssertThrowsError(try store.acquireLock()) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .lockContended)
        }
    }

    func testOrphanPendingMarkerWithValidBackupRestoresBeforeCleanup() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(store: store, fixture: fixture, backupContents: "old", targetContents: "new")

        let outcome = store.recoverOrphanedMarker(marker)

        XCTAssertEqual(outcome, .restored(marker))
        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertEqual(store.cooldown(target: marker.targetVersion, failureClass: .orphanedPendingMarker)?.attempt, 1)
    }

    func testExpiredPendingMarkerStillRestoresFromBackup() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        var (marker, binary, backup) = try makePendingMarkerFixture(store: store, fixture: fixture, backupContents: "old", targetContents: "new")
        marker = AutoUpdatePendingMarker(
            updateID: marker.updateID,
            targetVersion: marker.targetVersion,
            targetPath: marker.targetPath,
            backupPath: marker.backupPath,
            size: marker.size,
            mode: marker.mode,
            sha256: marker.sha256,
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(from: Date().addingTimeInterval(-3_600))
        )
        try store.writePending(marker)

        let outcome = store.recoverOrphanedMarker(marker)

        XCTAssertEqual(outcome, .restored(marker))
        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testFullReleasePendingMarkerRestoresAllOwnedResourcesAndRemovesNewOnlyBundle() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: binary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)
        try Data("new-binary".utf8).write(to: binary)
        try replaceOwnedReleaseResources(in: binaryDirectory, prefix: "new")
        let newOnlyBundle = binaryDirectory.appendingPathComponent("NewOnly.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: newOnlyBundle, withIntermediateDirectories: false)
        try Data("new-only".utf8).write(to: newOnlyBundle.appendingPathComponent("resource"))

        let outcome = store.recoverOrphanedMarker(marker)

        XCTAssertEqual(outcome, .restored(marker))
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertEqual(try String(contentsOf: binaryDirectory.appendingPathComponent("mlx.metallib")), "old-metal")
        XCTAssertEqual(try String(contentsOf: binaryDirectory.appendingPathComponent("THIRD-PARTY-NOTICES.txt")), "old-notices")
        XCTAssertEqual(
            try String(contentsOf: binaryDirectory.appendingPathComponent("Runtime.bundle/resource")),
            "old-bundle"
        )
        XCTAssertEqual(
            try String(contentsOf: binaryDirectory.appendingPathComponent("catalog-release/release.json")),
            "old-catalog"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: newOnlyBundle.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.backupPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.releaseBackupPath ?? ""))
    }

    func testExactCompatibilityRollbackRetainsSnapshotsUntilPreviousSetReadinessCommit() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        let legacyMarker = try store.preserveReleaseRollbackBackup(
            binaryURL: binary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        let marker = AutoUpdatePendingMarker(
            updateID: legacyMarker.updateID,
            targetVersion: legacyMarker.targetVersion,
            targetPath: legacyMarker.targetPath,
            backupPath: legacyMarker.backupPath,
            size: legacyMarker.size,
            mode: legacyMarker.mode,
            sha256: legacyMarker.sha256,
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(
                from: Date().addingTimeInterval(-1)
            ),
            releaseBackupPath: legacyMarker.releaseBackupPath,
            releaseBackupSHA256: legacyMarker.releaseBackupSHA256,
            commitOwner: "coordinator",
            targetCompatibilitySetID: "Augustas11/macprovider:v1.7.0@fedcba9876543210fedcba9876543210fedcba98",
            targetCompatibilitySetSHA256: String(repeating: "7", count: 64),
            previousVersion: "1.6.0",
            previousCompatibilitySetID: "Augustas11/macprovider:v1.6.0@0123456789abcdef0123456789abcdef01234567",
            previousCompatibilitySetSHA256: String(repeating: "6", count: 64),
            transactionState: .activatingTarget
        )
        try store.writePending(marker)
        try Data("new-binary".utf8).write(to: binary)
        try replaceOwnedReleaseResources(in: binaryDirectory, prefix: "new")

        let outcome = store.recoverOrphanedMarker(marker)
        guard case .restoredAwaitingReadiness(let awaiting) = outcome else {
            return XCTFail("expected restoredAwaitingReadiness, got \(outcome)")
        }
        XCTAssertEqual(awaiting.transactionState, .awaitingPreviousReadiness)
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.backupPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.releaseBackupPath ?? ""))

        try store.completeRestoredPreviousSet(awaiting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.backupPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.releaseBackupPath ?? ""))
    }

    func testFullReleasePendingMarkerRejectsTamperedResourceSnapshot() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: binary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)
        try Data("new-binary".utf8).write(to: binary)
        try replaceOwnedReleaseResources(in: binaryDirectory, prefix: "new")
        let releaseBackup = URL(fileURLWithPath: try XCTUnwrap(marker.releaseBackupPath), isDirectory: true)
            .appendingPathComponent("mlx.metallib")
        try Data("tampered".utf8).write(to: releaseBackup)

        let outcome = store.recoverOrphanedMarker(marker)

        guard case .backupCorrupt = outcome else {
            return XCTFail("expected backupCorrupt, got \(outcome)")
        }
        XCTAssertEqual(try String(contentsOf: binary), "new-binary")
        XCTAssertEqual(try String(contentsOf: binaryDirectory.appendingPathComponent("mlx.metallib")), "new-metal")
    }

    func testReleasePayloadActivationAndRollbackKeepBinaryResourcesAndCatalogTogether() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let watchdogDirectory = fixture.url.appendingPathComponent(".local/share/macprovider-watchdog", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: watchdogDirectory, withIntermediateDirectories: true)
        let providerPlist = launchAgents.appendingPathComponent("live.malibu.provider.plist")
        let watchdogScript = watchdogDirectory.appendingPathComponent("macprovider-health-monitor")
        let watchdogPlist = launchAgents.appendingPathComponent("live.malibu.provider-watchdog.plist")
        try Data("old-provider-plist".utf8).write(to: providerPlist)
        try Data("old-watchdog".utf8).write(to: watchdogScript)
        try installedWatchdogPlist(home: fixture.url, installDirectory: live).write(to: watchdogPlist)
        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)

        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)
        XCTAssertEqual(try String(contentsOf: liveBinary), "new-binary")
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("mlx.metallib")), "new-metal")
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("catalog-release/release.json")), "new-catalog")
        XCTAssertEqual(
            try String(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)),
            "new-compatibility-set"
        )
        XCTAssertEqual(try String(contentsOf: watchdogScript), "new-watchdog")
        XCTAssertTrue(try String(contentsOf: providerPlist).contains("live.malibu.provider"))
        XCTAssertTrue(try String(contentsOf: watchdogPlist).contains("live.malibu.provider-watchdog"))

        try store.restoreBackup(marker)
        XCTAssertEqual(try String(contentsOf: liveBinary), "old-binary")
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("mlx.metallib")), "old-metal")
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("catalog-release/release.json")), "old-catalog")
        XCTAssertEqual(
            try String(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)),
            "old-compatibility-set"
        )
        XCTAssertEqual(try String(contentsOf: providerPlist), "old-provider-plist")
        XCTAssertEqual(try String(contentsOf: watchdogScript), "old-watchdog")
        XCTAssertEqual(
            try Data(contentsOf: watchdogPlist),
            try installedWatchdogPlist(home: fixture.url, installDirectory: live)
        )
    }

    func testActivationConvergesStalePathEntrypointCopyWithNoSiblingSetToSymlink() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")

        // Legacy pre-symlink install: a standalone stale copy at the PATH
        // entrypoint with no sibling compatibility-set.json (the exact #616
        // reproduction).
        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localBin.appendingPathComponent(CompatibilitySetManifest.fileName).path))

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)

        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)

        var entrypointInfo = stat()
        XCTAssertEqual(lstat(entrypoint.path, &entrypointInfo), 0)
        XCTAssertEqual(entrypointInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            liveBinary.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "new-binary")
        // The PATH entrypoint must now resolve to a sibling compatibility-set.json --
        // the exact gap the issue reports ("PATH binary ... no sibling set").
        let resolvedDirectory = entrypoint.resolvingSymlinksInPath().deletingLastPathComponent()
        XCTAssertEqual(resolvedDirectory.standardizedFileURL, live.standardizedFileURL)
        XCTAssertEqual(
            try String(contentsOf: resolvedDirectory.appendingPathComponent(CompatibilitySetManifest.fileName)),
            "new-compatibility-set"
        )
    }

    func testActivationIsIdempotentWhenPathEntrypointAlreadyConverged() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try FileManager.default.createSymbolicLink(at: entrypoint, withDestinationURL: liveBinary)

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)

        // Already converged: activation must not need to touch the
        // entrypoint again; the symlink identity is preserved exactly.
        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            liveBinary.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "new-binary")
    }

    func testActivationSkipsPathEntrypointConvergenceWhenNoneIsInstalled() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        // No ~/.local/bin at all: nothing to converge, must not be created here.

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)

        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".local/bin").path))
    }

    func testActivationFailsClosedWhenPathEntrypointDirectoryIsUnsafe() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")

        // A world-writable ~/.local/bin is unsafe to repair into: activation
        // must fail closed (and the caller rolls back) rather than silently
        // declare success with a mixed PATH/payload state.
        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)

        XCTAssertThrowsError(
            try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)
        ) { error in
            guard case AutoUpdateMarkerError.trustedRootInvalid = error else {
                return XCTFail("expected trustedRootInvalid, got \(error)")
            }
        }
        // The stale copy must be left untouched rather than partially repaired.
        XCTAssertEqual(try String(contentsOf: entrypoint), "stale-path-copy")

        // Rollback restores the canonical binary, then must also refuse to
        // leave PATH divergent when the entrypoint directory is unsafe.
        XCTAssertThrowsError(try store.restoreBackup(marker)) { error in
            guard case AutoUpdateMarkerError.trustedRootInvalid = error else {
                return XCTFail("expected trustedRootInvalid on rollback PATH converge, got \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: liveBinary), "old-binary")
        XCTAssertEqual(try String(contentsOf: entrypoint), "stale-path-copy")
    }

    func testRestoreBackupReConvergesPathEntrypointToRestoredCanonicalBinary() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)
        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: liveBinary)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            liveBinary.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "new-binary")

        try store.restoreBackup(marker)
        XCTAssertEqual(try String(contentsOf: liveBinary), "old-binary")
        var entrypointInfo = stat()
        XCTAssertEqual(lstat(entrypoint.path, &entrypointInfo), 0)
        XCTAssertEqual(entrypointInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            liveBinary.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "old-binary")
    }

    func testResolveCanonicalInstallBinaryPrefersInstallerContractOverStalePathCopy() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        let resolved = store.resolveCanonicalInstallBinary(launchedExecutableURL: entrypoint)
        XCTAssertEqual(resolved?.standardizedFileURL, canonical.standardizedFileURL)
        XCTAssertNotEqual(resolved?.standardizedFileURL, entrypoint.standardizedFileURL)
    }

    func testResolveCanonicalInstallBinaryPrefersLaunchdProgramArguments() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)

        let other = fixture.url.appendingPathComponent("other-install", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let otherBinary = other.appendingPathComponent("macprovider-cli")
        try Data("other-binary".utf8).write(to: otherBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: otherBinary.path)

        let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let plist = try PropertyListSerialization.data(
            fromPropertyList: [
                "Label": "live.malibu.provider",
                "ProgramArguments": [
                    otherBinary.path,
                    "serve",
                    "--config",
                    fixture.url.appendingPathComponent(".config/macprovider/config.yaml").path,
                ],
                "WorkingDirectory": other.path,
            ],
            format: .xml,
            options: 0
        )
        try plist.write(to: launchAgents.appendingPathComponent("live.malibu.provider.plist"))

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)

        let resolved = store.resolveCanonicalInstallBinary(launchedExecutableURL: entrypoint)
        XCTAssertEqual(resolved?.standardizedFileURL, otherBinary.standardizedFileURL)
    }

    func testActivationFromStalePathLaunchStillActivatesCanonicalInstallAndConvergesPath() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        // Simulate SelfUpdate/AutoUpdater resolving authority while launched
        // from the stale PATH regular copy (no sibling compatibility-set).
        let current = try XCTUnwrap(
            store.resolveCanonicalInstallBinary(launchedExecutableURL: entrypoint)
        )
        XCTAssertEqual(current.standardizedFileURL, liveBinary.standardizedFileURL)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: entrypoint.deletingLastPathComponent()
                    .appendingPathComponent(CompatibilitySetManifest.fileName).path
            )
        )

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: current,
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0"
        )
        try store.writePending(marker)
        try store.activateReleasePayload(from: payload, newBinary: newBinary, to: current)

        XCTAssertEqual(try String(contentsOf: liveBinary), "new-binary")
        XCTAssertEqual(
            try String(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)),
            "new-compatibility-set"
        )
        var entrypointInfo = stat()
        XCTAssertEqual(lstat(entrypoint.path, &entrypointInfo), 0)
        XCTAssertEqual(entrypointInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            liveBinary.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "new-binary")
    }

    func testEnsurePathEntrypointMatchesInstallAuthorityRepairsRegularFileAndNoopsSymlink() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        let repaired = try store.ensurePathEntrypointMatchesInstallAuthority(launchedExecutableURL: entrypoint)
        XCTAssertEqual(repaired?.standardizedFileURL, canonical.standardizedFileURL)
        var entrypointInfo = stat()
        XCTAssertEqual(lstat(entrypoint.path, &entrypointInfo), 0)
        XCTAssertEqual(entrypointInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            canonical.path
        )
        XCTAssertEqual(try String(contentsOf: entrypoint), "canonical-binary")

        // Symlink already converged: idempotent no-op.
        let again = try store.ensurePathEntrypointMatchesInstallAuthority(launchedExecutableURL: entrypoint)
        XCTAssertEqual(again?.standardizedFileURL, canonical.standardizedFileURL)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: entrypoint.path),
            canonical.path
        )
    }

    func testEnsurePathEntrypointMaterializesMalibuCliAlias() throws {
        // #1261: the branded `malibu-cli` alias is created (not just repaired)
        // alongside the canonical entrypoint, so self-updating providers gain
        // the command without re-running install.sh.
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)
        // Alias absent before convergence.
        let alias = localBin.appendingPathComponent("malibu-cli")
        XCTAssertFalse(FileManager.default.fileExists(atPath: alias.path))

        _ = try store.ensurePathEntrypointMatchesInstallAuthority(launchedExecutableURL: entrypoint)

        // Alias created as a symlink to the canonical *entrypoint* (stable), and
        // the chain resolves through to the canonical binary content.
        var aliasInfo = stat()
        XCTAssertEqual(lstat(alias.path, &aliasInfo), 0)
        XCTAssertEqual(aliasInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: alias.path),
            entrypoint.standardizedFileURL.path
        )
        XCTAssertTrue(store.aliasEntrypointIsOwnedSymlink(alias))
        XCTAssertEqual(try String(contentsOf: alias), "canonical-binary")

        // Idempotent: a converged alias is left untouched on a second pass.
        XCTAssertFalse(try store.convergeAliasPathEntrypoint())
    }

    func testConvergeAliasDoesNotClobberUnrelatedUserFile() throws {
        // #1261: malibu-cli is a newly introduced name; a user's own regular
        // file or a symlink to some other target at ~/.local/bin/malibu-cli must
        // be left untouched, and must not be treated as owned by uninstall.
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Canonical entrypoint present, so alias convergence is not short-circuited
        // by the damaged-install guard and actually exercises the leave-existing path.
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        // Case 1: user's own regular file at malibu-cli is preserved.
        let alias = localBin.appendingPathComponent("malibu-cli")
        try Data("user-own-tool".utf8).write(to: alias)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alias.path)
        XCTAssertFalse(try store.convergeAliasPathEntrypoint())
        XCTAssertEqual(try String(contentsOf: alias), "user-own-tool")
        XCTAssertFalse(store.aliasEntrypointIsOwnedSymlink(alias))

        // Case 2: a symlink to a *different* target -- even one whose basename is
        // `macprovider-cli` but is not our entrypoint -- is not owned, and
        // create-only convergence leaves it in place.
        try FileManager.default.removeItem(at: alias)
        let foreignTools = fixture.url.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: foreignTools, withIntermediateDirectories: true)
        let foreign = foreignTools.appendingPathComponent("macprovider-cli")
        try Data("foreign".utf8).write(to: foreign)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: foreign.path)
        XCTAssertFalse(store.aliasEntrypointIsOwnedSymlink(alias))
        XCTAssertFalse(try store.convergeAliasPathEntrypoint())
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: alias.path),
            foreign.path
        )
    }

    func testLoadInstalledPreferringInstallAuthorityFallsBackFromPathRegularFile() throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)
        let manifestFixture = try CompatibilityManifestFixture(
            root: install,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "b84b430aad74574e8a37bc052fe4f9863d0c0ce8",
            populateResources: true
        )

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        XCTAssertNil(
            CompatibilitySetManifest.loadInstalled(
                executableURL: entrypoint,
                expectedVersion: "1.8.48",
                publicKeyPEM: manifestPublicKey
            )
        )
        let installed = try XCTUnwrap(
            CompatibilitySetManifest.loadInstalledPreferringInstallAuthority(
                launchedExecutableURL: entrypoint,
                canonicalBinaryURL: canonical,
                expectedVersion: "1.8.48",
                publicKeyPEM: manifestPublicKey
            )
        )
        XCTAssertEqual(installed.compatibilitySetID, manifestFixture.compatibilitySetID)
        XCTAssertEqual(installed.version, "1.8.48")
    }

    func testLoadInstalledPreferringInstallAuthorityAcceptsNewerCanonicalThanPathExpectedVersion() throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)
        let manifestFixture = try CompatibilityManifestFixture(
            root: install,
            privateKey: manifestSigningKey,
            version: "1.8.57",
            providerCLIVersion: "1.8.57",
            malibuAppVersion: "1.8.43",
            commit: "ea9093e406c7c85764d65e21d31c12ddcca45208",
            populateResources: true
        )

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy-1.8.48".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        // Updater discovery may surface the newer install-authority set even
        // when the running PATH copy still expects 1.8.48.
        let installed = try XCTUnwrap(
            CompatibilitySetManifest.loadInstalledPreferringInstallAuthority(
                launchedExecutableURL: entrypoint,
                canonicalBinaryURL: canonical,
                expectedVersion: "1.8.48",
                allowProviderVersionMismatch: true,
                publicKeyPEM: manifestPublicKey
            )
        )
        XCTAssertEqual(installed.compatibilitySetID, manifestFixture.compatibilitySetID)
        XCTAssertEqual(installed.version, "1.8.57")
        XCTAssertEqual(installed.providerCLIVersion, "1.8.57")

        // Serve/runtime admission must not advertise that newer set while still
        // executing the stale PATH binary.
        XCTAssertNil(
            CompatibilitySetManifest.loadInstalledPreferringInstallAuthority(
                launchedExecutableURL: entrypoint,
                canonicalBinaryURL: canonical,
                expectedVersion: "1.8.48",
                allowProviderVersionMismatch: false,
                publicKeyPEM: manifestPublicKey
            )
        )
    }

    func testRequireCoordinatorAdmissionResolvesCurrentSetFromCanonicalWhenPathLacksSiblingSet() throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let install = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = install.appendingPathComponent("macprovider-cli")
        try Data("canonical-binary".utf8).write(to: canonical)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canonical.path)
        let currentFixture = try CompatibilityManifestFixture(
            root: install,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "b84b430aad74574e8a37bc052fe4f9863d0c0ce8",
            populateResources: true
        )
        let target = "Augustas11/macprovider:v1.8.57@ea9093e406c7c85764d65e21d31c12ddcca45208"
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        try store.persistCompatibilityAdmission(
            acceptedCompatibilitySetID: currentFixture.compatibilitySetID,
            recommendedCompatibilitySetID: target,
            now: observed,
            validitySeconds: 90
        )

        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)

        // Physical J1 shape: PATH regular file cannot resolve a sibling set, so
        // callers pass nil current — install authority must supply it.
        XCTAssertNoThrow(try store.requireCoordinatorCompatibilityTarget(
            target,
            currentCompatibilitySetID: nil,
            now: observed.addingTimeInterval(30),
            launchedExecutableURL: entrypoint
        ))
    }

    func testAutoUpdaterPathConvergeFailureRollsBackCanonicalBinary() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: payload,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        let manifestFixture = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        XCTAssertEqual(manifest.compatibilitySetID, manifestFixture.compatibilitySetID)

        // Unsafe PATH directory forces converge failure during activation.
        let localBin = fixture.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        let entrypoint = localBin.appendingPathComponent("macprovider-cli")
        try Data("stale-path-copy".utf8).write(to: entrypoint)

        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifest.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: false,
                    tier: nil,
                    encryptedLegValid: false,
                    attestationRequired: false,
                    attestationSatisfied: false,
                    tokenConfigured: true,
                    tokenValidated: false,
                    bearerlessDuplicate: false,
                    connected: false,
                    stableReason: "coordinator_disconnected"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: {
                store.resolveCanonicalInstallBinary(launchedExecutableURL: entrypoint)
            },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { false },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        do {
            try await updater.preserveMarkerAndSwapForTest(
                updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                target: "1.8.50",
                prepared: prepared,
                authorityMode: "signed_discovery_head",
                discoveryHead: head,
                requireCurrentTrustAtSwap: false
            )
            XCTFail("expected PATH converge failure to abort activation")
        } catch {
            // Production caller path must restore the canonical binary even when
            // PATH re-converge on rollback also fails closed (unsafe directory).
        }

        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertEqual(
            try String(contentsOf: binaryDirectory.appendingPathComponent("mlx.metallib")),
            "old-metal"
        )
        // Entrypoint left untouched under unsafe PATH directory (fail closed).
        XCTAssertEqual(try String(contentsOf: entrypoint), "stale-path-copy")
    }

    func testInterruptedCompatibilitySetCutoverRecoversAtEveryDestructivePhase() throws {
        for phase in CompatibilitySetCutoverPhase.allCases
        where phase != .enginePlistActivated && phase != .engineBinaryActivated {
            let fixture = try TempHome()
            let manifestSigningKey = P256.Signing.PrivateKey()
            let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
            let store = AutoUpdateMarkerStore(
                homeDirectory: fixture.url,
                compatibilityManifestPublicKeyPEM: manifestPublicKey
            )
            try store.ensureTrustedRoot()
            let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
            let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
            try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let liveBinary = live.appendingPathComponent("macprovider-cli")
            let newBinary = payload.appendingPathComponent("macprovider-cli")
            try Data("old-binary".utf8).write(to: liveBinary)
            try Data("new-binary".utf8).write(to: newBinary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
            try writeOwnedReleaseResources(in: live, prefix: "old")
            try writeOwnedReleaseResources(in: payload, prefix: "new")
            let priorManifestFixture = try CompatibilityManifestFixture(
                root: live,
                privateKey: manifestSigningKey,
                version: "1.8.40",
                providerCLIVersion: "1.8.40",
                malibuAppVersion: "1.8.40",
                commit: "1111111111111111111111111111111111111111",
                populateResources: false
            )
            let targetManifestFixture = try CompatibilityManifestFixture(
                root: payload,
                privateKey: manifestSigningKey,
                version: "1.8.42",
                providerCLIVersion: "1.8.40",
                malibuAppVersion: "1.8.41",
                commit: "2222222222222222222222222222222222222222",
                populateResources: false
            )
            let priorManifestData = try Data(
                contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)
            )
            let targetManifestData = try Data(
                contentsOf: payload.appendingPathComponent(CompatibilitySetManifest.fileName)
            )
            let priorManifest = try CompatibilitySetManifest.loadValidated(
                from: live,
                expectedProviderVersion: "1.8.40",
                publicKeyPEM: manifestPublicKey
            )
            XCTAssertEqual(priorManifest.compatibilitySetID, priorManifestFixture.compatibilitySetID)
            XCTAssertEqual(priorManifest.malibuAppVersion, "1.8.40")
            let targetManifest = try CompatibilitySetManifest.loadValidated(
                from: payload,
                expectedProviderVersion: "1.8.40",
                publicKeyPEM: manifestPublicKey
            )
            XCTAssertEqual(targetManifest.compatibilitySetID, targetManifestFixture.compatibilitySetID)
            XCTAssertEqual(targetManifest.version, "1.8.42")
            XCTAssertEqual(targetManifest.providerCLIVersion, "1.8.40")
            XCTAssertEqual(targetManifest.malibuAppVersion, "1.8.41")
            let applications = fixture.url.appendingPathComponent("Applications", isDirectory: true)
            try FileManager.default.createDirectory(
                at: applications,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let installedMalibu = applications.appendingPathComponent("Malibu.app", isDirectory: true)
            try writeMalibuAppFixture(
                at: installedMalibu,
                version: "1.8.40",
                compatibilityManifest: priorManifestData,
                marker: "old-app"
            )
            let stagedMalibu = fixture.url.appendingPathComponent("staged/Malibu.app", isDirectory: true)
            try writeMalibuAppFixture(
                at: stagedMalibu,
                version: "1.8.41",
                compatibilityManifest: targetManifestData,
                marker: "new-app"
            )

            let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            let watchdogDirectory = fixture.url.appendingPathComponent(".local/share/macprovider-watchdog", isDirectory: true)
            try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: watchdogDirectory, withIntermediateDirectories: true)
            let providerPlist = launchAgents.appendingPathComponent("live.malibu.provider.plist")
            let watchdogScript = watchdogDirectory.appendingPathComponent("macprovider-health-monitor")
            let watchdogPlist = launchAgents.appendingPathComponent("live.malibu.provider-watchdog.plist")
            let oldWatchdogPlist = try installedWatchdogPlist(home: fixture.url, installDirectory: live)
            try Data("old-provider-plist".utf8).write(to: providerPlist)
            try Data("old-watchdog".utf8).write(to: watchdogScript)
            try oldWatchdogPlist.write(to: watchdogPlist)

            let marker = try store.preserveReleaseRollbackBackup(
                binaryURL: liveBinary,
                updateID: UUID().uuidString.lowercased(),
                targetVersion: "1.8.40",
                previousVersion: "1.8.40",
                targetCompatibilitySetID: targetManifest.compatibilitySetID,
                targetCompatibilitySetSHA256: targetManifest.envelopeSHA256
            )
            try store.writePending(marker)

            var observedCheckpoint: CompatibilitySetCutoverPhase?
            XCTAssertThrowsError(
                try store.activateReleasePayload(
                    from: payload,
                    newBinary: newBinary,
                    to: liveBinary,
                    stagedMalibuApp: stagedMalibu,
                    rollbackMarker: marker,
                    cutoverCheckpoint: { checkpoint in
                        if checkpoint == phase {
                            observedCheckpoint = checkpoint
                            throw SimulatedCutoverInterruption.stop
                        }
                    }
                ),
                "phase \(phase.rawValue)"
            ) { error in
                XCTAssertEqual(
                    error as? SimulatedCutoverInterruption,
                    .stop,
                    "phase \(phase.rawValue)"
                )
                XCTAssertEqual(observedCheckpoint, phase, "phase \(phase.rawValue)")
            }
            let restartedStore = AutoUpdateMarkerStore(
                homeDirectory: fixture.url,
                compatibilityManifestPublicKeyPEM: manifestPublicKey
            )
            let persistedMarker = try XCTUnwrap(restartedStore.readPending(), "phase \(phase.rawValue)")

            let recovery = restartedStore.recoverOrphanedMarker(persistedMarker)
            guard case .restoredAwaitingReadiness(let awaitingPrevious) = recovery else {
                XCTFail(
                    "expected restoredAwaitingReadiness for phase \(phase.rawValue), got \(recovery)"
                )
                continue
            }
            XCTAssertEqual(
                awaitingPrevious.transactionState,
                .awaitingPreviousReadiness,
                "phase \(phase.rawValue)"
            )
            XCTAssertEqual(
                awaitingPrevious.previousCompatibilitySetID,
                priorManifestFixture.compatibilitySetID,
                "phase \(phase.rawValue)"
            )
            XCTAssertEqual(try String(contentsOf: liveBinary), "old-binary", "phase \(phase.rawValue)")
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("mlx.metallib")), "old-metal", "phase \(phase.rawValue)")
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("catalog-release/release.json")), "old-catalog", "phase \(phase.rawValue)")
            XCTAssertEqual(
                try Data(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)),
                priorManifestData,
                "phase \(phase.rawValue)"
            )
            let restoredManifest = try CompatibilitySetManifest.loadValidated(
                from: live,
                expectedProviderVersion: "1.8.40",
                publicKeyPEM: manifestPublicKey
            )
            XCTAssertEqual(
                restoredManifest.compatibilitySetID,
                priorManifestFixture.compatibilitySetID,
                "phase \(phase.rawValue)"
            )
            XCTAssertEqual(restoredManifest.malibuAppVersion, "1.8.40", "phase \(phase.rawValue)")
            XCTAssertEqual(try String(contentsOf: providerPlist), "old-provider-plist", "phase \(phase.rawValue)")
            XCTAssertEqual(try String(contentsOf: watchdogScript), "old-watchdog", "phase \(phase.rawValue)")
            XCTAssertEqual(try Data(contentsOf: watchdogPlist), oldWatchdogPlist, "phase \(phase.rawValue)")
            XCTAssertEqual(
                try String(contentsOf: installedMalibu.appendingPathComponent("Contents/Resources/test-marker")),
                "old-app",
                "phase \(phase.rawValue)"
            )
            XCTAssertEqual(
                try Data(
                    contentsOf: installedMalibu.appendingPathComponent(
                        "Contents/Resources/\(CompatibilitySetManifest.fileName)"
                    )
                ),
                priorManifestData,
                "phase \(phase.rawValue)"
            )
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: restartedStore.pendingURL.path),
                "phase \(phase.rawValue)"
            )
            try restartedStore.completeRestoredPreviousSet(awaitingPrevious)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: restartedStore.pendingURL.path),
                "phase \(phase.rawValue)"
            )
        }
    }

    func testStageBSplitEngineCutoverPreservationAndDowngradeGuards() throws {
        let engineTemplate = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Label</key><string>live.malibu.engine</string>
        <key>ProgramArguments</key><array><string>__ENGINE_BINARY_PATH__</string><string>serve</string><string>--config</string><string>__CONFIG_PATH__</string></array>
        <key>StandardOutPath</key><string>__LOG_DIR__/malibu-engine.out.log</string>
        <key>WorkingDirectory</key><string>__INSTALL_DIR__</string>
        <key>EnvironmentVariables</key><dict><key>HOME</key><string>__USER_HOME__</string></dict>
        </dict></plist>
        """

        @discardableResult
        func populateStageResources(in dir: URL, prefix: String, includeEngine: Bool, includeEngineTemplate: Bool) throws -> Data {
            try writeOwnedReleaseResources(in: dir, prefix: prefix)
            let localArtifacts = dir.appendingPathComponent(
                CompatibilitySetManifest.localArtifactDirectoryName,
                isDirectory: true
            )
            if includeEngineTemplate {
                try Data(engineTemplate.utf8).write(
                    to: localArtifacts.appendingPathComponent("engine-launch-agent.plist.template")
                )
            }
            if includeEngine {
                let eng = dir.appendingPathComponent("malibu-engine")
                try Data("\(prefix)-engine".utf8).write(to: eng)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: eng.path)
            }
            try CompatibilitySetRollbackPlan.canonicalSupportedData(includeEngine: includeEngine).write(
                to: localArtifacts.appendingPathComponent("updater-rollback.json")
            )
            return try Data(contentsOf: dir.appendingPathComponent(CompatibilitySetManifest.fileName))
        }

        // 1. Interrupted cutover recovery at Stage B engine phases restores malibu-engine and engine.plist.
        for phase in [CompatibilitySetCutoverPhase.enginePlistActivated, .engineBinaryActivated] {
            let fixture = try TempHome()
            let key = P256.Signing.PrivateKey()
            let pubPEM = key.publicKey.pemRepresentation
            let store = AutoUpdateMarkerStore(homeDirectory: fixture.url, compatibilityManifestPublicKeyPEM: pubPEM)
            try store.ensureTrustedRoot()
            let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
            let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
            try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let liveBinary = live.appendingPathComponent("macprovider-cli")
            let newBinary = payload.appendingPathComponent("macprovider-cli")
            try Data("old-binary".utf8).write(to: liveBinary)
            try Data("new-binary".utf8).write(to: newBinary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
            try populateStageResources(in: live, prefix: "old", includeEngine: true, includeEngineTemplate: true)
            try populateStageResources(in: payload, prefix: "new", includeEngine: true, includeEngineTemplate: true)
            _ = try CompatibilityManifestFixture(
                root: live, privateKey: key, version: "1.8.40", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.40",
                commit: "1111111111111111111111111111111111111111", populateResources: false, includeEngine: true
            )
            let targetManifestFixture = try CompatibilityManifestFixture(
                root: payload, privateKey: key, version: "1.8.42", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.41",
                commit: "2222222222222222222222222222222222222222", populateResources: false, includeEngine: true
            )
            let priorManifestData = try Data(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName))
            let targetManifestData = try Data(contentsOf: payload.appendingPathComponent(CompatibilitySetManifest.fileName))
            let targetManifest = try CompatibilitySetManifest.loadValidated(from: payload, expectedProviderVersion: "1.8.40", publicKeyPEM: pubPEM)

            let apps = fixture.url.appendingPathComponent("Applications", isDirectory: true)
            try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let installedMalibu = apps.appendingPathComponent("Malibu.app", isDirectory: true)
            try writeMalibuAppFixture(at: installedMalibu, version: "1.8.40", compatibilityManifest: priorManifestData, marker: "old-app")
            let stagedMalibu = fixture.url.appendingPathComponent("staged/Malibu.app", isDirectory: true)
            try writeMalibuAppFixture(at: stagedMalibu, version: "1.8.41", compatibilityManifest: targetManifestData, marker: "new-app")

            let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            let watchdogDir = fixture.url.appendingPathComponent(".local/share/macprovider-watchdog", isDirectory: true)
            try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: watchdogDir, withIntermediateDirectories: true)
            let providerPlist = launchAgents.appendingPathComponent("live.malibu.provider.plist")
            let enginePlist = launchAgents.appendingPathComponent("live.malibu.engine.plist")
            let watchdogScript = watchdogDir.appendingPathComponent("macprovider-health-monitor")
            let watchdogPlist = launchAgents.appendingPathComponent("live.malibu.provider-watchdog.plist")
            let splitProviderPlist = try PropertyListSerialization.data(
                fromPropertyList: [
                    "Label": "live.malibu.provider",
                    "ProgramArguments": [
                        liveBinary.path, "serve", "--config",
                        fixture.url.appendingPathComponent(".config/macprovider/config.yaml").path,
                        "--attach-engine", "--engine-socket", "/tmp/eng.sock", "--engine-attach-timeout", "45"
                    ],
                ],
                format: .xml,
                options: 0
            )
            try splitProviderPlist.write(to: providerPlist)
            try Data("old-engine-plist".utf8).write(to: enginePlist)
            try Data("old-watchdog".utf8).write(to: watchdogScript)
            try installedWatchdogPlist(home: fixture.url, installDirectory: live).write(to: watchdogPlist)

            let marker = try store.preserveReleaseRollbackBackup(
                binaryURL: liveBinary,
                updateID: UUID().uuidString.lowercased(),
                targetVersion: "1.8.40",
                previousVersion: "1.8.40",
                targetCompatibilitySetID: targetManifest.compatibilitySetID,
                targetCompatibilitySetSHA256: targetManifest.envelopeSHA256
            )
            try store.writePending(marker)
            XCTAssertThrowsError(
                try store.activateReleasePayload(
                    from: payload,
                    newBinary: newBinary,
                    to: liveBinary,
                    stagedMalibuApp: stagedMalibu,
                    rollbackMarker: marker,
                    cutoverCheckpoint: { checkpoint in
                        if checkpoint == phase {
                            throw SimulatedCutoverInterruption.stop
                        }
                    }
                )
            )
            let restartedStore = AutoUpdateMarkerStore(homeDirectory: fixture.url, compatibilityManifestPublicKeyPEM: pubPEM)
            let persistedMarker = try XCTUnwrap(restartedStore.readPending())
            guard case .restoredAwaitingReadiness(let awaitingPrevious) = restartedStore.recoverOrphanedMarker(persistedMarker) else {
                XCTFail("expected Stage B rollback recovery for phase \(phase.rawValue)")
                continue
            }
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("malibu-engine")), "old-engine")
            XCTAssertEqual(try String(contentsOf: enginePlist), "old-engine-plist")
            XCTAssertEqual(try Data(contentsOf: providerPlist), splitProviderPlist)
            try restartedStore.completeRestoredPreviousSet(awaitingPrevious)
        }

        // 2. Full Stage B activation preserves --attach-engine flags & rejects Stage B -> Stage A downgrade.
        let fixture = try TempHome()
        let key = P256.Signing.PrivateKey()
        let pubPEM = key.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url, compatibilityManifestPublicKeyPEM: pubPEM)
        try store.ensureTrustedRoot()
        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try populateStageResources(in: live, prefix: "old", includeEngine: true, includeEngineTemplate: true)
        try populateStageResources(in: payload, prefix: "new", includeEngine: true, includeEngineTemplate: true)
        _ = try CompatibilityManifestFixture(
            root: live, privateKey: key, version: "1.8.40", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.40",
            commit: "1111111111111111111111111111111111111111", populateResources: false, includeEngine: true
        )
        let targetManifestFixture = try CompatibilityManifestFixture(
            root: payload, privateKey: key, version: "1.8.42", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.41",
            commit: "2222222222222222222222222222222222222222", populateResources: false, includeEngine: true
        )
        let priorManifestData = try Data(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName))
        let targetManifestData = try Data(contentsOf: payload.appendingPathComponent(CompatibilitySetManifest.fileName))
        let targetManifest = try CompatibilitySetManifest.loadValidated(from: payload, expectedProviderVersion: "1.8.40", publicKeyPEM: pubPEM)

        let apps = fixture.url.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let installedMalibu = apps.appendingPathComponent("Malibu.app", isDirectory: true)
        try writeMalibuAppFixture(at: installedMalibu, version: "1.8.40", compatibilityManifest: priorManifestData, marker: "old-app")
        let stagedMalibu = fixture.url.appendingPathComponent("staged/Malibu.app", isDirectory: true)
        try writeMalibuAppFixture(at: stagedMalibu, version: "1.8.41", compatibilityManifest: targetManifestData, marker: "new-app")

        let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let watchdogDir = fixture.url.appendingPathComponent(".local/share/macprovider-watchdog", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: watchdogDir, withIntermediateDirectories: true)
        let providerPlist = launchAgents.appendingPathComponent("live.malibu.provider.plist")
        let enginePlist = launchAgents.appendingPathComponent("live.malibu.engine.plist")
        let watchdogScript = watchdogDir.appendingPathComponent("macprovider-health-monitor")
        let watchdogPlist = launchAgents.appendingPathComponent("live.malibu.provider-watchdog.plist")
        let splitProviderPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "Label": "live.malibu.provider",
                "ProgramArguments": [
                    liveBinary.path, "serve", "--config",
                    fixture.url.appendingPathComponent(".config/macprovider/config.yaml").path,
                    "--attach-engine", "--engine-socket", "/tmp/eng.sock", "--engine-attach-timeout", "45"
                ],
            ],
            format: .xml,
            options: 0
        )
        try splitProviderPlist.write(to: providerPlist)
        try Data("old-engine-plist".utf8).write(to: enginePlist)
        try Data("old-watchdog".utf8).write(to: watchdogScript)
        try installedWatchdogPlist(home: fixture.url, installDirectory: live).write(to: watchdogPlist)

        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: UUID().uuidString.lowercased(),
            targetVersion: "1.8.40",
            previousVersion: "1.8.40",
            targetCompatibilitySetID: targetManifest.compatibilitySetID,
            targetCompatibilitySetSHA256: targetManifest.envelopeSHA256
        )
        try store.activateReleasePayload(
            from: payload,
            newBinary: newBinary,
            to: liveBinary,
            stagedMalibuApp: stagedMalibu,
            rollbackMarker: marker
        )
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("malibu-engine")), "new-engine")
        let renderedProviderPlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: providerPlist), format: nil) as? [String: Any]
        )
        let renderedArgs = try XCTUnwrap(renderedProviderPlist["ProgramArguments"] as? [String])
        XCTAssertTrue(renderedArgs.contains("--attach-engine"))
        XCTAssertTrue(renderedArgs.contains("--engine-socket"))
        XCTAssertTrue(renderedArgs.contains("/tmp/eng.sock"))
        XCTAssertTrue(renderedArgs.contains("--engine-attach-timeout"))
        XCTAssertTrue(renderedArgs.contains("45"))
        let renderedEnginePlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: enginePlist), format: nil) as? [String: Any]
        )
        let renderedEngineArgs = try XCTUnwrap(renderedEnginePlist["ProgramArguments"] as? [String])
        XCTAssertEqual(renderedEngineArgs.first, live.appendingPathComponent("malibu-engine").path)

        // Downgrading an active split-engine node to a Stage A payload must fail closed.
        let stageAPayload = fixture.url.appendingPathComponent("stage-a-payload", isDirectory: true)
        try FileManager.default.createDirectory(at: stageAPayload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageABin = stageAPayload.appendingPathComponent("macprovider-cli")
        try Data("stage-a-bin".utf8).write(to: stageABin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stageABin.path)
        try populateStageResources(in: stageAPayload, prefix: "stagea", includeEngine: false, includeEngineTemplate: false)
        _ = try CompatibilityManifestFixture(
            root: stageAPayload, privateKey: key, version: "1.8.43", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.41",
            commit: "3333333333333333333333333333333333333333", populateResources: false, includeEngine: false
        )
        let liveCompatibilityDataBefore = try Data(contentsOf: live.appendingPathComponent("compatibility-set.json"))
        XCTAssertThrowsError(
            try store.activateReleasePayload(from: stageAPayload, newBinary: stageABin, to: liveBinary)
        ) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .trustedRootInvalid("split_engine_stage_a_downgrade_disallowed"))
        }
        // Verify failed Stage A downgrade left live split-engine state completely unmutated.
        XCTAssertEqual(try? String(contentsOf: live.appendingPathComponent("malibu-engine"), encoding: .utf8), "new-engine")
        XCTAssertTrue(FileManager.default.fileExists(atPath: enginePlist.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: providerPlist.path))
        XCTAssertEqual(try Data(contentsOf: live.appendingPathComponent("compatibility-set.json")), liveCompatibilityDataBefore)

        // Stage A payload carrying an unmanifested malibu-engine binary must be rejected.
        try Data("smuggled-engine".utf8).write(to: stageAPayload.appendingPathComponent("malibu-engine"))
        XCTAssertThrowsError(
            try store.activateReleasePayload(from: stageAPayload, newBinary: stageABin, to: liveBinary)
        ) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .trustedRootInvalid("release_local_artifact_members_invalid"))
        }
    }

    func testAutoUpdateMarkerStoreDefaultsCompatibilityManifestTrustToReleaseKey() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)

        XCTAssertEqual(
            store.compatibilityManifestPublicKeyPEM,
            SelfUpdate.checksumPublicKeyPEM
        )
    }

    func testExtendPendingDeadlinePersistsUpdatedMarkerDeadline() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, _, _) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let now = Date()
        let extended = try store.extendPendingDeadline(
            marker,
            readinessTimeoutSeconds: 900,
            now: now
        )
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let expected = formatter.string(from: now.addingTimeInterval(960))
        XCTAssertEqual(extended.markerDeadline, expected)
        XCTAssertEqual(try store.readPending()?.markerDeadline, expected)
    }

    func testRestoreBackupAwaitingPreviousReadinessExtendsRestoringDeadlineAcrossEngineReload() throws {
        let fixture = try TempHome()
        let key = P256.Signing.PrivateKey()
        let pubPEM = key.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url, compatibilityManifestPublicKeyPEM: pubPEM)
        try store.ensureTrustedRoot()

        let live = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let liveBinary = live.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: liveBinary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: liveBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: live, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: live, privateKey: key, version: "1.8.40", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.40",
            commit: "1111111111111111111111111111111111111111", populateResources: false, includeEngine: false
        )
        _ = try CompatibilityManifestFixture(
            root: payload, privateKey: key, version: "1.8.42", providerCLIVersion: "1.8.40", malibuAppVersion: "1.8.41",
            commit: "2222222222222222222222222222222222222222", populateResources: false, includeEngine: false
        )
        let targetManifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.40",
            publicKeyPEM: pubPEM
        )

        let apps = fixture.url.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let installedMalibu = apps.appendingPathComponent("Malibu.app", isDirectory: true)
        try writeMalibuAppFixture(
            at: installedMalibu,
            version: "1.8.40",
            compatibilityManifest: try Data(contentsOf: live.appendingPathComponent(CompatibilitySetManifest.fileName)),
            marker: "old-app"
        )
        let marker = try store.preserveReleaseRollbackBackup(
            binaryURL: liveBinary,
            updateID: UUID().uuidString.lowercased(),
            targetVersion: "1.8.40",
            previousVersion: "1.8.40",
            targetCompatibilitySetID: targetManifest.compatibilitySetID,
            targetCompatibilitySetSHA256: targetManifest.envelopeSHA256,
            readinessTimeoutSeconds: 120
        )
        try store.writePending(marker)

        var observedRestoringDeadline: Date?
        let beforeTest = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        _ = try store.restoreBackupAwaitingPreviousReadiness(
            marker,
            readinessTimeoutSeconds: 120,
            beforeMarkAwaitingReadiness: {
                let persisted = try XCTUnwrap(store.readPending())
                XCTAssertEqual(persisted.transactionState, .restoringPrevious)
                observedRestoringDeadline = formatter.date(from: persisted.markerDeadline)
            }
        )
        let deadline = try XCTUnwrap(observedRestoringDeadline)
        XCTAssertGreaterThanOrEqual(deadline, beforeTest.addingTimeInterval(940))
    }

    func testShouldReloadEngineAfterActivationSkipsWhenEngineArtifactsAndSocketUnchanged() throws {
        let fixture = try TempHome()
        let installDir = fixture.url.appendingPathComponent("macprovider", isDirectory: true)
        let launchAgents = fixture.url.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let bundleDir = installDir.appendingPathComponent("mlx.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)

        let engineURL = installDir.appendingPathComponent("malibu-engine")
        let metallibURL = installDir.appendingPathComponent("mlx.metallib")
        let enginePlistURL = launchAgents.appendingPathComponent("live.malibu.engine.plist")
        let bundleFileURL = bundleDir.appendingPathComponent("weights.bin")

        try Data("engine-v1".utf8).write(to: engineURL)
        try Data("metallib-v1".utf8).write(to: metallibURL)
        try Data("plist-v1".utf8).write(to: enginePlistURL)
        try Data("bundle-v1".utf8).write(to: bundleFileURL)

        let pre = try XCTUnwrap(SelfUpdate.engineReloadFingerprint(installDirectory: installDir, homeDirectory: fixture.url))
        let postSame = try XCTUnwrap(SelfUpdate.engineReloadFingerprint(installDirectory: installDir, homeDirectory: fixture.url))
        XCTAssertEqual(pre, postSame)

        // Stage B -> B unchanged with live engine loaded & socket ready skips reload.
        XCTAssertFalse(
            SelfUpdate.shouldReloadEngineAfterActivation(
                preFingerprint: pre,
                postFingerprint: postSame,
                homeDirectory: fixture.url,
                serviceLoaded: { _ in true },
                socketReady: { _ in true }
            )
        )
        // If engine socket is unavailable or service is unloaded, must reload.
        XCTAssertTrue(
            SelfUpdate.shouldReloadEngineAfterActivation(
                preFingerprint: pre,
                postFingerprint: postSame,
                homeDirectory: fixture.url,
                serviceLoaded: { _ in true },
                socketReady: { _ in false }
            )
        )
        XCTAssertTrue(
            SelfUpdate.shouldReloadEngineAfterActivation(
                preFingerprint: pre,
                postFingerprint: postSame,
                homeDirectory: fixture.url,
                serviceLoaded: { _ in false },
                socketReady: { _ in true }
            )
        )

        // Changing malibu-engine or metallib or bundle or engine plist forces reload.
        try Data("engine-v2".utf8).write(to: engineURL)
        let postEngineChanged = SelfUpdate.engineReloadFingerprint(installDirectory: installDir, homeDirectory: fixture.url)
        XCTAssertNotEqual(pre, postEngineChanged)
        XCTAssertTrue(
            SelfUpdate.shouldReloadEngineAfterActivation(
                preFingerprint: pre,
                postFingerprint: postEngineChanged,
                homeDirectory: fixture.url,
                serviceLoaded: { _ in true },
                socketReady: { _ in true }
            )
        )

        try Data("engine-v1".utf8).write(to: engineURL)
        try Data("bundle-v2".utf8).write(to: bundleFileURL)
        let postBundleChanged = SelfUpdate.engineReloadFingerprint(installDirectory: installDir, homeDirectory: fixture.url)
        XCTAssertTrue(
            SelfUpdate.shouldReloadEngineAfterActivation(
                preFingerprint: pre,
                postFingerprint: postBundleChanged,
                homeDirectory: fixture.url,
                serviceLoaded: { _ in true },
                socketReady: { _ in true }
            )
        )
    }

    func testLegacyBinaryOnlyPendingMarkerEncodingOmitsReleaseSnapshotFields() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, _, _) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )

        let raw = try Data(contentsOf: store.pendingURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertNil(object["release_backup_path"])
        XCTAssertNil(object["release_backup_sha256"])
        XCTAssertEqual(try store.readPending(), marker)
    }

    func testOrphanPendingMarkerWithMissingOrCorruptBackupQuarantinesWithoutRestore() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(store: store, fixture: fixture, backupContents: "wrong", targetContents: "new")

        let outcome = store.recoverOrphanedMarker(marker)

        guard case .backupCorrupt(let recovered, _) = outcome else {
            return XCTFail("expected backupCorrupt, got \(outcome)")
        }
        XCTAssertEqual(recovered, marker)
        XCTAssertEqual(try String(contentsOf: binary), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: store.root.path)
            .filter { $0.hasPrefix("pending-quarantined-") && $0.hasSuffix(".json") }
        XCTAssertEqual(quarantined.count, 1)
        XCTAssertNil(store.cooldown(target: marker.targetVersion, failureClass: .orphanedPendingMarker))
    }

    func testOrphanPendingMarkerRejectsBackupOutsideDerivedRollbackPath() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        var (marker, binary, backup) = try makePendingMarkerFixture(store: store, fixture: fixture, backupContents: "old", targetContents: "new")
        let attackerBackup = fixture.url.appendingPathComponent("attacker-backup")
        try Data("old".utf8).write(to: attackerBackup)
        marker = AutoUpdatePendingMarker(
            updateID: marker.updateID,
            targetVersion: marker.targetVersion,
            targetPath: marker.targetPath,
            backupPath: attackerBackup.path,
            size: marker.size,
            mode: marker.mode,
            sha256: marker.sha256,
            markerDeadline: marker.markerDeadline
        )
        try store.writePending(marker)

        let outcome = store.recoverOrphanedMarker(marker)

        guard case .backupCorrupt = outcome else {
            return XCTFail("expected backupCorrupt, got \(outcome)")
        }
        XCTAssertEqual(try String(contentsOf: binary), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: attackerBackup.path))
    }

    func testSuccessCleanupIsIdempotentAcrossCrashSteps() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(store: store, fixture: fixture, backupContents: "old", targetContents: "new")
        let sentinel = store.successSentinelPath(binaryURL: binary, updateID: marker.updateID)

        try store.writeSuccessSentinel(binaryURL: binary, updateID: marker.updateID, targetVersion: marker.targetVersion)
        try store.completeSuccessfulUpdate(marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        try store.writePending(marker)
        try Data("old".utf8).write(to: backup)
        FileManager.default.createFile(atPath: store.lockURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        store.clearPending()
        try store.completeSuccessfulUpdate(marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        try store.finalizeSuccessfulUpdate(marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    }

    func testMarkerValidationRejectsUppercaseShaAndNonCanonicalVersion() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binary = fixture.url.appendingPathComponent("bin/macprovider-cli")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = AutoUpdatePendingMarker(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "v1.7.0",
            targetPath: binary.path,
            backupPath: binary.deletingLastPathComponent().appendingPathComponent(".macprovider-cli.rollback-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee").path,
            size: 0,
            mode: 0o755,
            sha256: String(repeating: "A", count: 64),
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(from: Date().addingTimeInterval(300))
        )
        XCTAssertThrowsError(try store.validateMarker(marker))
    }

    func testCoordinatorCompatibilityAdmissionRequiresFreshExactCurrentAndTargetSets() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let current = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let observed = Date(timeIntervalSince1970: 1_800_000_000)

        try store.persistCompatibilityAdmission(
            acceptedCompatibilitySetID: current,
            recommendedCompatibilitySetID: target,
            now: observed,
            validitySeconds: 90
        )

        XCTAssertNoThrow(try store.requireCoordinatorCompatibilityTarget(
            target,
            currentCompatibilitySetID: current,
            now: observed.addingTimeInterval(45)
        ))
        XCTAssertThrowsError(try store.requireCoordinatorCompatibilityTarget(
            target,
            currentCompatibilitySetID: target,
            now: observed.addingTimeInterval(45)
        ))
        XCTAssertThrowsError(try store.requireCoordinatorCompatibilityTarget(
            current,
            currentCompatibilitySetID: current,
            now: observed.addingTimeInterval(45)
        ))
        XCTAssertThrowsError(try store.requireCoordinatorCompatibilityTarget(
            target,
            currentCompatibilitySetID: current,
            now: observed.addingTimeInterval(91)
        ))
    }

    /// #610 first-hop: public pre-fix CLI 1.8.48 still requires a fresh
    /// coordinator admission whose accepted set is the installed v1.8.48 set
    /// and whose recommended set is the recovery target. Production exposes
    /// that contract via coordinator `first_hop_bridge_ids` without widening
    /// buyer-serving acceptance. After the hop, #631 signed_release authority
    /// no longer needs this record (`testSignedReleaseDiscoverySwapDoesNotRequireCoordinatorTrust`).
    func testPublicPreFixFirstHopAdmissionMatchesExactV1848SetAndRecoveryTarget() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let publicPreFixSet = "Augustas11/macprovider:v1.8.48@b84b430aad74574e8a37bc052fe4f9863d0c0ce8"
        let recoveryTargetSet = "Augustas11/macprovider:v1.8.56@0937d230cb7bbfe779480ffb72dbb6ea78d0a14b"
        let observed = Date(timeIntervalSince1970: 1_800_000_000)

        try store.persistCompatibilityAdmission(
            acceptedCompatibilitySetID: publicPreFixSet,
            recommendedCompatibilitySetID: recoveryTargetSet,
            now: observed,
            validitySeconds: 90
        )

        XCTAssertNoThrow(try store.requireCoordinatorCompatibilityTarget(
            recoveryTargetSet,
            currentCompatibilitySetID: publicPreFixSet,
            now: observed.addingTimeInterval(30)
        ))
        // A mismatched recommendation (for example latest drifted from Pearl
        // target_id) must keep the immutable 1.8.48 updater fail-closed.
        XCTAssertThrowsError(try store.requireCoordinatorCompatibilityTarget(
            "Augustas11/macprovider:v1.8.55@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            currentCompatibilitySetID: publicPreFixSet,
            now: observed.addingTimeInterval(30)
        )) { error in
            guard case AutoUpdateMarkerError.compatibilityAdmissionRequired(let reason) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(reason, "recommended_set_mismatch")
        }
    }

    func testCoordinatorCompatibilityAdmissionRejectsUnknownFieldsAndClearsDurably() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let current = "Augustas11/macprovider:v1.8.3@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let target = "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        try store.persistCompatibilityAdmission(
            acceptedCompatibilitySetID: current,
            recommendedCompatibilitySetID: target
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: store.compatibilityAdmissionURL))
                as? [String: Any]
        )
        object["unexpected"] = true
        let tampered = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try tampered.write(to: store.compatibilityAdmissionURL, options: .atomic)

        XCTAssertThrowsError(try store.readCompatibilityAdmissionForTest())
        try store.clearCompatibilityAdmission()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.compatibilityAdmissionURL.path))
    }

    func testSignedReleaseDiscoveryVerifiesSignatureExpiryAndTamperResistance() throws {
        let privateKey = P256.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let signed = signedDiscoveryPayload(
            sequence: 7,
            targetSetID: "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            artifactIndexSHA256: String(repeating: "b", count: 64),
            issuedAt: now.addingTimeInterval(-60),
            expiresAt: now.addingTimeInterval(300),
            minimum: "1.8.0",
            revoked: ["1.7.9"]
        )
        let headData = try canonicalJSON(["schema_version": SignedReleaseDiscoveryHead.envelopeSchema, "signed": signed])
        let signedBytes = try canonicalJSON(signed)
        let signature = try privateKey.signature(for: SHA256.hash(data: signedBytes)).derRepresentation

        let head = try SignedReleaseDiscoveryHead.loadVerified(
            headData: headData,
            signatureData: signature,
            now: now,
            publicKeyPEM: privateKey.publicKey.pemRepresentation
        )

        XCTAssertEqual(head.releaseSequence, 7)
        XCTAssertEqual(head.targetVersion, "1.8.4")
        XCTAssertEqual(head.targetArtifactIndexSHA256, String(repeating: "b", count: 64))
        XCTAssertEqual(head.signedPolicyMinimum, "1.8.0")
        XCTAssertEqual(head.signedPolicyRevoked, ["1.7.9"])

        var tampered = headData
        tampered[tampered.count - 2] = UInt8(ascii: "c")
        XCTAssertThrowsError(try SignedReleaseDiscoveryHead.loadVerified(
            headData: tampered,
            signatureData: signature,
            now: now,
            publicKeyPEM: privateKey.publicKey.pemRepresentation
        )) { error in
            guard case .discoveryHeadInvalid? = error as? UpdateError else {
                return XCTFail("expected discoveryHeadInvalid, got \(error)")
            }
        }

        // expires_at is structural only (#1938): a head past its calendar date,
        // signed with a window longer than the old 168h cap, still verifies.
        let pastExpiry = signedDiscoveryPayload(
            sequence: 8,
            targetSetID: "Augustas11/macprovider:v1.8.5@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            artifactIndexSHA256: String(repeating: "c", count: 64),
            issuedAt: now.addingTimeInterval(-30 * 86_400),
            expiresAt: now.addingTimeInterval(-1)
        )
        let pastExpiryData = try canonicalJSON(["schema_version": SignedReleaseDiscoveryHead.envelopeSchema, "signed": pastExpiry])
        let pastExpirySignature = try privateKey.signature(for: SHA256.hash(data: try canonicalJSON(pastExpiry))).derRepresentation
        let pastExpiryHead = try SignedReleaseDiscoveryHead.loadVerified(
            headData: pastExpiryData,
            signatureData: pastExpirySignature,
            now: now,
            publicKeyPEM: privateKey.publicKey.pemRepresentation
        )
        XCTAssertEqual(pastExpiryHead.releaseSequence, 8)

        let futureIssued = signedDiscoveryPayload(
            sequence: 9,
            targetSetID: "Augustas11/macprovider:v1.8.5@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            artifactIndexSHA256: String(repeating: "c", count: 64),
            issuedAt: now.addingTimeInterval(600),
            expiresAt: now.addingTimeInterval(1_200)
        )
        let futureData = try canonicalJSON(["schema_version": SignedReleaseDiscoveryHead.envelopeSchema, "signed": futureIssued])
        let futureSignature = try privateKey.signature(for: SHA256.hash(data: try canonicalJSON(futureIssued))).derRepresentation
        XCTAssertThrowsError(try SignedReleaseDiscoveryHead.loadVerified(
            headData: futureData,
            signatureData: futureSignature,
            now: now,
            publicKeyPEM: privateKey.publicKey.pemRepresentation
        )) { error in
            guard case .discoveryHeadExpired? = error as? UpdateError else {
                return XCTFail("expected discoveryHeadExpired, got \(error)")
            }
        }
    }

    func testDiscoveryStateRejectsReplayAndEquivocationBeforeMutation() throws {
        let privateKey = P256.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let first = try signedDiscoveryHead(
            sequence: 10,
            targetSetID: "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            privateKey: privateKey,
            now: now
        )
        let replay = try signedDiscoveryHead(
            sequence: 9,
            targetSetID: "Augustas11/macprovider:v1.8.3@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            privateKey: privateKey,
            now: now
        )
        let equivocation = try signedDiscoveryHead(
            sequence: 10,
            targetSetID: "Augustas11/macprovider:v1.8.5@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            privateKey: privateKey,
            now: now
        )

        try store.acceptDiscoveryHead(first)
        XCTAssertEqual(try XCTUnwrap(store.readDiscoveryStateForTest()).releaseSequence, 10)
        XCTAssertThrowsError(try store.acceptDiscoveryHead(replay)) { error in
            guard case .discoveryHeadReplay? = error as? UpdateError else {
                return XCTFail("expected discoveryHeadReplay, got \(error)")
            }
        }
        XCTAssertThrowsError(try store.acceptDiscoveryHead(equivocation)) { error in
            guard case .discoveryHeadEquivocation? = error as? UpdateError else {
                return XCTFail("expected discoveryHeadEquivocation, got \(error)")
            }
        }
    }

    func testSignedReleasePendingMarkerRequiresDiscoveryAndExactTargetSetBinding() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binary = fixture.url.appendingPathComponent("bin/macprovider-cli")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let backup = binary.deletingLastPathComponent().appendingPathComponent(".macprovider-cli.rollback-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        let base = AutoUpdatePendingMarker(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.8.4",
            targetPath: binary.path,
            backupPath: backup.path,
            size: 0,
            mode: 0o755,
            sha256: String(repeating: "a", count: 64),
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(from: Date().addingTimeInterval(300)),
            targetCompatibilitySetID: "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            targetCompatibilitySetSHA256: String(repeating: "b", count: 64),
            updateAuthorityMode: "signed_release"
        )

        XCTAssertThrowsError(try store.validateMarker(base))

        let bound = AutoUpdatePendingMarker(
            updateID: base.updateID,
            targetVersion: base.targetVersion,
            targetPath: base.targetPath,
            backupPath: base.backupPath,
            size: base.size,
            mode: base.mode,
            sha256: base.sha256,
            markerDeadline: base.markerDeadline,
            targetCompatibilitySetID: base.targetCompatibilitySetID,
            targetCompatibilitySetSHA256: base.targetCompatibilitySetSHA256,
            discoveryHeadSequence: 12,
            discoveryHeadSHA256: String(repeating: "c", count: 64),
            updateAuthorityMode: "signed_release"
        )
        XCTAssertNoThrow(try store.validateMarker(bound))
    }

    func testRollbackTargetDisallowedByPersistedMinimumOrRevocation() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        var (marker, binary, _) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        marker = AutoUpdatePendingMarker(
            updateID: marker.updateID,
            targetVersion: marker.targetVersion,
            targetPath: marker.targetPath,
            backupPath: marker.backupPath,
            size: marker.size,
            mode: marker.mode,
            sha256: marker.sha256,
            markerDeadline: marker.markerDeadline,
            previousVersion: "1.6.9"
        )
        try await store.updateSignedPolicy(minimum: "1.7.0", revoked: [])

        XCTAssertThrowsError(try store.restoreBackupAwaitingPreviousReadiness(marker)) { error in
            XCTAssertEqual(error as? AutoUpdateMarkerError, .rollbackTargetDisallowed)
        }
        XCTAssertEqual(try String(contentsOf: binary), "new")
    }

    func testSuccessSentinelBindsExactCompatibilitySetIdentityAndDigest() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        var (marker, binary, _) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        marker = AutoUpdatePendingMarker(
            updateID: marker.updateID,
            targetVersion: marker.targetVersion,
            targetPath: marker.targetPath,
            backupPath: marker.backupPath,
            size: marker.size,
            mode: marker.mode,
            sha256: marker.sha256,
            markerDeadline: marker.markerDeadline,
            targetCompatibilitySetID: "Augustas11/macprovider:v1.7.0@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            targetCompatibilitySetSHA256: String(repeating: "d", count: 64)
        )

        try store.writeSuccessSentinel(binaryURL: binary, marker: marker)
        let payload = try store.readSuccessSentinel(store.successSentinelPath(binaryURL: binary, updateID: marker.updateID))
        XCTAssertEqual(payload.targetCompatibilitySetID, marker.targetCompatibilitySetID)
        XCTAssertEqual(payload.targetCompatibilitySetSHA256, marker.targetCompatibilitySetSHA256)

        let sentinel = store.successSentinelPath(binaryURL: binary, updateID: marker.updateID)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sentinel)) as? [String: Any])
        object["target_compatibility_set_sha256"] = String(repeating: "e", count: 64)
        try canonicalJSON(object).write(to: sentinel, options: .atomic)
        let tampered = try store.readSuccessSentinel(sentinel)
        XCTAssertNotEqual(tampered.targetCompatibilitySetSHA256, marker.targetCompatibilitySetSHA256)
    }

    func testNotifyOnlyTrustDoesNotCreateAutoupdateState() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                // Provider config opts out of provisional autoupdate
                // (`auto_update_accept_provisional: false`), so provisional
                // trust is "notify only" — the scenario the test name
                // promises. Without this override, v1.8.16's default
                // `acceptProvisional=true` treats provisional as eligible
                // and autoupdate state DOES get created.
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "provisional",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: false,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true,
                    stableReason: "tier_demoted",
                    acceptProvisional: false
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        await updater.handleCoordinatorRecommendation("1.7.0")

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "tier_demoted")
    }

    func testTrustLossBetweenAuthAndSwapAbortsAutoupdate() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let trustCalls = AutoUpdateCounter()
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                if trustCalls.incrementAndGet() == 1 {
                    return AutoUpdateTrustState(
                        v2Accepted: true,
                        tier: "pinned",
                        encryptedLegValid: true,
                        attestationRequired: false,
                        attestationSatisfied: true,
                        tokenConfigured: true,
                        tokenValidated: true,
                        bearerlessDuplicate: false,
                        connected: true
                    )
                }
                // Provider config opts out of provisional autoupdate
                // (`auto_update_accept_provisional: false`), so the tier
                // demotion between auth and swap DOES disqualify the
                // update — the scenario the test name promises. Without
                // this override, v1.8.16's default `acceptProvisional=true`
                // treats provisional as eligible and execution falls
                // through to the release API.
                return AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "provisional",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true,
                    stableReason: "tier_demoted",
                    acceptProvisional: false
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        await updater.handleCoordinatorRecommendation("1.7.0")

        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.trustStateLost.rawValue)
        XCTAssertEqual(event?["reason"] as? String, "tier_demoted")
    }

    func testSignedReleaseDiscoverySwapDoesNotRequireCoordinatorTrust() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: payload,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        let priorManifestFixture = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        let manifestFixture = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        XCTAssertEqual(priorManifestFixture.compatibilitySetID, "Augustas11/macprovider:v1.8.48@1111111111111111111111111111111111111111")
        XCTAssertEqual(manifest.compatibilitySetID, manifestFixture.compatibilitySetID)
        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifest.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: false,
                    tier: nil,
                    encryptedLegValid: false,
                    attestationRequired: false,
                    attestationSatisfied: false,
                    tokenConfigured: true,
                    tokenValidated: false,
                    bearerlessDuplicate: false,
                    connected: false,
                    stableReason: "coordinator_disconnected"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        try await updater.preserveMarkerAndSwapForTest(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            target: "1.8.50",
            prepared: prepared,
            authorityMode: "signed_release",
            discoveryHead: head,
            requireCurrentTrustAtSwap: false
        )

        XCTAssertEqual(try String(contentsOf: binary), "new-binary")
        let marker = try XCTUnwrap(store.readPending())
        XCTAssertEqual(marker.updateAuthorityMode, "signed_release")
        XCTAssertEqual(marker.discoveryHeadSequence, 12)
        XCTAssertEqual(marker.targetCompatibilitySetID, manifest.compatibilitySetID)
        XCTAssertEqual(marker.targetCompatibilitySetSHA256, manifest.envelopeSHA256)
    }

    // SPEC-020-R005 round-6 HIGH: the swap-boundary gate is the authoritative
    // precedence check. When it returns .abort at the swap boundary, the payload is
    // NOT activated (binary unchanged) and the pending marker is unwound — proving
    // the gate sits AT the swap and aborts the terminal action itself.
    /// Where the live downgrade authorization is withdrawn in a full
    /// coordinator-rail downgrade run.
    private enum R007Withdrawal { case never, duringDrain, afterEviction }

    /// Drives a full SPEC-020-R007 downgrade (1.8.233 -> 1.8.232) through drain,
    /// swap, eviction and restart, withdrawing the live authorization at the
    /// given point. Returns the updater outcome, the bytes the restart callback
    /// saw (nil when no restart ran), and the final live binary bytes.
    private func runR007Downgrade(withdraw: R007Withdrawal) async throws -> (
        outcome: AutoUpdater.RecommendationOutcome,
        restartSaw: [String],
        binary: String,
        pendingAfter: AutoUpdatePendingMarker?
    ) {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url, compatibilityManifestPublicKeyPEM: manifestPublicKey)
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("revoked-binary".utf8).write(to: binary)
        try Data("previous-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        let installed = try CompatibilityManifestFixture(
            root: binaryDirectory, privateKey: manifestSigningKey,
            version: "1.8.233", providerCLIVersion: "1.8.233", malibuAppVersion: "1.8.233",
            commit: "1111111111111111111111111111111111111111", populateResources: false
        )
        _ = try CompatibilityManifestFixture(
            root: payload, privateKey: manifestSigningKey,
            version: "1.8.232", providerCLIVersion: "1.8.232", malibuAppVersion: "1.8.232",
            commit: "2222222222222222222222222222222222222222", populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload, expectedProviderVersion: "1.8.232", publicKeyPEM: manifestPublicKey
        )
        let scratch = fixture.url.appendingPathComponent("prepare-scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let prepared = PreparedSelfUpdate(
            tempDir: scratch, newBinary: newBinary, stagedMalibuApp: nil, signedPolicy: nil,
            compatibilityManifest: manifest, artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let notice = CoordinatorRevocationNotice(
            revokedCompatibilitySetID: installed.compatibilitySetID,
            recommendedCompatibilitySetID: manifest.compatibilitySetID
        )
        let live = AutoUpdateLiveFlag()
        live.value = true
        let trust = r005PinnedTrust()
        let restartSaw = LockedStringRecorder()
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.providerID = "provider-test"
        var updater = AutoUpdater(
            config: config,
            currentVersion: "1.8.233",
            providerStatus: r005Status(),
            expectedCompatibilitySetID: manifest.compatibilitySetID,
            coordinatorRevocation: notice,
            liveRevocation: { body in
                try body(LiveDowngradeAuthorization(
                    trust: trust,
                    notice: live.value ? notice : nil,
                    recommendedCompatibilitySetID: manifest.compatibilitySetID,
                    recommendedBinaryVersion: "1.8.232",
                    sessionGeneration: 5
                ))
            },
            downgradeSessionGeneration: 5,
            markerStore: store,
            trustProvider: { trust },
            drain: { _ in
                if withdraw == .duringDrain { live.value = false }
                return true
            },
            sendReady: {},
            restartLaunchd: { restartSaw.append((try? String(contentsOf: binary, encoding: .utf8)) ?? "?") },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            lifecycleLeaseStore: ProviderLifecycleLeaseStore(
                url: ProviderLifecycleLeaseStore.candidateURL(rootDirectory: fixture.url)
            ),
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() },
            evictStaleLocalStatusOwner: { _, _ in
                if withdraw == .afterEviction { live.value = false }
            }
        )
        updater.preparedReleaseForTest = { _ in prepared }
        let outcome = await updater.handleCoordinatorRecommendation("1.8.232")
        // Inspect while the fixture still exists (TempHome deletes it on return).
        let pendingAfter = try store.readPending()
        return (outcome, restartSaw.snapshot(), try String(contentsOf: binary, encoding: .utf8), pendingAfter)
    }

    // SPEC-020-R007: authorization withdrawn during the drain aborts before any
    // backup or activation: the revoked build keeps running, nothing restarts,
    // and the abort event is emitted.
    func testRevokedBuildDowngradeAbortsWhenAuthorizationIsWithdrawnDuringDrain() async throws {
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let run = try await runR007Downgrade(withdraw: .duringDrain)
        XCTAssertEqual(run.binary, "revoked-binary", "no activation")
        XCTAssertEqual(run.restartSaw, [], "no restart")
        XCTAssertNil(run.pendingAfter, "no pending transaction remains")
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "downgrade_authorization_changed")
        // The post-drain check refused before any backup: a refusal that only
        // came from the later activation gate would be a .swap-phase event.
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.eligibility.rawValue)
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.trustStateLost.rawValue)
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
    }

    // SPEC-020-R007: authorization withdrawn after the pre-restart eviction
    // refuses the restart into the older release inside the critical section:
    // the swap is rolled back, the older release never starts (the only
    // restart is the rollback's, of the restored revoked build), and the abort
    // event is emitted.
    func testRevokedBuildDowngradeAbortsWhenAuthorizationIsWithdrawnAfterEviction() async throws {
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let run = try await runR007Downgrade(withdraw: .afterEviction)
        XCTAssertEqual(run.binary, "revoked-binary", "the swap is rolled back")
        XCTAssertEqual(run.restartSaw, ["revoked-binary"], "only the rollback's restart of the restored revoked build ran; the older release never started")
        // The restored revoked build awaits its readiness proof (retired by the
        // held session on local health, SPEC-020-R007); it is not the target.
        XCTAssertEqual(run.pendingAfter?.transactionState, .awaitingPreviousReadiness)
        XCTAssertEqual(run.pendingAfter?.previousVersion, "1.8.233")
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "downgrade_authorization_changed")
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
    }

    // Control for the two withdrawal tests: with the authorization live the
    // same run activates the older release and restarts into it.
    func testRevokedBuildDowngradeHarnessCompletesWhileAuthorized() async throws {
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let run = try await runR007Downgrade(withdraw: .never)
        XCTAssertEqual(run.binary, "previous-binary")
        XCTAssertEqual(run.restartSaw, ["previous-binary"])
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "launchctl_restart_invoked")
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
    }

    // The signed-policy lock serializes a policy persist (for example from a
    // concurrent manual `update --check` in another process) behind a
    // downgrade's final policy check and mutation.
    func testSignedPolicyPersistWaitsForTheSignedPolicyLock() async throws {
        let fixture = try TempHome()
        let holder = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let writer = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try holder.ensureTrustedRoot()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let thread = Thread {
            try? holder.withSignedPolicyLock {
                entered.signal()
                release.wait()
            }
        }
        thread.start()
        entered.wait()
        let written = AutoUpdateLiveFlag()
        let persist = Task {
            try await writer.updateSignedPolicy(minimum: nil, revoked: ["1.8.232"])
            written.value = true
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(written.value, "the persist must wait while the lock is held")
        XCTAssertFalse(writer.effectivePolicy().revoked.contains("1.8.232"))
        release.signal()
        try await persist.value
        XCTAssertTrue(writer.effectivePolicy().revoked.contains("1.8.232"))
    }

    // SPEC-020-R007: a downgrade activates only inside the session actor's
    // critical section, after the live authorization is proven there. A
    // withdrawn authorization aborts before activation and leaves no pending
    // transaction; a live one activates.
    func testDowngradeActivationRunsOnlyInsideTheLiveAuthorizationSection() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        let manifestFixture = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        XCTAssertEqual(manifest.compatibilitySetID, manifestFixture.compatibilitySetID)
        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifest.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let notice = CoordinatorRevocationNotice(
            revokedCompatibilitySetID: "Augustas11/macprovider:v1.8.48@1111111111111111111111111111111111111111",
            recommendedCompatibilitySetID: manifest.compatibilitySetID
        )
        let live = AutoUpdateLiveFlag()
        let bodies = AutoUpdateCounter()
        let trust = r005PinnedTrust()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: r005Status(),
            expectedCompatibilitySetID: manifest.compatibilitySetID,
            coordinatorRevocation: notice,
            liveRevocation: { body in
                try body(LiveDowngradeAuthorization(
                    trust: trust,
                    notice: notice,
                    recommendedCompatibilitySetID: manifest.compatibilitySetID,
                    recommendedBinaryVersion: "1.8.50",
                    sessionGeneration: live.value ? 3 : 4
                ))
                _ = bodies.incrementAndGet()
            },
            downgradeSessionGeneration: 3,
            markerStore: store,
            trustProvider: { trust },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        live.value = false
        do {
            try await updater.preserveMarkerAndSwapForTest(
                updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                target: "1.8.50",
                prepared: prepared,
                downgrade: notice
            )
            XCTFail("expected a withdrawn authorization to abort before activation")
        } catch let abort as AutoUpdateSwapPrecedenceAborted {
            XCTAssertEqual(abort.reason, "downgrade_authorization_changed")
        }
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertNil(try store.readPending())
        XCTAssertEqual(bodies.current, 0)

        live.value = true
        try await updater.preserveMarkerAndSwapForTest(
            updateID: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
            target: "1.8.50",
            prepared: prepared,
            downgrade: notice
        )
        XCTAssertEqual(try String(contentsOf: binary), "new-binary")
        XCTAssertEqual(bodies.current, 1, "activation ran inside the live authorization section")
    }

    func testSwapBoundaryGateAbortPreventsActivation() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        let manifestFixture = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        XCTAssertEqual(manifest.compatibilitySetID, manifestFixture.compatibilitySetID)
        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifest.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                // Irrelevant here: the .abort gate throws before any trust check.
                AutoUpdateTrustState(
                    v2Accepted: false, tier: nil, encryptedLegValid: false,
                    attestationRequired: false, attestationSatisfied: false,
                    tokenConfigured: true, tokenValidated: false,
                    bearerlessDuplicate: false, connected: false,
                    stableReason: "coordinator_disconnected"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        do {
            try await updater.preserveMarkerAndSwapForTest(
                updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                target: "1.8.50",
                prepared: prepared,
                authorityMode: "signed_release",
                discoveryHead: head,
                swapBoundaryGate: { .abort(reason: "accepted_session_recovery_superseded_by_primary") }
            )
            XCTFail("expected the swap-boundary gate to abort the swap")
        } catch let abort as AutoUpdateSwapPrecedenceAborted {
            XCTAssertEqual(abort.reason, "accepted_session_recovery_superseded_by_primary")
        }

        // (1) The payload was NOT activated — the terminal swap did not run.
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertEqual(try String(contentsOf: newBinary), "new-binary")
        // (2) round-7 HIGH: NO durable pending marker remains — a pre-activation
        // abort fully rolls back, so it cannot lock out the primary rail.
        XCTAssertNil(try store.readPending())
        // (3) The lock is released: a subsequent update attempt acquires the lock
        // and does NOT hit transactionPending. Prove it via a real re-run that now
        // proceeds and activates.
        try await updater.preserveMarkerAndSwapForTest(
            updateID: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
            target: "1.8.50",
            prepared: prepared,
            authorityMode: "signed_release",
            discoveryHead: head,
            swapBoundaryGate: { .proceed }
        )
        XCTAssertEqual(try String(contentsOf: binary), "new-binary")
    }

    // SPEC-020-R005 round-7 HIGH (discrimination, the other direction): a genuine
    // post-writePending FAILURE that is NOT a precedence abort still PRESERVES the
    // durable pending marker for CLI startup recovery — the clean rollback must not
    // be broadened to arbitrary thrown errors. Here `.ensureTrust` with lost trust
    // throws trustStateLost at the same swap-boundary position as the abort.
    func testGenuinePostWritePendingFailurePreservesPendingMarker() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        _ = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifest.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                // Lost trust: `.ensureTrust` will throw trustStateLost at the swap
                // boundary, a NON-abort error after writePending.
                AutoUpdateTrustState(
                    v2Accepted: false, tier: nil, encryptedLegValid: false,
                    attestationRequired: false, attestationSatisfied: false,
                    tokenConfigured: true, tokenValidated: false,
                    bearerlessDuplicate: false, connected: false,
                    stableReason: "attestation_degraded"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        do {
            try await updater.preserveMarkerAndSwapForTest(
                updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                target: "1.8.50",
                prepared: prepared,
                authorityMode: "signed_release",
                discoveryHead: head,
                swapBoundaryGate: { .ensureTrust }
            )
            XCTFail("expected ensureTrust to abort on lost trust")
        } catch let error as AutoUpdateError {
            guard case .trustStateLost = error else {
                return XCTFail("expected trustStateLost, got \(error)")
            }
        }

        // Binary unchanged, but the durable pending marker IS preserved for CLI
        // startup recovery (the genuine-failure path is unchanged).
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        XCTAssertNotNil(try store.readPending())
    }

    func testAutoUpdaterOwnsMutationLockBeforeFencingReloadJobs() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let fenceObservedOwnedLock = LockedInvocationCounter()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {
                do {
                    let unexpectedLock = try store.acquireLock()
                    withExtendedLifetime(unexpectedLock) {}
                    throw SimulatedCutoverInterruption.stop
                } catch AutoUpdateMarkerError.lockContended {
                    fenceObservedOwnedLock.record()
                }
            },
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let lock = try updater.acquireUpdateLockAndFenceReloadJobsForTest()
        defer { withExtendedLifetime(lock) {} }

        XCTAssertEqual(fenceObservedOwnedLock.value, 1)
    }

    func testDiscoveryHonorsDiscoveryCooldownWithoutPollingNetwork() async throws {
        // Regression for the discovery-head cooldown that was written by
        // `fail(... target: "<discovery>" ...)` on discovery_head_expired /
        // replay / equivocation but never consulted before the next poll,
        // so head-expiry failures retried every cycle with no backoff
        // (observed x139/x157 on live nodes). The discovery path must check
        // the "<discovery>" sentinel cooldown up front, the same way the
        // concrete-target cooldown is checked once a valid head resolves.
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        store.recordCooldown(target: "<discovery>", failureClass: .discoveryHeadExpired)

        DiscoveryCooldownGuardMockURLProtocol.requestCount = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiscoveryCooldownGuardMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }

        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            releasesAPIURL: "https://example.invalid/releases",
            markerStore: store,
            session: session,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        await updater.handleSignedReleaseDiscovery()

        XCTAssertEqual(DiscoveryCooldownGuardMockURLProtocol.requestCount, 0)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["source"] as? String, AutoUpdateSource.githubPoll.rawValue)
        XCTAssertEqual(event?["phase"] as? String, AutoUpdatePhase.cooldown.rawValue)
        XCTAssertEqual(event?["outcome"] as? String, AutoUpdateOutcome.skipped.rawValue)
        XCTAssertEqual(event?["target_version"] as? String, "<discovery>")
        XCTAssertTrue(
            (event?["reason"] as? String)?.hasPrefix("cooldown_\(AutoUpdateFailureClass.discoveryHeadExpired.rawValue)_until_") ?? false
        )
    }

    func testSignedRailFailureAfterTargetResolvesBacksOffNextRun() async throws {
        // A signed-rail failure after the head names a target (for example too
        // little disk for the update) must cool down under that target, so the
        // next run is skipped instead of retrying at the fixed rail interval.
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()

        DiscoveryCooldownGuardMockURLProtocol.requestCount = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiscoveryCooldownGuardMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }

        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        var updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            releasesAPIURL: "https://example.invalid/releases",
            markerStore: store,
            session: session,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.4",
            targetCompatibilitySetID: "Augustas11/macprovider:v1.8.4@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            targetArtifactIndexSHA256: String(repeating: "a", count: 64),
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        updater.signedDiscoveryHeadForTest = { head }

        await updater.handleSignedReleaseDiscovery()

        let failed = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(failed?["outcome"] as? String, AutoUpdateOutcome.failure.rawValue)
        XCTAssertEqual(failed?["target_version"] as? String, "1.8.4")
        XCTAssertNotNil(store.activeCooldown(target: "1.8.4"))
        XCTAssertNil(store.activeCooldown(target: "<unknown>"))
        let requestsAfterFirstRun = DiscoveryCooldownGuardMockURLProtocol.requestCount

        await updater.handleSignedReleaseDiscovery()

        let skipped = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(skipped?["phase"] as? String, AutoUpdatePhase.cooldown.rawValue)
        XCTAssertEqual(skipped?["outcome"] as? String, AutoUpdateOutcome.skipped.rawValue)
        XCTAssertEqual(skipped?["target_version"] as? String, "1.8.4")
        XCTAssertEqual(DiscoveryCooldownGuardMockURLProtocol.requestCount, requestsAfterFirstRun)
    }

    func testRateLimitedDiscoveryIsASkippedDeferralWithoutCooldown() async throws {
        // #2036: a spent anonymous GitHub budget defers the periodic signed
        // discovery; it is neither a failure nor a cooldown.
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()

        RateLimitedGitHubMockURLProtocol.requestCount = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RateLimitedGitHubMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }

        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            releasesAPIURL: "https://api.github.com/repos/Augustas11/macprovider/releases/latest",
            markerStore: store,
            session: session,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        await updater.handleSignedReleaseDiscovery()

        XCTAssertEqual(RateLimitedGitHubMockURLProtocol.requestCount, 1)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["outcome"] as? String, AutoUpdateOutcome.skipped.rawValue)
        XCTAssertEqual(event?["target_version"] as? String, "<discovery>")
        XCTAssertTrue((event?["reason"] as? String)?.hasPrefix("github_rate_limited_deferred_until_") ?? false)
        XCTAssertNil(store.activeCooldown(target: "<discovery>"))
    }

    func testTrustLossRollbackAndCleanupRemainUnderMutationLock() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let fenceObservedOwnedLock = LockedInvocationCounter()
        let fenceObservedNewBinary = LockedInvocationCounter()
        let cleanupObservedOwnedLock = LockedInvocationCounter()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {
                do {
                    let unexpectedLock = try store.acquireRecoveryLock()
                    withExtendedLifetime(unexpectedLock) {}
                } catch AutoUpdateMarkerError.lockContended {
                    fenceObservedOwnedLock.record()
                } catch {
                    XCTFail("Unexpected competing lock error: \(error)")
                }
                if (try? String(contentsOf: binary)) == "new" {
                    fenceObservedNewBinary.record()
                }
            },
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
        let lock = try store.acquireRecoveryLock()
        defer { withExtendedLifetime(lock) {} }

        updater.rollbackAfterTrustLossForTest(marker, whileHolding: lock) {
            do {
                let unexpectedLock = try store.acquireRecoveryLock()
                withExtendedLifetime(unexpectedLock) {}
            } catch AutoUpdateMarkerError.lockContended {
                cleanupObservedOwnedLock.record()
            } catch {
                XCTFail("Unexpected competing lock error: \(error)")
            }
        }

        XCTAssertEqual(fenceObservedOwnedLock.value, 1)
        XCTAssertEqual(fenceObservedNewBinary.value, 1)
        XCTAssertEqual(cleanupObservedOwnedLock.value, 1)
        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testActivationFailureRefencesBeforeRestoringUnderMutationLock() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let fenceObservedOwnedLock = LockedInvocationCounter()
        let fenceObservedNewBinary = LockedInvocationCounter()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {
                do {
                    let unexpectedLock = try store.acquireRecoveryLock()
                    withExtendedLifetime(unexpectedLock) {}
                } catch AutoUpdateMarkerError.lockContended {
                    fenceObservedOwnedLock.record()
                } catch {
                    XCTFail("Unexpected competing lock error: \(error)")
                }
                if (try? String(contentsOf: binary)) == "new" {
                    fenceObservedNewBinary.record()
                }
            },
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
        let lock = try store.acquireRecoveryLock()
        defer { withExtendedLifetime(lock) {} }

        try updater.rollbackAfterActivationFailureForTest(marker, whileHolding: lock)

        XCTAssertEqual(fenceObservedOwnedLock.value, 1)
        XCTAssertEqual(fenceObservedNewBinary.value, 1)
        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testPostSwapPolicyPersistFailureUsesHeldMutationLockAndRefencesBeforeRestore() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let fenceObservedOwnedLock = LockedInvocationCounter()
        let fenceObservedNewBinary = LockedInvocationCounter()
        let rollbackObservedOwnedLock = LockedInvocationCounter()
        let binary = fixture.url.appendingPathComponent("bin/macprovider-cli")
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {
                do {
                    let unexpectedLock = try store.acquireRecoveryLock()
                    withExtendedLifetime(unexpectedLock) {}
                } catch AutoUpdateMarkerError.lockContended {
                    fenceObservedOwnedLock.record()
                } catch {
                    XCTFail("Unexpected competing lock error: \(error)")
                }
                if (try? String(contentsOf: binary)) == "new" {
                    fenceObservedNewBinary.record()
                }
            },
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
        let lock = try updater.acquireUpdateLockAndFenceReloadJobsForTest()
        defer { withExtendedLifetime(lock) {} }
        let (marker, _, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )

        updater.rollbackAfterSignedPolicyPersistFailureForTest(
            marker,
            whileHolding: lock
        ) {
            do {
                let unexpectedLock = try store.acquireRecoveryLock()
                withExtendedLifetime(unexpectedLock) {}
            } catch AutoUpdateMarkerError.lockContended {
                rollbackObservedOwnedLock.record()
            } catch {
                XCTFail("Unexpected competing lock error: \(error)")
            }
        }

        XCTAssertEqual(fenceObservedOwnedLock.value, 2)
        XCTAssertEqual(fenceObservedNewBinary.value, 1)
        XCTAssertEqual(rollbackObservedOwnedLock.value, 1)
        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testRestartFailureRollbackRestoresBinaryAndClearsPendingState() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let reloads = LockedInvocationCounter()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { reloads.record() },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        updater.rollbackCommittedSwapAfterRestartFailureForTest(marker)

        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        XCTAssertEqual(reloads.value, 1)
    }

    func testRestartFailureRollbackKeepsRecoveryStateWhenRestoredJobsCannotReload() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { throw SimulatedCutoverInterruption.stop },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        updater.rollbackCommittedSwapAfterRestartFailureForTest(marker)

        XCTAssertEqual(try String(contentsOf: binary), "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
    }

    func testRestartFailureRollbackDoesNotRestoreBeforeReloadJobsAreFenced() throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        let fenceAttempts = LockedInvocationCounter()
        let reloads = LockedInvocationCounter()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { reloads.record() },
            fenceReloadJobs: {
                fenceAttempts.record()
                throw SimulatedCutoverInterruption.stop
            },
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        updater.rollbackCommittedSwapAfterRestartFailureForTest(marker)

        XCTAssertEqual(fenceAttempts.value, 1)
        XCTAssertEqual(reloads.value, 0)
        XCTAssertEqual(try String(contentsOf: binary), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.pendingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
    }

    func testStartupHandoffEvictsStaleLocalStatusOwnerBeforeRestart() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(
            at: binaryDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        try Data("current-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let leaseStore = ProviderLifecycleLeaseStore(
            url: ProviderLifecycleLeaseStore.candidateURL(rootDirectory: fixture.url)
        )
        let operationID = "autoupdate:aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let lease = try leaseStore.acquire(kind: .maintenance, operationID: operationID, duration: 300)
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.providerID = "provider-test"
        let order = LockedStringRecorder()
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.8.109",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { order.append("restart") },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            lifecycleLeaseStore: leaseStore,
            evictStaleLocalStatusOwner: { targetVersion, expectedExecutablePath in
                order.append("evict:\(targetVersion):\(expectedExecutablePath)")
            }
        )

        try await updater.prepareStartupHandoffEvictAndRestartForTest(
            maintenanceLease: lease,
            operationID: operationID,
            targetVersion: "1.8.110",
            readinessTimeoutSeconds: 300
        )

        XCTAssertEqual(order.snapshot(), ["evict:1.8.110:\(binary.path)", "restart"])
        guard case let .valid(record) = leaseStore.inspect() else {
            XCTFail("expected prepared startup handoff")
            return
        }
        XCTAssertEqual(record.startupHandoff?.targetExecutablePath, binary.path)
        XCTAssertEqual(record.startupHandoff?.state, .prepared)
    }

    func testAutoupdateReasonRedactionUsesStableCodes() {
        let errors: [Error] = [
            UpdateError.invalidURL("https://example.com/update?token=secret"),
            UpdateError.checksumMismatch(expected: String(repeating: "a", count: 64), actual: String(repeating: "b", count: 64)),
            UpdateError.unsafeArchiveEntry("/Users/example/.ssh/id_rsa"),
            UpdateError.processFailed("/tmp/macprovider-cli", 1),
        ]
        for error in errors {
            let reason = AutoUpdater.redactedReason(for: error)
            XCTAssertFalse(reason.contains("https://"))
            XCTAssertFalse(reason.contains("/tmp/"))
            XCTAssertFalse(reason.range(of: #"[0-9a-fA-F]{17,}"#, options: .regularExpression) != nil)
        }
    }

    func testCompatibilityManifestInvalidReasonSurfacesSanitizedSublabel() {
        // The specific rejection sublabel (e.g. cli_identifier) must be surfaced so
        // remote diagnosis can tell an identifier/rebrand mismatch apart from a
        // truncated payload — the generic code alone previously hid this root cause.
        XCTAssertEqual(
            AutoUpdater.redactedReason(for: UpdateError.compatibilityManifestInvalid("cli_identifier")),
            "compatibility_set_invalid:cli_identifier"
        )
        // An internally-interpolated component label (e.g. "<component>_digest_mismatch")
        // is a valid slug and is surfaced.
        XCTAssertEqual(
            AutoUpdater.redactedReason(for: UpdateError.compatibilityManifestInvalid("catalog_digest_mismatch")),
            "compatibility_set_invalid:catalog_digest_mismatch"
        )
        // The longest current internal throw label (49 chars) must still surface —
        // the length bound has to clear every real label, not just short ones.
        XCTAssertEqual(
            AutoUpdater.redactedReason(
                for: UpdateError.compatibilityManifestInvalid("updater_rollback_plan_noncanonical_or_unsupported")
            ),
            "compatibility_set_invalid:updater_rollback_plan_noncanonical_or_unsupported"
        )
        // Empty labels degrade to the bare stable code.
        XCTAssertEqual(
            AutoUpdater.redactedReason(for: UpdateError.compatibilityManifestInvalid("")),
            "compatibility_set_invalid"
        )
        // Any label that does not fully match the strict slug shape is dropped whole
        // to the bare code — the label is never partially transformed — so no
        // path/username/secret fragment can leak. (Filtering separators alone would
        // have left "someone"/"secret" behind, which is the failure this guards.)
        let dirty = AutoUpdater.redactedReason(
            for: UpdateError.compatibilityManifestInvalid("/Users/someone/secret path!!")
        )
        XCTAssertEqual(dirty, "compatibility_set_invalid")
        for leaked in ["someone", "secret", "users", "/"] {
            XCTAssertFalse(dirty.lowercased().contains(leaked), "reason must not contain \(leaked)")
        }
        // A slug longer than the 64-char bound also degrades to the bare code.
        XCTAssertEqual(
            AutoUpdater.redactedReason(for: UpdateError.compatibilityManifestInvalid(String(repeating: "x", count: 80))),
            "compatibility_set_invalid"
        )
    }

    func testSignedPolicyPersistenceIsMonotonic() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        try await store.updateSignedPolicy(minimum: "1.7.0", revoked: ["1.6.1"])
        try await store.updateSignedPolicy(minimum: "1.6.0", revoked: [])
        var policy = store.effectivePolicy()
        XCTAssertEqual(policy.minimum, "1.7.0")
        XCTAssertTrue(policy.revoked.contains("1.6.1"))
        try await store.updateSignedPolicy(minimum: "1.8.0", revoked: ["1.7.1"])
        policy = store.effectivePolicy()
        XCTAssertEqual(policy.minimum, "1.8.0")
        XCTAssertTrue(policy.revoked.contains("1.6.1"))
        XCTAssertTrue(policy.revoked.contains("1.7.1"))
    }

    func testPreLockSignedPolicyPersistFailureNeverRestoresPendingReleaseBytes() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let (marker, binary, backup) = try makePendingMarkerFixture(
            store: store,
            fixture: fixture,
            backupContents: "old",
            targetContents: "new"
        )
        try FileManager.default.createDirectory(
            at: store.policyURL,
            withIntermediateDirectories: false
        )
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }

        do {
            try await store.updateSignedPolicy(minimum: "1.7.0", revoked: [])
            XCTFail("Expected signed policy persistence to fail")
        } catch is AutoUpdateSignedPolicyPersistError {
            // Expected.
        }

        XCTAssertEqual(try String(contentsOf: binary), "new")
        XCTAssertEqual(try String(contentsOf: backup), "old")
        XCTAssertEqual(try store.readPending(), marker)
        XCTAssertTrue(SessionAutoupdateGate.shared.isDisabled)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "signed_policy_persist_failed")
    }

    func testUnsignedReleasePolicyMetadataIsIgnored() throws {
        let data = Data("""
        {
          "tag_name": "v1.8.0",
          "assets": [],
          "signed_policy_minimum": "9.9.9",
          "signed_policy_revoked": ["1.8.0"],
          "body": "```json\\n{\\\"signed_policy_minimum\\\":\\\"9.9.9\\\"}\\n```"
        }
        """.utf8)

        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)

        XCTAssertNil(release.signedPolicy)
    }

    func testSelfUpdateResolvesReleaseByVTagThenBareTag() async throws {
        let latest = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/latest")!
        let vTag = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/tags/v1.7.0")!
        let bare = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/tags/1.7.0")!
        AutoUpdateMockURLProtocol.responses = [
            vTag: (404, Data("{}".utf8)),
            bare: (200, Data(#"{"tag_name":"1.7.0","assets":[]}"#.utf8)),
        ]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoUpdateMockURLProtocol.self]
        let update = SelfUpdate(currentVersion: "1.6.1", releasesAPIURL: latest.absoluteString, session: URLSession(configuration: configuration))

        let release = try await update.resolveReleaseByTags(normalizedTarget: "1.7.0")

        XCTAssertEqual(release.tagName, "1.7.0")
    }

    // A release object for another (older) tag served for the requested tag is
    // refused, so it can never stand in for the target.
    func testSelfUpdateRefusesAReleaseObjectNamingAnotherTag() async throws {
        let latest = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/latest")!
        let vTag = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/tags/v1.8.232")!
        AutoUpdateMockURLProtocol.responses = [
            vTag: (200, Data(#"{"tag_name":"v1.8.200","assets":[]}"#.utf8)),
        ]
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoUpdateMockURLProtocol.self]
        let update = SelfUpdate(currentVersion: "1.8.233", releasesAPIURL: latest.absoluteString, session: URLSession(configuration: configuration))

        do {
            _ = try await update.resolveReleaseByTags(normalizedTarget: "1.8.232")
            XCTFail("expected a mismatched release tag to be refused")
        } catch UpdateError.invalidReleaseVersion(let tag) {
            XCTAssertEqual(tag, "v1.8.200")
        }
    }

    // MARK: - SPEC-020-R005 handleCoordinatorRecommendation outcome mapping

    private func r005PinnedTrust() -> AutoUpdateTrustState {
        AutoUpdateTrustState(
            v2Accepted: true,
            tier: "pinned",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: true,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true
        )
    }

    private func r005Status() -> ProviderStatus {
        ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
    }

    // The live production state: the coordinator advertises a recommended binary
    // version with no compatibility-set target. The recommendation resolves a
    // release but has no installable compatibility-set target -> .missingTarget.
    func testHandleCoordinatorRecommendationReturnsMissingTargetWhenNoCompatSet() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }

        let latest = "https://api.github.com/repos/Augustas11/macprovider/releases/latest"
        let vTag = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/tags/v1.7.0")!
        AutoUpdateMockURLProtocol.responses = [
            vTag: (200, Data(#"{"tag_name":"1.7.0","assets":[]}"#.utf8)),
        ]
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoUpdateMockURLProtocol.self]

        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            expectedCompatibilitySetID: nil,
            releasesAPIURL: latest,
            markerStore: store,
            session: URLSession(configuration: configuration),
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")

        XCTAssertEqual(outcome, .missingTarget)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "coordinator_compatibility_target_missing")
    }

    func testHandleCoordinatorRecommendationReturnsNotAttemptedOnTargetNotNewer() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .notAttempted)
    }

    func testHandleCoordinatorRecommendationReturnsNotAttemptedOnTrustSkip() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: false,
                    tier: nil,
                    encryptedLegValid: false,
                    attestationRequired: false,
                    attestationSatisfied: false,
                    tokenConfigured: true,
                    tokenValidated: false,
                    bearerlessDuplicate: false,
                    connected: false,
                    stableReason: "coordinator_disconnected"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .notAttempted)
    }

    func testHandleCoordinatorRecommendationReturnsForwardProgressFailureOnUnsupportedTopology() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { false },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .forwardProgressFailure)
    }

    // A headless_fleet / system-domain provider has no consumer LaunchAgent, so
    // it lands on the same topology gate — but it is healthy, not broken. It MUST
    // report the actionable `headless_operator_update_required` skip (.notAttempted,
    // NOT a forward-progress failure) so it never accrues R005 failures. SPEC-020
    // R-4.13.
    func testHandleCoordinatorRecommendationSkipsHeadlessOperatorUpdateWithoutForwardProgressFailure() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.credentialStore = .protectedFile
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            // Safety boundary (SPEC-020 R-4.13): even with a stale/loaded consumer
            // LaunchAgent present (launchdProviderAvailable == true), a headless
            // provider MUST be diverted to the operator-handoff skip and never
            // driven into consumer autoupdate mutation.
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { true },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        // Pin the headless fixture independently of the test host's install
        // manifest; default topology determination has dedicated tests below.
        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .notAttempted)

        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "headless_operator_update_required")
        XCTAssertEqual(event?["outcome"] as? String, "skipped")
    }

    // The signed recovery rail (R005) also cannot converge a system-domain
    // provider, so it must emit the same actionable skip rather than a topology
    // failure — otherwise a stranded headless node loops failure→R005→failure.
    // SPEC-020 R-4.13.
    func testSignedReleaseDiscoverySkipsHeadlessOperatorUpdate() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.credentialStore = .protectedFile
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            // Same safety boundary on the R005 signed-recovery path.
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { true },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        await updater.handleSignedReleaseDiscovery(attribution: [:])

        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "headless_operator_update_required")
        XCTAssertEqual(event?["outcome"] as? String, "skipped")
    }

    func testDefaultHeadlessOperatorManagedTopologyDetermination() {
        let config = AppConfig.defaults(configPath: "/tmp/does-not-exist/config.yaml")
        let noManifest: () -> UninstallCommand.ManifestLoadResult? = { UninstallCommand.ManifestLoadResult.missing }
        // launchctl "print" absent status (isLaunchdAbsentStatus): no system daemon.
        let launchdAbsent: ([String]) throws -> Int32 = { _ in 113 }
        let guiDomain = "gui/\(getuid())"
        let mismatchedGUIDomain = "gui/\(getuid() + 1)"
        func manifest(profile: String?, domain: String?) -> UninstallCommand.InstallManifest {
            UninstallCommand.InstallManifest(
                installPrefix: "/opt/macprovider",
                launchdLabels: ["live.malibu.provider"],
                dataDirs: [],
                version: nil,
                binaryPath: nil,
                symlinkPath: nil,
                launchdPlists: [],
                installProfile: profile,
                launchdDomain: domain
            )
        }

        // protected_file custody without a positive consumer GUI manifest still
        // fails closed to the headless handoff.
        var headless = config
        headless.credentialStore = .protectedFile
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: headless,
            fileExists: { _ in false },
            loadInstallManifest: noManifest,
            runLaunchctl: launchdAbsent
        ))
        // protected_file custody is allowed through the consumer path only when
        // a valid consumer_user / gui/<uid> manifest is present and the system
        // artifacts/services are proven absent.
        XCTAssertFalse(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: headless,
            fileExists: { _ in false },
            loadInstallManifest: { .loaded(manifest(profile: "consumer_user", domain: guiDomain)) },
            runLaunchctl: launchdAbsent
        ))
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: headless,
            fileExists: { _ in false },
            loadInstallManifest: { .loaded(manifest(profile: "consumer_user", domain: "gui")) },
            runLaunchctl: launchdAbsent
        ))
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: headless,
            fileExists: { _ in false },
            loadInstallManifest: { .loaded(manifest(profile: "consumer_user", domain: mismatchedGUIDomain)) },
            runLaunchctl: launchdAbsent
        ))
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: headless,
            fileExists: { _ in false },
            loadInstallManifest: { .loaded(manifest(profile: "consumer_user", domain: guiDomain)) },
            runLaunchctl: { _ in 0 }
        ))
        // consumer_user keychain custody, no manifest, no plist, no loaded daemon.
        XCTAssertFalse(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: noManifest,
            runLaunchctl: launchdAbsent
        ))
        // Manifest declaring the headless_fleet profile qualifies even without
        // protected_file custody or a plist (parity with validateHeadlessUpdateMode).
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: { UninstallCommand.ManifestLoadResult.loaded(manifest(profile: "headless_fleet", domain: nil)) },
            runLaunchctl: launchdAbsent
        ))
        // Manifest declaring the system launchd domain also qualifies.
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: { UninstallCommand.ManifestLoadResult.loaded(manifest(profile: nil, domain: "system")) },
            runLaunchctl: launchdAbsent
        ))
        // An invalid/indeterminate manifest (load threw -> nil) fails closed.
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: { nil },
            runLaunchctl: launchdAbsent
        ))
        // A managed system LaunchDaemon plist physically present also qualifies.
        let firstManagedPlist = UninstallCommand.managedSystemLaunchDaemonPlists[0]
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { $0 == firstManagedPlist },
            loadInstallManifest: noManifest,
            runLaunchctl: launchdAbsent
        ))
        // No plist on disk, but the system daemon is still LOADED (launchctl print
        // returns 0): fail closed to headless (parity with the mutating gate).
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: noManifest,
            runLaunchctl: { _ in 0 }
        ))
        // An indeterminate launchd status (not absent, not loaded) also fails closed.
        XCTAssertTrue(AutoUpdater.defaultHeadlessOperatorManagedTopology(
            config: config,
            fileExists: { _ in false },
            loadInstallManifest: noManifest,
            runLaunchctl: { _ in 5 }
        ))
    }

    func testHandleCoordinatorRecommendationReturnsCooldownActive() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        store.recordCooldown(target: "1.7.0", failureClass: .other)
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .cooldownActive)
    }

    // MEDIUM-2: target_revoked_or_below_minimum records a cooldown/failure, so it
    // is a recorded forward-progress failure cycle and MUST increment the counter.
    func testHandleCoordinatorRecommendationReturnsForwardProgressFailureOnBelowMinimum() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        try await store.updateSignedPolicy(minimum: "1.8.0", revoked: [])
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        // Target 1.7.0 is below the persisted minimum 1.8.0.
        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")
        XCTAssertEqual(outcome, .forwardProgressFailure)
    }

    func testHandleCoordinatorRecommendationRejectsRevokedTargetWhenMinimumIsNil() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        try await store.updateSignedPolicy(minimum: nil, revoked: ["1.7.0"])
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )

        let outcome = await updater.handleCoordinatorRecommendation("1.7.0")

        XCTAssertEqual(outcome, .forwardProgressFailure)
    }

    // MARK: - SPEC-020-R007 revoked-build downgrade

    private static let r007Revoked = "Augustas11/macprovider:v1.8.233@cccccccccccccccccccccccccccccccccccccccc"
    private static let r007Recommended = "Augustas11/macprovider:v1.8.232@dddddddddddddddddddddddddddddddddddddddd"
    private static let r007Notice = CoordinatorRevocationNotice(
        revokedCompatibilitySetID: r007Revoked,
        recommendedCompatibilitySetID: r007Recommended
    )

    func testRevokedBuildDowngradeDecisionMatrix() {
        func decide(
            current: String = "1.8.233",
            target: String = "1.8.232",
            notice: CoordinatorRevocationNotice? = AutoUpdateTests.r007Notice,
            expected: String? = AutoUpdateTests.r007Recommended
        ) -> RevokedBuildDowngradeDecision {
            AutoUpdater.revokedBuildDowngradeDecision(
                currentVersion: current,
                target: target,
                notice: notice,
                expectedCompatibilitySetID: expected
            )
        }
        // Exactly revoked running build, recommended older set: allow.
        XCTAssertEqual(decide(), .allow)
        // Not revoked: R-2.1 unchanged.
        XCTAssertEqual(decide(notice: nil), .deny(reason: "target_not_newer"))
        // Revoked, but the target is not the recommended set's version.
        XCTAssertEqual(decide(target: "1.8.231"), .deny(reason: "downgrade_target_not_recommended_set"))
        // Revoked, but the updater's expected set is not the recommended set.
        XCTAssertEqual(
            decide(expected: "Augustas11/macprovider:v1.8.232@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"),
            .deny(reason: "downgrade_target_not_recommended_set")
        )
        XCTAssertEqual(decide(expected: nil), .deny(reason: "downgrade_target_not_recommended_set"))
        // The revocation names another build than the one running.
        XCTAssertEqual(decide(current: "1.8.234"), .deny(reason: "downgrade_revoked_set_not_running_build"))
        // Equal versions are never a downgrade.
        XCTAssertEqual(
            decide(current: "1.8.232", notice: CoordinatorRevocationNotice(
                revokedCompatibilitySetID: "Augustas11/macprovider:v1.8.232@cccccccccccccccccccccccccccccccccccccccc",
                recommendedCompatibilitySetID: Self.r007Recommended
            )),
            .deny(reason: "target_not_newer")
        )
        // Malformed, foreign-repository, leading-zero and self-recommending notices.
        for (revoked, recommended) in [
            ("bad", Self.r007Recommended),
            (Self.r007Revoked, "Augustas11/other:v1.8.232@dddddddddddddddddddddddddddddddddddddddd"),
            (Self.r007Revoked, "Augustas11/macprovider:v1.8.0232@dddddddddddddddddddddddddddddddddddddddd"),
            (Self.r007Revoked, Self.r007Revoked),
        ] {
            XCTAssertEqual(
                decide(notice: CoordinatorRevocationNotice(revokedCompatibilitySetID: revoked, recommendedCompatibilitySetID: recommended), expected: recommended),
                .deny(reason: "downgrade_revocation_notice_invalid"),
                "\(revoked) -> \(recommended)"
            )
        }
        // Below the compiled-in floor, even when everything else binds.
        let old = "Augustas11/macprovider:v1.8.200@dddddddddddddddddddddddddddddddddddddddd"
        XCTAssertEqual(
            decide(target: "1.8.200", notice: CoordinatorRevocationNotice(revokedCompatibilitySetID: Self.r007Revoked, recommendedCompatibilitySetID: old), expected: old),
            .deny(reason: "downgrade_target_below_floor")
        )
    }

    func testSignedDiscoveryRailNeverDowngrades() {
        XCTAssertFalse(AutoUpdater.signedDiscoveryAllowsTarget(installedReleaseVersion: "1.8.233", target: "1.8.232"))
        XCTAssertFalse(AutoUpdater.signedDiscoveryAllowsTarget(installedReleaseVersion: "1.8.233", target: "1.8.233"))
        XCTAssertTrue(AutoUpdater.signedDiscoveryAllowsTarget(installedReleaseVersion: "1.8.232", target: "1.8.233"))
    }

    private func r007Updater(
        fixture: TempHome,
        store: AutoUpdateMarkerStore,
        binary: URL?,
        notice: CoordinatorRevocationNotice?,
        session: URLSession = .shared,
        live: CoordinatorRevocationNotice?? = .none,
        liveSnapshot: AutoUpdater.LiveRevocation? = nil
    ) -> AutoUpdater {
        // By default the live session still says what the captured notice said.
        let liveNotice: CoordinatorRevocationNotice? = live ?? notice
        let trust = r005PinnedTrust()
        return AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.233",
            providerStatus: r005Status(),
            expectedCompatibilitySetID: Self.r007Recommended,
            coordinatorRevocation: notice,
            liveRevocation: liveSnapshot ?? { body in
                try body(LiveDowngradeAuthorization(
                    trust: trust,
                    notice: liveNotice,
                    recommendedCompatibilitySetID: liveNotice?.recommendedCompatibilitySetID,
                    recommendedBinaryVersion: "1.8.232",
                    sessionGeneration: 7
                ))
            },
            downgradeSessionGeneration: 7,
            releasesAPIURL: "https://api.github.com/repos/Augustas11/macprovider/releases/latest",
            markerStore: store,
            session: session,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
    }

    private func r007MockSession(_ responses: [URL: (status: Int, body: Data)]) -> URLSession {
        AutoUpdateMockURLProtocol.responses = responses
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoUpdateMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    // Not revoked: an older recommendation stays a no-op and touches no network.
    func testOlderRecommendationWithoutRevocationIsNotAttempted() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let session = r007MockSession([:])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let outcome = await r007Updater(fixture: fixture, store: store, binary: nil, notice: nil, session: session)
            .handleCoordinatorRecommendation("1.8.232")
        XCTAssertEqual(outcome, .notAttempted)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "target_not_newer")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
    }

    // Revoked, recommended, older: the downgrade enters the same release path as
    // an upgrade (here the tag is absent, so it stops at release resolution), and
    // every event of the attempt carries update_direction=downgrade_from_revoked.
    func testRevokedBuildDowngradeEntersTheUpgradeReleasePath() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let base = "https://api.github.com/repos/Augustas11/macprovider/releases/tags/"
        let session = r007MockSession([
            URL(string: base + "v1.8.232")!: (404, Data("{}".utf8)),
            URL(string: base + "1.8.232")!: (404, Data("{}".utf8)),
        ])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        try Data("revoked-binary".utf8).write(to: binary)
        let outcome = await r007Updater(fixture: fixture, store: store, binary: binary, notice: Self.r007Notice, session: session)
            .handleCoordinatorRecommendation("1.8.232")
        XCTAssertEqual(outcome, .forwardProgressFailure)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "target_release_not_found")
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
    }

    // The downgrade stays authorized only while the live session still revokes
    // this build with the same recommendation: a reconnect to a session that no
    // longer does stops it before any download.
    func testRevokedBuildDowngradeStopsWhenTheLiveSessionNoLongerRevokes() async throws {
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let session = r007MockSession([:])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let other = CoordinatorRevocationNotice(
            revokedCompatibilitySetID: Self.r007Revoked,
            recommendedCompatibilitySetID: "Augustas11/macprovider:v1.8.232@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        )
        for live: CoordinatorRevocationNotice? in [nil, other] {
            let fixture = try TempHome()
            let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
            try store.ensureTrustedRoot()
            let outcome = await r007Updater(fixture: fixture, store: store, binary: nil, notice: Self.r007Notice, session: session, live: .some(live))
                .handleCoordinatorRecommendation("1.8.232")
            XCTAssertEqual(outcome, .forwardProgressFailure)
            let event = await AutoUpdateEventStore.shared.lastWireObject()
            XCTAssertEqual(event?["reason"] as? String, "downgrade_authorization_changed")
            XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.trustStateLost.rawValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
        }
    }

    // The live snapshot must also keep the session generation and the exact
    // recommended version; a signed policy advanced mid-attempt (for example by
    // a concurrent manual check) stops the downgrade too.
    func testRevokedBuildDowngradeStopsOnGenerationVersionOrPolicyChange() async throws {
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let session = r007MockSession([:])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let trust = r005PinnedTrust()
        func snapshot(generation: Int = 7, version: String? = "1.8.232") -> LiveDowngradeAuthorization {
            LiveDowngradeAuthorization(
                trust: trust,
                notice: Self.r007Notice,
                recommendedCompatibilitySetID: Self.r007Recommended,
                recommendedBinaryVersion: version,
                sessionGeneration: generation
            )
        }
        for live in [snapshot(generation: 8), snapshot(version: "1.8.233"), snapshot(version: nil)] {
            let fixture = try TempHome()
            let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
            try store.ensureTrustedRoot()
            let outcome = await r007Updater(fixture: fixture, store: store, binary: nil, notice: Self.r007Notice, session: session, liveSnapshot: { body in try body(live) })
                .handleCoordinatorRecommendation("1.8.232")
            XCTAssertEqual(outcome, .forwardProgressFailure)
            let event = await AutoUpdateEventStore.shared.lastWireObject()
            XCTAssertEqual(event?["reason"] as? String, "downgrade_authorization_changed")
        }

        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let calls = AutoUpdateCounter()
        let advancing: AutoUpdater.LiveRevocation = { body in
            if calls.incrementAndGet() == 2 {
                try? await store.updateSignedPolicy(minimum: nil, revoked: ["1.8.232"])
            }
            try body(snapshot())
        }
        let outcome = await r007Updater(fixture: fixture, store: store, binary: nil, notice: Self.r007Notice, session: session, liveSnapshot: advancing)
            .handleCoordinatorRecommendation("1.8.232")
        XCTAssertEqual(outcome, .forwardProgressFailure)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "downgrade_authorization_changed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
    }

    // Events of a downgrade transaction carry the direction whichever producer
    // records them; an upgrade's and a refused recommendation's never do.
    func testDowngradeTransactionEventsCarryTheDirection() {
        func direction(_ phase: AutoUpdatePhase, current: String, target: String) -> String? {
            AutoUpdateEvent(
                updateID: "u", currentVersion: current, targetVersion: target,
                phase: phase, outcome: .failure, reason: "r", attempt: 1
            ).wireObject()["extra_metadata"].flatMap { ($0 as? [String: String])?["update_direction"] }
        }
        for phase: AutoUpdatePhase in [.drain, .backup, .swap, .restart, .postStart, .rollback] {
            XCTAssertEqual(direction(phase, current: "1.8.233", target: "1.8.232"), "downgrade_from_revoked", phase.rawValue)
            XCTAssertNil(direction(phase, current: "1.8.232", target: "1.8.233"), phase.rawValue)
        }
        XCTAssertNil(direction(.eligibility, current: "1.8.233", target: "1.8.232"))
        XCTAssertNil(direction(.rollback, current: "", target: "1.8.232"))
    }

    // A recommended target that is itself revoked by signed policy is refused
    // before any download, even for a revoked running build.
    func testRevokedBuildDowngradeRefusesASignedRevokedTarget() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        try await store.updateSignedPolicy(minimum: nil, revoked: ["1.8.232"])
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let session = r007MockSession([:])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let outcome = await r007Updater(fixture: fixture, store: store, binary: nil, notice: Self.r007Notice, session: session)
            .handleCoordinatorRecommendation("1.8.232")
        XCTAssertEqual(outcome, .forwardProgressFailure)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "target_revoked_or_below_minimum")
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
    }

    // A downgrade target whose checksums signature does not verify is refused
    // exactly as an upgrade would be: nothing is swapped, no marker is written.
    func testRevokedBuildDowngradeRefusesABadSignature() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        try store.ensureTrustedRoot()
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        try Data("revoked-binary".utf8).write(to: binary)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        let download = "https://github.com/Augustas11/macprovider/releases/download/v1.8.232/"
        let names = [
            "macprovider-cli-v1.8.232-darwin-arm64.tar.gz",
            "Malibu-v1.8.232.dmg",
            CompatibilityArtifactIndex.fileName,
            "checksums.txt",
            "checksums.txt.sig",
        ]
        let assets = names.map { ["name": $0, "browser_download_url": download + $0] }
        let release = try JSONSerialization.data(withJSONObject: ["tag_name": "v1.8.232", "assets": assets])
        let session = r007MockSession([
            URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases/tags/v1.8.232")!: (200, release),
            URL(string: download + "checksums.txt")!: (200, Data("deadbeef  macprovider-cli-v1.8.232-darwin-arm64.tar.gz\n".utf8)),
            URL(string: download + "checksums.txt.sig")!: (200, Data("not-a-signature".utf8)),
        ])
        defer { AutoUpdateMockURLProtocol.responses = [:] }
        let outcome = await r007Updater(fixture: fixture, store: store, binary: binary, notice: Self.r007Notice, session: session)
            .handleCoordinatorRecommendation("1.8.232")
        XCTAssertEqual(outcome, .forwardProgressFailure)
        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["failure_class"] as? String, AutoUpdateFailureClass.signatureInvalid.rawValue)
        XCTAssertEqual((event?["extra_metadata"] as? [String: String])?["update_direction"], "downgrade_from_revoked")
        XCTAssertEqual(try String(contentsOf: binary, encoding: .utf8), "revoked-binary")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
    }

    // SPEC-020-R005 round-4 MEDIUM-2 / R-6.8: an R005-triggered signed-recovery
    // invocation that ends on a NON-detection terminal path still carries the R005
    // attribution on the terminal event (the coordinator only sees the last event).
    func testR005AttributionSurvivesOnNonDetectionTerminalEvent() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        await AutoUpdateEventStore.shared.clear()
        SessionAutoupdateGate.shared.resetForTest()
        defer { SessionAutoupdateGate.shared.resetForTest() }
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.autoUpdateEnabled = false
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.6.0",
            providerStatus: r005Status(),
            markerStore: store,
            trustProvider: { self.r005PinnedTrust() },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: {},
            fenceReloadJobs: {},
            currentBinaryURL: { nil },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() }
        )
        let attribution = [
            "accepted_session_recovery": "true",
            "recommendation_identity": "99.9.9|<none>",
            "consecutive_failure_count": "3",
        ]

        // autoupdate disabled => terminal event is `autoupdate_disabled` (a non-
        // detection path that previously dropped the R005 marker).
        await updater.handleSignedReleaseDiscovery(attribution: attribution)

        let event = await AutoUpdateEventStore.shared.lastWireObject()
        XCTAssertEqual(event?["reason"] as? String, "autoupdate_disabled")
        let meta = event?["extra_metadata"] as? [String: String]
        XCTAssertEqual(meta?["accepted_session_recovery"], "true")
        XCTAssertEqual(meta?["consecutive_failure_count"], "3")
    }

    private func signedDiscoveryPayload(
        sequence: UInt64,
        targetSetID: String,
        artifactIndexSHA256: String = String(repeating: "a", count: 64),
        issuedAt: Date,
        expiresAt: Date,
        minimum: String? = nil,
        revoked: [String] = []
    ) -> [String: Any] {
        [
            "schema_version": SignedReleaseDiscoveryHead.payloadSchema,
            "release_sequence": NSNumber(value: sequence),
            "target_compatibility_set_id": targetSetID,
            "target_artifact_index_sha256": artifactIndexSHA256,
            "signed_policy_minimum": minimum ?? NSNull(),
            "signed_policy_revoked": revoked,
            "issued_at": ISO8601DateFormatter.autoupdateTest.string(from: issuedAt),
            "expires_at": ISO8601DateFormatter.autoupdateTest.string(from: expiresAt),
        ]
    }

    private func signedDiscoveryHead(
        sequence: UInt64,
        targetSetID: String,
        privateKey: P256.Signing.PrivateKey,
        now: Date
    ) throws -> SignedReleaseDiscoveryHead {
        let payload = signedDiscoveryPayload(
            sequence: sequence,
            targetSetID: targetSetID,
            issuedAt: now.addingTimeInterval(-60),
            expiresAt: now.addingTimeInterval(300)
        )
        let headData = try canonicalJSON([
            "schema_version": SignedReleaseDiscoveryHead.envelopeSchema,
            "signed": payload,
        ])
        let signature = try privateKey.signature(for: SHA256.hash(data: try canonicalJSON(payload))).derRepresentation
        return try SignedReleaseDiscoveryHead.loadVerified(
            headData: headData,
            signatureData: signature,
            now: now,
            publicKeyPEM: privateKey.publicKey.pemRepresentation
        )
    }

    private func canonicalJSON(_ object: Any) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    private func makePendingMarkerFixture(
        store: AutoUpdateMarkerStore,
        fixture: TempHome,
        backupContents: String,
        targetContents: String
    ) throws -> (AutoUpdatePendingMarker, URL, URL) {
        try store.ensureTrustedRoot()
        FileManager.default.createFile(atPath: store.lockURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        let binaryDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDir.appendingPathComponent("macprovider-cli")
        let backup = binaryDir.appendingPathComponent(".macprovider-cli.rollback-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        try Data(targetContents.utf8).write(to: binary)
        try Data(backupContents.utf8).write(to: backup)
        let marker = AutoUpdatePendingMarker(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            targetVersion: "1.7.0",
            targetPath: binary.path,
            backupPath: backup.path,
            size: 3,
            mode: 0o755,
            sha256: AutoUpdateEvent.sha256Hex("old"),
            markerDeadline: ISO8601DateFormatter.autoupdateTest.string(from: Date().addingTimeInterval(300))
        )
        try store.writePending(marker)
        return (marker, binary, backup)
    }

    private func writeOwnedReleaseResources(in directory: URL, prefix: String) throws {
        try Data("\(prefix)-metal".utf8).write(to: directory.appendingPathComponent("mlx.metallib"))
        try Data("\(prefix)-notices".utf8).write(to: directory.appendingPathComponent("THIRD-PARTY-NOTICES.txt"))
        try Data("\(prefix)-compatibility-set".utf8).write(
            to: directory.appendingPathComponent(CompatibilitySetManifest.fileName)
        )
        let bundle = directory.appendingPathComponent("Runtime.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        try Data("\(prefix)-bundle".utf8).write(to: bundle.appendingPathComponent("resource"))
        let catalog = directory.appendingPathComponent("catalog-release", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
        for name in [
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
            let contents = name == "release.json" ? "\(prefix)-catalog" : "\(prefix)-\(name)"
            try Data(contents.utf8).write(to: catalog.appendingPathComponent(name))
        }
        let localArtifacts = directory.appendingPathComponent(
            CompatibilitySetManifest.localArtifactDirectoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: localArtifacts, withIntermediateDirectories: false)
        try Data("new-install".utf8).write(to: localArtifacts.appendingPathComponent("install.sh"))
        try Data(providerPlistTemplate.utf8).write(
            to: localArtifacts.appendingPathComponent("provider-launch-agent.plist.template")
        )
        try CompatibilitySetRollbackPlan.canonicalSupportedData().write(
            to: localArtifacts.appendingPathComponent("updater-rollback.json")
        )
        try Data(watchdogPlistTemplate.utf8).write(
            to: localArtifacts.appendingPathComponent("watchdog-launch-agent.plist.template")
        )
        try Data("\(prefix)-watchdog".utf8).write(to: localArtifacts.appendingPathComponent("watchdog.sh"))
    }

    private func replaceOwnedReleaseResources(in directory: URL, prefix: String) throws {
        for name in [
            "mlx.metallib",
            "THIRD-PARTY-NOTICES.txt",
            CompatibilitySetManifest.fileName,
            "Runtime.bundle",
            "catalog-release",
            CompatibilitySetManifest.localArtifactDirectoryName,
        ] {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        try writeOwnedReleaseResources(in: directory, prefix: prefix)
    }

    private func writeMalibuAppFixture(
        at app: URL,
        version: String,
        compatibilityManifest: Data,
        marker: String
    ) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "tech.malibu.app",
                "CFBundleShortVersionString": version,
                "CFBundleExecutable": "Malibu",
            ],
            format: .binary,
            options: 0
        )
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        try compatibilityManifest.write(
            to: resources.appendingPathComponent(CompatibilitySetManifest.fileName)
        )
        try Data(marker.utf8).write(to: resources.appendingPathComponent("test-marker"))
        let executable = macOS.appendingPathComponent("Malibu")
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    private var providerPlistTemplate: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Label</key><string>live.malibu.provider</string>
        <key>ProgramArguments</key><array><string>__INSTALL_DIR__/macprovider-cli</string><string>serve</string><string>--config</string><string>__HOME__/.config/macprovider/config.yaml</string></array>
        <key>WorkingDirectory</key><string>__INSTALL_DIR__</string>
        </dict></plist>
        """
    }

    private var watchdogPlistTemplate: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Label</key><string>live.malibu.provider-watchdog</string>
        <key>ProgramArguments</key><array><string>__HOME__/.local/share/macprovider-watchdog/macprovider-health-monitor</string></array>
        <key>EnvironmentVariables</key><dict>
        <key>MACPROVIDER_BINARY_PATH</key><string>__INSTALL_DIR__/macprovider-cli</string>
        <key>MACPROVIDER_COORDINATOR_HOST</key><string>__COORDINATOR_HOST__</string>
        <key>MACPROVIDER_PYTHON3</key><string>python3</string>
        </dict>
        </dict></plist>
        """
    }

    private func installedWatchdogPlist(home: URL, installDirectory: URL) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: [
                "Label": "live.malibu.provider-watchdog",
                "EnvironmentVariables": ["MACPROVIDER_COORDINATOR_HOST": "coordinator.example.test"],
            ],
            format: .xml,
            options: 0
        )
    }

    // MARK: — Provisional-tier auto-update graduation (2026-07-03)

    // Before this fix: `guard tier == "pinned" else { return .provisional }`
    // architecturally blocked every self-service (curl|bash-onboarded) provider
    // from ever receiving auto-updates. After the fix, `acceptProvisional`
    // (fed from `auto_update_accept_provisional` in the provider config or
    // MACPROVIDER_AUTO_UPDATE_ACCEPT_PROVISIONAL env var) is an explicit
    // operator opt-in that flips only the auto-update tier gate — pool cap,
    // rate limit, routing-weight halving, and the other provisional-tier
    // restrictions remain untouched (those live in the coordinator, not in
    // this trust state).

    func testTrustVerdictProvisionalDefaultsToEligible() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true
        )
        XCTAssertEqual(state.verdict, .eligible)
        XCTAssertTrue(state.isEligible)
    }

    func testTrustVerdictProvisionalExplicitOptOutStaysIneligible() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: false
        )
        XCTAssertEqual(state.verdict, .provisional)
        XCTAssertFalse(state.isEligible)
    }

    func testTrustVerdictProvisionalWithAcceptFlagBecomesEligible() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: true
        )
        XCTAssertEqual(state.verdict, .eligible)
        XCTAssertTrue(state.isEligible)
    }

    // Belt-and-suspenders: acceptProvisional must NOT loosen anything else.
    // Even with acceptProvisional=true, encryptedLegFailed / attestationFailed
    // / tokenRejected / bearerlessDuplicate must still block.
    func testAcceptProvisionalDoesNotBypassEncryptedLegGate() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: false,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: true
        )
        XCTAssertEqual(state.verdict, .encryptedLegFailed)
    }

    func testAcceptProvisionalDoesNotBypassBearerlessDuplicateGate() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: true,
            tokenValidated: false,
            bearerlessDuplicate: true,
            connected: true,
            acceptProvisional: true
        )
        XCTAssertEqual(state.verdict, .bearerlessDuplicate)
    }

    func testAcceptProvisionalDoesNotBypassTokenRejectionGate() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "provisional",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: true,
            tokenValidated: false,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: true
        )
        XCTAssertEqual(state.verdict, .tokenRejected)
    }

    // Rejected tier is a hard-refuse from the coordinator; acceptProvisional
    // must not turn it into eligible. Only "pinned", "trusted", and
    // "provisional+opt-in" pass the gate.
    func testAcceptProvisionalDoesNotEscalateRejectedTier() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "rejected",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: true
        )
        XCTAssertEqual(state.verdict, .provisional)
    }

    // Pinned and trusted providers must remain eligible with or without the
    // flag — flag affects only the provisional tier gate.
    func testPinnedRemainsEligibleWhenAcceptProvisionalIsFalse() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "pinned",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: false
        )
        XCTAssertEqual(state.verdict, .eligible)
    }

    func testTrustVerdictTrustedDefaultsToEligible() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "trusted",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true
        )
        XCTAssertEqual(state.verdict, .eligible)
        XCTAssertTrue(state.isEligible)
    }

    func testTrustedRemainsEligibleWhenAcceptProvisionalIsFalse() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "trusted",
            encryptedLegValid: true,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true,
            acceptProvisional: false
        )
        XCTAssertEqual(state.verdict, .eligible)
        XCTAssertTrue(state.isEligible)
    }

    func testTrustedDoesNotBypassEncryptedLegGate() {
        let state = AutoUpdateTrustState(
            v2Accepted: true,
            tier: "trusted",
            encryptedLegValid: false,
            attestationRequired: false,
            attestationSatisfied: true,
            tokenConfigured: false,
            tokenValidated: true,
            bearerlessDuplicate: false,
            connected: true
        )
        XCTAssertEqual(state.verdict, .encryptedLegFailed)
        XCTAssertFalse(state.isEligible)
    }

    func testFromCoordinatorPayloadTrustedTierIsEligible() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "trusted",
            "auth_state": "bearer_validated",
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: "token",
            assignedProviderTokenAdopted: false,
            acceptProvisional: false
        )
        XCTAssertEqual(state.tier, "trusted")
        XCTAssertEqual(state.verdict, .eligible)
        XCTAssertTrue(state.isEligible)
    }

    // fromCoordinatorPayload must forward the flag intact. Prior version
    // silently dropped it (missing param → default false), which was the
    // shape of the trust-orphan bug the fix closes.
    func testFromCoordinatorPayloadForwardsAcceptProvisional() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "provisional",
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: "test-token",
            assignedProviderTokenAdopted: false,
            acceptProvisional: true
        )
        XCTAssertEqual(state.tier, "provisional")
        XCTAssertTrue(state.acceptProvisional)
        XCTAssertEqual(state.verdict, .eligible)
    }

    func testFromCoordinatorPayloadTreatsOptionalAttestationAsEligible() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "pinned",
            "tier2_session": [
                "attestation": ["status": "not_required"]
            ]
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )

        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil,
            assignedProviderTokenAdopted: false
        )

        XCTAssertTrue(state.isEligible)
        XCTAssertEqual(state.verdict, .eligible)
    }

    func testFromCoordinatorPayloadStillBlocksUnsupportedAttestation() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "pinned",
            "tier2_session": [
                "attestation": ["status": "unsupported"]
            ]
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )

        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil,
            assignedProviderTokenAdopted: false
        )

        XCTAssertFalse(state.isEligible)
        XCTAssertEqual(state.verdict, .attestationFailed)
    }

    // Runbook item 23 / SPEC-020: closes the tokenless race-loser residual. In
    // that corner the admitted bearerless-duplicate session is TOKENLESS (no held
    // token, no assigned_provider_token in the ack), so the pre-existing heuristic
    // computes tokenConfigured=false → bearerlessDuplicate=false and can wrongly
    // reach .eligible. The coordinator now sends auth_state=bearerless_duplicate,
    // which is authoritative → the notify-only floor is client-enforceable.
    func testFromCoordinatorPayloadExplicitBearerlessDuplicateClosesTokenlessResidual() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "provisional",
            "auth_state": "bearerless_duplicate", // no assigned_provider_token — tokenless racer
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil, // tokenless — heuristic alone yields tokenConfigured=false => NOT flagged
            assignedProviderTokenAdopted: false,
            acceptProvisional: true
        )
        XCTAssertFalse(state.tokenConfigured) // confirms the heuristic could not flag it
        XCTAssertTrue(state.bearerlessDuplicate) // explicit verdict does
        XCTAssertEqual(state.verdict, .bearerlessDuplicate)
        XCTAssertFalse(state.isEligible)
    }

    // The explicit verdict also SUPPRESSES a heuristic false-positive: an
    // assigned_provider_token in the payload with no held token would make the
    // inference say bearerless, but auth_state=bearer_validated is authoritative.
    func testFromCoordinatorPayloadExplicitBearerValidatedOverridesHeuristic() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "provisional",
            "assigned_provider_token": "minted-xyz", // makes tokenConfigured true
            "auth_state": "bearer_validated",
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil, // heuristic: tokenConfigured && nil token && !adopted => bearerless
            assignedProviderTokenAdopted: false,
            acceptProvisional: true
        )
        // The explicit verdict suppresses the heuristic's bearerless false
        // positive. (tokenValidated is a separate, unchanged dimension: with an
        // unadopted assigned token and no held token the verdict is tokenRejected,
        // not bearerlessDuplicate — the override worked. Item 23 only makes the
        // restrictive bearerless floor authoritative; it does not relax token
        // validation on a coordinator claim.)
        XCTAssertFalse(state.bearerlessDuplicate)
        XCTAssertNotEqual(state.verdict, .bearerlessDuplicate)
        XCTAssertEqual(state.verdict, .tokenRejected)
    }

    // Legacy coordinator (no auth_state) must fall back to the pre-existing
    // heuristic so behavior is unchanged against old coordinators.
    func testFromCoordinatorPayloadLegacyNoAuthStateFallsBackToHeuristic() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "provisional",
            "assigned_provider_token": "minted-xyz", // tokenConfigured true, no auth_state
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil,
            assignedProviderTokenAdopted: false,
            acceptProvisional: true
        )
        XCTAssertTrue(state.bearerlessDuplicate) // heuristic preserved for legacy
        XCTAssertEqual(state.verdict, .bearerlessDuplicate)
    }

    // An UNKNOWN/unexpected auth_state (enum evolution, malformed) must FAIL
    // CLOSED to the notify-only floor, not silently become eligible. Here a
    // tokenless session (heuristic would say tokenConfigured=false → not
    // bearerless → eligible) carries an unrecognized auth_state; the switch
    // holds it notify-only.
    func testFromCoordinatorPayloadUnknownAuthStateFailsClosed() throws {
        let payload: [String: Any] = [
            "type": "auth_response",
            "status": "accepted",
            "tier": "provisional",
            "auth_state": "some_future_state_v9",
        ]
        let session = try Tier2ProviderSession(
            providerID: "provider-test",
            assignedID: "assigned-test",
            selectedAEAD: Tier2ProviderSession.aeadSuite,
            keyID: "kid-test",
            c2pKey: Data(repeating: 0x11, count: 32),
            p2cKey: Data(repeating: 0x22, count: 32),
            c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
            p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
        )
        let state = AutoUpdateTrustState.fromCoordinatorPayload(
            payload,
            isV2: true,
            session: session,
            providerToken: nil, // tokenless — heuristic would NOT flag; fail-open risk
            assignedProviderTokenAdopted: false,
            acceptProvisional: true
        )
        XCTAssertTrue(state.bearerlessDuplicate)
        XCTAssertEqual(state.verdict, .bearerlessDuplicate)
        XCTAssertFalse(state.isEligible)
    }

    // A PRESENT-but-malformed auth_state (empty string, NSNull, number, bool,
    // object) must FAIL CLOSED — it must not fall through to the legacy heuristic
    // (which, tokenless, would reach .eligible). Only an ABSENT key uses the
    // heuristic. Each malformed value below is a tokenless v2 provisional session
    // that the heuristic alone would let become eligible.
    func testFromCoordinatorPayloadMalformedAuthStateFailsClosed() throws {
        let malformed: [Any] = ["", NSNull(), 123, true, ["k": "v"], [1, 2, 3]]
        for badValue in malformed {
            let payload: [String: Any] = [
                "type": "auth_response",
                "status": "accepted",
                "tier": "provisional",
                "auth_state": badValue,
            ]
            let session = try Tier2ProviderSession(
                providerID: "provider-test",
                assignedID: "assigned-test",
                selectedAEAD: Tier2ProviderSession.aeadSuite,
                keyID: "kid-test",
                c2pKey: Data(repeating: 0x11, count: 32),
                p2cKey: Data(repeating: 0x22, count: 32),
                c2pNonceBase: Data([0x01, 0x02, 0x03, 0x04]),
                p2cNonceBase: Data([0x05, 0x06, 0x07, 0x08])
            )
            let state = AutoUpdateTrustState.fromCoordinatorPayload(
                payload,
                isV2: true,
                session: session,
                providerToken: nil,
                assignedProviderTokenAdopted: false,
                acceptProvisional: true
            )
            XCTAssertTrue(state.bearerlessDuplicate, "malformed auth_state \(badValue) must fail closed")
            XCTAssertEqual(state.verdict, .bearerlessDuplicate, "malformed auth_state \(badValue) must be notify-only")
        }
    }

    // Config loader must accept the flag from both YAML flat key,
    // YAML nested `autoupdate.accept_provisional`, and the env var.
    func testConfigLoaderReadsAcceptProvisionalFromYAMLFlatAndNestedAndEnv() throws {
        // 1. Flat YAML key.
        let flatYAML = """
        auto_update_accept_provisional: true
        """
        let fromFlat = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in flatYAML }
        )
        XCTAssertEqual(fromFlat.autoUpdateAcceptProvisional, true)

        // 2. Nested YAML block.
        let nestedYAML = """
        autoupdate:
          accept_provisional: true
        """
        let fromNested = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in nestedYAML }
        )
        XCTAssertEqual(fromNested.autoUpdateAcceptProvisional, true)

        // 3. Env var overrides YAML (matches existing precedence).
        let fromEnv = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: ["MACPROVIDER_AUTO_UPDATE_ACCEPT_PROVISIONAL": "false"],
            fileExists: { _ in true },
            readFile: { _ in flatYAML }
        )
        XCTAssertEqual(fromEnv.autoUpdateAcceptProvisional, false)

        // 4. Default is nil in config; runtime treats nil as enabled for
        //    provisional-tier autoupdate unless explicitly set false.
        let fromDefault = try ConfigLoader.load(
            cli: CLIOverrides(configPath: "/tmp/provider.yaml"),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "port: 8080" }
        )
        XCTAssertNil(fromDefault.autoUpdateAcceptProvisional)
        XCTAssertTrue(AutoUpdateConfig.acceptProvisional(fromDefault))
        var optedOut = AppConfig.defaults(configPath: "/tmp/provider.yaml")
        optedOut.autoUpdateAcceptProvisional = false
        XCTAssertFalse(AutoUpdateConfig.acceptProvisional(optedOut))
    }

    func testInProcessRollbackReloadsEngineBeforeBumpingMarkerDeadline() async throws {
        let fixture = try TempHome()
        let manifestSigningKey = P256.Signing.PrivateKey()
        let manifestPublicKey = manifestSigningKey.publicKey.pemRepresentation
        let store = AutoUpdateMarkerStore(
            homeDirectory: fixture.url,
            compatibilityManifestPublicKeyPEM: manifestPublicKey
        )
        try store.ensureTrustedRoot()
        let binaryDirectory = fixture.url.appendingPathComponent("bin", isDirectory: true)
        let payload = fixture.url.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = binaryDirectory.appendingPathComponent("macprovider-cli")
        let newBinary = payload.appendingPathComponent("macprovider-cli")
        try Data("old-binary".utf8).write(to: binary)
        try Data("new-binary".utf8).write(to: newBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)

        try writeOwnedReleaseResources(in: binaryDirectory, prefix: "old")
        try writeOwnedReleaseResources(in: payload, prefix: "new")
        _ = try CompatibilityManifestFixture(
            root: binaryDirectory,
            privateKey: manifestSigningKey,
            version: "1.8.48",
            providerCLIVersion: "1.8.48",
            malibuAppVersion: "1.8.43",
            commit: "1111111111111111111111111111111111111111",
            populateResources: false
        )
        let manifestFixture = try CompatibilityManifestFixture(
            root: payload,
            privateKey: manifestSigningKey,
            version: "1.8.50",
            providerCLIVersion: "1.8.50",
            malibuAppVersion: "1.8.43",
            commit: "2222222222222222222222222222222222222222",
            populateResources: false
        )
        let manifest = try CompatibilitySetManifest.loadValidated(
            from: payload,
            expectedProviderVersion: "1.8.50",
            publicKeyPEM: manifestPublicKey
        )
        let prepared = PreparedSelfUpdate(
            tempDir: fixture.url,
            newBinary: newBinary,
            stagedMalibuApp: nil,
            signedPolicy: nil,
            compatibilityManifest: manifest,
            artifactIndexSHA256: String(repeating: "a", count: 64)
        )
        let head = SignedReleaseDiscoveryHead(
            releaseSequence: 12,
            targetVersion: "1.8.50",
            targetCompatibilitySetID: manifestFixture.compatibilitySetID,
            targetArtifactIndexSHA256: prepared.artifactIndexSHA256,
            signedPolicyMinimum: nil,
            signedPolicyRevoked: [],
            issuedAt: Date().addingTimeInterval(-30),
            expiresAt: Date().addingTimeInterval(300),
            digest: String(repeating: "b", count: 64)
        )
        let status = ProviderStatus(
            modelID: "mlx-community/Test-Model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
        )
        let reloadCalled = AutoUpdateLiveFlag()
        let restartCalled = AutoUpdateLiveFlag()
        let updater = AutoUpdater(
            config: .defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path),
            currentVersion: "1.8.48",
            providerStatus: status,
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: false,
                    tier: nil,
                    encryptedLegValid: false,
                    attestationRequired: false,
                    attestationSatisfied: false,
                    tokenConfigured: true,
                    tokenValidated: false,
                    bearerlessDuplicate: false,
                    connected: false,
                    stableReason: "coordinator_disconnected"
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { restartCalled.value = true },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            headlessOperatorManagedTopology: { false },
            localStatusProbe: { _ in Self.inactiveContinuousBatchingLocalStatus() },
            reloadRestoredEngine: { _ in
                reloadCalled.value = true
                throw SimulatedCutoverInterruption.stop
            }
        )

        try await updater.preserveMarkerAndSwapForTest(
            updateID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            target: "1.8.50",
            prepared: prepared,
            authorityMode: "signed_release",
            discoveryHead: head,
            requireCurrentTrustAtSwap: false
        )
        let activeMarker = try XCTUnwrap(try store.readPending())
        updater.rollbackCommittedSwapAfterRestartFailureForTest(activeMarker)

        XCTAssertTrue(reloadCalled.value)
        XCTAssertFalse(restartCalled.value)
        XCTAssertEqual(try String(contentsOf: binary), "old-binary")
        let pending = try XCTUnwrap(try store.readPending())
        XCTAssertEqual(pending.transactionState, .restoringPrevious)
        XCTAssertEqual(pending.markerDeadline, activeMarker.markerDeadline)
        XCTAssertNotEqual(pending.transactionState, .awaitingPreviousReadiness)
    }

    func testStageBEngineReloadExceedingHandoffDurationPreparesFreshUnexpiredHandoff() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let binDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binDir.appendingPathComponent("macprovider-cli")
        try Data("new-stage-b-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let binarySHA256 = try AutoUpdateMarkerStore.sha256(file: binary)

        let t0WallMs: Int64 = 1_784_016_000_000
        let t0MonoNs: Int64 = 500_000_000_000
        let fakeClock = LockedFakeLeaseClock(wallMilliseconds: t0WallMs, monotonicNanoseconds: t0MonoNs)
        let leaseEnv = ProviderLifecycleLeaseEnvironment(
            wallMilliseconds: { fakeClock.wallMilliseconds },
            monotonicNanoseconds: { fakeClock.monotonicNanoseconds },
            bootSession: { "boot-stage-b" },
            processStartMicroseconds: { _ in 123_456 },
            processID: { 4_321 },
            launchdServiceProcessID: { label in
                label == SelfUpdate.launchdLabel ? 4_321 : nil
            },
            executablePath: { pid in
                pid == 4_321 ? binary.path : nil
            },
            executableSHA256: { path in
                path == binary.path ? binarySHA256 : nil
            }
        )
        let leaseStore = ProviderLifecycleLeaseStore(
            url: ProviderLifecycleLeaseStore.candidateURL(rootDirectory: fixture.url),
            environment: leaseEnv
        )
        let operationID = "autoupdate:bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let lease = try leaseStore.acquire(kind: .maintenance, operationID: operationID, duration: 600)

        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.providerID = "provider-stage-b"
        let order = LockedStringRecorder()
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.8.109",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { order.append("restart") },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            lifecycleLeaseStore: leaseStore,
            evictStaleLocalStatusOwner: { _, _ in order.append("evict") },
            reloadEngineBeforeHandoff: { _ in
                order.append("reload_engine")
                // Engine cold-load + socket wait exceeds the 60 s startup handoff window.
                fakeClock.advance(seconds: 90)
            },
            setUpdaterEngineReloadInProgress: { inProgress in
                order.append("reload_guard:\(inProgress)")
            }
        )

        try await updater.prepareStartupHandoffEvictAndRestartForTest(
            maintenanceLease: lease,
            operationID: operationID,
            targetVersion: "1.8.110",
            readinessTimeoutSeconds: 300,
            maintenanceLeaseDurationSeconds: 600
        )

        XCTAssertEqual(order.snapshot(), ["reload_guard:true", "reload_engine", "evict", "restart"])
        guard case let .valid(record) = leaseStore.inspect() else {
            XCTFail("expected valid lease with freshly prepared startup handoff")
            return
        }
        let handoff = try XCTUnwrap(record.startupHandoff)
        XCTAssertEqual(handoff.state, .prepared)
        XCTAssertEqual(handoff.issuedWallMilliseconds, t0WallMs + 90_000)
        XCTAssertEqual(handoff.expiresWallMilliseconds, t0WallMs + 150_000)

        fakeClock.advance(seconds: 5)
        let adopted = try leaseStore.adoptStartupHandoff(
            operationID: operationID,
            providerID: "provider-stage-b",
            serviceIdentity: SelfUpdate.launchdLabel
        )
        XCTAssertEqual(adopted.kind, .startup)
        XCTAssertEqual(adopted.startupHandoff?.state, .adopted)
    }

    func testDowngradeCriticalSectionRefusalSkipsEngineBootstrapAndReload() async throws {
        let fixture = try TempHome()
        let store = AutoUpdateMarkerStore(homeDirectory: fixture.url)
        let binDir = fixture.url.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = binDir.appendingPathComponent("macprovider-cli")
        try Data("current-binary".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let leaseStore = ProviderLifecycleLeaseStore(
            url: ProviderLifecycleLeaseStore.candidateURL(rootDirectory: fixture.url)
        )
        let operationID = "autoupdate:cccccccc-dddd-4eee-8fff-111111111111"
        let lease = try leaseStore.acquire(kind: .maintenance, operationID: operationID, duration: 600)
        var config = AppConfig.defaults(configPath: fixture.url.appendingPathComponent("config.yaml").path)
        config.providerID = "provider-downgrade"

        let events = LockedStringRecorder()
        let updater = AutoUpdater(
            config: config,
            currentVersion: "1.8.110",
            providerStatus: ProviderStatus(
                modelID: "mlx-community/Test-Model",
                modelLoaded: true,
                capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: nil)
            ),
            markerStore: store,
            trustProvider: {
                AutoUpdateTrustState(
                    v2Accepted: true,
                    tier: "pinned",
                    encryptedLegValid: true,
                    attestationRequired: false,
                    attestationSatisfied: true,
                    tokenConfigured: true,
                    tokenValidated: true,
                    bearerlessDuplicate: false,
                    connected: true
                )
            },
            drain: { _ in true },
            sendReady: {},
            restartLaunchd: { events.append("restart") },
            fenceReloadJobs: {},
            currentBinaryURL: { binary },
            rollbackObserverAvailable: { true },
            launchdProviderAvailable: { true },
            lifecycleLeaseStore: leaseStore,
            evictStaleLocalStatusOwner: { _, _ in events.append("evict") },
            bootstrapEngineBeforeHandoff: { _ in
                events.append("bootstrap_engine")
                return true
            },
            reloadEngineBeforeHandoff: { _ in
                events.append("wait_engine_socket")
            },
            setUpdaterEngineReloadInProgress: { inProgress in
                events.append("reload_guard:\(inProgress)")
            }
        )

        do {
            try await updater.prepareStartupHandoffEvictAndRestartForTest(
                maintenanceLease: lease,
                operationID: operationID,
                targetVersion: "1.8.109",
                readinessTimeoutSeconds: 300,
                maintenanceLeaseDurationSeconds: 600,
                restartCriticalSection: { _ in
                    events.append("critical_section_refused")
                    throw AutoUpdateError.trustStateLost("downgrade_authorization_changed")
                }
            )
            XCTFail("expected downgrade_authorization_changed")
        } catch AutoUpdateError.trustStateLost(let reason) {
            XCTAssertEqual(reason, "downgrade_authorization_changed")
        }

        XCTAssertEqual(
            events.snapshot(),
            ["reload_guard:true", "critical_section_refused", "reload_guard:false"]
        )
        guard case let .valid(record) = leaseStore.inspect() else {
            XCTFail("expected original maintenance lease untouched")
            return
        }
        XCTAssertNil(record.startupHandoff)
    }
}

private extension ISO8601DateFormatter {
    static let autoupdateTest: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
}

private enum SimulatedCutoverInterruption: Error, Equatable {
    case stop
}

private final class LockedInvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class LockedStringRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class LockedFakeLeaseClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentWallMilliseconds: Int64
    private var currentMonotonicNanoseconds: Int64

    init(wallMilliseconds: Int64, monotonicNanoseconds: Int64) {
        self.currentWallMilliseconds = wallMilliseconds
        self.currentMonotonicNanoseconds = monotonicNanoseconds
    }

    var wallMilliseconds: Int64 {
        lock.lock(); defer { lock.unlock() }; return currentWallMilliseconds
    }

    var monotonicNanoseconds: Int64 {
        lock.lock(); defer { lock.unlock() }; return currentMonotonicNanoseconds
    }

    func advance(seconds: Int64) {
        lock.lock()
        currentWallMilliseconds += seconds * 1_000
        currentMonotonicNanoseconds += seconds * 1_000_000_000
        lock.unlock()
    }
}

private final class TempHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoUpdateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private final class AutoUpdateCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class AutoUpdateLiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Fails every request but records that one was attempted, so tests can
/// assert a cooldown-skip path never reaches the network.
private final class RateLimitedGitHubMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestCount += 1
        guard let url = request.url else { return }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(
                url: url,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["x-ratelimit-remaining": "0"]
            )!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class DiscoveryCooldownGuardMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        DiscoveryCooldownGuardMockURLProtocol.requestCount += 1
        client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
    }

    override func stopLoading() {}
}

private final class AutoUpdateMockURLProtocol: URLProtocol {
    static var responses: [URL: (status: Int, body: Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = Self.responses[url] else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: nil)!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
