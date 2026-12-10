import ArgumentParser
import Darwin
import Foundation
import MacProviderCore
import MalibuEngineProtocol
import XCTest
@testable import MacProviderCLILib

final class ServeCommandTests: XCTestCase {
    func testV1853FirstHopFencesRecurringReloadHelperBeforeStartupWork() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .prepared)
        var recurringHelperActive = true
        var fenceCalls = 0

        let fenced = try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: {
                fenceCalls += 1
                recurringHelperActive = false
            }
        )

        XCTAssertTrue(fenced)
        XCTAssertEqual(fenceCalls, 1)
        XCTAssertFalse(recurringHelperActive)
        XCTAssertNotEqual(
            fixture.pending.sha256,
            try AutoUpdateMarkerStore.sha256(file: fixture.executable),
            "pending.sha256 is the preserved v1.8.53 rollback binary, not the v1.8.54 target"
        )
    }

    func testV1853FirstHopFencesAfterRecurringHelperKilledFirstAdoptedTarget() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .adopted)
        var fenceCalls = 0

        let fenced = try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: {
                .invalidOrExpired(
                    record: fixture.lease,
                    reason: .ownerProcessMissingOrReused
                )
            },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )

        XCTAssertTrue(fenced)
        XCTAssertEqual(fenceCalls, 1)
    }

    func testAdoptedRestartBeforeCommitFencesAfterOriginalHandoffExpires() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(
            handoffState: .adopted,
            handoffExpiresWallMilliseconds: 9_000,
            handoffExpiresMonotonicNanoseconds: 9_000_000_000
        )
        var fenceCalls = 0

        XCTAssertTrue(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: {
                .invalidOrExpired(
                    record: fixture.lease,
                    reason: .ownerProcessMissingOrReused
                )
            },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        ))
        XCTAssertEqual(fenceCalls, 1)
    }

    func testCoordinatorOwnedRecommendationFirstHopFencesExactLaunchdTarget() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(
            handoffState: .prepared,
            commitOwner: "coordinator",
            updateAuthorityMode: "coordinator_recommendation"
        )
        try AutoUpdateMarkerStore().validateMarker(fixture.pending)
        var fenceCalls = 0

        XCTAssertTrue(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        ))
        XCTAssertEqual(fenceCalls, 1)
    }

    func testCoordinatorOwnedSignedReleaseFirstHopFencesExactLaunchdTarget() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(
            handoffState: .prepared,
            commitOwner: "coordinator",
            updateAuthorityMode: "signed_release"
        )
        try AutoUpdateMarkerStore().validateMarker(fixture.pending)
        var fenceCalls = 0

        XCTAssertTrue(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        ))
        XCTAssertEqual(fenceCalls, 1)
    }

    func testManualServeProcessCannotUseUpdateHandoffToFenceLaunchdHelper() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .prepared)
        var fenceCalls = 0

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(
                processID: 5_321,
                launchdServiceProcessID: 6_321
            ),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("launchd_service_owner")
            )
        }
        XCTAssertEqual(fenceCalls, 0)
    }

    func testAdoptedRestartBeforeCommitFencesAfterReboot() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .adopted)
        var fenceCalls = 0

        XCTAssertTrue(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: {
                .invalidOrExpired(
                    record: fixture.lease,
                    reason: .bootSessionChanged
                )
            },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(bootSession: "boot-b"),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        ))
        XCTAssertEqual(fenceCalls, 1)
    }

    func testRestoredPreviousStartupFencesWithoutRecoveringFailedTargetHandoff() throws {
        for rollbackState in [
            CompatibilitySetTransactionState.restoringPrevious,
            .awaitingPreviousReadiness,
        ] {
            let fixture = try makeSelfUpdateStartupFenceFixture(
                handoffState: .adopted,
                updateAuthorityMode: "coordinator_recommendation",
                transactionState: rollbackState
            )
            try Data("v1.8.53 public".utf8).write(to: fixture.executable)
            var inspectedLease = false
            var fenceCalls = 0

            let authorizesFailedTargetHandoff = try ServeCommand
                .fenceAuthorizedSelfUpdateReloadJobsAtStartup(
                    loadPending: { fixture.pending },
                    inspectLifecycleLease: {
                        inspectedLease = true
                        return .valid(fixture.lease)
                    },
                    currentExecutableURL: fixture.executable,
                    targetVersion: "1.8.53",
                    lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
                    executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
                    fenceReloadJobs: { fenceCalls += 1 }
                )

            XCTAssertFalse(authorizesFailedTargetHandoff)
            XCTAssertFalse(inspectedLease)
            XCTAssertEqual(fenceCalls, 1)
        }
    }

    func testRestoredPreviousStartupRejectsWrongVersionAndBinary() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(
            handoffState: .adopted,
            updateAuthorityMode: "coordinator_recommendation",
            transactionState: .awaitingPreviousReadiness
        )
        var fenceCalls = 0

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.52",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("rollback_previous_version")
            )
        }

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.53",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("rollback_previous_sha256")
            )
        }
        XCTAssertEqual(fenceCalls, 0)
    }

    func testManualProcessCannotUseRetainedRollbackMarker() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(
            handoffState: .adopted,
            updateAuthorityMode: "coordinator_recommendation",
            transactionState: .awaitingPreviousReadiness
        )
        try Data("v1.8.53 public".utf8).write(to: fixture.executable)
        var fenceCalls = 0

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.53",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(
                processID: 5_321,
                launchdServiceProcessID: 6_321
            ),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("launchd_service_owner")
            )
        }
        XCTAssertEqual(fenceCalls, 0)
    }

    func testSelfUpdateStartupFenceRejectsAuthorizationMismatchWithoutFencing() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .prepared)
        var fenceCalls = 0

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .valid(fixture.lease) },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.55",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("target_version")
            )
        }
        XCTAssertEqual(fenceCalls, 0)
    }

    func testSelfUpdateStartupFenceRequiresMatchingHandoffBeforeFencing() throws {
        let fixture = try makeSelfUpdateStartupFenceFixture(handoffState: .prepared)
        var fenceCalls = 0

        XCTAssertThrowsError(try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { fixture.pending },
            inspectLifecycleLease: { .missing },
            currentExecutableURL: fixture.executable,
            targetVersion: "1.8.54",
            lifecycleEnvironment: selfUpdateStartupFenceEnvironment(),
            executableSHA256: { try AutoUpdateMarkerStore.sha256(file: $0) },
            fenceReloadJobs: { fenceCalls += 1 }
        )) { error in
            XCTAssertEqual(
                error as? SelfUpdateStartupFenceError,
                .authorizationMismatch("startup_handoff")
            )
        }
        XCTAssertEqual(fenceCalls, 0)
    }

    func testOrdinaryStartupWithoutPendingUpdateDoesNotFenceReloadJobs() throws {
        var inspectedLease = false
        var fenceCalls = 0

        let fenced = try ServeCommand.fenceAuthorizedSelfUpdateReloadJobsAtStartup(
            loadPending: { nil },
            inspectLifecycleLease: {
                inspectedLease = true
                return .missing
            },
            currentExecutableURL: nil,
            targetVersion: "1.8.54",
            executableSHA256: { _ in
                XCTFail("ordinary startup must not hash an executable")
                return ""
            },
            fenceReloadJobs: { fenceCalls += 1 }
        )

        XCTAssertFalse(fenced)
        XCTAssertFalse(inspectedLease)
        XCTAssertEqual(fenceCalls, 0)
    }

    func testAdmissionIdentityStartupTopologyClassifiesMarkedPendingKeyAsRecovery() {
        let current = Data(repeating: 0x11, count: 32)
        let pending = Data(repeating: 0x22, count: 32)

        XCTAssertEqual(
            AdmissionIdentityStartupTopology.resolve(
                currentPublicKey: current,
                pendingPublicKey: pending,
                recoveryMarkerPublicKey: pending
            ),
            .recoveryPending
        )
        XCTAssertEqual(
            AdmissionIdentityStartupTopology.resolve(
                currentPublicKey: current,
                pendingPublicKey: pending,
                recoveryMarkerPublicKey: nil
            ),
            .rotationPending
        )
        XCTAssertEqual(
            AdmissionIdentityStartupTopology.resolve(
                currentPublicKey: current,
                pendingPublicKey: pending,
                recoveryMarkerPublicKey: Data(repeating: 0x33, count: 32)
            ),
            .invalidRecoveryMarker
        )
        XCTAssertEqual(
            AdmissionIdentityStartupTopology.resolve(
                currentPublicKey: pending,
                pendingPublicKey: pending,
                recoveryMarkerPublicKey: pending
            ),
            .recoveryPending,
            "a crash after replacing current but before marker cleanup must replay recovery idempotently"
        )
        XCTAssertEqual(
            AdmissionIdentityStartupTopology.resolve(
                currentPublicKey: pending,
                pendingPublicKey: nil,
                recoveryMarkerPublicKey: pending
            ),
            .recoveryCommittedCleanup,
            "a crash after deleting pending but before deleting the marker must finish local cleanup"
        )
    }

    func testServeCommandRejectsInlineProviderTokenArguments() throws {
        let deprecated = try ServeCommand.parse(["--token", "secret"])
        XCTAssertThrowsError(try ConfigLoader.load(cli: CLIOverrides(providerToken: deprecated.providerToken), environment: [:])) { error in
            XCTAssertTrue(String(describing: error).contains("--provider-token"))
        }

        let legacy = try ServeCommand.parse(["--provider-token", "secret"])
        XCTAssertThrowsError(try ConfigLoader.load(cli: CLIOverrides(providerToken: legacy.providerToken), environment: [:])) { error in
            XCTAssertTrue(String(describing: error).contains("--provider-token"))
        }
    }

    func testConfigLoaderReadsProviderTokenFromPrivateTokenFile() throws {
        let dir = try tempDir()
        let tokenFile = dir.appendingPathComponent("token")
        try "file-token\n".write(to: tokenFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)

        let config = try ConfigLoader.load(cli: CLIOverrides(providerTokenFile: tokenFile.path), environment: [:])

        XCTAssertEqual(config.providerToken, "file-token")
    }

    func testConfigLoaderReadsCredentialStoreFromYAMLEnvironmentAndCLI() throws {
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent("config.yaml")
        try "credential_store: keychain\n".write(to: configURL, atomically: true, encoding: .utf8)

        let fromYAML = try ConfigLoader.load(
            cli: CLIOverrides(configPath: configURL.path),
            environment: [:]
        )
        XCTAssertEqual(fromYAML.credentialStore, .keychain)

        let fromEnvironment = try ConfigLoader.load(
            cli: CLIOverrides(configPath: configURL.path),
            environment: ["MACPROVIDER_CREDENTIAL_STORE": "protected_file"]
        )
        XCTAssertEqual(fromEnvironment.credentialStore, .protectedFile)

        let fromCLI = try ConfigLoader.load(
            cli: CLIOverrides(configPath: configURL.path, credentialStore: "keychain"),
            environment: ["MACPROVIDER_CREDENTIAL_STORE": "protected_file"]
        )
        XCTAssertEqual(fromCLI.credentialStore, .keychain)
    }

    func testConfigLoaderRejectsWorldReadableProviderTokenFile() throws {
        let dir = try tempDir()
        let tokenFile = dir.appendingPathComponent("token")
        try "file-token\n".write(to: tokenFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tokenFile.path)

        XCTAssertThrowsError(try ConfigLoader.load(cli: CLIOverrides(providerTokenFile: tokenFile.path), environment: [:]))
    }

    func testNoJoinFlagParses() throws {
        let command = try ServeCommand.parse([
            "--no-join",
            "--model", "model-a",
            "--port", "18080",
        ])

        XCTAssertTrue(command.noJoin)
        XCTAssertEqual(command.model, "model-a")
        XCTAssertEqual(command.port, 18080)
    }

    // MARK: - SPEC-037 FR-KVP11 / AC-9: serve exposes + forwards the KV disk-tier flags

    /// MEDIUM-5: every `--kv-disk-cache-*` flag parses on ServeCommand and maps to the
    /// matching KVDiskCacheCLIOverrides field, so the triple-source config surface reaches
    /// the resolver from the CLI. CLI-wins precedence is then verified through the resolver.
    func testKVDiskCacheServeFlagsParseAndForward() throws {
        let command = try ServeCommand.parse([
            "--no-join", "--model", "model-a",
            "--kv-disk-cache-enabled",
            "--kv-disk-cache-dir", "/var/kvcache",
            "--kv-disk-cache-max-bytes", "3000000000",
            "--kv-disk-cache-max-entries", "42",
            "--kv-disk-cache-max-entry-bytes", "500000000",
            "--kv-disk-cache-retention-minutes", "30",
            "--kv-disk-cache-staging-max-bytes", "100000000",
            "--kv-disk-cache-write-staging-max-bytes", "200000000",
            "--kv-disk-cache-min-free-bytes", "2000000000",
            "--kv-disk-cache-promotion-max-s", "9",
            "--kv-disk-cache-shutdown-drain-s", "7",
        ])
        let o = command.kvDiskCacheCLIOverrides
        XCTAssertEqual(o.enabled, true)
        XCTAssertEqual(o.directory, "/var/kvcache")
        XCTAssertEqual(o.maxBytes, 3_000_000_000)
        XCTAssertEqual(o.maxEntries, 42)
        XCTAssertEqual(o.maxEntryBytes, 500_000_000)
        XCTAssertEqual(o.retentionMinutes, 30)
        XCTAssertEqual(o.stagingMaxBytes, 100_000_000)
        XCTAssertEqual(o.writeStagingMaxBytes, 200_000_000)
        XCTAssertEqual(o.minFreeBytes, 2_000_000_000)
        XCTAssertEqual(o.promotionMaxSeconds, 9)
        XCTAssertEqual(o.shutdownDrainSeconds, 7)
        XCTAssertNil(o.allowBuyerKeys, "an unset flag defers to env/YAML (nil), not false")

        // CLI-wins precedence: the CLI max_bytes overrides a conflicting environment value.
        let resolved = KVDiskCacheConfigResolver.resolve(
            yaml: nil, environment: ["MACPROVIDER_KV_DISK_CACHE_MAX_BYTES": "999"],
            cli: o, homeDirectory: "/Users/tester")
        XCTAssertTrue(resolved.effectiveEnabled)
        XCTAssertEqual(resolved.maxBytes, 3_000_000_000, "CLI override wins over the environment")
        XCTAssertEqual(resolved.directory, "/var/kvcache")
    }

    /// AC-9: fleet policy reaches the resolver without replacing request-level
    /// authenticated-grant enforcement in KVDiskCacheGate.
    func testKVDiskCacheAllowBuyerKeysFlagReachesFleetPolicy() throws {
        let command = try ServeCommand.parse([
            "--no-join", "--model", "model-a",
            "--kv-disk-cache-enabled",
            "--kv-disk-cache-allow-buyer-keys",
        ])
        XCTAssertEqual(command.kvDiskCacheCLIOverrides.allowBuyerKeys, true)
        let resolved = KVDiskCacheConfigResolver.resolve(
            yaml: nil, environment: [:], cli: command.kvDiskCacheCLIOverrides, homeDirectory: "/Users/tester")
        XCTAssertTrue(resolved.effectiveEnabled)
        XCTAssertTrue(resolved.allowBuyerKeys)
        XCTAssertTrue(resolved.errors.isEmpty)
    }

    func testAutotuneCandidateFlagRequiresNoJoin() throws {
        XCTAssertThrowsError(try ServeCommand.parse([
            "--autotune-candidate",
            "--model", "model-a",
            "--port", "18080",
        ])) { error in
            XCTAssertTrue(
                String(describing: error).contains("--autotune-candidate requires --no-join"),
                "unexpected error: \(error)"
            )
        }

        let command = try ServeCommand.parse([
            "--no-join",
            "--autotune-candidate",
            "--model", "model-a",
            "--port", "18080",
        ])
        XCTAssertTrue(command.noJoin)
        XCTAssertTrue(command.autotuneCandidate)
    }

    func testAutotuneCandidateSkipsDuplicateStartupMeasurement() async {
        let candidateEstimate = await ServeCommand.startupThroughputEstimate(
            autotuneCandidate: true,
            measure: {
                XCTFail("autotune candidates must leave inference measurement to Stage 1")
                return 99
            }
        )
        XCTAssertEqual(candidateEstimate, 0)

        let providerEstimate = await ServeCommand.startupThroughputEstimate(
            autotuneCandidate: false,
            measure: { 42 }
        )
        XCTAssertEqual(providerEstimate, 42)
    }

    func testAutotuneCandidateRoutesLifecycleStoreToCandidateFile() {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("serve-lifecycle-home-\(UUID().uuidString)", isDirectory: true)

        let candidateStore = ServeCommand.lifecycleStateStore(
            autotuneCandidate: true,
            homeDirectory: home
        )
        XCTAssertEqual(candidateStore.url.lastPathComponent, "candidate-state-v1.json")
        XCTAssertEqual(
            candidateStore.url,
            ProviderLifecycleStateStore.candidateURL(homeDirectory: home)
        )

        let incumbentStore = ServeCommand.lifecycleStateStore(
            autotuneCandidate: false,
            homeDirectory: home
        )
        XCTAssertEqual(incumbentStore.url.lastPathComponent, "state-v1.json")
        XCTAssertEqual(
            incumbentStore.url,
            ProviderLifecycleStateStore.defaultURL(homeDirectory: home)
        )

        XCTAssertNotEqual(candidateStore.url, incumbentStore.url)
        XCTAssertEqual(
            candidateStore.url.deletingLastPathComponent(),
            incumbentStore.url.deletingLastPathComponent(),
            "candidate and incumbent stores must share the lifecycle directory"
        )
    }

    /// #2531 C3: an isolated `--no-join` lab serve keeps the control socket
    /// and switch-state paths its operator set, the paths `models switch
    /// --ctl-socket-path` looks at; only unset paths move into the isolation root.
    func testIsolatedNoJoinLabKeepsConfiguredControlPaths() {
        let root = URL(fileURLWithPath: "/private/tmp/macprovider-autotune-test", isDirectory: true)
        let configured = ServeCommand.isolatedNoJoinLabControlPaths(
            configuredCtlSocketPath: "/private/tmp/operator-lab/lab/swap/tmp/ctl.sock",
            configuredSwitchStatePath: "/private/tmp/operator-lab/lab/swap/tmp/last-switch.ts",
            rootDirectory: root
        )
        XCTAssertEqual(configured.ctlSocketPath, "/private/tmp/operator-lab/lab/swap/tmp/ctl.sock")
        XCTAssertEqual(configured.switchStatePath, "/private/tmp/operator-lab/lab/swap/tmp/last-switch.ts")
        for unset in [nil, ""] as [String?] {
            let isolated = ServeCommand.isolatedNoJoinLabControlPaths(
                configuredCtlSocketPath: unset,
                configuredSwitchStatePath: unset,
                rootDirectory: root
            )
            XCTAssertEqual(isolated.ctlSocketPath, ServeCommand.candidateControlSocketPath(rootDirectory: root))
            XCTAssertEqual(isolated.switchStatePath, ServeCommand.candidateSwitchStatePath(rootDirectory: root))
        }
    }

    func testNoJoinProtectedFileIsolatesLabServe() {
        XCTAssertTrue(ServeCommand.isolatesNoJoinLabServe(
            noJoin: true, credentialStore: .protectedFile, autotuneCandidate: false))
        XCTAssertFalse(ServeCommand.isolatesNoJoinLabServe(
            noJoin: false, credentialStore: .protectedFile, autotuneCandidate: false))
        XCTAssertTrue(ServeCommand.isolatesNoJoinLabServe(
            noJoin: false, isolateLifecycle: true, credentialStore: .protectedFile, autotuneCandidate: false))
        XCTAssertFalse(ServeCommand.isolatesNoJoinLabServe(
            noJoin: true, credentialStore: .keychain, autotuneCandidate: false))
        XCTAssertFalse(ServeCommand.isolatesNoJoinLabServe(
            noJoin: true, credentialStore: .protectedFile, autotuneCandidate: true))
        XCTAssertFalse(ServeCommand.isolatesNoJoinLabServe(
            noJoin: false, isolateLifecycle: true, credentialStore: .protectedFile, autotuneCandidate: true))
        XCTAssertTrue(ServeCommand.relaxesJoinAdmissionForLab(
            isolateLifecycle: true,
            coordinatorURL: "wss://127.0.0.1:18444/ws/provider"
        ))
        XCTAssertFalse(ServeCommand.relaxesJoinAdmissionForLab(
            isolateLifecycle: true,
            coordinatorURL: "wss://coordinator.malibu.tech/provider/ws"
        ))
        XCTAssertFalse(ServeCommand.relaxesJoinAdmissionForLab(
            isolateLifecycle: false,
            coordinatorURL: "wss://127.0.0.1:18444/ws/provider"
        ))
    }

    func testLabJoinRunsTheCatalogPreflightOnlyWithALabStaticFeedOrigin() {
        let loopback = "ws://127.0.0.1:19302/ws/provider"
        XCTAssertTrue(ServeCommand.skipsCatalogPreflightForLabJoin(
            isolateLifecycle: true, coordinatorURL: loopback, labStaticFeedOverrideActive: false))
        XCTAssertFalse(ServeCommand.skipsCatalogPreflightForLabJoin(
            isolateLifecycle: true, coordinatorURL: loopback, labStaticFeedOverrideActive: true),
            "a lab join with its own signed static-feed origin runs the real preflight")
        XCTAssertFalse(ServeCommand.skipsCatalogPreflightForLabJoin(
            isolateLifecycle: true, coordinatorURL: "wss://coordinator.malibu.tech/ws/provider",
            labStaticFeedOverrideActive: false))
        XCTAssertFalse(ServeCommand.skipsCatalogPreflightForLabJoin(
            isolateLifecycle: false, coordinatorURL: loopback, labStaticFeedOverrideActive: false))
        XCTAssertNil(StaticFeedOrigin.labOverride, "the test process has no lab override")
        XCTAssertTrue(ServeCommand.skipsCatalogPreflightForLabJoin(isolateLifecycle: true, coordinatorURL: loopback))
    }

    func testLabLoopbackReadinessWaiverRequiresEveryIsolatedLabCondition() {
        let loopback = "ws://127.0.0.1:19082/ws/provider"
        XCTAssertTrue(ServeCommand.waivesLabLoopbackCatalogReadiness(
            isolateLifecycle: true, credentialStore: .protectedFile, coordinatorURL: loopback, hasCatalogTrust: false))
        XCTAssertFalse(ServeCommand.waivesLabLoopbackCatalogReadiness(
            isolateLifecycle: true, credentialStore: .protectedFile,
            coordinatorURL: "wss://coordinator.malibu.tech/ws/provider", hasCatalogTrust: false),
            "a production coordinator keeps the readiness gate")
        XCTAssertFalse(ServeCommand.waivesLabLoopbackCatalogReadiness(
            isolateLifecycle: false, credentialStore: .protectedFile, coordinatorURL: loopback, hasCatalogTrust: false))
        XCTAssertFalse(ServeCommand.waivesLabLoopbackCatalogReadiness(
            isolateLifecycle: true, credentialStore: .keychain, coordinatorURL: loopback, hasCatalogTrust: false))
        XCTAssertFalse(ServeCommand.waivesLabLoopbackCatalogReadiness(
            isolateLifecycle: true, credentialStore: .protectedFile, coordinatorURL: loopback, hasCatalogTrust: true),
            "a provider with a catalog envelope is checked normally")
    }

    func testAutotuneCandidateIsolationRootIsFreshAndOwnerOnly() throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("serve-candidate-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let first = try ServeCommand.makeCandidateIsolationRoot(temporaryDirectory: temporaryDirectory)
        let second = try ServeCommand.makeCandidateIsolationRoot(temporaryDirectory: temporaryDirectory)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }

        XCTAssertNotEqual(first, second)
        var info = stat()
        XCTAssertEqual(lstat(first.path, &info), 0)
        XCTAssertEqual(info.st_uid, geteuid())
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(
            ServeCommand.candidateControlSocketPath(rootDirectory: first),
            first.appendingPathComponent("control.sock").path
        )
        XCTAssertEqual(
            ProviderLifecycleLeaseStore.candidateURL(rootDirectory: first),
            first.appendingPathComponent("lifecycle/lease.json")
        )
    }

    func testEnableReceiptsFlagParses() throws {
        let command = try ServeCommand.parse([
            "--enable-receipts",
            "--model", "model-a",
        ])

        XCTAssertEqual(command.enableReceipts, true)
    }

    func testNoJoinSkipsCoordinatorClientInstantiation() {
        var factoryInvoked = false

        let client = ServeCommand.makeCoordinatorClient(noJoin: true) {
            factoryInvoked = true
            return nil
        }

        XCTAssertNil(client)
        XCTAssertFalse(factoryInvoked)
    }

    func testDefaultServePathInvokesCoordinatorClientFactory() {
        var factoryInvoked = false

        _ = ServeCommand.makeCoordinatorClient(noJoin: false) {
            factoryInvoked = true
            return nil
        }

        XCTAssertTrue(factoryInvoked)
    }

    func testDonorModeSkipsCoordinatorClientInstantiation() {
        var factoryInvoked = false

        let client = ServeCommand.makeCoordinatorClient(noJoin: false, donorMode: true) {
            factoryInvoked = true
            return nil
        }

        XCTAssertNil(client)
        XCTAssertFalse(factoryInvoked)
    }

    func testCoordinatorStartIsScheduledByListeningCallback() async {
        let started = expectation(description: "coordinator start scheduled")

        ServeCommand.startCoordinatorAfterListening {
            started.fulfill()
        }

        await fulfillment(of: [started], timeout: 1)
    }

    func testEstablishedBootstrapShapedProviderCannotServeWithoutCredential() {
        var config = AppConfig.defaults()
        config.providerID = "mp-0123456789abcdef0123456789abcdef"
        config.providerToken = nil

        XCTAssertThrowsError(try ServeCommand.validateCoordinatorCredential(
            config: config,
            credentialStatus: ProviderCredentialStatus(
                source: .none,
                state: .missing,
                restartSafe: false
            ),
            noJoin: false
        )) { error in
            XCTAssertTrue(String(describing: error).contains("credential state is missing"))
        }
    }

    func testCoordinatorCredentialPreflightRejectsEveryNonReadyCustodyState() {
        var config = AppConfig.defaults()
        config.providerID = "provider-a"
        config.providerToken = nil
        let failures: [ProviderCredentialStatus.State] = [
            .degraded, .conflict, .missing, .locked, .notLoggedIn,
            .permissionDenied, .corrupt, .keychainFailure, .incompatible, .unavailable,
        ]

        for state in failures {
            XCTAssertThrowsError(try ServeCommand.validateCoordinatorCredential(
                config: config,
                credentialStatus: ProviderCredentialStatus(
                    source: .none,
                    state: state,
                    restartSafe: false
                ),
                noJoin: false
            ), "state=\(state.rawValue)")
        }
    }

    func testCoordinatorCredentialPreflightAllowsExplicitNonJoiningModes() throws {
        var config = AppConfig.defaults()
        config.providerID = "provider-a"
        config.providerToken = nil
        let missing = ProviderCredentialStatus(
            source: .none,
            state: .missing,
            restartSafe: false
        )

        XCTAssertNoThrow(try ServeCommand.validateCoordinatorCredential(
            config: config,
            credentialStatus: missing,
            noJoin: true
        ))
        config.donorMode = true
        XCTAssertNoThrow(try ServeCommand.validateCoordinatorCredential(
            config: config,
            credentialStatus: missing,
            noJoin: false
        ))
        config.donorMode = false
        config.coordinatorURL = "wss://127.0.0.1:18444/ws/provider"
        XCTAssertNoThrow(try ServeCommand.validateCoordinatorCredential(
            config: config,
            credentialStatus: missing,
            noJoin: false,
            isolateLifecycle: true
        ))
        config.coordinatorURL = "wss://coordinator.malibu.tech/provider/ws"
        XCTAssertThrowsError(try ServeCommand.validateCoordinatorCredential(
            config: config,
            credentialStatus: missing,
            noJoin: false,
            isolateLifecycle: true
        ))
    }

    func testSafeOfflineCatalogFallbackRequestsCoordinatorCompatibility() {
        var factoryInvoked = false

        let client = ServeCommand.makeCoordinatorClient(
            noJoin: false,
            catalogTrustState: "safe_offline_fallback"
        ) {
            factoryInvoked = true
            return nil
        }

        XCTAssertNil(client)
        XCTAssertTrue(factoryInvoked)
    }

    func testCatalogIntegrityFailureDoesNotJoinCoordinator() {
        var factoryInvoked = false
        let client = ServeCommand.makeCoordinatorClient(
            noJoin: false,
            catalogTrustState: "catalog_integrity_failure"
        ) {
            factoryInvoked = true
            return nil
        }
        XCTAssertNil(client)
        XCTAssertFalse(factoryInvoked)
    }

    func testServeStartupPreflightsAcquireSingletonBeforeModelArtifactPreflight() async throws {
        let lockDirectory = try tempDir()
        let heldLock = try ProviderServeLock.acquire(providerID: "mac", port: 61_919, directory: lockDirectory)
        defer { heldLock.release() }
        var config = configWithInvalidArtifact(port: 61_919)

        do {
            _ = try await ServeCommand.runServeStartupPreflights(
                &config,
                joiningCoordinator: false,
                portIsOpen: { _ in false },
                acquireServeLock: { config in
                    do {
                        return try ProviderServeLock.acquire(
                            providerID: config.providerID,
                            port: config.port,
                            directory: lockDirectory
                        )
                    } catch is ProviderServeLockError {
                        throw ExitCode(1)
                    }
                }
            )
            XCTFail("duplicate serve startup must fail before model artifact preflight")
        } catch {
            XCTAssertEqual(error as? ExitCode, ExitCode(1))
        }
    }

    func testServeStartupPreflightsRejectOpenPortBeforeModelArtifactPreflightAndReleaseLock() async throws {
        let lockDirectory = try tempDir()
        var config = configWithInvalidArtifact(port: 61_920)

        do {
            _ = try await ServeCommand.runServeStartupPreflights(
                &config,
                joiningCoordinator: false,
                portIsOpen: { port in port == 61_920 },
                acquireServeLock: { config in
                    try ProviderServeLock.acquire(
                        providerID: config.providerID,
                        port: config.port,
                        directory: lockDirectory
                    )
                }
            )
            XCTFail("legacy listener on serve port must fail before model artifact preflight")
        } catch {
            XCTAssertEqual(error as? ExitCode, ExitCode(1))
        }

        let retryLock = try ProviderServeLock.acquire(providerID: "retry", port: 61_920, directory: lockDirectory)
        retryLock.release()
    }

    func testCoordinatorCatalogPreflightFailureIsClassifiedAndReleasesServeLock() async throws {
        let lockDirectory = try tempDir()
        let snapshot = try makeSnapshot()
        var config = AppConfig.defaults()
        config.providerID = "mac"
        config.port = 61_921
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)

        do {
            _ = try await ServeCommand.runServeStartupPreflights(
                &config,
                joiningCoordinator: true,
                portIsOpen: { _ in false },
                acquireServeLock: { config in
                    try ProviderServeLock.acquire(
                        providerID: config.providerID,
                        port: config.port,
                        directory: lockDirectory
                    )
                }
            )
            XCTFail("missing catalog provenance must fail as catalog-incompatible")
        } catch {
            XCTAssertTrue(error is ServeCatalogPreflightError)
        }

        let retryLock = try ProviderServeLock.acquire(providerID: "retry", port: 61_921, directory: lockDirectory)
        retryLock.release()
    }

    func testReceiptBuilderDisabledByDefault() throws {
        var config = AppConfig.defaults()
        config.providerID = "provider-a"

        XCTAssertNil(try ServeCommand.makeReceiptBuilder(config: config, keyStore: InMemoryReceiptKeyStore()))
    }

    func testReceiptBuilderRequiresProviderID() throws {
        var config = AppConfig.defaults()
        config.enableReceipts = true

        XCTAssertNil(try ServeCommand.makeReceiptBuilder(config: config, keyStore: InMemoryReceiptKeyStore()))
    }

    func testReceiptBuilderEnabledGeneratesCurrentKey() throws {
        var config = AppConfig.defaults()
        config.enableReceipts = true
        config.providerID = "provider-a"
        let store = InMemoryReceiptKeyStore()

        let builder = try XCTUnwrap(ServeCommand.makeReceiptBuilder(config: config, keyStore: store))

        XCTAssertNotNil(try store.loadCurrent(providerId: "provider-a"))
        XCTAssertNotNil(builder)
    }

    func testProtectedFileReceiptRuntimeFailsClosedWhenCurrentKeyIsMissing() throws {
        var config = AppConfig.defaults()
        config.enableReceipts = true
        config.providerID = "provider-a"
        config.credentialStore = .protectedFile
        let store = InMemoryReceiptKeyStore()

        XCTAssertThrowsError(try ServeCommand.makeReceiptRuntime(config: config, keyStore: store)) { error in
            XCTAssertEqual(error as? ReceiptKeyStoreError, .missingCurrentKey(providerId: "provider-a"))
        }
    }

    func testProtectedFileAdmissionIdentityServeFailsClosedWhenCurrentKeyIsMissing() throws {
        var config = AppConfig.defaults()
        config.providerID = "provider-a"
        config.credentialStore = .protectedFile

        XCTAssertThrowsError(try ServeCommand.validateProtectedFileAdmissionIdentityForServe(
            config: config,
            providerID: "provider-a",
            recoveryMarker: nil
        )) { error in
            XCTAssertEqual(error as? ReceiptKeyStoreError, .missingAdmissionIdentity(providerId: "provider-a"))
        }

        XCTAssertNoThrow(try ServeCommand.validateProtectedFileAdmissionIdentityForServe(
            config: config,
            providerID: "provider-a",
            recoveryMarker: Data([1, 2, 3])
        ))
        config.credentialStore = .keychain
        XCTAssertNoThrow(try ServeCommand.validateProtectedFileAdmissionIdentityForServe(
            config: config,
            providerID: "provider-a",
            recoveryMarker: nil
        ))
        config.credentialStore = .protectedFile
        config.coordinatorURL = "wss://127.0.0.1:18444/ws/provider"
        XCTAssertNoThrow(try ServeCommand.validateProtectedFileAdmissionIdentityForServe(
            config: config,
            providerID: "provider-a",
            recoveryMarker: nil,
            isolateLifecycle: true
        ))
        config.coordinatorURL = "wss://coordinator.malibu.tech/provider/ws"
        XCTAssertThrowsError(try ServeCommand.validateProtectedFileAdmissionIdentityForServe(
            config: config,
            providerID: "provider-a",
            recoveryMarker: nil,
            isolateLifecycle: true
        )) { error in
            XCTAssertEqual(error as? ReceiptKeyStoreError, .missingAdmissionIdentity(providerId: "provider-a"))
        }
    }

    func testReceiptRuntimePublishesCurrentKeyPublicBytes() throws {
        var config = AppConfig.defaults()
        config.enableReceipts = true
        config.providerID = "provider-a"
        let store = InMemoryReceiptKeyStore()

        let runtime = try ServeCommand.makeReceiptRuntime(config: config, keyStore: store)
        let current = try XCTUnwrap(store.loadCurrent(providerId: "provider-a"))

        XCTAssertNotNil(runtime.builder)
        XCTAssertEqual(runtime.publicKeyBase64, Data(current.publicKey.rawRepresentation).base64EncodedString())
    }

    func testNoJoinModelArtifactPreflightAcceptsMatchingLocalSnapshotHash() async throws {
        let snapshot = try makeSnapshot()
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = expected

        try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: false)
    }

    func testBuild1PrivateRuntimeLoadsOnlyAuthorityBoundFourBitVariant() throws {
        let durableRoot = try tempDir()
        let artifact = durableRoot.appendingPathComponent("artifact", isDirectory: true)
        let runtime = artifact.appendingPathComponent("4-bit", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: runtime.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: runtime.appendingPathComponent("model.safetensors.index.json"))
        var config = AppConfig.defaults()
        config.modelArtifactSHA256 = Build1PrivatePrepareProfile.hash
        config.modelCatalogKey = Build1PrivatePrepareProfile.modelKey
        config.modelCatalogModelID = Build1PrivatePrepareProfile.modelID
        config.modelCatalogRevision = Build1PrivatePrepareProfile.revision
        config.modelCatalogSHA256 = "4ec355cd7cd3f48f7b6403d14ef8064b84678eb51eb2b3471d23522d2678e49d"
        config.modelCatalogVersion = Build1PrivatePrepareProfile.releaseID
        let resolver = CachedModelArtifactResolver(
            hubRoot: durableRoot.appendingPathComponent("hub"),
            durableRoot: durableRoot
        )

        let loadPath = try ServeCommand.runtimeModelLoadPath(
            verifiedArtifactPath: artifact.path,
            config: config,
            artifactResolver: resolver
        )
        XCTAssertEqual(loadPath, runtime.path)
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(
            directory: artifact,
            scopedSubdirectory: Build1PrivatePrepareProfile.runtimeVariantDirectory
        )
        XCTAssertEqual(
            inspection.scopedSHA256,
            try ModelArtifactVerifier.canonicalArtifactHash(directory: runtime)
        )

        let pinnedLoadSHA256 = try XCTUnwrap(inspection.scopedSHA256)
        try Data("changed".utf8).write(to: runtime.appendingPathComponent("config.json"))
        XCTAssertThrowsError(
            try ModelRuntime.verifyLoadedArtifact(directory: runtime, expectedSHA256: pinnedLoadSHA256),
            "a post-preflight mutation must fail closed against the authority-bound load hash"
        )
    }

    func testBuild1PrivateRuntimeFailsClosedWhenFourBitVariantIsIncomplete() throws {
        let durableRoot = try tempDir()
        let artifact = durableRoot.appendingPathComponent("artifact", isDirectory: true)
        let runtime = artifact.appendingPathComponent("4-bit", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: runtime.appendingPathComponent("config.json"))
        var config = AppConfig.defaults()
        config.modelArtifactSHA256 = Build1PrivatePrepareProfile.hash
        config.modelCatalogKey = Build1PrivatePrepareProfile.modelKey
        config.modelCatalogModelID = Build1PrivatePrepareProfile.modelID
        config.modelCatalogRevision = Build1PrivatePrepareProfile.revision
        config.modelCatalogSHA256 = "4ec355cd7cd3f48f7b6403d14ef8064b84678eb51eb2b3471d23522d2678e49d"
        config.modelCatalogVersion = Build1PrivatePrepareProfile.releaseID
        let resolver = CachedModelArtifactResolver(
            hubRoot: durableRoot.appendingPathComponent("hub"),
            durableRoot: durableRoot
        )

        XCTAssertThrowsError(try ServeCommand.runtimeModelLoadPath(
            verifiedArtifactPath: artifact.path,
            config: config,
            artifactResolver: resolver
        ))
    }

    func testSelfTestUsesVerifiedArtifactPathForRuntimeLoad() {
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactPath = "/tmp/macprovider-test-snapshot"

        XCTAssertEqual(SelfTestCommand.modelLoadPath(for: config), "/tmp/macprovider-test-snapshot")
    }

    func testCoordinatorJoinRequiresCatalogBindingForVerifiedArtifact() async throws {
        let snapshot = try makeSnapshot()
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = expected

        do {
            try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: true)
            XCTFail("coordinator-joining paid mode must require catalog provenance")
        } catch {
            // expected
        }
    }

    /// #1816: a native model served as a signed pool entry has no catalog
    /// row. The join keeps the artifact hash gate and skips only the catalog
    /// preflight; the coordinator alone matches the hash to the pool entry.
    func testCoordinatorJoinServesASignedPoolEntryWithoutACatalogRow() async throws {
        let snapshot = try makeSnapshot()
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = expected
        config.poolModelID = "pool/AbCdEfGhIjKlMnOpQrStUv/test-model"
        let fetched = LoopbackFetchCounter()
        let inputs = AutotuneStaticInputs(fetch: { _ in
            fetched.increment()
            throw AutotuneRecommendError.invalidStaticJSON("offline")
        })
        let outcome = try await ServeCommand.runModelArtifactPreflightOutcome(
            &config, joiningCoordinator: true, staticInputs: inputs
        )
        XCTAssertNil(outcome.catalogTrust, "a pool entry never mints catalog trust")
        XCTAssertEqual(outcome.runtimeBinding?.authoritySHA256, expected)
        XCTAssertEqual(fetched.value, 0, "no catalog feed is consulted")

        var mismatched = config
        mismatched.modelArtifactSHA256 = String(repeating: "0", count: 64)
        do {
            _ = try await ServeCommand.runModelArtifactPreflightOutcome(&mismatched, joiningCoordinator: true, staticInputs: inputs)
            XCTFail("the served artifact hash must still verify")
        } catch {
            // expected
        }
        var withoutHash = config
        withoutHash.modelArtifactSHA256 = nil
        withoutHash.modelArtifactPath = nil
        do {
            _ = try await ServeCommand.runModelArtifactPreflightOutcome(&withoutHash, joiningCoordinator: true, staticInputs: inputs)
            XCTFail("a pool entry join still requires a verified artifact hash")
        } catch {
            // expected
        }
        for (poolModelID, catalogKey) in [("pool/short/test-model", nil), ("pool/AbCdEfGhIjKlMnOpQrStUv/test-model", "qwen3-8b")] {
            var invalid = config
            invalid.poolModelID = poolModelID
            invalid.modelCatalogKey = catalogKey
            do {
                _ = try await ServeCommand.runModelArtifactPreflightOutcome(&invalid, joiningCoordinator: false, staticInputs: inputs)
                XCTFail("\(poolModelID) with catalog key \(catalogKey ?? "nil") must be refused")
            } catch {
                XCTAssertEqual(error as? ExitCode, ExitCode(2))
            }
        }
    }

    func testAttachEngineReusesMatchingEngineVerifiedArtifactSHA256AndFailsClosedOnMismatch() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attach-engine-root-\(UUID().uuidString)", isDirectory: true)
        let durableArtifactDir = rootDir.appendingPathComponent("model-snap", isDirectory: true)
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attach-engine-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: durableArtifactDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        let expectedSHA = String(repeating: "b", count: 64)
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactRoot = rootDir.path
        config.modelArtifactPath = durableArtifactDir.path
        config.modelArtifactSHA256 = expectedSHA
        config.poolModelID = "pool/AbCdEfGhIjKlMnOpQrStUv/test-model"
        let inputs = AutotuneStaticInputs(fetch: { _ in
            throw AutotuneRecommendError.invalidStaticJSON("offline")
        })

        let reused = try await ServeCommand.runModelArtifactPreflightOutcome(
            &config,
            joiningCoordinator: true,
            staticInputs: inputs,
            attachEngine: true,
            engineVerifiedArtifactSHA256: expectedSHA,
            engineVerifiedArtifactPath: durableArtifactDir.path
        )
        XCTAssertEqual(reused.runtimeBinding?.authoritySHA256, expectedSHA)
        XCTAssertEqual(reused.runtimeBinding?.loadPath, durableArtifactDir.path)

        var mismatchedSHA = config
        do {
            _ = try await ServeCommand.runModelArtifactPreflightOutcome(
                &mismatchedSHA,
                joiningCoordinator: true,
                staticInputs: inputs,
                attachEngine: true,
                engineVerifiedArtifactSHA256: String(repeating: "c", count: 64),
                engineVerifiedArtifactPath: durableArtifactDir.path
            )
            XCTFail("mismatched engine SHA must fall back to disk verification and fail on empty dir")
        } catch {
            // expected
        }

        var mismatchedPath = config
        do {
            _ = try await ServeCommand.runModelArtifactPreflightOutcome(
                &mismatchedPath,
                joiningCoordinator: true,
                staticInputs: inputs,
                attachEngine: true,
                engineVerifiedArtifactSHA256: expectedSHA,
                engineVerifiedArtifactPath: outsideDir.path
            )
            XCTFail("mismatched engine load path must fall back to disk verification and fail")
        } catch {
            // expected
        }

        var outsideConfig = config
        outsideConfig.modelArtifactPath = outsideDir.path
        do {
            _ = try await ServeCommand.runModelArtifactPreflightOutcome(
                &outsideConfig,
                joiningCoordinator: true,
                staticInputs: inputs,
                attachEngine: true,
                engineVerifiedArtifactSHA256: expectedSHA,
                engineVerifiedArtifactPath: outsideDir.path
            )
            XCTFail("non-durable path outside durableRoot must not skip disk hash")
        } catch {
            // expected
        }
    }

    func testCoordinatorJoinRequiresVerifiedModelArtifactMetadata() async throws {
        var config = AppConfig.defaults()
        config.model = "test-public-model"

        do {
            try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: true)
            XCTFail("coordinator-joining paid mode must require a verified artifact hash")
        } catch {
            // expected
        }
    }

    func testDonorModeRequiresVerifiedModelArtifactHash() async throws {
        var config = AppConfig.defaults()
        config.donorMode = true
        config.model = "/tmp/arbitrary-model"

        do {
            try await ServeCommand.runModelArtifactPreflight(&config)
            XCTFail("donor mode must require an artifact hash")
        } catch {
            // expected
        }
    }

    func testDonorModeRequiresCatalogBindingForVerifiedArtifact() async throws {
        let snapshot = try makeSnapshot()
        let expected = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        var config = AppConfig.defaults()
        config.donorMode = true
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = expected

        do {
            try await ServeCommand.runModelArtifactPreflight(&config)
            XCTFail("donor mode must require catalog provenance")
        } catch {
            // expected
        }
    }

    func testDonorModeAcceptsCatalogBoundSnapshot() async throws {
        try await assertCatalogBoundSnapshotPreflight(runtimeStatus: "listed", donorMode: true)
    }

    func testCoordinatorJoinAcceptsCatalogBoundRecommendableSnapshot() async throws {
        try await assertCatalogBoundSnapshotPreflight(runtimeStatus: "recommendable", donorMode: false)
    }

    func testCoordinatorJoinAcceptsNormalizedPublicKeyForCatalogBoundSnapshot() async throws {
        try await assertCatalogBoundSnapshotPreflight(
            runtimeStatus: "recommendable",
            donorMode: false,
            catalogKey: "mlx-community/gpt-oss-20b-MXFP4-Q8",
            configuredModel: "openai/gpt-oss-20b",
            rateCardKey: "openai/gpt-oss-20b"
        )
    }

    func testCoordinatorJoinRejectsCatalogBoundListedSnapshot() async throws {
        do {
            try await assertCatalogBoundSnapshotPreflight(runtimeStatus: "listed", donorMode: false)
            XCTFail("paid coordinator join must require a recommendable catalog row")
        } catch {
            // expected
        }
    }

    // #1690 M6: a loopback model pinned to a signed catalog row gets that
    // row's release envelope for its hello; an unpinned one stays envelope-less.
    private func bakedRecommendableRow() throws -> (key: String, modelID: String) {
        let catalog = try AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
        let row = try XCTUnwrap(catalog.rows.sorted { $0.key < $1.key }.first { $0.value.runtimeStatus == "recommendable" })
        return (row.key, row.value.modelID)
    }

    func testLoopbackPoolCatalogPreflightWithoutPinKeepsNoEnvelope() async throws {
        var config = AppConfig.defaults()
        config.model = "llamacpp:qwen2.5-0.5b-instruct-q4_k_m"
        let trust = try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: true)
        XCTAssertNil(trust)
    }

    func testLoopbackPoolCatalogPreflightBindsPinnedRecommendableRow() async throws {
        let row = try bakedRecommendableRow()
        var config = AppConfig.defaults()
        config.model = "llamacpp:qwen2.5-0.5b-instruct-q4_k_m"
        config.modelCatalogKey = row.key
        config.modelCatalogModelID = row.modelID
        config.coordinatorURL = "ws://127.0.0.1:19102/ws/provider"
        let fetched = LoopbackFetchCounter()
        let inputs = AutotuneStaticInputs(fetch: { _ in
            fetched.increment()
            throw AutotuneRecommendError.invalidStaticJSON("offline")
        })
        // A lab join (isolated lifecycle, loopback coordinator) never fetches.
        let preflight = try await ServeCommand.runModelArtifactPreflight(
            &config, joiningCoordinator: true, isolateLifecycle: true, staticInputs: inputs
        )
        let trust = try XCTUnwrap(preflight)
        XCTAssertEqual(fetched.value, 0)
        XCTAssertEqual(trust.source, "baked")
        XCTAssertEqual(trust.releaseID, try AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)).version)
        XCTAssertEqual(trust.signerKeyID, AutotuneStaticInputs.bakedCatalogSignerKeyID)
        XCTAssertNotNil(trust.rowIdentity)
        XCTAssertNil(trust.modelSHA256, "the GGUF digest, not the row MLX sha, proves a loopback artifact")
    }

    func testLoopbackPoolCatalogPreflightRejectsPinThatIsNotTheRow() async throws {
        let row = try bakedRecommendableRow()
        for (key, modelID) in [(row.key, "other-org/other-model"), ("not-a-catalog-key", row.modelID)] {
            var config = AppConfig.defaults()
            config.model = "llamacpp:qwen2.5-0.5b-instruct-q4_k_m"
            config.modelCatalogKey = key
            config.modelCatalogModelID = modelID
            config.coordinatorURL = "ws://127.0.0.1:19102/ws/provider"
            let inputs = AutotuneStaticInputs(fetch: { _ in throw AutotuneRecommendError.invalidStaticJSON("offline") })
            do {
                _ = try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: true, isolateLifecycle: true, staticInputs: inputs)
                XCTFail("\(key)/\(modelID) must not bind a loopback pool envelope")
            } catch {
                // expected
            }
        }
    }

    func testCoordinatorJoinAcceptsCatalogBoundSnapshotWithStaleProvenanceEnvelope() async throws {
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let key = "test-model"
        let modelID = "test/model"
        let revision = String(repeating: "1", count: 40)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let currentCatalogJSON = """
        {"version":"current-catalog","generated_at":"\(Self.currentStaticFixtureGeneratedAt)","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"\(key)":{"model_id":"\(modelID)","model_revision":"\(revision)","model_sha256":"\(artifactSHA)","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":"test fixture"}},"runtime_status":"recommendable"}}}
        """
        let rateCardJSON = Self.validRateCardJSON(keys: [key])
        let demandRankJSON = Self.validDemandRankJSON(keys: [key], version: "current-catalog")
        let catalogBytes = Data(currentCatalogJSON.utf8)
        let rateCardBytes = Data(rateCardJSON.utf8)
        let demandRankBytes = Data(demandRankJSON.utf8)
        let staticInputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case "/v1/rate-card":
                    return rateCardBytes
                case "/v1/autotune-candidates":
                    return catalogBytes
                case "/v1/demand-rank":
                    return demandRankBytes
                default:
                    break
                }
                if url.path.hasSuffix(".sig") {
                    let signature = Data(repeating: 0, count: 64).base64EncodedString()
                    return Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
                }
                return catalogBytes
            },
            verifySignature: { _, _ in true },
            now: { ISO8601DateFormatter.autotuneInternet.date(from: Self.currentStaticFixtureGeneratedAt)! }
        )
        var config = AppConfig.defaults()
        config.model = key
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = artifactSHA
        config.modelCatalogKey = key
        config.modelCatalogModelID = modelID
        config.modelCatalogRevision = revision
        config.modelCatalogSHA256 = artifactSHA
        // Simulate config written by an older autotune --apply against a prior catalog publish.
        config.modelCatalogVersion = "prior-catalog"
        config.modelCatalogHash = String(repeating: "a", count: 64)

        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: staticInputs,
            artifactResolver: resolver
        )
    }

    func testCoordinatorJoinRejectsPublicModelKeyMismatchForCatalogBoundSnapshot() async throws {
        do {
            try await assertCatalogBoundSnapshotPreflight(
                runtimeStatus: "recommendable",
                donorMode: false,
                catalogKey: "test-model",
                configuredModel: "different-public-model",
                rateCardKey: "test-model"
            )
            XCTFail("paid coordinator join must bind public model key to verified catalog provenance")
        } catch {
            // expected
        }
    }

    func testCoordinatorJoinAcceptsDefaultRateCardForCatalogBoundSnapshot() async throws {
        try await assertCatalogBoundSnapshotPreflight(
            runtimeStatus: "recommendable",
            donorMode: false,
            catalogKey: "test-model",
            configuredModel: "test-model",
            rateCardKey: "default"
        )
    }

    func testCoordinatorJoinRejectsDefaultRateCardAsPublicModelForCatalogBoundSnapshot() async throws {
        do {
            try await assertCatalogBoundSnapshotPreflight(
                runtimeStatus: "recommendable",
                donorMode: false,
                catalogKey: "test-model",
                configuredModel: "default",
                rateCardKey: "default"
            )
            XCTFail("default rate-card row must not become the served public model")
        } catch {
            // expected
        }
    }

    func testCoordinatorJoinRejectsRateCardIntegrityFailureForCatalogBoundSnapshot() async throws {
        do {
            try await assertCatalogBoundSnapshotPreflight(
                runtimeStatus: "recommendable",
                donorMode: false,
                catalogKey: "test-model",
                configuredModel: nil,
                rateCardKey: "test-model",
                rateCardSidecarMissing: true
            )
            XCTFail("paid coordinator join must block untrusted signed rate-card inputs")
        } catch {
            // expected
        }
    }

    func testCoordinatorJoinRejectsRateCardReleaseMismatchForCatalogBoundSnapshot() async throws {
        do {
            try await assertCatalogBoundSnapshotPreflight(
                runtimeStatus: "recommendable",
                donorMode: false,
                catalogKey: "test-model",
                configuredModel: nil,
                rateCardKey: "test-model",
                // Within clock skew, but deliberately different from the
                // catalog: exercise pairing, not older-than-baked rejection.
                rateCardGeneratedAt: ISO8601DateFormatter.autotuneInternet.string(
                    from: Self.currentStaticFixtureDate.addingTimeInterval(60)
                )
            )
            XCTFail("paid coordinator join must block signed rate-card/catalog release mismatch")
        } catch {
            // expected
        }
    }

    // #1705 SPEC-023-R010: the in-process refresh re-runs the signed live
    // fetch and rebuilds the envelope only for the row already being served.
    func testCatalogEnvelopeRefreshReturnsLiveEnvelopeForServedRow() async throws {
        let fixture = try await makeCatalogBoundFixture()
        let served = try XCTUnwrap(fixture.config.modelArtifactSHA256)
        let envelope = await ServeCommand.refreshCatalogEnvelope(
            config: fixture.config,
            servedModelSHA256: served,
            staticInputs: fixture.staticInputs
        )
        let refreshed = try XCTUnwrap(envelope)
        XCTAssertEqual(refreshed.releaseID, "test-catalog")
        XCTAssertEqual(refreshed.candidateSHA256, fixture.config.modelCatalogHash)
        XCTAssertEqual(refreshed.policyVersion, "autotune-policy-v1")
        XCTAssertEqual(refreshed.signerKeyID, "streamvc-autotune-static-v4")
        XCTAssertEqual(refreshed.modelSHA256, served)
        XCTAssertFalse(refreshed.rowIdentity.isEmpty)

        var donor = fixture.config
        donor.donorMode = true
        let donorEnvelope = await ServeCommand.refreshCatalogEnvelope(
            config: donor,
            servedModelSHA256: served,
            staticInputs: fixture.staticInputs
        )
        XCTAssertEqual(donorEnvelope, refreshed)
    }

    func testCatalogEnvelopeRefreshRejectsChangedRowUnsignedOrBakedCatalog() async throws {
        let fixture = try await makeCatalogBoundFixture()
        let served = try XCTUnwrap(fixture.config.modelArtifactSHA256)

        let changedRow = await ServeCommand.refreshCatalogEnvelope(
            config: fixture.config,
            servedModelSHA256: String(repeating: "f", count: 64),
            staticInputs: fixture.staticInputs
        )
        XCTAssertNil(changedRow, "a row that no longer pins the loaded weights needs a restart")

        var absentRow = fixture.config
        absentRow.modelCatalogKey = "missing-model"
        absentRow.model = "missing-model"
        let absent = await ServeCommand.refreshCatalogEnvelope(
            config: absentRow,
            servedModelSHA256: served,
            staticInputs: fixture.staticInputs
        )
        XCTAssertNil(absent)

        var unsigned = fixture.staticInputs
        unsigned.verifySignature = { _, _ in false }
        let badSignature = await ServeCommand.refreshCatalogEnvelope(
            config: fixture.config,
            servedModelSHA256: served,
            staticInputs: unsigned
        )
        XCTAssertNil(badSignature, "an unverified document must never become a new envelope")

        var offline = fixture.staticInputs
        offline.fetch = { _ in throw URLError(.notConnectedToInternet) }
        var offlineDonor = fixture.config
        offlineDonor.donorMode = true
        let baked = await ServeCommand.refreshCatalogEnvelope(
            config: offlineDonor,
            servedModelSHA256: served,
            staticInputs: offline
        )
        XCTAssertNil(baked, "baked catalog bytes are a startup fallback only")
    }

    func testCoordinatorJoinMigratesCacheBackedSnapshotToDurableStore() async throws {
        let fixture = try await makeCatalogBoundFixture()
        var config = fixture.config
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.durablePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.snapshot.path))
    }

    func testCoordinatorJoinServesDurableStoreAfterHuggingFaceCacheDeleted() async throws {
        let fixture = try await makeCatalogBoundFixture()
        var config = fixture.config
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        try FileManager.default.removeItem(at: fixture.snapshot)
        config.modelArtifactPath = fixture.snapshot.path
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.durablePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.snapshot.path))
    }

    func testCoordinatorJoinPersistsMigratedDurablePathWithoutTouchingHomeConfig() async throws {
        let fixture = try await makeCatalogBoundFixture()
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        try """
        model: \(fixture.config.model ?? "")
        model_artifact_path: \(fixture.snapshot.path)
        model_artifact_sha256: \(fixture.config.modelArtifactSHA256 ?? "")
        """.write(to: yaml, atomically: true, encoding: .utf8)
        var config = fixture.config
        config.configPath = yaml.path
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver,
            persistConfigMigration: true
        )
        let post = try String(contentsOf: yaml, encoding: .utf8)
        XCTAssertTrue(post.contains(fixture.durablePath), post)
        XCTAssertFalse(post.contains("model_artifact_path: \(fixture.snapshot.path)\n"), post)
        XCTAssertTrue(FileManager.default.fileExists(atPath: yaml.path + ".pre-durable-artifact.bak"))
        XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
    }

    /// A `--no-join` serve with native MTP `auto` and a catalog key resolves
    /// the signed admission set like a join, without persisting config or
    /// minting catalog trust; off, no key, or a failed preflight keeps the
    /// plain no-join binding with native MTP off. The preflight runs only on
    /// the durable canonical artifact, so it never copies into the store.
    func testNoJoinNativeMTPAutoResolvesAdmissionAndFallsBackOff() async throws {
        let fixture = try await makeCatalogBoundFixture()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: fixture.durablePath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(atPath: fixture.snapshot.path, toPath: fixture.durablePath)
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        let yamlText = "model: \(fixture.config.model ?? "")\nmodel_artifact_path: \(fixture.durablePath)\n"
        try yamlText.write(to: yaml, atomically: true, encoding: .utf8)
        let sha = try XCTUnwrap(fixture.config.modelArtifactSHA256)
        let admission = ServeCommand.NativeMTPResolvedAdmission(
            authority: NativeMTPResolvedArtifactAuthority.uncheckedForTesting(
                releaseID: "test-catalog", signerKeyID: AutotuneStaticInputs.keyID, feedSHA256: String(repeating: "f", count: 64),
                modelKey: "test-model", artifactID: "artifact", hashAlgorithm: NativeMTPResolvedArtifactAuthority.nativeMTPHashAlgorithm,
                hash: sha, verificationStatus: "verified", targetURLPath: fixture.durablePath, targetSHA256: sha
            ),
            sidecarPath: "/tmp/native-mtp-admission.json",
            artifactRoot: "/tmp/native-mtp-store"
        )
        let calls = LockedBox(0)
        func run(
            _ mutate: (inout AppConfig) -> Void,
            staticInputs: AutotuneStaticInputs? = nil,
            resolution: ServeCommand.NativeMTPAdmissionResolution = .noEntry
        ) async throws -> (ServeCommand.ModelArtifactPreflightOutcome, AppConfig) {
            var config = fixture.config
            config.configPath = yaml.path
            config.modelArtifactPath = fixture.durablePath
            config.nativeMTPMode = .auto
            mutate(&config)
            let outcome = try await ServeCommand.runModelArtifactPreflightOutcome(
                &config,
                joiningCoordinator: false,
                staticInputs: staticInputs ?? fixture.staticInputs,
                artifactResolver: fixture.resolver,
                persistConfigMigration: true,
                resolveNativeMTP: { candidate, trust, path, authoritySHA in
                    calls.update { $0 += 1 }
                    XCTAssertEqual(trust.releaseID, "test-catalog")
                    XCTAssertEqual(candidate.modelCatalogKey, "test-model")
                    XCTAssertEqual(path, fixture.durablePath)
                    XCTAssertEqual(authoritySHA, sha)
                    return resolution
                }
            )
            return (outcome, config)
        }

        // (a) auto + catalog key reaches admission resolution and binds it.
        let (admitted, admittedConfig) = try await run({ _ in }, resolution: .admitted(admission))
        XCTAssertEqual(calls.get(), 1)
        XCTAssertNil(admitted.catalogTrust, "no-join never mints catalog trust")
        XCTAssertEqual(admitted.runtimeBinding?.nativeMTPResolvedArtifactAuthority?.targetURLPath, fixture.durablePath)
        XCTAssertEqual(admitted.runtimeBinding?.nativeMTPAdmissionSidecarPath, "/tmp/native-mtp-admission.json")
        XCTAssertEqual(admitted.runtimeBinding?.nativeMTPAdmissionArtifactRoot, "/tmp/native-mtp-store")
        XCTAssertEqual(admittedConfig.modelArtifactPath, fixture.durablePath)
        XCTAssertEqual(try String(contentsOf: yaml, encoding: .utf8), yamlText, "no-join persists no config migration")
        XCTAssertFalse(FileManager.default.fileExists(atPath: yaml.path + ".pre-durable-artifact.bak"))

        // A resolve with no admission keeps the plain no-join binding.
        let (unresolved, _) = try await run({ _ in }, resolution: .unavailable)
        XCTAssertEqual(calls.get(), 2)
        XCTAssertNil(unresolved.runtimeBinding?.nativeMTPResolvedArtifactAuthority)
        XCTAssertNil(unresolved.runtimeBinding?.nativeMTPAdmissionSidecarPath)

        // (b) mode off, or no catalog key, stays on the old path: no resolve.
        for mutate: (inout AppConfig) -> Void in [{ $0.nativeMTPMode = .off }, { $0.modelCatalogKey = nil }] {
            let (outcome, config) = try await run(mutate, resolution: .admitted(admission))
            XCTAssertNil(outcome.catalogTrust)
            XCTAssertNil(outcome.runtimeBinding?.nativeMTPResolvedArtifactAuthority)
            XCTAssertEqual(outcome.runtimeBinding?.authoritySHA256, sha)
            XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
        }
        XCTAssertEqual(calls.get(), 2)

        // (c) a failed catalog preflight falls back to native MTP off; the serve continues.
        let untrusted = AutotuneStaticInputs(
            fetch: { _ in throw URLError(.cannotConnectToHost) },
            verifySignature: { _, _ in false }
        )
        var failedRun: (ServeCommand.ModelArtifactPreflightOutcome, AppConfig)?
        let failedLog = try await captureServeStderr {
            failedRun = try await run({ _ in }, staticInputs: untrusted, resolution: .admitted(admission))
        }
        let (failed, failedConfig) = try XCTUnwrap(failedRun)
        XCTAssertEqual(calls.get(), 2, "admission is never resolved without a passing catalog preflight")
        XCTAssertNil(failed.catalogTrust)
        XCTAssertNil(failed.runtimeBinding?.nativeMTPResolvedArtifactAuthority)
        XCTAssertEqual(failed.runtimeBinding?.authoritySHA256, sha)
        XCTAssertEqual(failedConfig.modelArtifactPath, fixture.durablePath)
        XCTAssertEqual(try String(contentsOf: yaml, encoding: .utf8), yamlText)
        XCTAssertTrue(failedLog.contains("native_mtp no-join: catalog preflight failed"), failedLog)
        XCTAssertFalse(failedLog.contains("refusing coordinator join"), failedLog)

        // (d) the durable path with no admission entry loads from the
        // configured path and leaves config untouched.
        let (noEntry, noEntryConfig) = try await run({ _ in }, resolution: .noEntry)
        XCTAssertEqual(calls.get(), 3)
        XCTAssertNil(noEntry.catalogTrust)
        XCTAssertNil(noEntry.runtimeBinding?.nativeMTPResolvedArtifactAuthority)
        XCTAssertEqual(noEntry.runtimeBinding?.loadPath, fixture.durablePath)
        XCTAssertEqual(noEntryConfig.modelArtifactPath, fixture.durablePath)
        XCTAssertEqual(try String(contentsOf: yaml, encoding: .utf8), yamlText)
    }

    /// A `--no-join` serve whose model path is the catalog-pinned Hugging Face
    /// snapshot (not the durable artifact) skips the native-MTP preflight: no
    /// copy, nothing in the durable store, no config write, native MTP off.
    func testNoJoinNativeMTPAutoSkipsPreflightForHuggingFaceSnapshot() async throws {
        let fixture = try await makeCatalogBoundFixture()
        let durableRoot = fixture.resolver.durableRoot.standardizedFileURL.path
        let storeBefore = (try? FileManager.default.subpathsOfDirectory(atPath: durableRoot)) ?? []
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        let yamlText = "model: \(fixture.config.model ?? "")\nmodel_artifact_path: \(fixture.snapshot.path)\n"
        try yamlText.write(to: yaml, atomically: true, encoding: .utf8)
        var config = fixture.config
        config.configPath = yaml.path
        config.nativeMTPMode = .auto
        let resolveCalls = LockedBox(0)
        var outcome: ServeCommand.ModelArtifactPreflightOutcome?
        let log = try await captureServeStderr {
            outcome = try await ServeCommand.runModelArtifactPreflightOutcome(
                &config,
                joiningCoordinator: false,
                staticInputs: fixture.staticInputs,
                artifactResolver: fixture.resolver,
                persistConfigMigration: true,
                resolveNativeMTP: { _, _, _, _ in
                    resolveCalls.update { $0 += 1 }
                    return .noEntry
                }
            )
        }
        let skipped = try XCTUnwrap(outcome)
        XCTAssertEqual(resolveCalls.get(), 0)
        XCTAssertNil(skipped.catalogTrust)
        XCTAssertNil(skipped.runtimeBinding?.nativeMTPResolvedArtifactAuthority)
        XCTAssertEqual(skipped.runtimeBinding?.loadPath, fixture.snapshot.path)
        XCTAssertEqual(config.modelArtifactPath, fixture.snapshot.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.durablePath))
        XCTAssertEqual((try? FileManager.default.subpathsOfDirectory(atPath: durableRoot)) ?? [], storeBefore)
        XCTAssertEqual(try String(contentsOf: yaml, encoding: .utf8), yamlText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: yaml.path + ".pre-durable-artifact.bak"))
        XCTAssertEqual(
            log.components(separatedBy: "\n").filter { $0 == "native_mtp no-join: skipped (model path is not the durable provider artifact)" }.count,
            1,
            log
        )
        XCTAssertFalse(log.contains(DurableModelArtifactStore.cacheBackedWarning), log)
    }

    private func captureServeStderr(_ operation: () async throws -> Void) async throws -> String {
        let pipe = Pipe()
        let savedStderr = dup(STDERR_FILENO)
        guard savedStderr >= 0 else { throw POSIXError(.EBADF) }
        defer {
            _ = dup2(savedStderr, STDERR_FILENO)
            close(savedStderr)
            pipe.fileHandleForReading.closeFile()
        }
        guard dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) >= 0 else { throw POSIXError(.EBADF) }
        try await operation()
        guard dup2(savedStderr, STDERR_FILENO) >= 0 else { throw POSIXError(.EBADF) }
        pipe.fileHandleForWriting.closeFile()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    // Regression (both-sides sweep): the durable-store migration writer must
    // also keep forward slashes literal. A migrated path under
    // ".../Application Support/..." contains a space → quoted → must NOT be
    // JSON slash-escaped, or install.sh's read-back absolute-path check fails
    // exactly as in the fresh-install "no paid model cleared" bug.
    func testPersistMigratedArtifactPathWritesSpacedPathWithoutEscapedSlashes() throws {
        let dir = try tempDir()
        let cfg = dir.appendingPathComponent("config.yaml")
        try "model: m\nmodel_artifact_path: /old/snapshot\nmodel_artifact_sha256: abc\n"
            .write(to: cfg, atomically: true, encoding: .utf8)
        let spaced = dir.appendingPathComponent("Application Support/macprovider/models/x/y/z").path
        try ServeCommand.persistMigratedArtifactPath(configPath: cfg.path, from: "/old/snapshot", to: spaced)
        let post = try String(contentsOf: cfg, encoding: .utf8)
        XCTAssertTrue(post.contains("model_artifact_path: \"\(spaced)\"\n"), post)
        XCTAssertFalse(post.contains("\\/"), "migrated config must not contain escaped slashes: \(post)")
        let line = post.split(separator: "\n").first { $0.hasPrefix("model_artifact_path:") }
        let value = line
            .map { $0.replacingOccurrences(of: "model_artifact_path: ", with: "") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        XCTAssertEqual(value, spaced)
        XCTAssertTrue(value?.hasPrefix("/") == true, "read-back migrated path must start with /")
    }

    func testCoordinatorJoinRewritesNonCanonicalDurablePathToCatalogIdentity() async throws {
        let fixture = try await makeCatalogBoundFixture()
        var config = fixture.config
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        let alias = fixture.resolver.durableRoot
            .appendingPathComponent("wrong--identity", isDirectory: true)
            .appendingPathComponent(String(repeating: "1", count: 40), isDirectory: true)
            .appendingPathComponent(try XCTUnwrap(config.modelArtifactSHA256), isDirectory: true)
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.durablePath), to: alias)
        config.modelArtifactPath = alias.path
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
    }

    func testCoordinatorJoinRejectsExactDurableIdentityReachedThroughSymlinkAncestor() async throws {
        let fixture = try await makeCatalogBoundFixture()
        var config = fixture.config
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver
        )
        let identity = URL(fileURLWithPath: fixture.durablePath)
        let modelDir = identity.deletingLastPathComponent().deletingLastPathComponent()
        let outside = try tempDir()
        let escaped = outside.appendingPathComponent(modelDir.lastPathComponent, isDirectory: true)
        try FileManager.default.moveItem(at: modelDir, to: escaped)
        try FileManager.default.createSymbolicLink(at: modelDir, withDestinationURL: escaped)
        config.modelArtifactPath = fixture.durablePath
        do {
            try await ServeCommand.runModelArtifactPreflight(
                &config,
                joiningCoordinator: true,
                staticInputs: fixture.staticInputs,
                artifactResolver: fixture.resolver
            )
            XCTFail("symlink-escaped durable identity path must fail closed")
        } catch is ExitCode {
            // expected
        }
    }

    func testCoordinatorJoinPersistIgnoresIndentedNestedArtifactPath() async throws {
        let fixture = try await makeCatalogBoundFixture()
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        try """
        model: \(fixture.config.model ?? "")
        model_artifact_path: \(fixture.snapshot.path)
        model_artifact_sha256: \(fixture.config.modelArtifactSHA256 ?? "")
        nested:
          model_artifact_path: \(fixture.snapshot.path)
        """.write(to: yaml, atomically: true, encoding: .utf8)
        var config = fixture.config
        config.configPath = yaml.path
        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: fixture.staticInputs,
            artifactResolver: fixture.resolver,
            persistConfigMigration: true
        )
        let post = try String(contentsOf: yaml, encoding: .utf8)
        XCTAssertTrue(post.contains("model_artifact_path: \(fixture.durablePath)"), post)
        XCTAssertTrue(post.contains("  model_artifact_path: \(fixture.snapshot.path)"), post)
        XCTAssertEqual(config.modelArtifactPath, fixture.durablePath)
    }

    func testPersistMigratedArtifactPathBackupIsOwnerOnly() throws {
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        try """
        model_artifact_path: /old/snapshot
        provider_token: secret-token
        """.write(to: yaml, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: yaml.path)
        try ServeCommand.persistMigratedArtifactPath(
            configPath: yaml.path,
            from: "/old/snapshot",
            to: "/new/durable"
        )
        let backup = yaml.path + ".pre-durable-artifact.bak"
        let backupMode = try FileManager.default.attributesOfItem(atPath: backup)[.posixPermissions] as? NSNumber
        XCTAssertEqual((backupMode?.intValue ?? 0) & 0o077, 0)
        let configMode = try FileManager.default.attributesOfItem(atPath: yaml.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual((configMode?.intValue ?? 0) & 0o777, 0o600)
        XCTAssertTrue(try String(contentsOf: yaml, encoding: .utf8).contains("model_artifact_path: /new/durable"))
        XCTAssertTrue(try String(contentsOf: URL(fileURLWithPath: backup), encoding: .utf8).contains("model_artifact_path: /old/snapshot"))
    }

    func testPersistMigratedArtifactPathWaitsForSharedProviderConfigMutationLock() throws {
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        try "model_artifact_path: /old/snapshot\n".write(to: yaml, atomically: true, encoding: .utf8)
        let lockURL = yaml.deletingLastPathComponent().appendingPathComponent(".config.yaml.lock")
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        guard lockFD >= 0 else { return }
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)

        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            started.signal()
            try? ServeCommand.persistMigratedArtifactPath(
                configPath: yaml.path,
                from: "/old/snapshot",
                to: "/new/durable"
            )
            finished.signal()
        }

        XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(
            finished.wait(timeout: .now() + 0.15),
            .timedOut,
            "artifact-path persist must wait for the shared provider config mutation lock"
        )
        XCTAssertEqual(flock(lockFD, LOCK_UN), 0)
        _ = close(lockFD)
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(try String(contentsOf: yaml, encoding: .utf8).contains("model_artifact_path: /new/durable"))
    }

    func testPersistMigratedArtifactPathSkipsWhenTopLevelPathAlreadyChanged() throws {
        let yaml = try tempDir().appendingPathComponent("config.yaml")
        try "model_artifact_path: /other/snapshot\n".write(to: yaml, atomically: true, encoding: .utf8)
        try ServeCommand.persistMigratedArtifactPath(
            configPath: yaml.path,
            from: "/old/snapshot",
            to: "/new/durable"
        )
        XCTAssertEqual(try String(contentsOf: yaml, encoding: .utf8), "model_artifact_path: /other/snapshot\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: yaml.path + ".pre-durable-artifact.bak"))
    }

    private func assertCatalogBoundSnapshotPreflight(runtimeStatus: String, donorMode: Bool) async throws {
        try await assertCatalogBoundSnapshotPreflight(
            runtimeStatus: runtimeStatus,
            donorMode: donorMode,
            catalogKey: "test-model",
            configuredModel: nil,
            rateCardKey: "test-model"
        )
    }

    private func assertCatalogBoundSnapshotPreflight(
        runtimeStatus: String,
        donorMode: Bool,
        catalogKey: String,
        configuredModel: String?,
        rateCardKey: String,
        rateCardSidecarMissing: Bool = false,
        rateCardGeneratedAt: String? = nil
    ) async throws {
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let key = catalogKey
        let modelID = "test/model"
        let revision = String(repeating: "1", count: 40)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let catalogJSON = """
        {"version":"test-catalog","generated_at":"\(Self.currentStaticFixtureGeneratedAt)","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"\(key)":{"model_id":"\(modelID)","model_revision":"\(revision)","model_sha256":"\(artifactSHA)","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":"test fixture"}},"runtime_status":"\(runtimeStatus)"}}}
        """
        let rateCardJSON = Self.validRateCardJSON(keys: [rateCardKey], generatedAt: rateCardGeneratedAt)
        let demandRankJSON = Self.validDemandRankJSON(keys: [key], version: "test-catalog")
        let catalogBytes = Data(catalogJSON.utf8)
        let rateCardBytes = Data(rateCardJSON.utf8)
        let demandRankBytes = Data(demandRankJSON.utf8)
        let staticInputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case "/v1/rate-card":
                    return rateCardBytes
                case "/v1/autotune-candidates":
                    return catalogBytes
                case "/v1/demand-rank":
                    return demandRankBytes
                default:
                    break
                }
                if url.path.hasSuffix(".sig") {
                    if rateCardSidecarMissing, url.path == "/v1/rate-card.sig" {
                        throw URLError(.fileDoesNotExist)
                    }
                    let signature = Data(repeating: 0, count: 64).base64EncodedString()
                    return Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
                }
                return catalogBytes
            },
            verifySignature: { _, _ in true },
            now: { ISO8601DateFormatter.autotuneInternet.date(from: Self.currentStaticFixtureGeneratedAt)! }
        )
        var config = AppConfig.defaults()
        config.donorMode = donorMode
        config.model = configuredModel ?? key
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = artifactSHA
        config.modelCatalogKey = key
        config.modelCatalogModelID = modelID
        config.modelCatalogRevision = revision
        config.modelCatalogSHA256 = artifactSHA
        config.modelCatalogVersion = "test-catalog"
        config.modelCatalogHash = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalogBytes)

        try await ServeCommand.runModelArtifactPreflight(
            &config,
            joiningCoordinator: true,
            staticInputs: staticInputs,
            artifactResolver: resolver
        )
    }

    private struct CatalogBoundFixture {
        var config: AppConfig
        var resolver: CachedModelArtifactResolver
        var snapshot: URL
        var durablePath: String
        var staticInputs: AutotuneStaticInputs
    }

    private static var currentStaticFixtureDate: Date {
        // Synthetic live feeds must be newer than every compiled-in input.
        // Keep all three stamps paired as release metadata advances.
        let stamps = try! [
            AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeCandidateCatalog(Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)).generatedAt,
            AutotuneStaticInputs.decodeDemandRank(Data(AutotuneStaticInputs.bakedDemandRankJSON.utf8)).generatedAt,
        ]
        return stamps.max()!.addingTimeInterval(3_600)
    }

    private static var currentStaticFixtureGeneratedAt: String {
        ISO8601DateFormatter.autotuneInternet.string(from: currentStaticFixtureDate)
    }

    private func makeCatalogBoundFixture() async throws -> CatalogBoundFixture {
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let key = "test-model"
        let modelID = "test/model"
        let revision = String(repeating: "1", count: 40)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let catalogJSON = """
        {"version":"test-catalog","generated_at":"\(Self.currentStaticFixtureGeneratedAt)","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"\(key)":{"model_id":"\(modelID)","model_revision":"\(revision)","model_sha256":"\(artifactSHA)","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":"test fixture"}},"runtime_status":"recommendable"}}}
        """
        let rateCardJSON = Self.validRateCardJSON(keys: [key])
        let demandRankJSON = Self.validDemandRankJSON(keys: [key], version: "test-catalog")
        let catalogBytes = Data(catalogJSON.utf8)
        let rateCardBytes = Data(rateCardJSON.utf8)
        let demandRankBytes = Data(demandRankJSON.utf8)
        let staticInputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case "/v1/rate-card":
                    return rateCardBytes
                case "/v1/autotune-candidates":
                    return catalogBytes
                case "/v1/demand-rank":
                    return demandRankBytes
                default:
                    break
                }
                if url.path.hasSuffix(".sig") {
                    let signature = Data(repeating: 0, count: 64).base64EncodedString()
                    return Data("{\"key_id\":\"streamvc-autotune-static-v4\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
                }
                return catalogBytes
            },
            verifySignature: { _, _ in true },
            now: { ISO8601DateFormatter.autotuneInternet.date(from: Self.currentStaticFixtureGeneratedAt)! }
        )
        var config = AppConfig.defaults()
        config.model = key
        config.modelArtifactPath = snapshot.path
        config.modelArtifactSHA256 = artifactSHA
        config.modelCatalogKey = key
        config.modelCatalogModelID = modelID
        config.modelCatalogRevision = revision
        config.modelCatalogSHA256 = artifactSHA
        config.modelCatalogVersion = "test-catalog"
        config.modelCatalogHash = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalogBytes)
        let durablePath = try resolver.durableStore.artifactURL(
            modelID: modelID,
            revision: revision,
            sha256: artifactSHA
        ).path
        return CatalogBoundFixture(
            config: config,
            resolver: resolver,
            snapshot: snapshot,
            durablePath: durablePath,
            staticInputs: staticInputs
        )
    }

    private static func validRateCardJSON(
        keys: [String],
        generatedAt: String? = nil
    ) -> String {
        let generatedAt = generatedAt ?? currentStaticFixtureGeneratedAt
        var rows: [String: RateCardProjection.Row] = [
            "default": RateCardProjection.Row(
                promptRatePerMtok: 1,
                completionRatePerMtok: 1,
                providerShareBPS: 9_000,
                globalMultiplierPPM: 1_000_000
            ),
        ]
        for key in keys where key != "default" {
            rows[key] = RateCardProjection.Row(
                promptRatePerMtok: 1,
                completionRatePerMtok: 1,
                providerShareBPS: 9_000,
                globalMultiplierPPM: 1_000_000
            )
        }
        let projection = RateCardProjection(
            version: "",
            policyVersion: "autotune-policy-v1",
            generatedAt: ISO8601DateFormatter.autotuneInternet.date(from: generatedAt)!,
            usdPerMillionCredits: 1,
            rows: rows
        )
        let rowsJSON = rows.keys.sorted().map { key -> String in
            let row = rows[key]!
            return "\(Self.jsonStringLiteral(key)):{\"prompt_rate_per_mtok\":\(row.promptRatePerMtok),\"prompt_cache_hit_rate_per_mtok\":\(row.promptCacheHitRatePerMtok),\"completion_rate_per_mtok\":\(row.completionRatePerMtok),\"provider_share_bps\":\(row.providerShareBPS),\"global_multiplier_ppm\":\(row.globalMultiplierPPM)}"
        }.joined(separator: ",")
        return """
        {"version":"\(projection.projectionHash)","policy_version":"autotune-policy-v1","generated_at":"\(generatedAt)","usd_per_million_credits":1,"rows":{\(rowsJSON)}}
        """
    }

    private static func validDemandRankJSON(
        keys: [String],
        version: String,
        generatedAt: String? = nil
    ) -> String {
        let generatedAt = generatedAt ?? currentStaticFixtureGeneratedAt
        let rowsJSON = keys.sorted().enumerated().map { index, key -> String in
            "\(Self.jsonStringLiteral(key)):{\"demand_weight\":0.5,\"rank\":\(index + 1),\"recommendable\":true,\"min_provider_target\":1}"
        }.joined(separator: ",")
        return """
        {"version":"\(version)","generated_at":"\(generatedAt)","source":"macprovider_buyer_supply_deficit_v1","policy_version":"autotune-policy-v1","cold_start_floor":0.15,"diversification_band":0.85,"rows":{\(rowsJSON)}}
        """
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        let data = try! JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    func testModelArtifactPreflightRejectsMismatch() async throws {
        let snapshot = try makeSnapshot()
        var config = AppConfig.defaults()
        config.model = snapshot.path
        config.modelArtifactSHA256 = String(repeating: "b", count: 64)

        do {
            try await ServeCommand.runModelArtifactPreflight(&config)
            XCTFail("artifact mismatch must fail")
        } catch {
            // expected
        }
    }

    func testModelArtifactPreflightRequiresLocalPathWhenHashSet() async throws {
        var config = AppConfig.defaults()
        config.model = "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit"
        config.modelArtifactSHA256 = String(repeating: "a", count: 64)

        do {
            try await ServeCommand.runModelArtifactPreflight(&config)
            XCTFail("artifact hash must require a local path")
        } catch {
            // expected
        }
    }

    func testModelArtifactPreflightRequiresHashWhenArtifactPathSet() async throws {
        let snapshot = try makeSnapshot()
        var config = AppConfig.defaults()
        config.model = "test-public-model"
        config.modelArtifactPath = snapshot.path

        do {
            try await ServeCommand.runModelArtifactPreflight(&config, joiningCoordinator: false)
            XCTFail("artifact path must require a verification hash")
        } catch {
            // expected
        }
    }

    private func makeSnapshot() throws -> URL {
        let root = try tempDir()
        try Data("weights".utf8).write(to: root.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("config.json"))
        return root
    }

    private func configWithInvalidArtifact(port: Int) -> AppConfig {
        var config = AppConfig.defaults()
        config.providerID = "mac"
        config.port = port
        config.model = "test-public-model"
        config.modelArtifactPath = "/tmp/macprovider-missing-\(UUID().uuidString)"
        config.modelArtifactSHA256 = String(repeating: "a", count: 64)
        return config
    }

    private func tempDir() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServeCommandTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func makeSelfUpdateStartupFenceFixture(
        handoffState: ProviderLifecycleStartupHandoff.State,
        handoffExpiresWallMilliseconds: Int64 = 61_000,
        handoffExpiresMonotonicNanoseconds: Int64 = 61_000_000_000,
        commitOwner: String = "self_update",
        updateAuthorityMode: String? = nil,
        transactionState: CompatibilitySetTransactionState? = nil
    ) throws -> (
        executable: URL,
        pending: AutoUpdatePendingMarker,
        lease: ProviderLifecycleLeaseRecord
    ) {
        let root = try tempDir()
        let executable = root.appendingPathComponent("macprovider-cli")
        try Data("v1.8.54 candidate".utf8).write(to: executable)
        let digest = try AutoUpdateMarkerStore.sha256(file: executable)
        let backup = root.appendingPathComponent("macprovider-cli.rollback")
        let backupBytes = Data("v1.8.53 public".utf8)
        try backupBytes.write(to: backup)
        let backupDigest = try AutoUpdateMarkerStore.sha256(file: backup)
        let compatibilityBound = updateAuthorityMode != nil
        let releaseBackup = root.appendingPathComponent(
            "macprovider-cli.release-rollback",
            isDirectory: true
        )
        let handoff = ProviderLifecycleStartupHandoff(
            version: ProviderLifecycleStartupHandoff.schemaVersion,
            handoffID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            state: handoffState,
            operationID: "self-update:aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            providerID: "provider-a",
            serviceIdentity: ServeCommand.providerLaunchdServiceIdentity,
            bootSession: "boot-a",
            targetExecutablePath: executable.path,
            targetExecutableSHA256: digest,
            issuedWallMilliseconds: 1_000,
            expiresWallMilliseconds: handoffExpiresWallMilliseconds,
            issuedMonotonicNanoseconds: 1_000_000_000,
            expiresMonotonicNanoseconds: handoffExpiresMonotonicNanoseconds,
            startupLeaseDurationMilliseconds: 300_000
        )
        let lease = ProviderLifecycleLeaseRecord(
            version: ProviderLifecycleLeaseRecord.schemaVersion,
            leaseID: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            operationID: handoff.operationID,
            kind: handoffState == .prepared ? .maintenance : .startup,
            owner: ProviderLifecycleLeaseOwner(
                pid: 4_321,
                processStartMicroseconds: 100_000_123,
                bootSession: "boot-a"
            ),
            issuedWallMilliseconds: 1_000,
            expiresWallMilliseconds: 301_000,
            issuedMonotonicNanoseconds: 1_000_000_000,
            expiresMonotonicNanoseconds: 301_000_000_000,
            startupHandoff: handoff
        )
        let pending = AutoUpdatePendingMarker(
            updateID: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
            targetVersion: "1.8.54",
            targetPath: executable.path,
            backupPath: backup.path,
            size: backupBytes.count,
            mode: 0o755,
            sha256: backupDigest,
            markerDeadline: "2026-07-20T12:00:00Z",
            releaseBackupPath: compatibilityBound ? releaseBackup.path : nil,
            releaseBackupSHA256: compatibilityBound ? String(repeating: "f", count: 64) : nil,
            commitOwner: commitOwner,
            targetCompatibilitySetID: compatibilityBound
                ? "Augustas11/macprovider:v1.8.54@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                : nil,
            targetCompatibilitySetSHA256: compatibilityBound
                ? String(repeating: "b", count: 64)
                : nil,
            previousVersion: compatibilityBound ? "1.8.53" : nil,
            previousCompatibilitySetID: compatibilityBound
                ? "Augustas11/macprovider:v1.8.53@cccccccccccccccccccccccccccccccccccccccc"
                : nil,
            previousCompatibilitySetSHA256: compatibilityBound
                ? String(repeating: "d", count: 64)
                : nil,
            discoveryHeadSequence: updateAuthorityMode == "signed_release" ? 54 : nil,
            discoveryHeadSHA256: updateAuthorityMode == "signed_release"
                ? String(repeating: "e", count: 64)
                : nil,
            updateAuthorityMode: updateAuthorityMode,
            transactionState: compatibilityBound
                ? (transactionState ?? .activatingTarget)
                : nil
        )
        return (executable, pending, lease)
    }

    private func selfUpdateStartupFenceEnvironment(
        bootSession: String = "boot-a",
        processID: pid_t = 5_321,
        launchdServiceProcessID: pid_t? = 5_321
    ) -> ProviderLifecycleLeaseEnvironment {
        ProviderLifecycleLeaseEnvironment(
            wallMilliseconds: { 10_000 },
            monotonicNanoseconds: { 10_000_000_000 },
            bootSession: { bootSession },
            processStartMicroseconds: { _ in nil },
            processID: { processID },
            launchdServiceProcessID: { _ in launchdServiceProcessID }
        )
    }

    func testRemoteEngineSwitchModelForwardsRealSwapSignalsAndRejectsOverlap() async throws {
        let dir = URL(fileURLWithPath: "/tmp/mp-swp-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockURL = dir.appendingPathComponent("engine.sock")
        let nonceURL = dir.appendingPathComponent("engine.nonce")
        let delegate = SwitchTestEngineDelegate()
        let server = EngineIPCServer(
            socketURL: sockURL,
            nonceURL: nonceURL,
            localTeamIDOverride: .some(nil),
            delegate: delegate
        )
        try server.start()
        defer { server.stop() }

        let client = EngineIPCClient(
            socketURL: sockURL,
            nonceURL: nonceURL,
            cliVersion: "1.8.320",
            localTeamIDOverride: .some(nil)
        )
        let ack = try await client.connect()
        let remote = RemoteEngineRuntime(
            socketURL: sockURL,
            cliVersion: "1.8.320",
            initialSnapshot: ack.snapshot,
            client: client
        )
        await remote.attachEventObserver()
        defer { Task { await client.detach(keepWarm: true) } }

        let stream = await remote.swapSignals()
        var iterator = stream.makeAsyncIterator()

        // 1. Accepted swap starts asynchronously; an overlapping request gets .notReady WITHOUT
        //    polluting the first switch's stream with .failed (M6).
        delegate.nextSwitchResponse = .accepted
        _ = try await remote.beginSwap(targetModelID: "model-b")

        delegate.nextSwitchResponse = .notReady
        do {
            _ = try await remote.beginSwap(targetModelID: "model-b")
            XCTFail("Expected RuntimeStateMachineError.notReady on overlapping switch")
        } catch let RuntimeStateMachineError.notReady(state) {
            XCTAssertEqual(state, .loading)
        }

        // 2. Real engine failure signal propagates as .failed rather than synthetic .completed (M5).
        let failedDetail = try JSONSerialization.data(withJSONObject: [
            "target_model_id": "model-b",
            "outcome": "failed",
            "reason": "hash_mismatch"
        ])
        server.broadcastEvent(EngineEventPush(kind: "swap_signal", snapshot: await delegate.currentEngineSnapshot(), detailJSON: failedDetail))
        let firstSignal = await iterator.next()
        guard case .failed(let reason) = firstSignal?.outcome else {
            return XCTFail("Expected .failed swap signal after engine broadcast, got \(String(describing: firstSignal))")
        }
        XCTAssertEqual(reason, "hash_mismatch")

        // 3. Successful swap signal completes cleanly.
        delegate.nextSwitchResponse = .accepted
        _ = try await remote.beginSwap(targetModelID: "model-b")
        let completedDetail = try JSONSerialization.data(withJSONObject: [
            "target_model_id": "model-b",
            "outcome": "completed",
            "new_model_id": "model-b",
            "new_model_hash": "hash-b"
        ])
        server.broadcastEvent(EngineEventPush(kind: "swap_signal", snapshot: await delegate.currentEngineSnapshot(), detailJSON: completedDetail))
        let secondSignal = await iterator.next()
        guard case .completed(let newModelID, let newModelHash) = secondSignal?.outcome else {
            return XCTFail("Expected .completed swap signal, got \(String(describing: secondSignal))")
        }
        XCTAssertEqual(newModelID, "model-b")
        XCTAssertEqual(newModelHash, "hash-b")
    }

    func testValidateAttachedEngineModelRejectsMismatchAndAcceptsAliasOrMatch() throws {
        let shaA = String(repeating: "a", count: 64)
        let shaB = String(repeating: "b", count: 64)
        func snapshot(
            modelID: String?,
            modelLoaded: Bool = true,
            sha: String? = shaA,
            decodePathDigest: String? = DecodePathIdentity.digest
        ) -> EngineRuntimeSnapshot {
            EngineRuntimeSnapshot(
                instanceID: "engine-1",
                pid: 123,
                binaryVersion: "1.8.320",
                startedAt: Date(),
                uptimeSeconds: 1,
                state: "warm",
                modelID: modelID,
                modelLoaded: modelLoaded,
                decodePathDigest: decodePathDigest,
                verifiedArtifactSHA256: sha
            )
        }

        // Exact model + SHA match succeeds.
        XCTAssertNoThrow(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a")
        ))

        // Catalog alias match succeeds.
        XCTAssertNoThrow(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: "cat/model-a",
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "cat/model-a")
        ))

        // Pool alias match succeeds.
        XCTAssertNoThrow(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: "pool-model-a",
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "pool-model-a")
        ))

        // Unloaded engine is rejected.
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", modelLoaded: false)
        ))

        // Mismatched model ID is rejected (M7).
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-b",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaB,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", sha: shaA)
        ))

        // Mismatched SHA on same model ID is rejected (M7).
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaB,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", sha: shaA)
        ))

        // Joining coordinator requires verified_artifact_sha256 when configured SHA is expected.
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", sha: nil)
        ))

        // Joining coordinator requires decode_path_digest matching the CLI binary.
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", decodePathDigest: nil)
        ))
        XCTAssertThrowsError(try ServeCommand.validateAttachedEngineModel(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactSHA256: shaA,
            joiningCoordinator: true,
            engineSnapshot: snapshot(modelID: "org/model-a", decodePathDigest: String(repeating: "0", count: 64))
        ))
    }

    func testEngineServerBridgeRestoresVerifiedArtifactAfterSameModelReloadOrFailedSwap() async throws {
        let runtime = try await ModelRuntime(modelID: nil)
        let status = ProviderStatus(
            modelID: "org/model-a",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let arbiter = EngineAdmissionArbiter(totalSlots: 1, reservedMalibuSlots: 1)
        let shaA = String(repeating: "a", count: 64)
        let manifestA = String(repeating: "m", count: 64)
        let pathA = "/var/tmp/models/model-a"
        let bridge = EngineServerBridge(
            enginePort: 18080,
            modelRuntime: runtime,
            providerStatus: status,
            kvDiskTier: nil,
            admissionArbiter: arbiter,
            throughputEstimate: 0,
            verifiedArtifactSHA256: shaA,
            verifiedArtifactPath: pathA,
            bootModelID: "org/model-a",
            bootModelHash: "hash-a",
            bootWeightsManifestSHA256: manifestA
        )

        XCTAssertEqual(bridge.currentVerifiedArtifact().sha256, shaA)
        XCTAssertEqual(bridge.currentVerifiedArtifact().path, pathA)

        // Accepted switch clears verified artifact while swap is in flight.
        bridge.clearVerifiedArtifact()
        XCTAssertNil(bridge.currentVerifiedArtifact().sha256)
        XCTAssertNil(bridge.currentVerifiedArtifact().path)

        // If runtime finishes unloaded or swapped to different model/hash, restore stays fail-closed (nil).
        bridge.restoreBootVerifiedArtifactIfUnchanged(
            modelID: "org/model-b",
            modelHash: "hash-b",
            weightsManifestSHA256: manifestA,
            state: .ready,
            isLoaded: true
        )
        XCTAssertNil(bridge.currentVerifiedArtifact().sha256)

        bridge.restoreBootVerifiedArtifactIfUnchanged(
            modelID: "org/model-a",
            modelHash: "hash-changed",
            weightsManifestSHA256: manifestA,
            state: .ready,
            isLoaded: true
        )
        XCTAssertNil(bridge.currentVerifiedArtifact().sha256)

        bridge.restoreBootVerifiedArtifactIfUnchanged(
            modelID: "org/model-a",
            modelHash: "hash-a",
            weightsManifestSHA256: manifestA,
            state: .loading,
            isLoaded: true
        )
        XCTAssertNil(bridge.currentVerifiedArtifact().sha256)

        // Same-model reload or failed swap rolling back to boot model/hash/manifest restores SHA and path cleanly.
        bridge.restoreBootVerifiedArtifactIfUnchanged(
            modelID: "org/model-a",
            modelHash: "hash-a",
            weightsManifestSHA256: manifestA,
            state: .ready,
            isLoaded: true
        )
        XCTAssertEqual(bridge.currentVerifiedArtifact().sha256, shaA)
        XCTAssertEqual(bridge.currentVerifiedArtifact().path, pathA)
    }

    func testValidateAttachedEngineSnapshotSkipsFallbackForDirectMatchAndResolvesWarmSwapOnDemand() async throws {
        let shaA = String(repeating: "a", count: 64)
        let shaB = String(repeating: "b", count: 64)
        let digest = DecodePathIdentity.digest
        func snapshot(
            modelID: String?,
            sha: String? = shaA,
            privacyEligible: Bool = false
        ) -> EngineRuntimeSnapshot {
            EngineRuntimeSnapshot(
                instanceID: "engine-snap-test",
                pid: Int(getpid()),
                binaryVersion: "1.8.323",
                startedAt: Date(),
                uptimeSeconds: 1,
                state: "warm",
                modelID: modelID,
                modelLoaded: true,
                decodePathDigest: digest,
                privacyEligible: privacyEligible,
                verifiedArtifactSHA256: sha
            )
        }

        // Direct configured/catalog match skips resolveSupportedTargetAuthority for both join modes.
        for joiningCoordinator in [true, false] {
            let calls = LoopbackFetchCounter()
            try await ServeCommand.validateAttachedEngineSnapshot(
                configuredModel: "model-a",
                catalogModelID: "org/model-a",
                poolModelID: nil,
                configuredArtifactPath: "/durable/model-a",
                configuredArtifactSHA256: shaA,
                supportedModels: ["model-a", "org/model-a", "org/model-b"],
                joiningCoordinator: joiningCoordinator,
                privacyRequired: false,
                engineSnapshot: snapshot(modelID: "org/model-a", sha: shaA),
                resolveSupportedTargetAuthority: { _ in
                    calls.increment()
                    return nil
                }
            )
            XCTAssertEqual(calls.value, 0)
        }

        // Warm-swapped supported target invokes resolveSupportedTargetAuthority once with switched model ID only.
        let swapCalls = LoopbackFetchCounter()
        let resolvedAuthority = ModelRuntimeTargetAuthority(
            modelArgument: "/durable/model-b",
            artifactSHA256: shaB,
            catalogRevision: String(repeating: "2", count: 40)
        )
        try await ServeCommand.validateAttachedEngineSnapshot(
            configuredModel: "org/model-a",
            catalogModelID: nil,
            poolModelID: nil,
            configuredArtifactPath: "/durable/model-a",
            configuredArtifactSHA256: shaA,
            supportedModels: ["org/model-a", "org/model-b"],
            joiningCoordinator: true,
            privacyRequired: false,
            engineSnapshot: snapshot(modelID: "org/model-b", sha: shaB),
            resolveSupportedTargetAuthority: { targetID in
                XCTAssertEqual(targetID, "org/model-b")
                swapCalls.increment()
                return resolvedAuthority
            }
        )
        XCTAssertEqual(swapCalls.value, 1)

        // SHA mismatch on warm-swapped supported target is rejected.
        do {
            try await ServeCommand.validateAttachedEngineSnapshot(
                configuredModel: "org/model-a",
                catalogModelID: nil,
                poolModelID: nil,
                configuredArtifactPath: "/durable/model-a",
                configuredArtifactSHA256: shaA,
                supportedModels: ["org/model-a", "org/model-b"],
                joiningCoordinator: true,
                privacyRequired: false,
                engineSnapshot: snapshot(modelID: "org/model-b", sha: shaA),
                resolveSupportedTargetAuthority: { _ in resolvedAuthority }
            )
            XCTFail("Expected SHA mismatch on warm-swapped target to throw")
        } catch {}

        // Unsupported model ID is rejected without calling resolveSupportedTargetAuthority.
        let unsupportedCalls = LoopbackFetchCounter()
        do {
            try await ServeCommand.validateAttachedEngineSnapshot(
                configuredModel: "org/model-a",
                catalogModelID: nil,
                poolModelID: nil,
                configuredArtifactPath: "/durable/model-a",
                configuredArtifactSHA256: shaA,
                supportedModels: ["org/model-a", "org/model-b"],
                joiningCoordinator: true,
                privacyRequired: false,
                engineSnapshot: snapshot(modelID: "org/model-c", sha: shaB),
                resolveSupportedTargetAuthority: { _ in
                    unsupportedCalls.increment()
                    return resolvedAuthority
                }
            )
            XCTFail("Expected unsupported model ID to throw")
        } catch {}
        XCTAssertEqual(unsupportedCalls.value, 0)

        // privacyRequired enforces privacyEligible even when model and SHA match.
        do {
            try await ServeCommand.validateAttachedEngineSnapshot(
                configuredModel: "org/model-a",
                catalogModelID: nil,
                poolModelID: nil,
                configuredArtifactPath: "/durable/model-a",
                configuredArtifactSHA256: shaA,
                supportedModels: ["org/model-a"],
                joiningCoordinator: true,
                privacyRequired: true,
                engineSnapshot: snapshot(modelID: "org/model-a", sha: shaA, privacyEligible: false),
                resolveSupportedTargetAuthority: { _ in resolvedAuthority }
            )
            XCTFail("Expected privacyRequired to reject privacyEligible=false")
        } catch {}
    }

    func testLocalRuntimeTargetAuthoritiesDeduplicatesCatalogRowAliases() throws {
        let hub = try tempDir()
        let resolver = CachedModelArtifactResolver(hubRoot: hub)
        let key = "alias-model"
        let modelID = "org/alias-model"
        let revision = String(repeating: "3", count: 40)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let artifactSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let catalogJSON = """
        {"version":"test-catalog","generated_at":"\(Self.currentStaticFixtureGeneratedAt)","source":"operator_curated_autotune_candidate_catalog","policy_version":"autotune-policy-v1","rows":{"\(key)":{"model_id":"\(modelID)","model_revision":"\(revision)","model_sha256":"\(artifactSHA)","min_ram_gb":1,"min_bandwidth_tier":"C","bench_gate":{"min_sustained_tps":1,"max_4k_ttft_ms":1000,"provenance":{"source":"legacy_unverified","notes":"test fixture"}},"runtime_status":"recommendable"}}}
        """
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(Data(catalogJSON.utf8))
        let callbackCounter = LoopbackFetchCounter()
        let authorities = ServeCommand.localRuntimeTargetAuthorities(
            supportedModels: [key, modelID],
            catalog: catalog,
            artifactResolver: resolver,
            onVerifiedTarget: { _, _, _ in callbackCounter.increment() }
        )
        XCTAssertEqual(callbackCounter.value, 1)
        XCTAssertEqual(authorities[key]?.artifactSHA256, artifactSHA)
        XCTAssertEqual(authorities[modelID]?.artifactSHA256, artifactSHA)
    }

    func testAttachEngineNoJoinPreflightReusesEngineHashAndSkipsCatalogFetches() async throws {
        var fixture = try await makeCatalogBoundFixture()
        let durableURL = URL(fileURLWithPath: fixture.durablePath, isDirectory: true)
        try FileManager.default.createDirectory(at: durableURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.snapshot, to: durableURL)
        fixture.config.modelArtifactPath = fixture.durablePath
        fixture.config.nativeMTPMode = .auto

        let fetchCounter = LoopbackFetchCounter()
        let countingInputs = AutotuneStaticInputs(
            fetch: { url in
                fetchCounter.increment()
                throw URLError(.notConnectedToInternet)
            },
            verifySignature: { _, _ in false }
        )

        var config = fixture.config
        let outcome = try await ServeCommand.runModelArtifactPreflightOutcome(
            &config,
            joiningCoordinator: false,
            staticInputs: countingInputs,
            artifactResolver: fixture.resolver,
            attachEngine: true,
            engineVerifiedArtifactSHA256: fixture.config.modelArtifactSHA256,
            engineVerifiedArtifactPath: fixture.durablePath
        )
        XCTAssertEqual(fetchCounter.value, 0)
        XCTAssertEqual(outcome.runtimeBinding?.authoritySHA256, fixture.config.modelArtifactSHA256)
        XCTAssertEqual(outcome.runtimeBinding?.loadPath, fixture.durablePath)
    }
}

