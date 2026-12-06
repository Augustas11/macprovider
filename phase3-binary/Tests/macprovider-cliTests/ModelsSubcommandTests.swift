import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class ModelsSubcommandTests: XCTestCase {
    /// SPEC-011 R-3.10.5: every warm-set member is listed with its state and
    /// the primary is marked; without members the table is unchanged.
    func testModelsTableListsWarmSetMembersAndMarksThePrimary() async throws {
        XCTAssertEqual(
            modelsTableLines(currentModelID: "model-a", supportedModels: ["model-a", "model-b"]),
            ["model_id\tstate", "model-a\twarm", "model-b\tidle"])
        XCTAssertEqual(
            modelsTableLines(
                currentModelID: "model-a", supportedModels: ["model-a", "model-b", "model-c", "model-d"],
                memberStates: ["model-b": "warm", "model-c": "loading"]),
            ["model_id\tstate\tprimary", "model-a\twarm\tyes", "model-b\twarm\tno", "model-c\tloading\tno", "model-d\tidle\tno"])

        let wire = try await makeModelsListWire(
            currentModelID: "model-a", supportedModels: ["model-a", "model-b", "model-c"], source: "control_socket",
            warmSwapAvailable: true, authorizedModelIDs: [], warmModelIDs: ["model-b"])
        XCTAssertEqual(wire.currentModelID, "model-a")
        XCTAssertEqual(wire.rows.map(\.state), ["warm", "warm", "idle"])
    }

    func testOutputCaptureHandlesMoreThanAPipeBuffer() async throws {
        let output = String(repeating: "output", count: 32_768)
        let diagnostic = String(repeating: "diagnostic", count: 32_768)
        let capture = await captureOutput {
            try FileHandle.standardOutput.write(contentsOf: Data(output.utf8))
            try FileHandle.standardError.write(contentsOf: Data(diagnostic.utf8))
        }
        XCTAssertNil(capture.error)
        XCTAssertEqual(capture.stdout, output)
        XCTAssertEqual(capture.stderr, diagnostic)
    }

    func testModelsStatusReturnsStatusResponse() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "old-model"))
        try await server.start()

        let command = try ModelsStatusCommand.parse(["--ctl-socket-path", socketPath.path])
        let capture = await captureOutput {
            try await command.run()
        }
        await server.stop()

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stdout.contains("old-model"))
        XCTAssertTrue(capture.stdout.contains("status_response"))
    }

    func testModelsStatusCase1ENOENT() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsStatusCommand.parse(["--ctl-socket-path", socketPath.path])

        let capture = await captureOutput {
            try await command.run()
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(4))
        XCTAssertTrue(capture.stderr.contains("is not running on this host"))
        XCTAssertTrue(capture.stderr.contains(socketPath.path))
    }

    func testModelsStatusCase2ECONNREFUSED() async throws {
        let socketPath = try makeSocketPath()
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: socketPath.path, contents: Data())
        let command = try ModelsStatusCommand.parse(["--ctl-socket-path", socketPath.path])

        let capture = await captureOutput {
            try await command.run()
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(4))
        XCTAssertTrue(capture.stderr.contains("stale control socket"))
    }

    func testModelsListDisabledModePrintsIdleTableAndExitsZero() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsListCommand.parse([
            "--ctl-socket-path", socketPath.path,
            "--model", "old-model",
            "--supported-models", "old-model",
        ])

        let capture = await captureOutput {
            try await command.run()
        }

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stdout.contains("serve not running; warm-swap disabled"))
        XCTAssertTrue(capture.stdout.contains("old-model\tidle"))
        XCTAssertTrue(capture.stderr.contains("malibu-cli serve is not running on this host"))
    }

    func testModelsListJSONFallbackIsOneStrictObject() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsListCommand.parse([
            "--json",
            "--ctl-socket-path", socketPath.path,
            "--model", "mlx-community/Qwen2.5-7B-Instruct-4bit",
            "--supported-models", "mlx-community/Qwen2.5-7B-Instruct-4bit",
        ])

        let capture = await captureOutput { try await command.run() }
        XCTAssertNil(capture.error)
        let lines = capture.stdout.split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.count, 1)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["schema_version"] as? String, "models_list.v1")
        XCTAssertEqual(object["source"] as? String, "config_fallback")
        XCTAssertEqual(object["warm_swap_available"] as? Bool, false)
        XCTAssertNil(object["current_model_id"] as? String)
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["action_model_id"] as? String, "mlx-community/Qwen2.5-7B-Instruct-4bit")
        XCTAssertEqual(rows.first?["state"] as? String, "idle")
        XCTAssertNotNil(rows.first?["weights_present_locally"] as? Bool)
    }

    func testModelsListJSONFallbackDeduplicatesModelIDsIgnoringCase() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsListCommand.parse([
            "--json",
            "--ctl-socket-path", socketPath.path,
            "--model", "Org/Model",
            "--supported-models", "Org/Model,org/model,Other/Model",
        ])

        let capture = await captureOutput { try await command.run() }
        XCTAssertNil(capture.error)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(capture.stdout.split(whereSeparator: \.isNewline).first!.utf8)
            ) as? [String: Any]
        )
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["action_model_id"] as? String }, ["Org/Model", "Other/Model"])
    }

    func testModelsCatalogEconomicsRequiresJSON() async throws {
        let command = try ModelsCatalogEconomicsCommand.parse([
            "--offline-artifact-feed",
            "--skip-coordinator-status",
            "--skip-ollama",
            "--skip-lmstudio",
            "--skip-llamacpp",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("models catalog-economics is JSON-only"))
    }


    func testModelsCatalogEconomicsRemainsV1UntilPreparationTransactionsLand() async throws {
        let command = try ModelsCatalogEconomicsCommand.parse([
            "--offline-artifact-feed",
            "--json",
            "--skip-coordinator-status",
            "--skip-ollama",
            "--skip-lmstudio",
            "--skip-llamacpp",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertNil(capture.error)
        let line = try XCTUnwrap(capture.stdout.split(whereSeparator: \.isNewline).first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(object["schema"] as? String, "model_catalog_economics.v1")
        let source = try XCTUnwrap(object["source"] as? [String: Any])
        XCTAssertEqual(source["projection_protocol_version"] as? String, "1")
        XCTAssertNil(object["storage"])
        XCTAssertNil(object["cleanup_targets"])
    }

    func testModelsCatalogEconomicsV1OutputIgnoresPrivateLaneAPreparationRecord() async throws {
        // A Lane A prepare that adopted and recorded an artifact under the
        // configured durable root must not change the public v1 projection or
        // leak any private digest, receipt, or path into it.
        let roots = try makeLaneAStagingRoots()
        let seed = roots.hub.appendingPathComponent("seed", isDirectory: true)
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        try Data("recorded-lane-a-bytes".utf8).write(to: seed.appendingPathComponent("weights.bin"))
        let hash = try ModelArtifactVerifier.canonicalArtifactHash(directory: seed)
        let authority = Build1LaneAArtifactAuthority(
            catalogKey: Build1LaneAPrepareProfile.catalogKey,
            modelID: Build1LaneAPrepareProfile.artifactModelID,
            revision: Build1LaneAPrepareProfile.artifactRevision,
            artifactID: Build1LaneAPrepareProfile.artifactID,
            hashAlgorithm: ModelArtifactIdentity.snapshotManifestV1,
            hash: hash,
            sizeBytes: 21,
            feedSHA256: String(repeating: "f", count: 64),
            feedSignerKeyID: "test-signer",
            releaseID: "test-release"
        )
        let stager = Build1LaneAArtifactStager(
            resolver: CachedModelArtifactResolver(
                hubRoot: roots.hub,
                durableRoot: roots.durable,
                downloader: Self.laneAFakeDownloader(payload: "recorded-lane-a-bytes", counter: Build1LaneACounter())
            ),
            reauthorize: { authority },
            diskProbe: { _ in Build1LaneADiskProbe(availableBytes: .max, deviceID: 1) }
        )
        let staged = try await stager.stageAndAdopt(authority: authority) { _, _, _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.privateInventoryURL(durable: roots.durable).path))

        let previous = ProcessInfo.processInfo.environment["MACPROVIDER_MODEL_ARTIFACT_ROOT"]
        setenv("MACPROVIDER_MODEL_ARTIFACT_ROOT", roots.durable.path, 1)
        defer {
            if let previous { setenv("MACPROVIDER_MODEL_ARTIFACT_ROOT", previous, 1) } else { unsetenv("MACPROVIDER_MODEL_ARTIFACT_ROOT") }
        }
        let command = try ModelsCatalogEconomicsCommand.parse([
            "--offline-artifact-feed",
            "--json",
            "--skip-coordinator-status",
            "--skip-ollama",
            "--skip-lmstudio",
            "--skip-llamacpp",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertNil(capture.error)
        let line = try XCTUnwrap(capture.stdout.split(whereSeparator: \.isNewline).first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(object["schema"] as? String, "model_catalog_economics.v1")
        let source = try XCTUnwrap(object["source"] as? [String: Any])
        XCTAssertEqual(source["projection_protocol_version"] as? String, "1")
        XCTAssertNil(object["storage"])
        XCTAssertNil(object["cleanup_targets"])
        XCTAssertFalse(capture.stdout.contains(staged.privateRecord.artifactIdentityDigest))
        XCTAssertFalse(capture.stdout.contains(staged.privateRecord.receiptSHA256))
        XCTAssertFalse(capture.stdout.contains(staged.privateRecord.rootIdentityDigest))
        XCTAssertFalse(capture.stdout.contains(roots.durable.path))
        XCTAssertFalse(capture.stdout.contains(Build1LaneAPreparationRecorder.authorityLeaf))
        XCTAssertFalse(capture.stdout.contains(ModelPreparationSecureFilesystem.namespaceLeaf))
    }

    func testModelsCatalogEconomicsRejectsUnlandedActionFlagsAtParseTime() throws {
        XCTAssertThrowsError(try ModelsCatalogEconomicsCommand.parse([
            "--json",
            "--run", "action-12345678",
            "--skip-coordinator-status",
            "--skip-ollama",
            "--skip-lmstudio",
            "--skip-llamacpp",
        ]))
        XCTAssertThrowsError(try ModelsCatalogEconomicsCommand.parse([
            "--json",
            "--cancel", "action-12345678",
            "--skip-coordinator-status",
            "--skip-ollama",
            "--skip-lmstudio",
            "--skip-llamacpp",
        ]))
    }

    func testModelsPrepareRequiresJSON() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--yes",
            "--coordinator-url", "ws://127.0.0.1:19090/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("models prepare is JSON-only"))
        XCTAssertEqual(capture.stdout, "")
    }

    func testModelsPrepareRequiresConfirmation() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--coordinator-url", "ws://127.0.0.1:19090/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("confirmation_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.schema, "model_catalog_transaction_event.v1")
        XCTAssertEqual(event.transactionKind, .prepareModel)
        XCTAssertEqual(event.modelKey, Build1LaneAPrepareProfile.catalogKey)
        XCTAssertEqual(event.state, .failed)
        XCTAssertEqual(event.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsUnsupportedProfile() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--profile", "default",
            "--coordinator-url", "ws://127.0.0.1:19090/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("unsupported_profile"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsUnsupportedTuple() async throws {
        let command = try ModelsPrepareCommand.parse([
            "mlx-community/Qwen3-8B-4bit",
            "--json",
            "--yes",
            "--coordinator-url", "ws://127.0.0.1:19090/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("unsupported_model_tuple"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.modelKey, "unsupported")
        XCTAssertEqual(event.errorCode, .actionUnavailable)
    }

    func testModelsPreparePrivateProfileRequiresAuthorityFiles() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1PrivatePrepareProfile.modelKey,
            "--json",
            "--yes",
            "--profile", Build1PrivatePrepareProfile.profile,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("private_authority_required"), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.modelKey), [Build1PrivatePrepareProfile.modelKey])
        XCTAssertEqual(events.map(\.state), [.failed])
    }

    func testModelsPreparePrivateProfileRejectsAnyCoordinator() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1PrivatePrepareProfile.modelKey,
            "--json",
            "--yes",
            "--profile", Build1PrivatePrepareProfile.profile,
            "--authority-file", "/tmp/authority.json",
            "--authority-signature", "/tmp/authority.json.sig",
            "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("coordinator_not_allowed_for_private_profile"), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.modelKey), [Build1PrivatePrepareProfile.modelKey])
        XCTAssertEqual(events.map(\.state), [.failed])
    }

    func testModelsPreparePrivateProfileRejectsLlamaRegressionTuple() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--profile", Build1PrivatePrepareProfile.profile,
            "--authority-file", "/tmp/authority.json",
            "--authority-signature", "/tmp/authority.json.sig",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("unsupported_model_tuple"), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.modelKey), ["unsupported"])
        XCTAssertEqual(events.map(\.state), [.failed])
    }

    func testModelsPreparePrivateProfileStagesExactQwenTupleWithoutCoordinator() async throws {
        let roots = try makeLaneAStagingRoots()
        let payload = "private-qwen-fixture"
        let seed = roots.hub.appendingPathComponent("private-seed", isDirectory: true)
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        try Data(payload.utf8).write(to: seed.appendingPathComponent("weights.bin"))
        let hash = try ModelArtifactVerifier.canonicalArtifactHash(directory: seed)
        let authority = Build1LaneAArtifactAuthority(
            catalogKey: Build1PrivatePrepareProfile.modelKey,
            modelID: Build1PrivatePrepareProfile.modelID,
            revision: Build1PrivatePrepareProfile.revision,
            artifactID: Build1PrivatePrepareProfile.artifactID,
            hashAlgorithm: Build1PrivatePrepareProfile.hashAlgorithm,
            hash: hash,
            sizeBytes: payload.utf8.count,
            feedSHA256: String(repeating: "a", count: 64),
            feedSignerKeyID: Build1PrivatePrepareProfile.signerKeyID,
            releaseID: "private-test-release"
        )
        let authorityLoads = Build1LaneACounter()
        let transfers = Build1LaneACounter()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: Self.laneAFakeDownloader(
                payload: payload,
                counter: transfers,
                revision: Build1PrivatePrepareProfile.revision
            )
        )

        let captures = try await withPrivatePrepareAuthority({ _, _ in
            authorityLoads.increment()
            return authority
        }) {
            try await withPrepareResolver(resolver, diskProbe: { _ in
                Build1LaneADiskProbe(availableBytes: .max, deviceID: 1)
            }) {
                var results: [CapturedOutput] = []
                for _ in 0..<2 {
                    let command = try ModelsPrepareCommand.parse([
                        Build1PrivatePrepareProfile.modelID,
                        "--json",
                        "--yes",
                        "--profile", Build1PrivatePrepareProfile.profile,
                        "--authority-file", "/tmp/authority.json",
                        "--authority-signature", "/tmp/authority.json.sig",
                        "--config", roots.config.path,
                    ])
                    results.append(await captureOutput { try await command.run() })
                }
                return results
            }
        }

        XCTAssertEqual(captures.count, 2)
        XCTAssertTrue(captures.allSatisfy { $0.error == nil })
        XCTAssertEqual(authorityLoads.value, 4, "fresh and reused paths must revalidate immediately before publication")
        XCTAssertEqual(transfers.value, 1)
        let events = try captures.flatMap { try decodePreparationEvents($0.stdout) }
        XCTAssertTrue(events.allSatisfy { $0.modelKey == Build1PrivatePrepareProfile.modelKey })
        XCTAssertEqual(events.first?.state, .queued)
        XCTAssertEqual(events.last?.state, .succeeded)
        XCTAssertTrue(captures.allSatisfy { $0.stderr.contains(Build1PrivatePrepareProfile.modelID) })
        XCTAssertTrue(captures.allSatisfy { !$0.stderr.contains("coordinator.malibu.tech") })
        XCTAssertTrue(captures[1].stderr.contains("private_record=reused"), captures[1].stderr)
        XCTAssertTrue(DurableModelArtifactStore(root: roots.durable).isModelMaterialized(modelID: Build1PrivatePrepareProfile.modelID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.privateInventoryURL(durable: roots.durable).path))
    }

    func testModelsPrepareRejectsProductionCoordinator() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "wss://coordinator.malibu.tech/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("staging_coordinator_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsProductionCoordinatorHostVariant() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "wss://coordinator.malibu.tech./ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("staging_coordinator_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsArbitraryCoordinatorHost() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "wss://staging.example.invalid/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("staging_coordinator_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsPlainHTTPStagingCoordinatorHost() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "http://api-staging.malibu.tech/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("staging_coordinator_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareRejectsNonDefaultStagingCoordinatorPort() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "wss://api-staging.malibu.tech:8443/ws/provider",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("staging_coordinator_required"))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareLaneAGuardsFailClosedWithoutArtifactAuthority() async throws {
        let inputs = AutotuneStaticInputs(fetch: { _ in throw URLError(.cannotConnectToHost) })
        let capture = try await withPrepareStaticInputs(inputs) {
            let command = try ModelsPrepareCommand.parse([
                Build1LaneAPrepareProfile.artifactModelID,
                "--json",
                "--yes",
                "--profile", Build1LaneAPrepareProfile.profile,
                "--coordinator-url", "wss://api-staging.malibu.tech/ws/provider",
            ])
            return await captureOutput { try await command.run() }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains(Build1LaneAPrepareProfile.unsupportedReason))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(Set(events.map(\.transactionID)).count, 1)
        XCTAssertEqual(events[0].transactionKind, .prepareModel)
        XCTAssertEqual(events[0].modelKey, Build1LaneAPrepareProfile.catalogKey)
        XCTAssertEqual(events[0].eventSequence, 1)
        XCTAssertEqual(events[0].state, .queued)
        XCTAssertNil(events[0].errorCode)
        XCTAssertEqual(events[1].transactionKind, .prepareModel)
        XCTAssertEqual(events[1].modelKey, Build1LaneAPrepareProfile.catalogKey)
        XCTAssertEqual(events[1].eventSequence, 2)
        XCTAssertEqual(events[1].state, .failed)
        XCTAssertEqual(events[1].errorCode, .authorityUnavailable)
    }

    func testModelsPrepareVerifiesLaneAAuthorityThenFailsClosedOnArtifactDigestMismatch() async throws {
        let fixture = try Self.laneAArtifactFeedFixture()
        let inputs = AutotuneStaticInputs(
            fetch: { url in
                XCTAssertEqual(url.scheme, "https")
                XCTAssertEqual(url.host, "api-staging.malibu.tech")
                switch url.path {
                case "/v1/catalog-artifacts":
                    return fixture.feedBytes
                case "/v1/catalog-artifacts.sig":
                    return fixture.sidecarBytes
                default:
                    throw URLError(.unsupportedURL)
                }
            },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let roots = try makeLaneAStagingRoots()
        // A canonical Hugging Face snapshot that does not match the signed
        // digest must survive untouched: prepare never repairs or deletes it.
        let canonical = CachedModelArtifactResolver(hubRoot: roots.hub)
            .snapshotURL(modelID: Build1LaneAPrepareProfile.artifactModelID, revision: Build1LaneAPrepareProfile.artifactRevision)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        try Data("incumbent".utf8).write(to: canonical.appendingPathComponent("weights.bin"))
        let downloadCount = Build1LaneACounter()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: Self.laneAFakeDownloader(payload: "not-the-signed-bytes", counter: downloadCount)
        )

        let capture = try await withPrepareStaticInputs(inputs) {
            try await withPrepareResolver(resolver) {
                let command = try ModelsPrepareCommand.parse([
                    Build1LaneAPrepareProfile.catalogKey,
                    "--json",
                    "--yes",
                    "--profile", Build1LaneAPrepareProfile.profile,
                    "--coordinator-url", "wss://api-staging.malibu.tech/ws/provider",
                    "--config", roots.config.path,
                ])
                return await captureOutput { try await command.run() }
            }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("models prepare failed: verification_failed"), capture.stderr)
        XCTAssertTrue(capture.stderr.contains("expected=\(Build1LaneAPrepareProfile.artifactHash)"), capture.stderr)
        XCTAssertFalse(capture.stdout.contains(roots.durable.path), "public JSON must not leak the durable root")
        XCTAssertFalse(capture.stdout.contains(roots.hub.path), "public JSON must not leak the staging root")
        XCTAssertEqual(downloadCount.value, 1)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(Set(events.map(\.transactionID)).count, 1)
        XCTAssertEqual(events.map(\.eventSequence), [1, 2, 3, 4])
        XCTAssertEqual(events[0].state, .queued)
        XCTAssertEqual(events[1].state, .running)
        XCTAssertEqual(events[1].progress?.stageLabelKey, "artifact_authority_verified")
        XCTAssertEqual(events[1].progress?.bytesExpected, Int64(fixture.laneAArtifactSizeBytes))
        XCTAssertEqual(events[2].state, .running)
        XCTAssertEqual(events[2].progress?.stageLabelKey, "artifact_staging")
        XCTAssertEqual(events[2].progress?.bytesCompleted, 0)
        XCTAssertEqual(events[2].progress?.bytesExpected, Int64(fixture.laneAArtifactSizeBytes))
        XCTAssertEqual(events[3].state, .failed)
        XCTAssertEqual(events[3].errorCode, .verificationFailed)
        XCTAssertNil(events[3].progress)

        // Nothing was adopted, the isolated staging directory was reclaimed,
        // and the canonical snapshot is byte-for-byte as it was.
        let durableStore = DurableModelArtifactStore(root: roots.durable)
        XCTAssertFalse(durableStore.isModelMaterialized(modelID: Build1LaneAPrepareProfile.artifactModelID))
        let staged = resolver.prefetchSnapshotURL(
            modelID: Build1LaneAPrepareProfile.artifactModelID,
            revision: Build1LaneAPrepareProfile.artifactRevision,
            sha256: Build1LaneAPrepareProfile.artifactHash
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try String(contentsOf: canonical.appendingPathComponent("weights.bin")), "incumbent")
    }

    func testModelsPrepareRefusesToStageWithoutDiskHeadroom() async throws {
        let fixture = try Self.laneAArtifactFeedFixture()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let roots = try makeLaneAStagingRoots()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: HuggingFaceSnapshotDownloader(
                fetch: { _ in
                    XCTFail("no network call may happen without disk headroom")
                    throw URLError(.cannotConnectToHost)
                },
                download: { _ in
                    XCTFail("no download may happen without disk headroom")
                    throw URLError(.cannotConnectToHost)
                }
            )
        )

        let capture = try await withPrepareStaticInputs(inputs) {
            try await withPrepareResolver(resolver, diskProbe: { _ in
                Build1LaneADiskProbe(availableBytes: 1024, deviceID: 7)
            }) {
                let command = try ModelsPrepareCommand.parse([
                    Build1LaneAPrepareProfile.catalogKey,
                    "--json",
                    "--yes",
                    "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
                    "--config", roots.config.path,
                ])
                return await captureOutput { try await command.run() }
            }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("models prepare failed: insufficient_disk_space"), capture.stderr)
        XCTAssertTrue(
            capture.stderr.contains(
                "required_bytes=\(Int64(fixture.laneAArtifactSizeBytes) * 2 + Build1LaneAArtifactStager.publicationReserveBytes)"
            ),
            capture.stderr
        )
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.queued, .running, .failed])
        XCTAssertEqual(events.last?.errorCode, .insufficientDiskSpace)
        XCTAssertFalse(DurableModelArtifactStore(root: roots.durable).isModelMaterialized(modelID: Build1LaneAPrepareProfile.artifactModelID))
    }

    func testModelsPrepareReportsCancellationWithoutAdoption() async throws {
        let fixture = try Self.laneAArtifactFeedFixture()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let roots = try makeLaneAStagingRoots()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: HuggingFaceSnapshotDownloader(
                fetch: { request in
                    let url = try XCTUnwrap(request.url)
                    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (Data(#"{"siblings":[{"rfilename":"weights.bin","size":5}]}"#.utf8), response)
                },
                download: { _ in
                    // Models SIGINT arriving mid-transfer: URLSession unwinds
                    // the async download with a cancellation error.
                    throw CancellationError()
                }
            )
        )

        let capture = try await withPrepareStaticInputs(inputs) {
            try await withPrepareResolver(resolver) {
                let command = try ModelsPrepareCommand.parse([
                    Build1LaneAPrepareProfile.catalogKey,
                    "--json",
                    "--yes",
                    "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
                    "--config", roots.config.path,
                ])
                return await captureOutput { try await command.run() }
            }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(130))
        XCTAssertTrue(capture.stderr.contains("models prepare cancelled"), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.queued, .running, .running, .cancelRequested, .cancelled])
        XCTAssertEqual(events.map(\.eventSequence), [1, 2, 3, 4, 5])
        XCTAssertNil(events.last?.errorCode)
        XCTAssertNil(events.last?.progress)
        XCTAssertFalse(DurableModelArtifactStore(root: roots.durable).isModelMaterialized(modelID: Build1LaneAPrepareProfile.artifactModelID))
        let hubContents = (try? FileManager.default.contentsOfDirectory(atPath: roots.hub.path)) ?? []
        XCTAssertTrue(hubContents.allSatisfy { !$0.contains("macprovider-prefetch") }, "\(hubContents)")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: Self.privateInventoryURL(durable: roots.durable).path),
            "cancellation must not write the private preparation record"
        )
    }

    func testModelsPrepareRejectsConcurrentPrepareOnSameDurableRoot() async throws {
        let fixture = try Self.laneAArtifactFeedFixture()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let roots = try makeLaneAStagingRoots()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: HuggingFaceSnapshotDownloader(
                fetch: { _ in
                    XCTFail("a conflicting prepare must not transfer")
                    throw URLError(.cannotConnectToHost)
                },
                download: { _ in
                    XCTFail("a conflicting prepare must not transfer")
                    throw URLError(.cannotConnectToHost)
                }
            )
        )
        try FileManager.default.createDirectory(at: roots.durable, withIntermediateDirectories: true)
        let lockPath = roots.durable.appendingPathComponent(Build1LaneAArtifactStager.prepareLockLeaf).path
        let holder = open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(holder, 0)
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        defer { _ = flock(holder, LOCK_UN); _ = close(holder) }

        let capture = try await withPrepareStaticInputs(inputs) {
            try await withPrepareResolver(resolver) {
                let command = try ModelsPrepareCommand.parse([
                    Build1LaneAPrepareProfile.catalogKey,
                    "--json",
                    "--yes",
                    "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
                    "--config", roots.config.path,
                ])
                return await captureOutput { try await command.run() }
            }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("models prepare failed: operation_conflict"), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.queued, .running, .failed])
        XCTAssertEqual(events.last?.errorCode, .operationConflict)
    }

    func testModelsPrepareRejectsNonPositiveTimeoutBeforeQueueing() async throws {
        let command = try ModelsPrepareCommand.parse([
            Build1LaneAPrepareProfile.catalogKey,
            "--json",
            "--yes",
            "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
            "--timeout-seconds", "0",
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains(Build1LaneAPrepareProfile.invalidTimeoutReason))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.failed])
        XCTAssertEqual(events.first?.errorCode, .actionUnavailable)
    }

    func testModelsPrepareFailsClosedWhenExplicitConfigIsUnreadable() async throws {
        let fixture = try Self.laneAArtifactFeedFixture()
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let missingConfig = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-lane-a-missing-\(UUID().uuidString).yaml")

        let capture = try await withPrepareStaticInputs(inputs) {
            let command = try ModelsPrepareCommand.parse([
                Build1LaneAPrepareProfile.catalogKey,
                "--json",
                "--yes",
                "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
                "--config", missingConfig.path,
            ])
            return await captureOutput { try await command.run() }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains(Build1LaneAPrepareProfile.configUnavailableReason), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.queued, .running, .failed])
        XCTAssertEqual(events.last?.errorCode, .rootUnavailable)
    }

    func testModelsPrepareRejectsSignedFeedWithOverLimitLaneAArtifactSize() async throws {
        let fixture = try Self.laneAArtifactFeedFixture(
            laneAArtifactSizeBytes: Build1LaneAPrepareProfile.maxArtifactSizeBytes + 1
        )
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let roots = try makeLaneAStagingRoots()
        let resolver = CachedModelArtifactResolver(
            hubRoot: roots.hub,
            durableRoot: roots.durable,
            downloader: HuggingFaceSnapshotDownloader(
                fetch: { _ in
                    XCTFail("over-limit authority must fail before any transfer")
                    throw URLError(.cannotConnectToHost)
                },
                download: { _ in
                    XCTFail("over-limit authority must fail before any transfer")
                    throw URLError(.cannotConnectToHost)
                }
            )
        )
        let capture = try await withPrepareStaticInputs(inputs) {
            try await withPrepareResolver(resolver, diskProbe: { _ in
                XCTFail("over-limit authority must fail before any disk probe")
                return Build1LaneADiskProbe(availableBytes: .max, deviceID: 1)
            }) {
                let command = try ModelsPrepareCommand.parse([
                    Build1LaneAPrepareProfile.catalogKey,
                    "--json",
                    "--yes",
                    "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
                    "--config", roots.config.path,
                ])
                return await captureOutput { try await command.run() }
            }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains(Build1LaneAPrepareProfile.unsupportedReason), capture.stderr)
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.map(\.state), [.queued, .failed])
        XCTAssertEqual(events.last?.errorCode, .authorityUnavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: roots.durable.path))
    }

    func testModelsPrepareRejectsSignedFeedWithWrongLaneAPrimaryArtifactID() async throws {
        let fixture = try Self.laneAArtifactFeedFixture(laneAArtifactID: "alternate")
        let inputs = AutotuneStaticInputs(
            fetch: { url in url.path.hasSuffix(".sig") ? fixture.sidecarBytes : fixture.feedBytes },
            trustedPublicKeys: fixture.trustedPublicKeys,
            now: { Self.currentStaticFixtureDate() }
        )
        let capture = try await withPrepareStaticInputs(inputs) {
            let command = try ModelsPrepareCommand.parse([
                Build1LaneAPrepareProfile.catalogKey,
                "--json",
                "--yes",
                "--profile", Build1LaneAPrepareProfile.profile,
                "--coordinator-url", "http://127.0.0.1:19090/ws/provider",
            ])
            return await captureOutput { try await command.run() }
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains(Build1LaneAPrepareProfile.unsupportedReason))
        let events = try decodePreparationEvents(capture.stdout)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1].state, .failed)
        XCTAssertEqual(events[1].errorCode, .authorityUnavailable)
    }

    func testModelsListConnectedPreservesSupportedModelWithoutRuntimeAuthority() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "old-model")
        )
        try await server.start()

        let command = try ModelsListCommand.parse([
            "--json",
            "--ctl-socket-path", socketPath.path,
            "--model", "old-model",
            "--supported-models", "old-model,uninstalled-model",
        ])
        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertNil(capture.error)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(capture.stdout.split(whereSeparator: \.isNewline).first!.utf8)
            ) as? [String: Any]
        )
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        let uninstalled = try XCTUnwrap(rows.first { ($0["action_model_id"] as? String) == "uninstalled-model" })
        XCTAssertEqual(uninstalled["state"] as? String, "idle")
        XCTAssertEqual(uninstalled["weights_present_locally"] as? Bool, false)
    }

    func testModelsSwitchSuccess() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "old-model") { target in
            try await Task.sleep(nanoseconds: 50_000_000)
            return (target, "hash")
        }
        let server = ControlSocketServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()

        let command = try ModelsSwitchCommand.parse([
            "new-model",
            "--supported-models", "old-model,new-model",
            "--model", "old-model",
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])
        let capture = await captureOutput {
            try await command.run()
        }
        await server.stop()

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stderr.contains("state=loading"))
        XCTAssertTrue(capture.stderr.contains("state=draining"))
        XCTAssertTrue(capture.stderr.contains("state=loaded"))
    }

    func testModelsSwitchJSONEmitsAuthoritativeTerminalLoadedEvent() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "old-model") { target in (target, "hash") },
            supportedModels: ["old-model", "new-model"]
        )
        try await server.start()
        let command = try ModelsSwitchCommand.parse([
            "new-model", "--json",
            "--supported-models", "old-model,new-model",
            "--model", "old-model",
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])

        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertNil(capture.error)
        let decoder = JSONDecoder()
        let events = try capture.stdout
            .split(whereSeparator: \.isNewline)
            .map { try decoder.decode(ModelSwitchEventWire.self, from: Data($0.utf8)) }
        XCTAssertTrue(events.contains { $0.phase == "loading" })
        XCTAssertTrue(events.contains { $0.phase == "draining" })
        let terminal = try XCTUnwrap(events.last)
        XCTAssertEqual(terminal.schemaVersion, "model_switch_event.v1")
        XCTAssertEqual(terminal.type, "terminal")
        XCTAssertEqual(terminal.phase, "loaded")
        XCTAssertEqual(terminal.fromModelID, "old-model")
    }

    func testModelsSwitchReportsDrainingWhileInFlightRequestFinishes() async throws {
        let socketPath = try makeSocketPath()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let requestStartedAt = await providerStatus.beginRequest()
        let runtime = makeRuntime(modelID: "old-model") { target in
            (target, "hash")
        }
        await runtime.setProviderStatus(providerStatus)
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: runtime,
            supportedModels: ["old-model", "new-model"]
        )
        try await server.start()

        let command = try ModelsSwitchCommand.parse([
            "new-model",
            "--supported-models", "old-model,new-model",
            "--model", "old-model",
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])
        let release = Task {
            try await Task.sleep(nanoseconds: 250_000_000)
            await providerStatus.finishRequest(startedAt: requestStartedAt, completion: nil, failed: false)
        }
        let capture = await captureOutput {
            try await command.run()
        }
        try await release.value
        await server.stop()

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stderr.contains("switch_progress state=loading"))
        XCTAssertTrue(capture.stderr.contains("switch_progress state=draining"))
        XCTAssertTrue(capture.stderr.contains("switch_progress state=loaded"))
    }

    func testModelsSwitchPreFlightRejection() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsSwitchCommand.parse([
            "C",
            "--supported-models", "A,B",
            "--model", "A",
            "--ctl-socket-path", socketPath.path,
        ])

        let capture = await captureOutput {
            try await command.run()
        }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stderr.contains("switch target C not in --supported-models"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath.path))
    }

    func testModelsSwitchJSONPreFlightRejectionEmitsTerminalEvent() async throws {
        let socketPath = try makeSocketPath()
        let command = try ModelsSwitchCommand.parse([
            "C", "--json",
            "--supported-models", "A,B",
            "--model", "A",
            "--ctl-socket-path", socketPath.path,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        let line = try XCTUnwrap(capture.stdout.split(whereSeparator: \.isNewline).first)
        let event = try JSONDecoder().decode(ModelSwitchEventWire.self, from: Data(line.utf8))
        XCTAssertEqual(event.type, "terminal")
        XCTAssertEqual(event.phase, "failed")
        XCTAssertEqual(event.reason, "not_in_supported_models")
        XCTAssertFalse(event.transactionID.isEmpty)
    }

    func testAdoptRecommendationSuccessAppliesOwnedConfigAndSwitches() async throws {
        let socketPath = try makeSocketPath()
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(
                modelID: "old-model",
                targetAuthority: fixture.targetAuthority
            ) { target in (target, fixture.artifactSHA256) },
            supportedModels: ["old-model", "new-model"]
        )
        try await server.start()
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])

        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertNil(capture.error)
        let events = try decodeAdoptionEvents(capture.stdout)
        XCTAssertEqual(events.first?.type, "accepted")
        XCTAssertEqual(events.last?.type, "completed")
        let post = try String(contentsOf: fixture.config)
        XCTAssertTrue(post.contains("model: new-model\n"))
        XCTAssertTrue(post.contains("coordinator_endpoint: https://coordinator.example\n"))
    }

    func testLoadRecommendationAcceptsCatalogKeyTargetWithCatalogModelID() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "qwen3-8b",
            catalogModelID: "mlx-community/Qwen3-8B-4bit"
        )

        let parsed = try ModelsAdoptRecommendationCommand.loadRecommendation(pathOrStdin: fixture.recommendation.path)

        XCTAssertEqual(parsed.targetModelID, "qwen3-8b")
        XCTAssertEqual(parsed.core.model, "qwen3-8b")
        XCTAssertEqual(parsed.core.modelCatalogKey, "qwen3-8b")
        XCTAssertEqual(parsed.core.modelCatalogModelID, "mlx-community/Qwen3-8B-4bit")
    }

    func testLoadRecommendationAcceptsCalibratedLowerContextAuthority() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let calibrationJSON = Self.contextCalibration(recommendedContext: 8_000).jsonString
        try mutateRecommendationFixture(fixture) { original in
            original
                .replacingOccurrences(
                    of: "  \"serve_config\": {",
                    with: "  \"context_calibration\": \(calibrationJSON),\n  \"serve_config\": {"
                )
                .replacingOccurrences(
                    of: "\"max_context_override\": 4000",
                    with: "\"max_context_override\": 8000"
                )
        }
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let parsed = try ModelsAdoptRecommendationCommand.loadRecommendation(pathOrStdin: fixture.recommendation.path)

        XCTAssertEqual(parsed.core.knobs.maxContext, 8_000)
        XCTAssertEqual(parsed.contextCalibration?.recommendedContext, 8_000)
        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: parsed,
            row: fixture.catalogRow(modelID: fixture.targetModelID),
            artifact: artifact,
            draftModel: nil
        ))
    }

    func testAdoptRecommendationContextAuthorityRejectsInflatedContext() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = CandidateCatalog.Row(
            modelID: fixture.targetModelID,
            modelRevision: String(repeating: "1", count: 40),
            modelSHA256: fixture.artifactSHA256,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let valid = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 32_768,
            hardwareMemoryGB: 64
        )
        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: valid,
            row: row,
            artifact: artifact,
            draftModel: nil
        ))

        let inflated = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 200_000,
            hardwareMemoryGB: 64
        )
        XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: inflated,
            row: row,
            artifact: artifact,
            draftModel: nil
        )) { error in
            XCTAssertTrue(String(describing: error).contains("context authority"))
        }
    }

    func testAdoptRecommendationContextAuthorityAppliesTheDraftCap() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = CandidateCatalog.Row(
            modelID: fixture.targetModelID,
            modelRevision: String(repeating: "1", count: 40),
            modelSHA256: fixture.artifactSHA256,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let undrafted = AutotuneRecommendHardware(
            machine: nil,
            chip: "",
            memoryGB: 16,
            bandwidthTier: .c,
            osVersion: "",
            binaryVersion: "",
            diversificationID: "",
            hardwareIdentityHash: ""
        ).recommendedMaxContext(
            modelID: row.modelID,
            verifiedConfigJSONData: artifact.configJSONData,
            verifiedConfigSHA256: artifact.configSHA256,
            catalogMinRAMGB: row.minRAMGB,
            draftModel: nil
        )
        let draftCap = ProviderCapacity.draftContextCap(forPhysicalMemoryGB: 16)
        XCTAssertGreaterThan(undrafted, draftCap, "precondition: the draft term binds on this fixture")

        func validate(maxContext: Int, draftModel: String?) throws {
            try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
                recommendation: Self.parsedAdoption(fixture: fixture, maxContext: maxContext, hardwareMemoryGB: 16),
                row: row,
                artifact: artifact,
                draftModel: draftModel
            )
        }
        XCTAssertNoThrow(try validate(maxContext: undrafted, draftModel: nil))
        XCTAssertNoThrow(try validate(maxContext: draftCap, draftModel: "d"))
        XCTAssertThrowsError(
            try validate(maxContext: undrafted, draftModel: "d"),
            "a recommendation above the draft cap would stop serve from starting"
        )
    }

    /// #1689 M1: serve refuses more than one slot with a draft model, so an
    /// adoption must refuse a multi-slot recommendation where the context
    /// check refuses an oversized context, before anything is written.
    func testAdoptRecommendationRefusesMultipleSlotsWhenTheAdoptingConfigHasADraftModel() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        // A model whose declared maximum (8,192) is already below the 256 GB
        // draft cap, so only the slot term can make serve refuse the result.
        try Data("""
        {
          "max_position_embeddings": 8192,
          "hidden_size": 128,
          "num_attention_heads": 4,
          "num_key_value_heads": 1,
          "num_hidden_layers": 1
        }
        """.utf8).write(to: fixture.artifact.appendingPathComponent("config.json"))
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = fixture.catalogRow(modelID: fixture.targetModelID)
        let context = AutotuneRecommendHardware(
            machine: nil,
            chip: "Apple M4 Max",
            memoryGB: 256,
            bandwidthTier: .c,
            osVersion: "",
            binaryVersion: "",
            diversificationID: "",
            hardwareIdentityHash: ""
        ).recommendedMaxContext(
            modelID: row.modelID,
            verifiedConfigJSONData: artifact.configJSONData,
            verifiedConfigSHA256: artifact.configSHA256,
            catalogMinRAMGB: row.minRAMGB,
            draftModel: "d"
        )
        XCTAssertLessThanOrEqual(context, 8_192, "precondition: the model bound is at or below the draft cap")

        func validate(maxBatch: Int) throws {
            try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
                recommendation: Self.parsedAdoption(fixture: fixture, maxContext: context, hardwareMemoryGB: 256, maxBatch: maxBatch),
                row: row,
                artifact: artifact,
                draftModel: "d"
            )
        }
        XCTAssertThrowsError(try validate(maxBatch: 8), "eight slots with a draft model: serve would exit draft_model_capacity_shortfall") { error in
            XCTAssertTrue(String(describing: error).contains("draft_model_capacity_shortfall"), "\(error)")
        }
        XCTAssertNoThrow(try validate(maxBatch: 1))

        // The accepted one-slot recommendation, written to a config with the
        // draft model, is one serve starts with.
        try "model: old-model\ndraft_model: d\n".write(to: fixture.config, atomically: true, encoding: .utf8)
        _ = try ConfigApplier(configPath: fixture.config).apply(
            recommendation: Self.parsedAdoption(fixture: fixture, maxContext: context, hardwareMemoryGB: 256, maxBatch: 1).core,
            now: Date(),
            physicalMemoryGB: 256
        )
        var applied = try ConfigLoader.load(cli: CLIOverrides(configPath: fixture.config.path), environment: [:])
        XCTAssertEqual(applied.maxConcurrencyOverride, 1)
        XCTAssertNoThrow(try ServeCommand.runSpecDecodeCapacityPreflight(&applied, physicalMemoryGB: 256))
    }

    /// SPEC-023-R018 item 9: a signed recommendation whose context and slot
    /// count jointly exceed the memory envelope is refused, not rewritten;
    /// one at or below the memory-fit slot cap at its context is accepted.
    func testAdoptRecommendationRefusesSlotsThatDoNotFitMemoryAtTheSignedContext() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let geometry = try XCTUnwrap(AutotuneRecommendTests.signedCandidateConfigGeometry["z-ai/glm-4.5-air"])
        try Data(geometry.json.utf8).write(to: fixture.artifact.appendingPathComponent("config.json"))
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = fixture.catalogRow(modelID: fixture.targetModelID, minRAMGB: 80)
        func validate(maxBatch: Int) throws {
            try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
                recommendation: Self.parsedAdoption(fixture: fixture, maxContext: 131_072, hardwareMemoryGB: 256, maxBatch: maxBatch),
                row: row,
                artifact: artifact,
                draftModel: nil
            )
        }
        XCTAssertNoThrow(try validate(maxBatch: 5))
        XCTAssertNoThrow(try validate(maxBatch: 1))
        for oversized in [6, 8] {
            XCTAssertThrowsError(try validate(maxBatch: oversized), "\(oversized) slots of 131,072 tokens exceed 256 GB") { error in
                XCTAssertTrue(String(describing: error).contains("memory-fit"), "\(error)")
            }
        }
    }

    /// Without readable KV geometry the memory fit is unknown; a signed
    /// recommendation may then carry at most the rows `autotune --recommend`
    /// plans for it (#2548 item 11): 8 when the catalog min_ram_gb leaves KV
    /// room on this Mac, else the chip/RAM tier constant.
    func testAdoptRecommendationWithUnknownGeometryAcceptsAtMostThePlannedRows() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        try Data(#"{"max_position_embeddings": 8192}"#.utf8).write(to: fixture.artifact.appendingPathComponent("config.json"))
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        func validate(maxBatch: Int, minRAMGB: Int) throws {
            try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
                recommendation: Self.parsedAdoption(fixture: fixture, maxContext: 8_192, hardwareMemoryGB: 64, maxBatch: maxBatch),
                row: fixture.catalogRow(modelID: fixture.targetModelID, minRAMGB: minRAMGB),
                artifact: artifact,
                draftModel: nil
            )
        }
        // Apple M4 Max with 64 GB, a 1 GB catalog row: KV room, 8 rows.
        XCTAssertNoThrow(try validate(maxBatch: 8, minRAMGB: 1))
        XCTAssertThrowsError(try validate(maxBatch: 9, minRAMGB: 1)) { error in
            XCTAssertTrue(String(describing: error).contains("unknown-geometry row cap 8"), "\(error)")
        }
        // A 64 GB catalog row leaves no KV room: the tier constant 2 stands.
        XCTAssertThrowsError(try validate(maxBatch: 3, minRAMGB: 64)) { error in
            XCTAssertTrue(String(describing: error).contains("unknown-geometry row cap 2"), "\(error)")
        }
    }

    func testAdoptRecommendationRefusesMultipleSlotsWithADraftModelBeforeAnyWriteOrSwap() async throws {
        let socketPath = try makeSocketPath()
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        try Data((try String(contentsOf: fixture.config) + "\ndraft_model: d\n").utf8).write(to: fixture.config)
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(of: #""max_concurrency_override": 1"#, with: #""max_concurrency_override": 8"#)
        }
        let before = try String(contentsOf: fixture.config)
        let runtime = makeRuntime(
            modelID: "old-model",
            targetAuthority: fixture.targetAuthority
        ) { target in (target, fixture.artifactSHA256) }
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: runtime,
            supportedModels: ["old-model", "new-model"]
        )
        try await server.start()
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])

        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        let events = try decodeAdoptionEvents(capture.stdout)
        XCTAssertFalse(events.contains { $0.type == "accepted" }, "refused before the runtime is asked to prepare")
        let terminal = try XCTUnwrap(events.last)
        XCTAssertEqual(terminal.type, "failed")
        XCTAssertEqual(terminal.reason, "draft_model_capacity_shortfall")
        XCTAssertEqual(try String(contentsOf: fixture.config), before)
        let backups = try FileManager.default.contentsOfDirectory(atPath: fixture.dir.path).filter { $0.contains(".bak-") }
        XCTAssertEqual(backups, [], "nothing written, not even a backup")
        let loadedModelID = await runtime.loadedModelID
        XCTAssertEqual(loadedModelID, "old-model")
    }

    func testAdoptRecommendationContextAuthorityAcceptsCalibratedLowerContext() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = fixture.catalogRow(modelID: fixture.targetModelID)
        let calibrated = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 8_000,
            hardwareMemoryGB: 64,
            contextCalibration: Self.contextCalibration(recommendedContext: 8_000)
        )

        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: calibrated,
            row: row,
            artifact: artifact,
            draftModel: nil
        ))
    }

    func testAdoptRecommendationContextAuthorityRejectsCalibratedContextMismatch() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = fixture.catalogRow(modelID: fixture.targetModelID)
        let mismatch = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 9_000,
            hardwareMemoryGB: 64,
            contextCalibration: Self.contextCalibration(recommendedContext: 8_000)
        )

        XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: mismatch,
            row: row,
            artifact: artifact,
            draftModel: nil
        )) { error in
            XCTAssertTrue(String(describing: error).contains("context"))
        }
    }

    /// SPEC-023-R018 item 9 (v0.22.50): tier-1 Inkling writer (plain and
    /// `--calibrate-concurrency`) and `adopt-recommendation` share one
    /// paged-plan context rule (46,319 on 32 GB), rejecting the unpaged
    /// item 1–8 value (54,319) and oversized slot counts.
    func testAdoptRecommendationAcceptsTierOneInklingPagedContextForPlainAndCalibratedConcurrency() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "thinkingmachines/inkling-2-mini",
            catalogModelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp"
        )
        try Data(AutotuneRecommendTests.inklingPagedLayoutJSON.utf8)
            .write(to: fixture.artifact.appendingPathComponent("config.json"))
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: fixture.artifact)
        let inklingBytes = try XCTUnwrap(
            AutotuneRecommendTests.signedCandidateArtifactSizeBytes()["thinkingmachines/inkling-2-mini"]
        )
        let artifact = VerifiedModelArtifact(
            modelArgument: fixture.artifact.path,
            sha256: fixture.artifactSHA256,
            sizeBytes: inklingBytes,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
        let row = fixture.catalogRow(modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp", minRAMGB: 28)
        let hardware = AutotuneRecommendHardware(
            machine: nil,
            chip: "Apple M5",
            memoryGB: 32,
            bandwidthTier: .c,
            osVersion: "15.0",
            binaryVersion: "1.8.90",
            diversificationID: "",
            hardwareIdentityHash: ""
        )
        let expectedContext = hardware.recommendedServeContext(
            modelID: row.modelID,
            verifiedConfigJSONData: artifact.configJSONData,
            verifiedConfigSHA256: artifact.configSHA256,
            verifiedArtifactSizeBytes: artifact.sizeBytes,
            catalogMinRAMGB: row.minRAMGB,
            draftModel: nil as String?
        )
        XCTAssertEqual(expectedContext, 46_319)

        // Plain tier-1 Inkling recommendation (2 x 46,319).
        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: Self.parsedAdoption(
                fixture: fixture,
                maxContext: expectedContext,
                hardwareMemoryGB: 32,
                maxBatch: 2,
                hardwareChip: "Apple M5"
            ),
            row: row,
            artifact: artifact,
            draftModel: nil
        ))

        // `--calibrate-concurrency` on tier-1 Inkling (1 x 46,319).
        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: Self.parsedAdoption(
                fixture: fixture,
                maxContext: expectedContext,
                hardwareMemoryGB: 32,
                maxBatch: 1,
                hardwareChip: "Apple M5"
            ),
            row: row,
            artifact: artifact,
            draftModel: nil
        ))

        // Unpaged item 1-8 context (54,319) and inflated context are rejected.
        for badContext in [54_319, 120_000] {
            XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
                recommendation: Self.parsedAdoption(
                    fixture: fixture,
                    maxContext: badContext,
                    hardwareMemoryGB: 32,
                    maxBatch: 1,
                    hardwareChip: "Apple M5"
                ),
                row: row,
                artifact: artifact,
                draftModel: nil
            )) { error in
                XCTAssertTrue(String(describing: error).contains("context"), "\(error)")
            }
        }

        // More than the 2 paged slots that fit 32 GB is rejected.
        XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validateSignedContextAuthority(
            recommendation: Self.parsedAdoption(
                fixture: fixture,
                maxContext: expectedContext,
                hardwareMemoryGB: 32,
                maxBatch: 3,
                hardwareChip: "Apple M5"
            ),
            row: row,
            artifact: artifact,
            draftModel: nil
        )) { error in
            XCTAssertTrue(String(describing: error).contains("memory-fit"), "\(error)")
        }
    }

    func testAdoptRecommendationSignedCatalogBindingAcceptsAliasModelID() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "qwen3-8b",
            catalogModelID: "mlx-community/Qwen3-8B-4bit"
        )
        let row = fixture.catalogRow(modelID: fixture.catalogModelID)
        let recommendation = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 32_768,
            hardwareMemoryGB: 64
        )

        XCTAssertNoThrow(try ModelsAdoptRecommendationCommand.validateSignedCatalogBinding(
            recommendation: recommendation,
            catalogKey: fixture.targetModelID,
            row: row
        ))
    }

    func testAdoptRecommendationSignedCatalogBindingRejectsMismatchedModelID() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "qwen3-8b",
            catalogModelID: "mlx-community/Qwen3-8B-4bit"
        )
        let row = fixture.catalogRow(modelID: "mlx-community/Other-8B-4bit")
        let recommendation = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 32_768,
            hardwareMemoryGB: 64
        )

        XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validateSignedCatalogBinding(
            recommendation: recommendation,
            catalogKey: fixture.targetModelID,
            row: row
        )) { error in
            XCTAssertTrue(String(describing: error).contains("current signed catalog inputs"))
        }
    }

    func testAdoptRecommendationRAMFitUsesArtifactModelIDWhenSignedRowIsBypassed() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "meta-llama/llama-3.1-8b-instruct",
            catalogModelID: "mlx-community/Meta-Llama-3.1-8B-Instruct-4bit"
        )
        let recommendation = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 4_000,
            hardwareMemoryGB: 16
        )

        XCTAssertEqual(
            ModelsAdoptRecommendationCommand.evaluateAdoptionRAMFit(
                recommendation: recommendation,
                signedCatalogRow: nil,
                ramGB: 16
            ),
            .fits
        )
        XCTAssertEqual(
            ModelFit.evaluate(modelID: recommendation.targetModelID, ramGB: 16),
            .wontFit(estGB: 16, ramGB: 16)
        )
    }

    func testAdoptRecommendationRAMFitUsesSignedCatalogMemoryFloor() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "meta-llama/llama-3.1-8b-instruct",
            catalogModelID: "mlx-community/Meta-Llama-3.1-8B-Instruct-4bit"
        )
        let recommendation = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 4_000,
            hardwareMemoryGB: 16
        )
        let row = fixture.catalogRow(minRAMGB: 12)

        XCTAssertEqual(
            ModelsAdoptRecommendationCommand.evaluateAdoptionRAMFit(
                recommendation: recommendation,
                signedCatalogRow: row,
                ramGB: 16
            ),
            .fits
        )
    }

    func testAdoptRecommendationRAMFitRejectsSignedCatalogFloorWithoutSafetyHeadroom() throws {
        let fixture = try AdoptionFixture(
            current: "old-model",
            target: "meta-llama/llama-3.1-8b-instruct",
            catalogModelID: "mlx-community/Meta-Llama-3.1-8B-Instruct-fp16"
        )
        let recommendation = Self.parsedAdoption(
            fixture: fixture,
            maxContext: 4_000,
            hardwareMemoryGB: 16
        )
        let row = fixture.catalogRow(minRAMGB: 16)

        XCTAssertEqual(
            ModelsAdoptRecommendationCommand.evaluateAdoptionRAMFit(
                recommendation: recommendation,
                signedCatalogRow: row,
                ramGB: 16
            ),
            .wontFit
        )
    }

    func testAdoptRecommendationRollsBackOwnedConfigWhenSwitchFails() async throws {
        let socketPath = try makeSocketPath()
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let before = try String(contentsOf: fixture.config)
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(
                modelID: "old-model",
                targetAuthority: fixture.targetAuthority
            ) { _ in throw ModelsSubcommandTestError.unexpectedContainerLoader },
            supportedModels: ["old-model", "new-model"]
        )
        try await server.start()
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", socketPath.path,
            "--switch-state-path", makeStatePath().path,
        ])

        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(5))
        let terminal = try XCTUnwrap(decodeAdoptionEvents(capture.stdout).last)
        XCTAssertEqual(terminal.type, "failed")
        XCTAssertEqual(terminal.rollbackState, "rolled_back")
        let post = try String(contentsOf: fixture.config)
        XCTAssertTrue(post.contains("model: old-model\n"))
        XCTAssertTrue(post.contains("max_context_override: 4000\n"))
        XCTAssertTrue(post.contains("coordinator_endpoint: https://coordinator.example"))
        XCTAssertFalse(post.contains("model: new-model\n"))
        XCTAssertFalse(before.isEmpty)
    }

    func testAdoptRecommendationMalformedJSONEmitsTypedTerminalWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let bad = fixture.dir.appendingPathComponent("bad.json")
        try Data(#"{"schema_version":"wrong"}"#.utf8).write(to: bad)
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", bad.path,
            "--ctl-socket-path", try makeSocketPath().path,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        let terminal = try XCTUnwrap(decodeAdoptionEvents(capture.stdout).last)
        XCTAssertEqual(terminal.schemaVersion, "model_adoption_event.v1")
        XCTAssertEqual(terminal.type, "failed")
        XCTAssertEqual(terminal.reason, "invalid_recommendation")
        XCTAssertTrue(try String(contentsOf: fixture.config).contains("model: old-model\n"))
    }

    func testAdoptRecommendationRejectsDuplicateKeysWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let duplicate = try String(contentsOf: fixture.recommendation).replacingOccurrences(
            of: #""warnings": [],"#,
            with: #""warnings": ["blocking"], "warnings": [],"#
        )
        try Data(duplicate.utf8).write(to: fixture.recommendation)
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", try makeSocketPath().path,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        let terminal = try XCTUnwrap(decodeAdoptionEvents(capture.stdout).last)
        XCTAssertEqual(terminal.type, "failed")
        XCTAssertEqual(terminal.reason, "invalid_recommendation")
        XCTAssertTrue(try String(contentsOf: fixture.config).contains("model: old-model\n"))
    }

    func testAdoptRecommendationRejectsBooleanMaxConcurrencyWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(of: #""max_concurrency_override": 1"#, with: #""max_concurrency_override": true"#)
        }

        try await assertAdoptionRejectsInvalidRecommendation(fixture)
    }

    func testAdoptRecommendationRejectsBooleanKVBitsWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(
                of: #""max_concurrency_override": 1"#,
                with: #""kv_bits": true, "max_concurrency_override": 1"#
            )
        }

        try await assertAdoptionRejectsInvalidRecommendation(fixture)
    }

    func testAdoptRecommendationRejectsBooleanMaxContextWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(of: #""max_context_override": 4000"#, with: #""max_context_override": true"#)
        }

        try await assertAdoptionRejectsInvalidRecommendation(fixture)
    }

    func testAdoptRecommendationRejectsMismatchedCatalogKeyWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "qwen3-8b")
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(of: #""model_catalog_key": "qwen3-8b""#, with: #""model_catalog_key": "other-key""#)
        }

        try await assertAdoptionRejectsInvalidRecommendation(fixture)
    }

    func testAdoptRecommendationRejectsEmptyCatalogModelIDWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "qwen3-8b")
        try mutateRecommendationFixture(fixture) {
            $0.replacingOccurrences(
                of: #""model_catalog_model_id": "qwen3-8b""#,
                with: #""model_catalog_model_id": """#
            )
        }

        try await assertAdoptionRejectsInvalidRecommendation(fixture)
    }

    func testAdoptRecommendationRejectsStaleRecommendationWithoutMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let stale = try String(contentsOf: fixture.recommendation).replacingOccurrences(
            of: AdoptionFixture.generatedAt,
            with: "2020-01-01T00:00:00Z"
        )
        try Data(stale.utf8).write(to: fixture.recommendation)
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", try makeSocketPath().path,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertEqual(try XCTUnwrap(decodeAdoptionEvents(capture.stdout).last).reason, "invalid_recommendation")
        XCTAssertTrue(try String(contentsOf: fixture.config).contains("model: old-model\n"))
    }

    func testAdoptionRecoveryRepairsFailedRollbackBeforeCancelCleanup() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        _ = try applier.restoreRecommendationOwnedFields(after, now: Date())
        let journalRoot = fixture.dir.appendingPathComponent("journals", isDirectory: true)
        let journalStore = RecommendationAdoptionJournalStore(root: journalRoot)
        let transactionID = UUID().uuidString.lowercased()
        var record = RecommendationAdoptionJournalRecord(
            transactionID: transactionID,
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        )
        var pendingRecord: RecommendationAdoptionJournalRecord? = record
        XCTAssertFalse(ModelsAdoptRecommendationCommand.persistCancelPending(
            record: &pendingRecord,
            rollback: "rollback_failed",
            journalStore: journalStore
        ))
        record = try XCTUnwrap(pendingRecord)
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "old-model")
        )
        try await server.start()

        try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
            store: journalStore,
            configPath: fixture.config,
            socketPath: socketPath
        )
        await server.stop()

        XCTAssertEqual(try applier.recommendationOwnedFieldValues(), before)
        XCTAssertTrue(try journalStore.records(for: fixture.config).isEmpty)
    }

    func testAdoptionRecoveryDoesNotOverwriteConcurrentLockedConfigMutation() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        _ = try applier.restoreRecommendationOwnedFields(after, now: Date())
        let journalStore = RecommendationAdoptionJournalStore(
            root: fixture.dir.appendingPathComponent("journals", isDirectory: true)
        )
        try journalStore.write(RecommendationAdoptionJournalRecord(
            transactionID: UUID().uuidString.lowercased(),
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        ))
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "old-model")
        )
        try await server.start()

        let lockURL = fixture.config.deletingLastPathComponent()
            .appendingPathComponent(".config.yaml.lock")
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        guard lockFD >= 0 else {
            await server.stop()
            return
        }
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)
        let recovery = Task {
            try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
                store: journalStore,
                configPath: fixture.config,
                socketPath: socketPath
            )
        }

        // Give the old implementation enough time to take its stale snapshot
        // before blocking only for restore. The fixed implementation blocks
        // before both snapshot and restore.
        try await Task.sleep(nanoseconds: 150_000_000)
        let concurrentText = try String(contentsOf: fixture.config)
            .replacingOccurrences(of: "model: new-model", with: "model: concurrent-model")
        try Data(concurrentText.utf8).write(to: fixture.config, options: .atomic)
        XCTAssertEqual(flock(lockFD, LOCK_UN), 0)
        _ = close(lockFD)

        do {
            try await recovery.value
            XCTFail("Expected recovery to reject the concurrent config state")
        } catch let error as RecommendationAdoptionJournalError {
            XCTAssertEqual(error, .invalidJournal)
        }
        await server.stop()

        XCTAssertEqual(try applier.recommendationOwnedFieldValues()["model"], "concurrent-model")
        XCTAssertEqual(try journalStore.records(for: fixture.config).count, 1)
    }

    func testAdoptionRecoveryRestoresPreRepairConfigWhenRuntimeFenceIsLost() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        _ = try applier.restoreRecommendationOwnedFields(after, now: Date())
        let journalStore = RecommendationAdoptionJournalStore(
            root: fixture.dir.appendingPathComponent("journals", isDirectory: true)
        )
        try journalStore.write(RecommendationAdoptionJournalRecord(
            transactionID: UUID().uuidString.lowercased(),
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        ))
        var claimCount = 0

        do {
            try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
                store: journalStore,
                configPath: fixture.config,
                socketPath: try makeSocketPath(),
                recoveryClaim: { _, _, _, _ in
                    claimCount += 1
                    return (
                        currentModelID: claimCount < 3 ? "old-model" : "manual-model",
                        runtimeState: .ready
                    )
                }
            )
            XCTFail("Expected recovery to reject a lost runtime fence")
        } catch let error as RecommendationAdoptionJournalError {
            XCTAssertEqual(error, .invalidJournal)
        }

        XCTAssertEqual(claimCount, 3)
        XCTAssertEqual(try applier.recommendationOwnedFieldValues(), after)
        XCTAssertEqual(try journalStore.records(for: fixture.config).count, 1)
    }

    func testRecommendationAdoptionLockSerializesSameConfigUntilOwnerFinishes() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let lockRoot = fixture.dir.appendingPathComponent("locks", isDirectory: true)
        let first = try RecommendationAdoptionLock.acquire(configPath: fixture.config, root: lockRoot)

        XCTAssertThrowsError(
            try RecommendationAdoptionLock.acquire(configPath: fixture.config, root: lockRoot)
        ) { error in
            XCTAssertEqual(error as? RecommendationAdoptionJournalError, .busy)
        }
        withExtendedLifetime(first) {}
    }

    func testRecommendationAdoptionLockCanonicalizesSymlinkAliases() throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let alias = fixture.dir.appendingPathComponent("config-link.yaml")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.config)
        let lockRoot = fixture.dir.appendingPathComponent("locks", isDirectory: true)
        let first = try RecommendationAdoptionLock.acquire(configPath: fixture.config, root: lockRoot)

        XCTAssertThrowsError(
            try RecommendationAdoptionLock.acquire(configPath: alias, root: lockRoot)
        ) { error in
            XCTAssertEqual(error as? RecommendationAdoptionJournalError, .busy)
        }
        withExtendedLifetime(first) {}
    }

    func testAdoptionRecoveryRejectsTargetRuntimeWithoutDurableCommitMarker() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        _ = try applier.restoreRecommendationOwnedFields(after, now: Date())
        let journalStore = RecommendationAdoptionJournalStore(
            root: fixture.dir.appendingPathComponent("journals", isDirectory: true)
        )
        try journalStore.write(RecommendationAdoptionJournalRecord(
            transactionID: UUID().uuidString.lowercased(),
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        ))
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "new-model")
        )
        try await server.start()

        do {
            try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
                store: journalStore,
                configPath: fixture.config,
                socketPath: socketPath
            )
            XCTFail("Expected recovery to reject an uncommitted target runtime")
        } catch let error as RecommendationAdoptionJournalError {
            XCTAssertEqual(error, .invalidJournal)
        }
        await server.stop()

        XCTAssertEqual(try applier.recommendationOwnedFieldValues(), after)
        XCTAssertEqual(try journalStore.records(for: fixture.config).count, 1)
    }

    func testAdoptionRecoveryFinishesDurablyCommittedTargetConfig() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        let journalStore = RecommendationAdoptionJournalStore(
            root: fixture.dir.appendingPathComponent("journals", isDirectory: true)
        )
        var record = RecommendationAdoptionJournalRecord(
            transactionID: UUID().uuidString.lowercased(),
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        )
        record.phase = .runtimeCommitted
        record.runtimeCommitObserved = true
        try journalStore.write(record)
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "new-model")
        )
        try await server.start()

        try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
            store: journalStore,
            configPath: fixture.config,
            socketPath: socketPath
        )
        await server.stop()

        XCTAssertEqual(try applier.recommendationOwnedFieldValues(), after)
        XCTAssertTrue(try journalStore.records(for: fixture.config).isEmpty)
    }

    func testAdoptionRecoveryFinishesIssuedSwitchWhenTargetRuntimeCommitted() async throws {
        let fixture = try AdoptionFixture(current: "old-model", target: "new-model")
        let applier = ConfigApplier(configPath: fixture.config)
        let before = try applier.recommendationOwnedFieldValues()
        var after = before
        after["model"] = "new-model"
        let journalStore = RecommendationAdoptionJournalStore(
            root: fixture.dir.appendingPathComponent("journals", isDirectory: true)
        )
        var record = RecommendationAdoptionJournalRecord(
            transactionID: UUID().uuidString.lowercased(),
            fromModelID: "old-model",
            targetModelID: "new-model",
            recommendationSHA256: String(repeating: "a", count: 64),
            configPath: fixture.config.standardizedFileURL.path,
            preApplyConfigSHA256: String(repeating: "b", count: 64),
            postApplyConfigSHA256: String(repeating: "c", count: 64),
            redactedBackupPath: "redacted",
            recommendationOwnedFieldsBefore: before,
            recommendationOwnedFieldsAfter: after,
            now: Date()
        )
        record.phase = .switchIssued
        try journalStore.write(record)
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "new-model")
        )
        try await server.start()

        try await ModelsAdoptRecommendationCommand.recoverPendingTransactions(
            store: journalStore,
            configPath: fixture.config,
            socketPath: socketPath
        )
        await server.stop()

        XCTAssertEqual(try applier.recommendationOwnedFieldValues(), after)
        XCTAssertTrue(try journalStore.records(for: fixture.config).isEmpty)
    }

    func testModelsBrowseJSONArgumentFailureEmitsCatalogError() async throws {
        let command = try ModelsBrowseCommand.parse(["--json", "--limit", "0"])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        let line = try XCTUnwrap(capture.stdout.split(whereSeparator: \.isNewline).first)
        let error = try JSONDecoder().decode(ModelCatalogErrorWire.self, from: Data(line.utf8))
        XCTAssertEqual(error.schemaVersion, "model_catalog_error.v1")
        XCTAssertEqual(error.code, "invalid_argument")
    }

    func testServerSideRejectsSwitchWhenNotInSupportedModels() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "A"),
            supportedModels: ["A", "B"]
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.switchRequest(targetModelID: "C", requestedAtMs: nowMs()))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        XCTAssertEqual(
            response,
            .switchAck(accepted: false, reason: .notInSupportedModels, currentTarget: nil, secondsRemaining: nil)
        )
    }

    func testModelsSwitchConcurrentRejection() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "old-model") { target in
            try await Task.sleep(nanoseconds: 300_000_000)
            return (target, "hash")
        }
        let server = ControlSocketServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()

        let first = try await ControlSocketClient.connect(socketPath: socketPath)
        try await first.send(.statusRequest)
        _ = try await first.receive(timeout: 1)
        try await first.send(.switchRequest(targetModelID: "slow-model", requestedAtMs: nowMs()))
        _ = try await first.receive(timeout: 1)
        _ = try await first.receive(timeout: 1)

        let command = try ModelsSwitchCommand.parse([
            "other-model",
            "--supported-models", "old-model,slow-model,other-model",
            "--model", "old-model",
            "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput {
            try await command.run()
        }

        await first.close()
        await server.stop()

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(3))
        XCTAssertTrue(capture.stderr.contains("provider is already loading slow-model"))
    }

    private func makeSocketPath() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-\(getpid())-\(Int.random(in: 0 ... 999_999))")
        return dir.appendingPathComponent("ctl.sock")
    }

    private func makeStatePath() -> URL {
        URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-state-\(getpid())-\(Int.random(in: 0 ... 999_999))")
            .appendingPathComponent("last-switch.ts")
    }

    private func makeRuntime(
        modelID: String?,
        targetAuthority: (modelID: String, authority: ModelRuntimeTargetAuthority)? = nil,
        loader: @escaping @Sendable (String) async throws -> (String, String?) = { target in (target, "hash") }
    ) -> ModelRuntime {
        ModelRuntime(
            modelID: modelID,
            warmSwapEnabled: true,
            targetAuthorities: targetAuthority.map { [$0.modelID: $0.authority] } ?? [:],
            authorizedSwitchModelIDs: targetAuthority.map { [$0.modelID] } ?? [],
            loader: { _ in throw ModelsSubcommandTestError.unexpectedContainerLoader },
            testLoader: loader
        )
    }

    private func makeProviderStatus(modelID: String?, modelHash: String?) -> ProviderStatus {
        ProviderStatus(
            modelID: modelID,
            modelLoaded: modelID != nil,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1),
            modelHash: modelHash
        )
    }

    private func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private func decodeAdoptionEvents(_ stdout: String) throws -> [ModelAdoptionEventWire] {
        try stdout.split(whereSeparator: \.isNewline).compactMap {
            let data = Data($0.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["schema_version"] as? String == "model_adoption_event.v1" else {
                return nil
            }
            return try JSONDecoder().decode(ModelAdoptionEventWire.self, from: data)
        }
    }

    private func decodePreparationEvents(_ stdout: String) throws -> [ModelPreparationTransactionEvent] {
        var lines = stdout.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" {
            lines.removeLast()
        }
        return try lines.map {
            guard !$0.isEmpty else {
                throw ModelsSubcommandTestError.unexpectedContainerLoader
            }
            let data = Data($0.utf8)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["schema"] as? String == "model_catalog_transaction_event.v1" else {
                throw ModelsSubcommandTestError.unexpectedContainerLoader
            }
            return try JSONDecoder().decode(ModelPreparationTransactionEvent.self, from: data)
        }
    }

    private func withPrepareStaticInputs<T>(
        _ inputs: AutotuneStaticInputs,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let original = Build1LaneAArtifactAuthorityResolver.makeStaticInputs
        Build1LaneAArtifactAuthorityResolver.makeStaticInputs = { _ in inputs }
        defer { Build1LaneAArtifactAuthorityResolver.makeStaticInputs = original }
        return try await body()
    }

    private func withPrivatePrepareAuthority<T>(
        _ loader: @escaping @Sendable (URL, URL) throws -> Build1LaneAArtifactAuthority,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let original = ModelsPrepareCommand.loadPrivateAuthority
        ModelsPrepareCommand.loadPrivateAuthority = loader
        defer { ModelsPrepareCommand.loadPrivateAuthority = original }
        return try await body()
    }

    private func withPrepareResolver<T>(
        _ resolver: CachedModelArtifactResolver,
        diskProbe: (@Sendable (URL) throws -> Build1LaneADiskProbe)? = nil,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let original = Build1LaneAArtifactStager.makeStager
        Build1LaneAArtifactStager.makeStager = { _, deadline, reauthorize in
            Build1LaneAArtifactStager(
                resolver: resolver,
                reauthorize: reauthorize,
                diskProbe: diskProbe ?? { try Build1LaneAArtifactStager.systemDiskProbe($0) },
                deadline: deadline
            )
        }
        defer { Build1LaneAArtifactStager.makeStager = original }
        return try await body()
    }

    private struct LaneAStagingRoots {
        var hub: URL
        var durable: URL
        var config: URL
    }

    private static func privateInventoryURL(durable: URL) -> URL {
        durable
            .appendingPathComponent(Build1LaneAPreparationRecorder.authorityLeaf, isDirectory: true)
            .appendingPathComponent(ModelPreparationSecureFilesystem.stateLeaf, isDirectory: true)
            .appendingPathComponent(ModelPreparationPrivateStateEnvelope.expectedTargetLeaf(for: .publishedInventory))
    }

    /// Isolated staging (Hugging Face cache) and durable roots plus a YAML
    /// config that points `model_artifact_root` at the durable root, so the
    /// command resolves storage exactly like `serve` would.
    private func makeLaneAStagingRoots() throws -> LaneAStagingRoots {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-lane-a-prepare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let hub = base.appendingPathComponent("hub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: hub,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let durable = base.appendingPathComponent("durable", isDirectory: true)
        let config = base.appendingPathComponent("config.yaml")
        try Data("model_artifact_root: \(durable.path)\n".utf8).write(to: config)
        return LaneAStagingRoots(hub: hub, durable: durable, config: config)
    }

    private static func laneAFakeDownloader(
        payload: String,
        counter: Build1LaneACounter,
        revision: String = Build1LaneAPrepareProfile.artifactRevision
    ) -> HuggingFaceSnapshotDownloader {
        HuggingFaceSnapshotDownloader(
            fetch: { request in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.host, "huggingface.co")
                XCTAssertTrue(url.path.contains(revision), url.path)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data("{\"siblings\":[{\"rfilename\":\"weights.bin\",\"size\":\(payload.utf8.count)}]}".utf8), response)
            },
            download: { request in
                counter.increment()
                let downloaded = FileManager.default.temporaryDirectory
                    .appendingPathComponent("lane-a-prepare-\(UUID().uuidString).bin")
                try Data(payload.utf8).write(to: downloaded)
                let url = try XCTUnwrap(request.url)
                return (downloaded, URLResponse(url: url, mimeType: nil, expectedContentLength: payload.utf8.count, textEncodingName: nil))
            }
        )
    }

    private struct LaneAArtifactFeedFixture {
        var feedBytes: Data
        var sidecarBytes: Data
        var trustedPublicKeys: [String: String]
        var laneAArtifactSizeBytes: Int
    }

    private static func laneAArtifactFeedFixture(
        laneAArtifactID: String = Build1LaneAPrepareProfile.artifactID,
        laneAArtifactSizeBytes: Int = 2_345_678_901
    ) throws -> LaneAArtifactFeedFixture {
        let candidateBytes = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let catalog = try AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(candidateBytes)
        let generatedAt = try XCTUnwrap(ArtifactFeed.rawGeneratedAt(in: candidateBytes))
        let catalogSHA256 = AutotuneStaticInputs.candidateCatalogSHA256(bytes: candidateBytes)
        var models: [String: Any] = [:]
        for key in catalog.rows.keys.sorted() {
            let row = catalog.rows[key]!
            if row.runtimeStatus == "blocked" {
                continue
            }
            let modelSHA256 = try XCTUnwrap(row.modelSHA256)
            let artifactID = key == Build1LaneAPrepareProfile.catalogKey ? laneAArtifactID : Build1LaneAPrepareProfile.artifactID
            let sizeBytes = key == Build1LaneAPrepareProfile.catalogKey ? laneAArtifactSizeBytes : 1
            models[key] = [
                "rate_class": "class-3b",
                "primary_artifact_id": artifactID,
                "artifacts": [
                    artifactID: [
                        "runtime_format": "mlx_safetensors",
                        "quantization": "4bit",
                        "source_ref": [
                            "kind": "huggingface_revision",
                            "repo_id": row.modelID,
                            "revision": row.modelRevision,
                        ],
                        "hash_algorithm": "macprovider.snapshot-manifest.v1",
                        "hash": modelSHA256,
                        "size_bytes": sizeBytes,
                        "min_ram_gb": row.minRAMGB,
                        "allowed_runtime_sources": [Build1LaneAPrepareProfile.runtimeSource],
                        "verification_status": "verified",
                        "verified_at": "2026-09-02",
                    ],
                ],
            ]
        }
        let feed: [String: Any] = [
            "version": catalog.version,
            "generated_at": generatedAt,
            "policy_version": catalog.policyVersion,
            "source": ArtifactFeed.source,
            "release_id": catalog.version,
            "candidate_catalog_sha256": catalogSHA256,
            "models": models,
        ]
        let feedBytes = try JSONSerialization.data(
            withJSONObject: feed,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let privateKey = Curve25519.Signing.PrivateKey()
        let keyID = AutotuneStaticInputs.bakedCatalogSignerKeyID ?? AutotuneStaticInputs.keyID
        let signature = try privateKey.signature(for: feedBytes).base64EncodedString()
        let sidecarBytes = Data("{\"key_id\":\"\(keyID)\",\"alg\":\"ed25519\",\"signature\":\"\(signature)\"}".utf8)
        var trustedPublicKeys = AutotuneStaticInputs.defaultTrustedPublicKeys
        trustedPublicKeys[keyID] = privateKey.publicKey.rawRepresentation.base64EncodedString()
        return LaneAArtifactFeedFixture(
            feedBytes: feedBytes,
            sidecarBytes: sidecarBytes,
            trustedPublicKeys: trustedPublicKeys,
            laneAArtifactSizeBytes: laneAArtifactSizeBytes
        )
    }

    private static func currentStaticFixtureDate() -> Date {
        let catalog = try! AutotuneStaticInputs.decodeCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        )
        return catalog.generatedAt.addingTimeInterval(3_600)
    }

    private func mutateRecommendationFixture(
        _ fixture: AdoptionFixture,
        _ mutate: (String) -> String
    ) throws {
        let original = try String(contentsOf: fixture.recommendation)
        try Data(mutate(original).utf8).write(to: fixture.recommendation)
    }

    private func assertAdoptionRejectsInvalidRecommendation(
        _ fixture: AdoptionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let command = try ModelsAdoptRecommendationCommand.parse([
            "--json",
            "--config", fixture.config.path,
            "--recommendation-json", fixture.recommendation.path,
            "--ctl-socket-path", try makeSocketPath().path,
        ])

        let capture = await captureOutput { try await command.run() }

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2), file: file, line: line)
        let terminal = try XCTUnwrap(decodeAdoptionEvents(capture.stdout).last, file: file, line: line)
        XCTAssertEqual(terminal.type, "failed", file: file, line: line)
        XCTAssertEqual(terminal.reason, "invalid_recommendation", file: file, line: line)
        XCTAssertTrue(try String(contentsOf: fixture.config).contains("model: old-model\n"), file: file, line: line)
    }

    /// #1689 F7: adoption checks the signed context, slots, and draft terms
    /// against the bytes where they are, and only then adopts them into the
    /// durable store: an over-cap recommendation leaves the store untouched.
    func testAdoptionValidatesSignedSlotsBeforeAdoptingHFBytes() throws {
        let root = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-adopt-order-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let durableRoot = root.appendingPathComponent("durable", isDirectory: true)
        let resolver = CachedModelArtifactResolver(hubRoot: root.appendingPathComponent("hub", isDirectory: true), durableRoot: durableRoot)
        let modelID = "namespace/big-kv"
        let revision = String(repeating: "1", count: 40)
        let snapshot = resolver.snapshotURL(modelID: modelID, revision: revision)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("""
        {
          "max_position_embeddings": 32768,
          "hidden_size": 8192,
          "num_attention_heads": 64,
          "num_key_value_heads": 8,
          "num_hidden_layers": 80
        }
        """.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: snapshot)
        let row = CandidateCatalog.Row(
            modelID: modelID,
            modelRevision: revision,
            modelSHA256: sha,
            minRAMGB: 1,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: snapshot)
        let context = AutotuneRecommendHardware(
            machine: nil,
            chip: "Apple M4 Max",
            memoryGB: 16,
            bandwidthTier: .c,
            osVersion: "",
            binaryVersion: "",
            diversificationID: "",
            hardwareIdentityHash: ""
        ).recommendedMaxContext(
            modelID: modelID,
            verifiedConfigJSONData: inspection.configJSONData,
            verifiedConfigSHA256: inspection.configSHA256,
            verifiedArtifactSizeBytes: inspection.sizeBytes,
            catalogMinRAMGB: row.minRAMGB,
            draftModel: nil
        )
        func recommendation(maxBatch: Int) -> ParsedRecommendationAdoption {
            ParsedRecommendationAdoption(
                targetModelID: modelID,
                core: RecommendationCore(
                    model: modelID,
                    targetContext: context,
                    knobs: WinningKnobs(kvBits: nil, maxBatch: maxBatch, maxContext: context),
                    tpsMedian: 0,
                    ttftP95MS: 0,
                    replicates: 0,
                    modelArtifactPath: snapshot.path,
                    modelArtifactSHA256: sha,
                    modelCatalogKey: modelID,
                    modelCatalogModelID: modelID,
                    modelCatalogRevision: revision,
                    modelCatalogSHA256: sha,
                    modelCatalogVersion: "test-catalog",
                    modelCatalogHash: String(repeating: "2", count: 64)
                ),
                contextCalibration: nil,
                donorMode: false,
                draftModel: nil,
                draftModelArtifactSHA256: nil,
                warnings: [],
                recommendationSHA256: String(repeating: "3", count: 64),
                rateCardVersion: "test-catalog",
                demandRankVersion: "test-catalog",
                candidateCatalogVersion: "test-catalog",
                hardwareChip: "Apple M4 Max",
                hardwareMemoryGB: 16,
                hardwareBinaryVersion: "1.8.90"
            )
        }

        XCTAssertThrowsError(try ModelsAdoptRecommendationCommand.validatedAdoptionArtifact(
            recommendation: recommendation(maxBatch: 8), row: row, resolver: resolver, draftModel: nil
        )) { error in
            XCTAssertTrue(String(describing: error).contains("memory-fit cap"), "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: durableRoot.path), "a refused adoption never populates the durable store")

        let adopted = try ModelsAdoptRecommendationCommand.validatedAdoptionArtifact(
            recommendation: recommendation(maxBatch: 1), row: row, resolver: resolver, draftModel: nil
        )
        XCTAssertTrue(adopted.modelArgument.hasPrefix(durableRoot.standardizedFileURL.path), adopted.modelArgument)
    }

    private static func parsedAdoption(
        fixture: AdoptionFixture,
        maxContext: Int,
        hardwareMemoryGB: Int,
        contextCalibration: AutotuneContextCalibrationResult? = nil,
        maxBatch: Int = 1,
        hardwareChip: String = "Apple M4 Max"
    ) -> ParsedRecommendationAdoption {
        ParsedRecommendationAdoption(
            targetModelID: fixture.targetModelID,
            core: RecommendationCore(
                model: fixture.targetModelID,
                targetContext: maxContext,
                knobs: WinningKnobs(kvBits: nil, maxBatch: maxBatch, maxContext: maxContext),
                tpsMedian: 0,
                ttftP95MS: 0,
                replicates: 0,
                modelArtifactPath: fixture.artifact.path,
                modelArtifactSHA256: fixture.artifactSHA256,
                modelCatalogKey: fixture.targetModelID,
                modelCatalogModelID: fixture.catalogModelID,
                modelCatalogRevision: String(repeating: "1", count: 40),
                modelCatalogSHA256: fixture.artifactSHA256,
                modelCatalogVersion: "test-catalog",
                modelCatalogHash: String(repeating: "2", count: 64)
            ),
            contextCalibration: contextCalibration,
            donorMode: false,
            draftModel: nil,
            draftModelArtifactSHA256: nil,
            warnings: [],
            recommendationSHA256: String(repeating: "3", count: 64),
            rateCardVersion: "test-catalog",
            demandRankVersion: "test-catalog",
            candidateCatalogVersion: "test-catalog",
            hardwareChip: hardwareChip,
            hardwareMemoryGB: hardwareMemoryGB,
            hardwareBinaryVersion: "1.8.90"
        )
    }

    private static func contextCalibration(recommendedContext: Int) -> AutotuneContextCalibrationResult {
        AutotuneContextCalibrationResult(
            recommendedContext: recommendedContext,
            safeUpperBound: 32_000,
            minimumContext: 4_000,
            ttftCeilingMS: 8_000,
            quantum: 1_000,
            measurements: [
                AutotuneContextCalibrationMeasurement(
                    contextTokens: 4_000,
                    ttftP95MS: 2_000,
                    decodeTPS: 10,
                    replicates: 1,
                    passed: true
                ),
                AutotuneContextCalibrationMeasurement(
                    contextTokens: recommendedContext,
                    ttftP95MS: 7_500,
                    decodeTPS: 10,
                    replicates: 3,
                    passed: true
                ),
            ]
        )
    }
}

private enum ModelsSubcommandTestError: Error {
    case unexpectedContainerLoader
}

private struct AdoptionFixture {
    static let generatedAt = ISO8601DateFormatter().string(from: Date())

    let dir: URL
    let config: URL
    let recommendation: URL
    let artifact: URL
    let artifactSHA256: String
    let targetModelID: String
    let catalogModelID: String

    var targetAuthority: (modelID: String, authority: ModelRuntimeTargetAuthority) {
        (
            targetModelID,
            ModelRuntimeTargetAuthority(
                modelArgument: artifact.path,
                artifactSHA256: artifactSHA256,
                catalogRevision: String(repeating: "1", count: 40)
            )
        )
    }

    func catalogRow(modelID: String? = nil, minRAMGB: Int = 1) -> CandidateCatalog.Row {
        CandidateCatalog.Row(
            modelID: modelID ?? catalogModelID,
            modelRevision: String(repeating: "1", count: 40),
            modelSHA256: artifactSHA256,
            minRAMGB: minRAMGB,
            minBandwidthTier: .c,
            benchGate: CandidateCatalog.BenchGate(minSustainedTPS: 1, max4KTTFTMS: 1_000),
            runtimeStatus: "recommendable",
            notes: nil
        )
    }

    init(current: String, target: String, catalogModelID: String? = nil) throws {
        dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpm-adopt-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        artifact = dir.appendingPathComponent("artifact", isDirectory: true)
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        try Data("""
        {
          "max_position_embeddings": 32768,
          "hidden_size": 128,
          "num_attention_heads": 4,
          "num_key_value_heads": 1,
          "num_hidden_layers": 1
        }
        """.utf8).write(to: artifact.appendingPathComponent("config.json"))
        try Data("weights".utf8).write(to: artifact.appendingPathComponent("model.safetensors"))
        artifactSHA256 = try ModelArtifactVerifier.canonicalArtifactHash(directory: artifact)
        let resolvedCatalogModelID = catalogModelID ?? target
        targetModelID = target
        self.catalogModelID = resolvedCatalogModelID
        config = dir.appendingPathComponent("config.yaml")
        try Data("""
        model: \(current)
        supported_models:
          - \(current)
          - \(target)
        max_context_override: 4000
        max_concurrency_override: 1
        coordinator_endpoint: https://coordinator.example
        """.utf8).write(to: config)
        recommendation = dir.appendingPathComponent("recommendation.json")
        try Data("""
        {
          "schema_version": "autotune_recommend.v1",
          "generated_at": "\(Self.generatedAt)",
          "hardware": {
            "chip": "Apple Test",
            "memory_gb": 16,
            "binary_version": "1.8.90"
          },
          "inputs": {
            "rate_card_version": "test-catalog",
            "demand_rank_version": "test-catalog",
            "candidate_catalog_version": "test-catalog"
          },
          "recommended_model": "\(target)",
          "warnings": [],
          "candidates": [
            {"model": "\(target)", "eligible": true}
          ],
          "serve_config": {
            "model": "\(target)",
            "model_artifact_path": "\(artifact.path)",
            "model_artifact_sha256": "\(artifactSHA256)",
            "model_catalog_key": "\(target)",
            "model_catalog_model_id": "\(resolvedCatalogModelID)",
            "model_catalog_revision": "\(String(repeating: "1", count: 40))",
            "model_catalog_sha256": "\(artifactSHA256)",
            "model_catalog_version": "test-catalog",
            "model_catalog_hash": "\(String(repeating: "2", count: 64))",
            "max_context_override": 4000,
            "max_concurrency_override": 1,
            "donor_mode": false
          }
        }
        """.utf8).write(to: recommendation)
    }
}

final class Build1LaneACounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private struct CapturedOutput {
    let stdout: String
    let stderr: String
    let error: Error?
}

// Catalog JSON can exceed a pipe's capacity. File-backed capture avoids blocking
// the command before the test gets a chance to read, and is removed on close.
private func captureOutput(_ body: () async throws -> Void) async -> CapturedOutput {
    guard let output = tmpfile() else {
        return CapturedOutput(stdout: "", stderr: "", error: POSIXError(.ENOSPC))
    }
    defer { fclose(output) }
    guard let diagnostic = tmpfile() else {
        return CapturedOutput(stdout: "", stderr: "", error: POSIXError(.ENOSPC))
    }
    defer { fclose(diagnostic) }
    fflush(stdout)
    fflush(stderr)
    let savedStdout = dup(STDOUT_FILENO)
    let savedStderr = dup(STDERR_FILENO)
    dup2(fileno(output), STDOUT_FILENO)
    dup2(fileno(diagnostic), STDERR_FILENO)

    let error: Error?
    do {
        try await body()
        error = nil
    } catch let caught {
        error = caught
    }

    fflush(stdout)
    fflush(stderr)
    dup2(savedStdout, STDOUT_FILENO)
    dup2(savedStderr, STDERR_FILENO)
    close(savedStdout)
    close(savedStderr)
    lseek(fileno(output), 0, SEEK_SET)
    lseek(fileno(diagnostic), 0, SEEK_SET)
    let stdoutData = FileHandle(fileDescriptor: fileno(output), closeOnDealloc: false).readDataToEndOfFile()
    let stderrData = FileHandle(fileDescriptor: fileno(diagnostic), closeOnDealloc: false).readDataToEndOfFile()
    return CapturedOutput(
        stdout: String(decoding: stdoutData, as: UTF8.self),
        stderr: String(decoding: stderrData, as: UTF8.self),
        error: error
    )
}

// MARK: - models warm check / --save

extension ModelsSubcommandTests {
    func testModelsWarmFlagsBelongToTheirActions() throws {
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["check"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["status", "--save"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["check", "org/second", "--save"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["unload", "org/second", "--context", "8192"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["load", "org/second", "--slots", "\(AppConfig.warmModelSlotsLimit + 1)"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["load", "org/second", "--context", "0"]))
        XCTAssertThrowsError(try ModelsWarmCommand.parse(["load", "org/second", "--json"]))
        XCTAssertNoThrow(try ModelsWarmCommand.parse(["load", "org/second", "--save", "--context", "8192", "--slots", "2"]))
        XCTAssertNoThrow(try ModelsWarmCommand.parse(["check", "org/second", "--json"]))
    }

    /// A load with --save sends the limits and, once serve loaded the model,
    /// writes it to config.yaml; without --save the file is untouched.
    func testModelsWarmLoadSaveWritesConfigOnlyAfterTheLoad() async throws {
        let configURL = try makeWarmConfig("model: main/model\nsupported_models: [main/model, org/second]\n")
        let warmSet = ScriptedWarmSet(load: .loaded)
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "main/model"), warmSet: warmSet)
        try await server.start()

        let plain = try ModelsWarmCommand.parse(["load", "org/second", "--config", configURL.path, "--ctl-socket-path", socketPath.path])
        let plainCapture = await captureOutput { try await plain.run() }
        XCTAssertNil(plainCapture.error)
        XCTAssertEqual(try String(contentsOf: configURL), "model: main/model\nsupported_models: [main/model, org/second]\n")

        let saving = try ModelsWarmCommand.parse([
            "load", "org/second", "--save", "--context", "8192", "--slots", "2",
            "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput { try await saving.run() }
        await server.stop()

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stdout.contains("\"status\":\"loaded\""))
        XCTAssertEqual(warmSet.loads.last?.limits, WarmModelLimits(contextTokens: 8192, slots: 2))
        let loaded = try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:])
        XCTAssertEqual(loaded.warmModels, ["org/second"])
        XCTAssertEqual(loaded.warmModelLimits(for: "org/second"), WarmModelLimits(contextTokens: 8192, slots: 2))
    }

    /// A model serve did not support at start is saved (with
    /// supported_models), and the command says a restart is needed.
    func testModelsWarmLoadSaveOfAModelServeDoesNotSupportAsksForARestart() async throws {
        let configURL = try makeWarmConfig("model: main/model\nsupported_models: [main/model]\n")
        let warmSet = ScriptedWarmSet(load: .unsupportedModel(detail: "not_in_supported_models"))
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "main/model"), warmSet: warmSet)
        try await server.start()
        let command = try ModelsWarmCommand.parse([
            "load", "org/second", "--save", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stderr.contains("Restart the provider to use it."))
        let loaded = try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:])
        XCTAssertEqual(loaded.warmModels, ["org/second"])
        XCTAssertEqual(loaded.supportedModels, ["main/model", "org/second"])
    }

    /// A refused load is never saved, --save or not.
    func testModelsWarmLoadSaveDoesNotSaveARefusedLoad() async throws {
        let original = "model: main/model\nsupported_models: [main/model, org/second]\n"
        let configURL = try makeWarmConfig(original)
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: makeRuntime(modelID: "main/model"),
            warmSet: ScriptedWarmSet(load: .insufficientMemory(detail: "needs 9 GiB")))
        try await server.start()
        let command = try ModelsWarmCommand.parse([
            "load", "org/second", "--save", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertEqual(try String(contentsOf: configURL), original)
    }

    /// A command-buffer budget conflict is reported under its own code, in
    /// the reply line, the refusal and the check summary, and never saved.
    func testModelsWarmLoadReportsACommandBufferBudgetConflictUnderItsOwnCode() async throws {
        let original = "model: main/model\nsupported_models: [main/model, org/second]\n"
        let configURL = try makeWarmConfig(original)
        let socketPath = try makeSocketPath()
        let detail = "command_buffer_budget_conflict model=org/second family=glm5_next wanted_mb=65536 effective_mb=default"
        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: makeRuntime(modelID: "main/model"),
            warmSet: ScriptedWarmSet(load: .commandBufferBudgetConflict(detail: detail)))
        try await server.start()
        let command = try ModelsWarmCommand.parse([
            "load", "org/second", "--save", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput { try await command.run() }
        await server.stop()

        XCTAssertEqual(capture.error as? ExitCode, ExitCode(2))
        XCTAssertTrue(capture.stdout.contains("\"status\":\"command_buffer_budget_conflict\""), capture.stdout)
        XCTAssertTrue(capture.stderr.contains("load refused: command_buffer_budget_conflict"), capture.stderr)
        XCTAssertEqual(try String(contentsOf: configURL), original)
        let summary = ModelsWarmCommand.runtimeCheckSummary(
            WarmSetControlReply(action: "check", status: "command_buffer_budget_conflict", modelID: "org/second", detail: detail, entries: []),
            modelID: "org/second")
        XCTAssertTrue(summary.contains("MLX_MAX_MB_PER_BUFFER"), summary)
    }

    /// With serve not running, --save is the whole change; unload --save
    /// takes the model back out.
    func testModelsWarmSaveWithoutServeWritesConfigAndUnloadRemovesIt() async throws {
        let configURL = try makeWarmConfig("model: main/model\nsupported_models: [main/model, org/second]\n")
        let socketPath = try makeSocketPath()
        let load = try ModelsWarmCommand.parse([
            "load", "org/second", "--save", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let loadCapture = await captureOutput { try await load.run() }
        XCTAssertNil(loadCapture.error)
        XCTAssertTrue(loadCapture.stderr.contains("when the provider starts"))
        XCTAssertEqual(try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:]).warmModels, ["org/second"])

        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: makeRuntime(modelID: "main/model"), warmSet: ScriptedWarmSet(load: .loaded))
        try await server.start()
        let unload = try ModelsWarmCommand.parse([
            "unload", "org/second", "--save", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let unloadCapture = await captureOutput { try await unload.run() }
        await server.stop()
        XCTAssertNil(unloadCapture.error)
        XCTAssertEqual(try ConfigLoader.load(cli: CLIOverrides(configPath: configURL.path), environment: [:]).warmModels, [])
    }

    func testModelsWarmCheckJSONIsOneObjectWithThePlan() throws {
        let plan = AutotuneWarmSetPlan(
            decision: .fits, reason: "fits",
            members: [
                .init(modelID: "main/model", role: "primary", contextTokens: 32_768, slots: 4, bytes: 1),
                .init(modelID: "org/second", role: "member", contextTokens: 16_384, slots: 2, bytes: 2),
            ],
            primaryFit: nil, limitBytes: 3, requiredBytes: 4)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(ModelsWarmCommand.checkJSON(plan, modelID: "org/second").utf8)) as? [String: Any])
        XCTAssertEqual(object["schema_version"] as? String, "models_warm_check.v1")
        XCTAssertEqual(object["model_id"] as? String, "org/second")
        XCTAssertEqual(object["source"] as? String, "estimate")
        XCTAssertEqual(object["estimate"] as? Bool, true)
        XCTAssertEqual(object["decision"] as? String, "fits")
        XCTAssertEqual((object["members"] as? [[String: Any]])?.last?["slots"] as? Int, 2)
        XCTAssertNil(object["primary_fit"])
        XCTAssertEqual(plan.summary(memberModelID: "org/second"),
                       "org/second fits beside main/model: 16384 tokens of context, 2 slots.")
    }

    /// With a provider running, `models warm check` prints that provider's
    /// own decision: here the main model holds more memory than its files
    /// say, so the estimate would say fits and the provider says no.
    func testModelsWarmCheckAsksTheRunningProviderAndPrintsItsDecision() async throws {
        let gib = WarmSetCheckRig.gib
        let rig = try WarmSetCheckRig(limitBytes: 44 * gib, primaryActiveBytes: 40 * gib)
        let configURL = try makeWarmConfig("model: model-a\nsupported_models: [model-a, org/second]\n")
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: makeRuntime(modelID: "model-a"), warmSet: rig.boot)
        try await server.start()
        let json = try ModelsWarmCommand.parse([
            "check", "org/second", "--json", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let jsonCapture = await captureOutput { try await json.run() }
        let text = try ModelsWarmCommand.parse([
            "check", "org/second", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let textCapture = await captureOutput { try await text.run() }
        await server.stop()

        XCTAssertNil(jsonCapture.error)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(jsonCapture.stdout.utf8)) as? [String: Any], jsonCapture.stdout)
        XCTAssertEqual(object["source"] as? String, "running_provider")
        XCTAssertEqual(object["estimate"] as? Bool, false)
        XCTAssertEqual(object["status"] as? String, "insufficient_memory")
        XCTAssertEqual((object["check"] as? [String: Any])?["loaded_resident_bytes"] as? Int, 40 * gib)
        XCTAssertNil(textCapture.error)
        XCTAssertTrue(textCapture.stdout.hasPrefix("The running provider would not load org/second"), textCapture.stdout)
        XCTAssertEqual(rig.loads, 0)
    }

    /// With no provider running, the estimate, labelled as one.
    func testModelsWarmCheckWithoutAProviderPrintsALabelledEstimate() async throws {
        let configURL = try makeWarmConfig(
            "model: main/model\nsupported_models: [main/model, org/second]\nmax_context_override: 8192\nmax_concurrency_override: 2\n")
        let socketPath = try makeSocketPath()
        let command = try ModelsWarmCommand.parse([
            "check", "org/second", "--config", configURL.path, "--ctl-socket-path", socketPath.path,
        ])
        let capture = await captureOutput { try await command.run() }
        XCTAssertNil(capture.error)
        XCTAssertTrue(capture.stdout.hasPrefix(AutotuneWarmSetPlan.estimateLabel), capture.stdout)
    }

    private func makeWarmConfig(_ text: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("warm-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.yaml")
        try Data(text.utf8).write(to: url)
        return url
    }
}

private final class ScriptedWarmSet: WarmSetControl, @unchecked Sendable {
    private let lock = NSLock()
    private let loadOutcome: WarmSetLoadOutcome
    private var recorded: [(modelID: String, limits: WarmModelLimits?)] = []
    var loads: [(modelID: String, limits: WarmModelLimits?)] { lock.lock(); defer { lock.unlock() }; return recorded }

    init(load: WarmSetLoadOutcome) { loadOutcome = load }

    func controlEntries() async -> [WarmSetControlEntry] {
        [WarmSetControlEntry(modelID: "main/model", state: "warm", primary: true, pinned: true, leases: 0, slotsTotal: 4, slotsFree: 4)]
    }

    func check(_ modelID: String, limits: WarmModelLimits?) async -> WarmSetCheckOutcome {
        WarmSetCheckOutcome(status: "fits", detail: nil, report: nil)
    }

    func load(_ modelID: String, limits: WarmModelLimits?) async -> WarmSetLoadOutcome {
        lock.lock(); recorded.append((modelID, limits)); lock.unlock()
        return loadOutcome
    }

    func unload(_ modelID: String) async -> WarmSetUnloadOutcome { .unloaded }
}