private final class SwitchTestEngineDelegate: EngineIPCServerDelegate, @unchecked Sendable {
    enum SwitchReply { case accepted, notReady }
    private let lock = NSLock()
    private var _nextSwitchResponse: SwitchReply = .accepted
    var nextSwitchResponse: SwitchReply {
        get { lock.withLock { _nextSwitchResponse } }
        set { lock.withLock { _nextSwitchResponse = newValue } }
    }

    func currentEngineSnapshot() async -> EngineRuntimeSnapshot {
        EngineRuntimeSnapshot(
            instanceID: "engine-switch-test",
            pid: Int(getpid()),
            binaryVersion: "1.8.320",
            startedAt: Date(),
            uptimeSeconds: 1,
            state: "loading",
            modelID: "model-a",
            modelLoaded: true
        )
    }

    func handleControlRequest(_ request: EngineControlRequest) async -> EngineControlResponse {
        if request.action == "switch_model" {
            switch nextSwitchResponse {
            case .accepted:
                return EngineControlResponse(requestID: request.requestID, ok: true)
            case .notReady:
                return EngineControlResponse(requestID: request.requestID, ok: false, errorCode: "runtime_not_ready", errorMessage: "busy")
            }
        }
        return EngineControlResponse(requestID: request.requestID, ok: true)
    }

    func runInferenceStream(
        _ request: EngineInferRequest,
        streamID: UInt64,
        onAdmitted: @escaping @Sendable (EngineInferAdmitted) async -> Void,
        onChunk: @escaping @Sendable (EngineInferChunk) async -> Void,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> EngineInferComplete {
        EngineInferComplete(content: "", finishReason: "stop", promptTokens: 0, completionTokens: 0, settlementDisposition: "eligible_owner")
    }

    func handleControllerDetach(controllerEpoch: UInt64, keepWarm: Bool) async {}
}

private final class LoopbackFetchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
