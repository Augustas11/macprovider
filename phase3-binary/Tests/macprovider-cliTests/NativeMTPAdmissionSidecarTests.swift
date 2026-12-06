import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacProviderCLILib

final class NativeMTPAdmissionSidecarTests: XCTestCase {
    func testDeepseekDSparkFamilyUsesEmbeddedGreedyBlockDrafter() {
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "deepseek_v4_dspark_v1"), "checkpoint_mtp")
        XCTAssertNil(NativeMTPAdmissionSidecar.maxNativeActiveRowsBound(familyAdapter: "deepseek_v4_dspark_v1"))
        XCTAssertEqual(NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: "deepseek_v4_dspark_v1"), ["native_mtp_greedy_text_v1"])
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "glm5_next_mtp_v1"), "checkpoint_mtp")
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "qwen3_5_mtp_v1"), "separate_artifact")
    }

    func testValidSidecarReturnsImmutableCapability() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.releaseSidecarData,
            signatureData: fixture.signature(for: fixture.releaseSidecarData),
            snapshotRoot: fixture.snapshot,
            context: fixture.releaseContext,
            trustedKeyring: fixture.trustedKeyring,
            resolvedArtifactAuthority: fixture.releaseAuthority
        )

        XCTAssertEqual(capability.modelID, "mlx-community/Qwen3-MTP")
        XCTAssertEqual(capability.modelRevision, fixture.digests["target.safetensors"])
        XCTAssertEqual(capability.familyAdapter, "qwen3_mtp_v1")
        XCTAssertEqual(capability.maxProposalDepth, 4)
        XCTAssertEqual(capability.targetArtifactSHA256, fixture.digests["target.safetensors"])
        XCTAssertEqual(capability.mtpArtifactSHA256, fixture.digests["mtp.safetensors"])
        XCTAssertEqual(capability.tokenizerSHA256, fixture.digests["tokenizer.json"])
        XCTAssertEqual(capability.mtpManifestSHA256, fixture.digests["mtp-manifest.json"])
        XCTAssertEqual(capability.providerRevision, Self.providerRevision)
        XCTAssertEqual(capability.upstreamMLXSwiftLMRevision, Self.upstreamRevision)
        XCTAssertEqual(capability.qualifiedSlots, 8)
        XCTAssertEqual(capability.maxNativeActiveRows, 8)
        XCTAssertEqual(capability.sourceLayout, "separate_artifact")
        XCTAssertEqual(capability.predictionLayerCount, 4)
        XCTAssertEqual(capability.completeWindowBytesByDepth, [1024, 2048, 4096, 8192, 16384])
        XCTAssertEqual(capability.throughputDeltaPPM, 42_000)
        XCTAssertEqual(capability.maxPromptTokens, 32768)
        XCTAssertEqual(capability.maxCompletionTokens, 1_048_576)
        XCTAssertEqual(capability.spec023ReleaseID, "native-mtp-release-2026-09-28")
        XCTAssertEqual(capability.spec023LiveExecutableCDHash, Self.liveExecutableCDHash)
        XCTAssertEqual(
            capability.evidenceArtifactSHA256,
            Array(repeating: Self.evidenceSHA, count: 7)
        )
        XCTAssertNil(capability.capturedArtifacts)
    }

    func testURLLoaderCapsSidecarAndSignatureBeforeWholeRead() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sidecarURL = fixture.root.appendingPathComponent("native-mtp-admission.json")
        let signatureURL = fixture.root.appendingPathComponent("native-mtp-admission.json.sig")
        try fixture.sidecarData.write(to: sidecarURL)
        try fixture.signatureData.write(to: signatureURL)

        try Data(repeating: UInt8(ascii: "{"), count: NativeMTPAdmissionSidecar.maxSidecarBytes + 1)
            .write(to: sidecarURL)
        XCTAssertEqual(
            try rejectedURLError(sidecarURL: sidecarURL, signatureURL: signatureURL, fixture: fixture),
            .artifactTooLarge("native-mtp-admission.json")
        )

        try fixture.sidecarData.write(to: sidecarURL)
        try Data(repeating: UInt8(ascii: "s"), count: NativeMTPAdmissionSidecar.maxSignatureBytes + 1)
            .write(to: signatureURL)
        XCTAssertEqual(
            try rejectedURLError(sidecarURL: sidecarURL, signatureURL: signatureURL, fixture: fixture),
            .artifactTooLarge("native-mtp-admission.json.sig")
        )
    }

    func testDataLoaderCapsAlreadyMaterializedSidecarAndSignature() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(
                Data(repeating: UInt8(ascii: "{"), count: NativeMTPAdmissionSidecar.maxSidecarBytes + 1),
                signatureData: fixture.signatureData,
                fixture: fixture
            ),
            .artifactTooLarge("native-mtp-admission.json")
        )
        XCTAssertEqual(
            try rejectedError(
                fixture.sidecarData,
                signatureData: Data(repeating: UInt8(ascii: "s"), count: NativeMTPAdmissionSidecar.maxSignatureBytes + 1),
                fixture: fixture
            ),
            .artifactTooLarge("native-mtp-admission.json.sig")
        )
    }

    func testAdmissionTupleBindsMTPLayoutAndPredictionLayerCount() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["source_layout"] = "checkpoint_mtp"
                root["mtp"] = mtp
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["prediction_layer_count"] = 8
                root["mtp"] = mtp
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
    }

    func testCaptureArtifactsReturnsPrivateStagedBytesAndSurvivesSourceMutation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sidecarURL = fixture.root.appendingPathComponent("native-mtp-admission.json")
        let signatureURL = fixture.root.appendingPathComponent("native-mtp-admission.json.sig")
        try fixture.sidecarData.write(to: sidecarURL)
        try fixture.signatureData.write(to: signatureURL)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarURL: sidecarURL,
            signatureURL: signatureURL,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: true
        )
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.rootURL.path))
        XCTAssertEqual(try Data(contentsOf: captured.mtpURL), Data("mtp weights".utf8))
        XCTAssertEqual(try permissions(captured.rootURL) & 0o777, 0o500)
        XCTAssertEqual(try permissions(captured.mtpURL) & 0o777, 0o400)
        XCTAssertNoThrow(try captured.revalidateAfterLoad())

        try Data("mutated source".utf8).write(to: fixture.snapshot.appendingPathComponent("mtp.safetensors"))
        XCTAssertEqual(try Data(contentsOf: captured.mtpURL), Data("mtp weights".utf8))
        XCTAssertNoThrow(try captured.revalidateAfterLoad())
    }

    func testDirectoryCaptureHashesStagedTree() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let targetDirectory = fixture.snapshot.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            to: targetDirectory.appendingPathComponent("model.safetensors")
        )
        try Data("config".utf8).write(to: targetDirectory.appendingPathComponent("config.json"))
        let digest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
        let sidecar = try fixture.mutatingRoot({ root in
            var artifacts = root["artifacts"] as! [String: Any]
            artifacts["target"] = ["path": "target", "sha256": digest]
            root["artifacts"] = artifacts
        }, recomputeTuple: true)
        let sidecarURL = fixture.root.appendingPathComponent("native-mtp-admission.json")
        let signatureURL = fixture.root.appendingPathComponent("native-mtp-admission.json.sig")
        try sidecar.write(to: sidecarURL)
        try fixture.signature(for: sidecar).write(to: signatureURL)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarURL: sidecarURL,
            signatureURL: signatureURL,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: true
        )
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, digest)
    }

    /// Moves the fixture's files into `target/` and `mtp/` directory artifacts.
    private func directoryArtifactSidecar(
        _ fixture: Fixture
    ) throws -> (sidecar: Data, targetDigest: String, mtpDigest: String) {
        let targetDirectory = fixture.snapshot.appendingPathComponent("target", isDirectory: true)
        let mtpDirectory = fixture.snapshot.appendingPathComponent("mtp", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mtpDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            to: targetDirectory.appendingPathComponent("model.safetensors")
        )
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("tokenizer.json"),
            to: targetDirectory.appendingPathComponent("tokenizer.json")
        )
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("mtp.safetensors"),
            to: mtpDirectory.appendingPathComponent("model.safetensors")
        )
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("mtp-manifest.json"),
            to: mtpDirectory.appendingPathComponent("config.json")
        )
        let targetDigest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
        let mtpDigest = try MLXSnapshotIdentity.compute(directory: mtpDirectory).digest
        let tokenizerDigest = fixture.digests["tokenizer.json"]!
        let manifestDigest = fixture.digests["mtp-manifest.json"]!
        return (try fixture.mutatingRoot({ root in
            var artifacts = root["artifacts"] as! [String: Any]
            artifacts["target"] = ["path": "target", "sha256": targetDigest]
            artifacts["mtp"] = ["path": "mtp", "sha256": mtpDigest]
            artifacts["tokenizer"] = ["path": "target/tokenizer.json", "sha256": tokenizerDigest]
            artifacts["manifest"] = ["path": "mtp/config.json", "sha256": manifestDigest]
            root["artifacts"] = artifacts
            var mtp = root["mtp"] as! [String: Any]
            mtp["manifest_sha256"] = manifestDigest
            root["mtp"] = mtp
        }, recomputeTuple: true), targetDigest, mtpDigest)
    }

    func testCaptureArtifactsReusesNestedTokenizerAndManifestAlreadyCopiedByParentDirectories() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let (sidecar, targetDigest, mtpDigest) = try directoryArtifactSidecar(fixture)
        let sidecarURL = fixture.root.appendingPathComponent("native-mtp-admission.json")
        let signatureURL = fixture.root.appendingPathComponent("native-mtp-admission.json.sig")
        try sidecar.write(to: sidecarURL)
        try fixture.signature(for: sidecar).write(to: signatureURL)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarURL: sidecarURL,
            signatureURL: signatureURL,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: true
        )
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertTrue(captured.tokenizerURL.path.hasPrefix(captured.targetURL.path + "/"))
        XCTAssertTrue(captured.manifestURL.path.hasPrefix(captured.mtpURL.path + "/"))
        XCTAssertEqual(try Data(contentsOf: captured.tokenizerURL), Data(#"{"kind":"tokenizer"}"#.utf8))
        XCTAssertEqual(try Data(contentsOf: captured.manifestURL), Data(#"{"layout":"mtp"}"#.utf8))
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, targetDigest)
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.mtpURL).digest, mtpDigest)
        // The capture's own hashes serve the post-load check; a change voids them.
        XCTAssertEqual(
            try ModelRuntime.verifyLoadedArtifact(directory: captured.targetURL, expectedSHA256: targetDigest), "identity")
        let staged = captured.targetURL.appendingPathComponent("model.safetensors")
        XCTAssertEqual(chmod(staged.path, 0o600), 0)
        try Data("TARGET weights".utf8).write(to: staged)
        XCTAssertThrowsError(
            try ModelRuntime.verifyLoadedArtifact(directory: captured.targetURL, expectedSHA256: targetDigest))
    }

    func testCaptureRejectsDirectoryMemberRewrittenAfterValidation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (sidecar, _, _) = try directoryArtifactSidecar(fixture)
        let member = fixture.snapshot.appendingPathComponent("target/model.safetensors")
        let original = try Data(contentsOf: member)
        defer { NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil }
        // Same bytes, written in place: only the file's identity changes.
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { _ in
            let handle = try FileHandle(forWritingTo: member)
            try handle.write(contentsOf: original)
            try handle.close()
        }

        XCTAssertEqual(try rejectedCaptureError(sidecar, fixture: fixture), .artifactDigestMismatch("target"))
    }

    func testCaptureRejectsPathSwapAfterValidation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        defer { NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil }
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { _ in
            try FileManager.default.removeItem(at: fixture.snapshot.appendingPathComponent("target.safetensors"))
            try FileManager.default.createSymbolicLink(
                at: fixture.snapshot.appendingPathComponent("target.safetensors"),
                withDestinationURL: fixture.snapshot.appendingPathComponent("mtp.safetensors")
            )
        }

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testCaptureRejectsRenameReplacementAfterValidation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        defer { NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil }
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { _ in
            let target = fixture.snapshot.appendingPathComponent("target.safetensors")
            try FileManager.default.moveItem(
                at: target,
                to: fixture.snapshot.appendingPathComponent("target.old")
            )
            try Data("target weights".utf8).write(to: target)
        }

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testCaptureRejectsTruncationAfterValidation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        defer { NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil }
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { _ in
            try Data().write(to: fixture.snapshot.appendingPathComponent("target.safetensors"))
        }

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testCaptureRejectsSameSizeRewriteWithRestoredMTimeAfterValidation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let target = fixture.snapshot.appendingPathComponent("target.safetensors")
        var before = stat()
        XCTAssertEqual(lstat(target.path, &before), 0)
        defer { NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil }
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { _ in
            try Data("TARGET weights".utf8).write(to: target)
            var times = [
                timeval(tv_sec: before.st_atimespec.tv_sec, tv_usec: Int32(before.st_atimespec.tv_nsec / 1000)),
                timeval(tv_sec: before.st_mtimespec.tv_sec, tv_usec: Int32(before.st_mtimespec.tv_nsec / 1000)),
            ]
            XCTAssertEqual(times.withUnsafeMutableBufferPointer { utimes(target.path, $0.baseAddress) }, 0)
        }

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testCaptureRejectsGroupWritableSourceMode() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let target = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(target.path, 0o664), 0)

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .pathRejected("target.safetensors")
        )
    }

    func testCaptureRejectsStagingDeviceMismatch() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var st = stat()
        XCTAssertEqual(lstat(fixture.snapshot.path, &st), 0)
        defer { NativeMTPAdmissionSidecar.testingExpectedStagingDeviceOverride = nil }
        NativeMTPAdmissionSidecar.testingExpectedStagingDeviceOverride = st.st_dev == 0 ? 1 : 0

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .pathRejected("captured_artifacts")
        )
    }

    func testCapturedBytesStayUnchangedWhenSourceIsRewritten() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        // Mode 0400 is what the capture clones. A writable source takes the
        // exclusive copy, which does not share a clone id.
        XCTAssertEqual(chmod(source.path, 0o400), 0)
        let original = try Data(contentsOf: source)
        let captured = try loadCapturedArtifacts(fixture)
        defer { _ = captured }
        let capturedURL = captured.targetURL
        XCTAssertEqual(try Data(contentsOf: capturedURL), original)
        if Self.volumeIsAPFS(source.path) {
            let sourceCloneID = try XCTUnwrap(Self.apfsCloneID(source.path))
            let capturedCloneID = try XCTUnwrap(Self.apfsCloneID(capturedURL.path))
            XCTAssertNotEqual(sourceCloneID, 0)
            XCTAssertEqual(sourceCloneID, capturedCloneID)
        }
        XCTAssertEqual(chmod(source.path, 0o644), 0)
        try Data("rewritten after capture".utf8).write(to: source)
        XCTAssertEqual(try Data(contentsOf: capturedURL), original)
        XCTAssertNotEqual(try Data(contentsOf: source), original)
    }

    func testWritableSourceTakesExclusiveCopyNotClone() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        // Only a 0400 source may be cloned: a clone of an owner-writable
        // source could change through a descriptor opened before the check.
        XCTAssertEqual(chmod(source.path, 0o644), 0)
        let original = try Data(contentsOf: source)
        let captured = try loadCapturedArtifacts(fixture)
        defer { _ = captured }
        let capturedURL = captured.targetURL
        XCTAssertEqual(try Data(contentsOf: capturedURL), original)
        guard Self.volumeIsAPFS(source.path) else { throw XCTSkip("clone ids need APFS") }
        let sourceCloneID = try XCTUnwrap(Self.apfsCloneID(source.path))
        guard sourceCloneID != 0 else { throw XCTSkip("volume reports no clone id") }
        XCTAssertNotEqual(try XCTUnwrap(Self.apfsCloneID(capturedURL.path)), sourceCloneID)
    }

    /// #2468: the provider's own model store kept weights at 0600, so every
    /// native-MTP start byte-copied the whole model. A store-owned 0600
    /// source is now sealed to 0400 before validation and cloned.
    func testOwnedStoreWritableSourceIsSealedAndCloned() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        var logLines: [String] = []
        NativeMTPAdmissionSidecar.testingCaptureLogSink = { logLines.append($0) }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingCaptureLogSink = nil
        }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let original = try Data(contentsOf: source)

        let captured = try loadCapturedArtifacts(fixture)
        let capturedURL = captured.targetURL
        XCTAssertEqual(try permissions(source) & 0o7777, 0o400)
        XCTAssertEqual(try permissions(capturedURL) & 0o7777, 0o400)
        XCTAssertEqual(try Data(contentsOf: capturedURL), original)
        XCTAssertEqual(logLines.filter { $0.contains("native_mtp_capture_clone_fallback") }, [])
        XCTAssertNoThrow(try captured.revalidateAfterLoad())
        if Self.volumeIsAPFS(source.path), let sourceCloneID = Self.apfsCloneID(source.path), sourceCloneID != 0 {
            XCTAssertEqual(try XCTUnwrap(Self.apfsCloneID(capturedURL.path)), sourceCloneID)
        }

        XCTAssertEqual(chmod(source.path, 0o644), 0)
        try Data("rewritten after capture".utf8).write(to: source)
        XCTAssertEqual(try Data(contentsOf: capturedURL), original)
        XCTAssertEqual(try permissions(capturedURL) & 0o7777, 0o400)
        XCTAssertNoThrow(try captured.revalidateAfterLoad())
    }

    func testOwnedStoreDirectoryArtifactIsSealedAndCloned() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        var logLines: [String] = []
        NativeMTPAdmissionSidecar.testingCaptureLogSink = { logLines.append($0) }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingCaptureLogSink = nil
        }
        let targetDirectory = fixture.snapshot.appendingPathComponent("target", isDirectory: true)
        let nested = targetDirectory.appendingPathComponent("shards", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let weights = nested.appendingPathComponent("model-00001-of-00001.safetensors")
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            to: weights
        )
        try Data("config".utf8).write(to: targetDirectory.appendingPathComponent("config.json"))
        XCTAssertEqual(chmod(weights.path, 0o600), 0)
        XCTAssertEqual(chmod(targetDirectory.appendingPathComponent("config.json").path, 0o600), 0)
        let digest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
        let sidecar = try fixture.mutatingRoot({ root in
            var artifacts = root["artifacts"] as! [String: Any]
            artifacts["target"] = ["path": "target", "sha256": digest]
            root["artifacts"] = artifacts
        }, recomputeTuple: true)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: sidecar,
            signatureData: fixture.signature(for: sidecar),
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: true
        )
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, digest)
        XCTAssertEqual(try permissions(weights) & 0o7777, 0o400)
        let capturedWeights = captured.targetURL.appendingPathComponent("shards/model-00001-of-00001.safetensors")
        XCTAssertEqual(try permissions(capturedWeights) & 0o7777, 0o400)
        XCTAssertEqual(logLines.filter { $0.contains("native_mtp_capture_clone_fallback") }, [])
        if Self.volumeIsAPFS(weights.path), let sourceCloneID = Self.apfsCloneID(weights.path), sourceCloneID != 0 {
            XCTAssertEqual(try XCTUnwrap(Self.apfsCloneID(capturedWeights.path)), sourceCloneID)
        }
    }

    /// A source outside the provider model store is never chmodded: it keeps
    /// its mode and takes the exclusive byte copy, which is now logged.
    func testWritableSourceOutsideStoreTakesLoggedCopy() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-mtp-other-store-\(UUID().uuidString)", isDirectory: true)
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [elsewhere]
        var logLines: [String] = []
        NativeMTPAdmissionSidecar.testingCaptureLogSink = { logLines.append($0) }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingCaptureLogSink = nil
        }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let original = try Data(contentsOf: source)

        let captured = try loadCapturedArtifacts(fixture)
        XCTAssertEqual(try permissions(source) & 0o7777, 0o600)
        XCTAssertEqual(try permissions(captured.targetURL) & 0o7777, 0o400)
        XCTAssertEqual(try Data(contentsOf: captured.targetURL), original)
        let fallback = logLines.filter {
            $0.contains("event=native_mtp_capture_clone_fallback")
                && $0.contains("reason=mode mode=0600")
                && $0.contains("path=\"target.safetensors\"")
                && $0.contains("bytes=\(original.count)")
        }
        XCTAssertEqual(fallback.count, 1, "\(logLines)")
        if Self.volumeIsAPFS(source.path), let sourceCloneID = Self.apfsCloneID(source.path), sourceCloneID != 0 {
            XCTAssertNotEqual(try XCTUnwrap(Self.apfsCloneID(captured.targetURL.path)), sourceCloneID)
        }
    }

    /// The seal runs only for a capture: validation-only loads under the
    /// store leave source modes alone.
    func testValidationWithoutCaptureDoesNotSealStoreSources() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        defer { NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: false
        )
        XCTAssertNil(capability.capturedArtifacts)
        XCTAssertEqual(try permissions(source) & 0o7777, 0o600)
    }

    func testOwnedModelStoreContainmentIncludesTheRootItself() {
        let root = URL(fileURLWithPath: "/tmp/native-mtp-store-\(UUID().uuidString)", isDirectory: true)
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [root]
        defer { NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil }
        XCTAssertTrue(NativeMTPAdmissionSidecar.isUnderOwnedModelStore(root.appendingPathComponent("org--model/rev/sha")))
        // The static-feed path validates with the store root as artifact root.
        XCTAssertTrue(NativeMTPAdmissionSidecar.isUnderOwnedModelStore(root))
        XCTAssertFalse(NativeMTPAdmissionSidecar.isUnderOwnedModelStore(root.deletingLastPathComponent()))
        XCTAssertFalse(NativeMTPAdmissionSidecar.isUnderOwnedModelStore(URL(fileURLWithPath: root.path + "-sibling/x")))
        XCTAssertFalse(NativeMTPAdmissionSidecar.isUnderOwnedModelStore(root.appendingPathComponent("a/../../escape")))
    }

    /// The static-feed admission path passes the store root itself as the
    /// artifact root. A 0600 source there must still be sealed and cloned.
    func testArtifactRootEqualToStoreRootIsSealedAndCloned() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.snapshot]
        var logLines: [String] = []
        NativeMTPAdmissionSidecar.testingCaptureLogSink = { logLines.append($0) }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingCaptureLogSink = nil
        }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let original = try Data(contentsOf: source)

        let captured = try loadCapturedArtifacts(fixture)
        XCTAssertEqual(try permissions(source) & 0o7777, 0o400)
        XCTAssertEqual(try permissions(captured.targetURL) & 0o7777, 0o400)
        XCTAssertEqual(try Data(contentsOf: captured.targetURL), original)
        XCTAssertEqual(logLines.filter { $0.contains("native_mtp_capture_clone_fallback") }, [])
        if Self.volumeIsAPFS(source.path), let sourceCloneID = Self.apfsCloneID(source.path), sourceCloneID != 0 {
            XCTAssertEqual(try XCTUnwrap(Self.apfsCloneID(captured.targetURL.path)), sourceCloneID)
        }
    }

    /// A symlink leaf under the store is not followed by the seal: the file
    /// it names keeps its mode, and validation rejects the symlink.
    func testStoreSymlinkLeafIsNotSealedAndRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        defer { NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil }
        let outside = fixture.root.appendingPathComponent("outside.safetensors")
        try Data("outside".utf8).write(to: outside)
        XCTAssertEqual(chmod(outside.path, 0o600), 0)
        try FileManager.default.removeItem(at: fixture.snapshot.appendingPathComponent("target.safetensors"))
        try FileManager.default.createSymbolicLink(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            withDestinationURL: outside
        )

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .pathRejected("target.safetensors")
        )
        XCTAssertEqual(try permissions(outside) & 0o7777, 0o600)
    }

    /// A hardlinked file (`nlink == 2`) under the store is not sealed, and
    /// validation rejects it.
    func testStoreHardlinkedFileIsNotSealedAndRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        defer { NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil }
        let original = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(original.path, 0o600), 0)
        let linked = fixture.snapshot.appendingPathComponent("target-hardlink.safetensors")
        try FileManager.default.linkItem(at: original, to: linked)

        XCTAssertEqual(
            try rejectedCaptureError(
                fixture.replacingArtifactPath("target", with: "target-hardlink.safetensors"),
                fixture: fixture
            ),
            .artifactNotRegularFile("target-hardlink.safetensors")
        )
        XCTAssertEqual(try permissions(linked) & 0o7777, 0o600)
    }

    /// A seal that does not hold (here the mode is restored between the seal
    /// and validation) leaves a 0600 validated stat: the capture takes the
    /// exclusive byte copy and logs it.
    func testFailedSealFallsBackToLoggedCopy() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        var logLines: [String] = []
        NativeMTPAdmissionSidecar.testingCaptureLogSink = { logLines.append($0) }
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { label in
            if label == "after_seal" {
                XCTAssertEqual(chmod(source.path, 0o600), 0)
            }
        }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingCaptureLogSink = nil
            NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil
        }
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let original = try Data(contentsOf: source)

        let captured = try loadCapturedArtifacts(fixture)
        XCTAssertEqual(try permissions(source) & 0o7777, 0o600)
        XCTAssertEqual(try permissions(captured.targetURL) & 0o7777, 0o400)
        XCTAssertEqual(try Data(contentsOf: captured.targetURL), original)
        let fallback = logLines.filter {
            $0.contains("event=native_mtp_capture_clone_fallback")
                && $0.contains("reason=mode mode=0600")
                && $0.contains("path=\"target.safetensors\"")
        }
        XCTAssertEqual(fallback.count, 1, "\(logLines)")
    }

    /// A chmod after the seal and validation, before the capture finishes,
    /// moves ctime and is rejected.
    func testChmodAfterSealBeforeCaptureRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { label in
            if label == "before_capture" {
                XCTAssertEqual(chmod(source.path, 0o600), 0)
            }
        }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil
        }
        XCTAssertEqual(chmod(source.path, 0o600), 0)

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    /// A rewrite after the seal and validation, before the capture finishes,
    /// is rejected. The writer holds a descriptor opened before the seal, so
    /// the 0400 mode does not stop the write; the identity checks do.
    func testRewriteThroughPreSealDescriptorBeforeCaptureRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.snapshot.appendingPathComponent("target.safetensors")
        XCTAssertEqual(chmod(source.path, 0o600), 0)
        let writer = try FileHandle(forWritingTo: source)
        defer { try? writer.close() }
        NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = [fixture.root]
        NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = { label in
            if label == "before_capture" {
                XCTAssertEqual(try self.permissions(source) & 0o7777, 0o400)
                try writer.seek(toOffset: 0)
                try writer.write(contentsOf: Data("X".utf8))
                try writer.synchronize()
            }
        }
        defer {
            NativeMTPAdmissionSidecar.testingOwnedModelStoreRootsOverride = nil
            NativeMTPAdmissionSidecar.testingDescriptorCaptureMutationHook = nil
        }

        XCTAssertEqual(
            try rejectedCaptureError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testRevalidateAfterLoadRejectsStagedMutation() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let captured = try loadCapturedArtifacts(fixture)
        XCTAssertNoThrow(try captured.revalidateAfterLoad())

        XCTAssertEqual(chmod(captured.mtpURL.path, 0o600), 0)
        try Data("mutated staged".utf8).write(to: captured.mtpURL)
        XCTAssertThrowsError(try captured.revalidateAfterLoad())
    }

    func testCapturedLeaseDeinitRemovesFrozenPrivateTree() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var captured: NativeMTPAdmissionCapturedArtifacts? = try loadCapturedArtifacts(fixture)
        let stagedRoot = try XCTUnwrap(captured?.rootURL)
        let stagedFile = try XCTUnwrap(captured?.targetURL)
        XCTAssertEqual(try permissions(stagedRoot) & 0o777, 0o500)
        XCTAssertEqual(try permissions(stagedFile) & 0o777, 0o400)

        captured = nil

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedRoot.path))
    }

    func testCaptureReclaimsUnlockedStalePrivateSiblingsAndPreservesLockedLiveSiblings() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let staleRoot = fixture.root
            .appendingPathComponent(
                "\(NativeMTPAdmissionCapturedArtifacts.captureDirectoryPrefix)stale",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: staleRoot.appendingPathComponent("nested", isDirectory: true),
            withIntermediateDirectories: true
        )
        let staleFile = staleRoot.appendingPathComponent("nested/file.bin")
        try Data("stale capture".utf8).write(to: staleFile)
        let staleLease = staleRoot.appendingPathComponent(NativeMTPAdmissionCapturedArtifacts.leaseFileName)
        try Data("stale lease".utf8).write(to: staleLease)
        XCTAssertEqual(chmod(staleLease.path, 0o400), 0)
        XCTAssertEqual(chmod(staleFile.path, 0o400), 0)
        XCTAssertEqual(chmod(staleRoot.appendingPathComponent("nested", isDirectory: true).path, 0o500), 0)
        XCTAssertEqual(chmod(staleRoot.path, 0o500), 0)

        let liveRoot = fixture.root
            .appendingPathComponent(
                "\(NativeMTPAdmissionCapturedArtifacts.captureDirectoryPrefix)live",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: liveRoot, withIntermediateDirectories: false)
        let liveLeaseFD = try NativeMTPAdmissionCapturedArtifacts.openLockedLease(
            for: liveRoot,
            create: true,
            nonblocking: false
        )
        defer { close(liveLeaseFD) }
        let liveFile = liveRoot.appendingPathComponent("live.bin")
        try Data("live capture".utf8).write(to: liveFile)
        XCTAssertEqual(chmod(liveRoot.appendingPathComponent(NativeMTPAdmissionCapturedArtifacts.leaseFileName).path, 0o400), 0)
        XCTAssertEqual(chmod(liveFile.path, 0o400), 0)
        XCTAssertEqual(chmod(liveRoot.path, 0o500), 0)
        defer { try? NativeMTPAdmissionCapturedArtifacts.removePrivateCaptureTree(liveRoot) }

        let captured = try loadCapturedArtifacts(fixture)
        defer { _ = captured }

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.rootURL.path))
    }

    func testDirectoryArtifactBindsCompleteSnapshotTree() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let targetDirectory = fixture.snapshot.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            to: targetDirectory.appendingPathComponent("model.safetensors")
        )
        try Data("config".utf8).write(to: targetDirectory.appendingPathComponent("config.json"))
        let digest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
        let sidecar = try fixture.mutatingRoot({ root in
            var artifacts = root["artifacts"] as! [String: Any]
            artifacts["target"] = ["path": "target", "sha256": digest]
            root["artifacts"] = artifacts
        }, recomputeTuple: true)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: sidecar,
            signatureData: fixture.signature(for: sidecar),
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring
        )
        XCTAssertEqual(capability.targetArtifactSHA256, digest)

        try Data("mutated".utf8).write(to: targetDirectory.appendingPathComponent("config.json"))
        XCTAssertEqual(
            try rejectedError(sidecar, fixture: fixture),
            .artifactDigestMismatch("target")
        )
    }

    func testDuplicateKeysRejectBeforeAdmission() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let duplicate = Data("""
        {"schema_version":"\(NativeMTPAdmissionSidecar.schemaVersion)","schema_version":"\(NativeMTPAdmissionSidecar.schemaVersion)"}
        """.utf8)

        XCTAssertThrowsError(try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: duplicate,
            signatureData: fixture.signature(for: duplicate),
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring
        )) { error in
            guard case .invalidJSON(let reason) = error as? NativeMTPAdmissionSidecarError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertTrue(reason.contains("duplicateKey"))
        }
    }

    func testProductionLoaderRejectsLegacyObjectSchema() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertThrowsError(try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring
        )) {
            XCTAssertEqual(
                $0 as? NativeMTPAdmissionSidecarError,
                .missingField("$.entries")
            )
        }
    }

    func testUnknownAndMissingFieldsReject() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { $0["surprise"] = true }, fixture: fixture),
            .unknownField("$.surprise")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { $0.removeValue(forKey: "flags") }, fixture: fixture),
            .missingField("$.flags")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var model = root["model"] as! [String: Any]
                model["extra"] = "x"
                root["model"] = model
            }, fixture: fixture),
            .unknownField("$.model.extra")
        )
    }

    func testMalformedSHAAndUnsupportedTupleFieldsReject() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { $0["tuple_sha256"] = String(repeating: "A", count: 64) }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var cache = root["cache_state"] as! [String: Any]
                cache["cache_class"] = "classic_kv"
                root["cache_state"] = cache
            }, fixture: fixture),
            .unsupported("$.cache_state.cache_class")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var request = root["request_profile"] as! [String: Any]
                request["tools"] = true
                root["request_profile"] = request
            }, recomputeTuple: true), fixture: fixture),
            .unsupported("$.request_profile")
        )
    }

    func testFourBitAffineMLXTupleIsRepresentedWithoutClaimingMXFP8() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sidecar = try fixture.mutatingRoot({ root in
            root["quantization"] = [
                "target": "mlx_affine_4bit",
                "mtp": "mlx_affine_4bit",
                "block_size_elements": 64,
                "representation_manifest_sha256": String(repeating: "a", count: 64),
                "unquantized_exceptions": ["mtp/norm"],
                "per_layer_exceptions": ["target/model.layers.0.mlp.gate"],
            ]
        }, recomputeTuple: true)

        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: sidecar,
            signatureData: fixture.signature(for: sidecar),
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring
        )

        XCTAssertEqual(capability.quantization.target, "mlx_affine_4bit")
        XCTAssertEqual(capability.quantization.mtp, "mlx_affine_4bit")
        XCTAssertEqual(capability.quantization.blockSizeElements, 64)
        XCTAssertEqual(capability.quantization.representationManifestSHA256, String(repeating: "a", count: 64))
        XCTAssertEqual(capability.quantization.unquantizedExceptions, ["mtp/norm"])
        XCTAssertEqual(capability.quantization.perLayerExceptions, ["target/model.layers.0.mlp.gate"])

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                root["quantization"] = [
                    "target": "mlx_affine_4bit",
                    "mtp": "mlx_affine_4bit",
                ]
            }), fixture: fixture),
            .missingField("$.quantization.representation_manifest_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                root["quantization"] = [
                    "target": "mlx_affine_4bit",
                    "mtp": "mlx_affine_4bit",
                    "representation_manifest_sha256": String(repeating: "a", count: 64),
                    "unquantized_exceptions": [],
                    "per_layer_exceptions": [],
                ]
            }), fixture: fixture),
            .missingField("$.quantization.block_size_elements")
        )
    }

    func testLiveTupleDriftAndAdmissionFlagsReject() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let drifted = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: String(repeating: "e", count: 40),
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: []
        )

        // SPEC-048-R013 (v0.1.32): the runtime revision is provenance; a new
        // MLX fork revision keeps the model admitted (the on-device self-check
        // qualifies it). The model identity still binds.
        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signature(for: fixture.sidecarData),
            snapshotRoot: fixture.snapshot,
            context: drifted,
            trustedKeyring: fixture.trustedKeyring
        ))
        let otherModel = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: String(repeating: "0", count: 64),
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: []
        )
        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, fixture: fixture, context: otherModel),
            .liveTupleMismatch("$.model.revision")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ $0["admission_enabled"] = false }, recomputeTuple: true), fixture: fixture),
            .unsupported("admission flags")
        )
    }

    func testDetachedSignatureAndExactSignerAreRequiredBeforeParsing() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var tampered = fixture.sidecarData
        tampered[tampered.count - 2] = UInt8(ascii: " ")
        let otherSigner = Curve25519.Signing.PrivateKey()
        let wrongKeyring = NativeMTPAdmissionSidecar.TrustedKeyring(
            publicKeysByKeyID: ["native-mtp-release": otherSigner.publicKey.rawRepresentation.base64EncodedString()],
            requiredKeyID: "native-mtp-release"
        )
        let wrongKeyID = NativeMTPAdmissionSidecar.TrustedKeyring(
            publicKeysByKeyID: fixture.trustedKeyring.publicKeysByKeyID,
            requiredKeyID: "other-release"
        )

        XCTAssertEqual(
            try rejectedError(tampered, signatureData: fixture.signatureData, fixture: fixture),
            .signatureInvalid("verification_failed")
        )
        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, signatureData: fixture.signatureData, fixture: fixture, trustedKeyring: wrongKeyring),
            .signatureInvalid("verification_failed")
        )
        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, signatureData: fixture.signatureData, fixture: fixture, trustedKeyring: wrongKeyID),
            .signatureInvalid("unexpected_key_id")
        )
    }

    func testTupleAndManifestDigestsAreRecomputed() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { $0["tuple_sha256"] = String(repeating: "4", count: 64) }, fixture: fixture),
            .invalidValue("$.spec023.native_mtp_admission_tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var spec023 = root["spec023"] as! [String: Any]
                spec023["live_executable_cdhash"] = String(repeating: "e", count: 40)
                root["spec023"] = spec023
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["complete_window_bytes_by_depth"] = [2048, 4096, 8192, 16384, 32768]
                root["mtp"] = mtp
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var spec023 = root["spec023"] as! [String: Any]
                spec023["native_mtp_admission_tuple_sha256"] = String(repeating: "4", count: 64)
                root["spec023"] = spec023
            }, fixture: fixture),
            .invalidValue("$.spec023.native_mtp_admission_tuple_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["manifest_sha256"] = String(repeating: "4", count: 64)
                root["mtp"] = mtp
            }, recomputeTuple: true), fixture: fixture),
            .invalidValue("$.mtp.manifest_sha256")
        )
    }

    func testCompleteWindowBytesByDepthIsRequiredMonotonicAndCapacityBounded() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp.removeValue(forKey: "complete_window_bytes_by_depth")
                root["mtp"] = mtp
            }), fixture: fixture),
            .missingField("$.mtp.complete_window_bytes_by_depth")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["complete_window_bytes_by_depth"] = [1024, 2048, 4096, 8192]
                root["mtp"] = mtp
            }), fixture: fixture),
            .invalidValue("$.mtp.complete_window_bytes_by_depth")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["complete_window_bytes_by_depth"] = [1024, 4096, 2048, 8192, 16384]
                root["mtp"] = mtp
            }), fixture: fixture),
            .invalidValue("$.mtp.complete_window_bytes_by_depth[2]")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["complete_window_bytes_by_depth"] = [1, 2, 3, 4, Int.max]
                root["mtp"] = mtp
            }, recomputeTuple: true), fixture: fixture),
            .invalidValue("$.mtp.complete_window_bytes_by_depth")
        )
    }

    func testThroughputDeltaPPMIsRequiredSignedSidecarData() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp.removeValue(forKey: "throughput_delta_ppm")
                root["mtp"] = mtp
            }), fixture: fixture),
            .missingField("$.mtp.throughput_delta_ppm")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["throughput_delta_ppm"] = 1_000_001
                root["mtp"] = mtp
            }), fixture: fixture),
            .invalidValue("$.mtp.throughput_delta_ppm")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var mtp = root["mtp"] as! [String: Any]
                mtp["throughput_delta_ppm"] = -10
                root["mtp"] = mtp
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
    }

    func testSelfTestChallengeBankIsRequiredAndSignedIntoTuple() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                root.removeValue(forKey: "selftest")
            }, recomputeTuple: false), fixture: fixture),
            .missingField("$.selftest")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var selftest = root["selftest"] as! [String: Any]
                selftest["challenge_bank_sha256"] = String(repeating: "e", count: 63)
                root["selftest"] = selftest
            }), fixture: fixture),
            .invalidValue("$.selftest.challenge_bank_sha256")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot { root in
                var selftest = root["selftest"] as! [String: Any]
                selftest["signer_key_id"] = fixture.trustedKeyring.requiredKeyID
                root["selftest"] = selftest
            }, fixture: fixture),
            .invalidValue("$.tuple_sha256")
        )
    }

    func testSpec023LiveExecutableCDHashIsRequiredLowercaseAndSignedIntoTuple() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var spec023 = root["spec023"] as! [String: Any]
                spec023.removeValue(forKey: "live_executable_cdhash")
                root["spec023"] = spec023
            }), fixture: fixture),
            .missingField("$.spec023.live_executable_cdhash")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var spec023 = root["spec023"] as! [String: Any]
                spec023["live_executable_cdhash"] = String(repeating: "E", count: 40)
                root["spec023"] = spec023
            }), fixture: fixture),
            .invalidValue("$.spec023.live_executable_cdhash")
        )
        XCTAssertEqual(
            try rejectedError(fixture.mutatingRoot({ root in
                var spec023 = root["spec023"] as! [String: Any]
                spec023["live_executable_cdhash"] = String(repeating: "e", count: 39)
                root["spec023"] = spec023
            }), fixture: fixture),
            .invalidValue("$.spec023.live_executable_cdhash")
        )
    }

    func testRevocationUnavailableOrRevokedRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let unavailable = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: nil
        )
        let revoked = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: [fixture.tupleSHA]
        )

        // SPEC-048-R014 (v0.1.32): unknown revocation state revokes nothing;
        // only a feed naming the tuple blocks it.
        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signature(for: fixture.sidecarData),
            snapshotRoot: fixture.snapshot,
            context: unavailable,
            trustedKeyring: fixture.trustedKeyring
        ))
        XCTAssertEqual(try rejectedError(fixture.sidecarData, fixture: fixture, context: revoked), .tupleRevoked(fixture.tupleSHA))
    }

    func testArtifactDigestMismatchRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("drift".utf8).write(to: fixture.snapshot.appendingPathComponent("target.safetensors"))

        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, fixture: fixture),
            .artifactDigestMismatch("target")
        )
    }

    func testArtifactPathsRejectAbsoluteTraversalNetworkBackslashAndMissing() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        for badPath in ["/tmp/target.safetensors", "../target.safetensors", "https://example.com/w", "nested\\file"] {
            XCTAssertEqual(
                try rejectedError(fixture.replacingArtifactPath("target", with: badPath), fixture: fixture),
                .pathRejected(badPath),
                badPath
            )
        }
        XCTAssertEqual(
            try rejectedError(fixture.replacingArtifactPath("target", with: "missing.safetensors"), fixture: fixture),
            .artifactNotFound("missing.safetensors")
        )
    }

    func testArtifactSymlinkRejectsEvenInsideSnapshot() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(at: fixture.snapshot.appendingPathComponent("target.safetensors"))
        try FileManager.default.createSymbolicLink(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            withDestinationURL: fixture.snapshot.appendingPathComponent("mtp.safetensors")
        )

        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, fixture: fixture),
            .artifactNotRegularFile("target.safetensors")
        )
    }

    func testUnmanifestedSnapshotArtifactsReject() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("unmanifested".utf8).write(to: fixture.snapshot.appendingPathComponent("extra.safetensors"))

        XCTAssertEqual(
            try rejectedError(fixture.sidecarData, fixture: fixture),
            .artifactNotManifested("extra.safetensors")
        )
    }

    /// The lab journey writes this envelope into the fixture root before load.
    /// It is auxiliary, like the artifact projection, so the scan must not
    /// treat it as an unmanifested weight.
    func testLabAdmissionEnvelopeIsAuxiliary() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("{}".utf8).write(
            to: fixture.snapshot.appendingPathComponent("native-mtp-lab-admission.json"))

        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signature(for: fixture.sidecarData),
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring
        ))
    }

    func testSymlinkDirectoryComponentRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(at: fixture.snapshot.appendingPathComponent("target.safetensors"))
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("target weights".utf8).write(to: outside.appendingPathComponent("target.safetensors"))
        try FileManager.default.createSymbolicLink(
            at: fixture.snapshot.appendingPathComponent("linked"),
            withDestinationURL: outside
        )

        XCTAssertEqual(
            try rejectedError(fixture.replacingArtifactPath("target", with: "linked/target.safetensors"), fixture: fixture),
            .pathRejected("linked/target.safetensors")
        )
    }

    func testHardlinkedArtifactRejects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let linked = fixture.snapshot.appendingPathComponent("target-hardlink.safetensors")
        try FileManager.default.linkItem(
            at: fixture.snapshot.appendingPathComponent("target.safetensors"),
            to: linked
        )

        XCTAssertEqual(
            try rejectedError(fixture.replacingArtifactPath("target", with: "target-hardlink.safetensors"), fixture: fixture),
            .artifactNotRegularFile("target-hardlink.safetensors")
        )
    }

    func testReleaseEnvelopeRequiresResolvedArtifactAuthority() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, includeAuthority: false),
            .missingField("$.artifact_authority")
        )
    }

    // expires_at is structural only (#1938): an admission past its calendar
    // date, signed with a window longer than the old 90-day cap, still loads.
    func testReleaseEnvelopeAcceptsAdmissionPastExpiresAt() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            issuedAt: Date().addingTimeInterval(-400 * 86_400),
            expiresAt: Date().addingTimeInterval(-200 * 86_400)
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        ))
    }

    func testReleaseEnvelopeRejectsExpiresAtNotAfterIssuedAt() throws {
        let issuedAt = Date().addingTimeInterval(-3600)
        let fixture = try makeReleaseEnvelopeFixture(issuedAt: issuedAt, expiresAt: issuedAt)
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), .invalidValue("$.expires_at"))
    }

    func testReleaseEnvelopeRejectsUnverifiedArtifactFeedMember() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        for status in ["declared", "blocked"] {
            XCTAssertEqual(
                try rejectedReleaseEnvelopeError(
                    fixture,
                    authority: fixture.authority(verificationStatus: status)
                ),
                .invalidValue("$.artifact_authority.verification_status"),
                status
            )
        }
    }

    func testReleaseEnvelopeRejectsAuthorityIdentityDrift() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(feedSHA256: "not-hex")),
            .invalidValue("$.artifact_authority.feed_sha256")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(releaseID: "other-release")),
            .liveTupleMismatch("$.artifact_authority.release_id")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(signerKeyID: "other-signer")),
            .signatureInvalid("artifact_authority_signer")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(modelKey: "other/model")),
            .liveTupleMismatch("$.artifact_authority.model_key")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(artifactID: "other-artifact")),
            .liveTupleMismatch("$.artifact_authority.artifact_id")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(hashAlgorithm: "sha256")),
            .liveTupleMismatch("$.artifact_authority.hash_algorithm")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(hash: String(repeating: "9", count: 64))),
            .liveTupleMismatch("$.artifact_authority.hash")
        )
    }

    func testReleaseEnvelopeRejectsNonCanonicalHardwareClass() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["hardware_class"] = "M2 Ultra"
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture),
            .invalidValue("$.entries[0].hardware_class")
        )
    }

    /// SPEC-048-R013 (v0.1.32): hardware, RAM, slots and runtime revision
    /// only pick the closest entry; another Mac running the same model is
    /// admitted and qualifies itself on device. A different model is not.
    func testReleaseEnvelopeAdmitsTheModelOnOtherHardwareAndRuntime() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let wrongHardware = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: "M1 Max",
            ramGB: 16,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount + 3,
            revokedTupleSHA256: []
        )
        let otherRuntime = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: fixture.context.modelID,
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: String(repeating: "f", count: 40),
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: nil
        )
        for context in [wrongHardware, otherRuntime] {
            XCTAssertNoThrow(try NativeMTPAdmissionSidecar.load(
                sidecarData: fixture.sidecarData,
                signatureData: fixture.signatureData,
                snapshotRoot: fixture.base.snapshot,
                context: context,
                trustedKeyring: fixture.base.trustedKeyring,
                resolvedArtifactAuthority: fixture.authority
            ))
        }
        let otherModel = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: "other/model",
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: []
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, context: otherModel),
            .liveTupleMismatch("$.entries")
        )
    }

    // MARK: SPEC-048-R013 (0.1.51) decode-path admission

    private static let decodePathMetallib = String(repeating: "d", count: 64)

    private func decodePathContext(
        _ base: NativeMTPAdmissionSidecar.RuntimeContext,
        decodePathDigest: String = DecodePathIdentity.digest,
        metallibSHA256: String? = NativeMTPAdmissionSidecarTests.decodePathMetallib,
        upstreamMLXSwiftLMRevision: String? = nil,
        hardwareChip: String? = nil,
        ramGB: Int? = nil,
        slotCount: Int? = nil,
        revokedTupleSHA256: Set<String>? = []
    ) -> NativeMTPAdmissionSidecar.RuntimeContext {
        NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: base.modelID,
            modelRevision: base.modelRevision,
            upstreamMLXSwiftLMRevision: upstreamMLXSwiftLMRevision ?? base.upstreamMLXSwiftLMRevision,
            hardwareChip: hardwareChip ?? base.hardwareChip,
            ramGB: ramGB ?? base.ramGB,
            osVersion: base.osVersion,
            slotCount: slotCount ?? base.slotCount,
            revokedTupleSHA256: revokedTupleSHA256,
            decodePathDigest: decodePathDigest,
            metallibSHA256: metallibSHA256
        )
    }

    private func loadRelease(
        _ fixture: ReleaseEnvelopeFixture,
        context: NativeMTPAdmissionSidecar.RuntimeContext
    ) throws -> NativeMTPAdmissionCapability {
        try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        )
    }

    /// A new signed CLI release with the same decode path keeps the admission:
    /// the entry's source commit, build digest and CDHash name some other
    /// build, and nothing about the running CLI's identity is consulted.
    func testDecodePathEntryStaysValidForANewCLIWithTheSameDecodePath() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = DecodePathIdentity.digest
            entry["metallib_sha256"] = Self.decodePathMetallib
            entry["source_commit"] = String(repeating: "9", count: 40)
            entry["reproducible_build_sha256"] = String(repeating: "8", count: 64)
            entry["live_executable_cdhash"] = String(repeating: "7", count: 40)
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let capability = try loadRelease(fixture, context: decodePathContext(fixture.context))
        XCTAssertEqual(capability.modelID, fixture.context.modelID)
        XCTAssertEqual(capability.spec023SourceCommit, String(repeating: "9", count: 40))
        XCTAssertEqual(capability.spec023LiveExecutableCDHash, String(repeating: "7", count: 40))
    }

    /// SPEC-048-R013 (0.1.81): the binding is provenance. A changed
    /// decode-path digest, Metal library, runtime revision, hardware, RAM or
    /// slot count still admits the model by the model-keyed rule; the MTP-16
    /// self-check at load decides whether native MTP serves.
    func testDecodePathEntryAdmitsTheModelWhenTheDecodePathDiffers() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = DecodePathIdentity.digest
            entry["metallib_sha256"] = Self.decodePathMetallib
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let changed: [NativeMTPAdmissionSidecar.RuntimeContext] = [
            decodePathContext(fixture.context, decodePathDigest: String(repeating: "e", count: 64)),
            decodePathContext(fixture.context, metallibSHA256: String(repeating: "f", count: 64)),
            decodePathContext(fixture.context, metallibSHA256: nil),
            decodePathContext(fixture.context, upstreamMLXSwiftLMRevision: String(repeating: "f", count: 40)),
            decodePathContext(fixture.context, hardwareChip: "M1 Max"),
            decodePathContext(fixture.context, ramGB: 128),
            decodePathContext(fixture.context, slotCount: 4),
        ]
        for context in changed {
            XCTAssertEqual(try loadRelease(fixture, context: context).modelID, fixture.context.modelID)
        }
        let otherModel = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: "other/model",
            modelRevision: fixture.context.modelRevision,
            upstreamMLXSwiftLMRevision: fixture.context.upstreamMLXSwiftLMRevision,
            hardwareChip: fixture.context.hardwareChip,
            ramGB: fixture.context.ramGB,
            osVersion: fixture.context.osVersion,
            slotCount: fixture.context.slotCount,
            revokedTupleSHA256: [],
            decodePathDigest: DecodePathIdentity.digest,
            metallibSHA256: Self.decodePathMetallib
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, context: otherModel),
            .liveTupleMismatch("$.entries")
        )
    }

    /// An entry matching this build's decode path is preferred over an
    /// old-format entry for the same model. With the decode path changed, the
    /// entry measured on this hardware, RAM and slot count is still preferred
    /// (#2530 2.7); with none, the first entry for the model is used instead
    /// of refusing.
    func testDecodePathEntryIsPreferredAndFallsBackToTheModelKeyedEntry() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            entryEdit: { entry in
                entry["decode_path_digest"] = DecodePathIdentity.digest
                entry["metallib_sha256"] = Self.decodePathMetallib
            },
            precedingEntryEdits: [{ legacy in
                legacy["qualified_slots"] = 4
                legacy["max_native_active_rows"] = 4
                var baseline = legacy["ordinary_baseline"] as! [String: Any]
                baseline["qualified_slots"] = 4
                legacy["ordinary_baseline"] = baseline
            }]
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(try loadRelease(fixture, context: decodePathContext(fixture.context)).qualifiedSlots, 8)
        XCTAssertEqual(
            try loadRelease(
                fixture,
                context: decodePathContext(fixture.context, decodePathDigest: String(repeating: "e", count: 64))
            ).qualifiedSlots,
            8
        )
        XCTAssertEqual(try loadRelease(fixture, context: decodePathContext(fixture.context, slotCount: 4)).qualifiedSlots, 4)
        XCTAssertEqual(
            try loadRelease(
                fixture,
                context: decodePathContext(fixture.context, decodePathDigest: String(repeating: "e", count: 64), slotCount: 2)
            ).qualifiedSlots,
            4
        )
    }

    /// #2530 2.7: two decode-path-bound entries for one model on different
    /// hardware. Under a decode-path mismatch the entry for this Mac's
    /// hardware is selected, not the first entry in sort order.
    func testDecodePathMismatchStillPrefersTheEntryForThisHardware() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            entryEdit: { entry in
                entry["decode_path_digest"] = DecodePathIdentity.digest
                entry["metallib_sha256"] = Self.decodePathMetallib
            },
            precedingEntryEdits: [{ other in
                // "m1-max" sorts before the fixture's "m2-ultra".
                other["hardware_class"] = "m1-max"
                other["throughput_delta_ppm"] = 41_000
                other["decode_path_digest"] = DecodePathIdentity.digest
                other["metallib_sha256"] = Self.decodePathMetallib
            }]
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let otherDigest = String(repeating: "e", count: 64)

        let m2 = try loadRelease(fixture, context: decodePathContext(fixture.context, decodePathDigest: otherDigest))
        XCTAssertEqual(m2.throughputDeltaPPM, 42_000, "the M2 Ultra entry, not the first in sort order")
        let m1 = try loadRelease(
            fixture,
            context: decodePathContext(fixture.context, decodePathDigest: otherDigest, hardwareChip: "M1 Max")
        )
        XCTAssertEqual(m1.throughputDeltaPPM, 41_000)
        // Matched decode path: unchanged.
        XCTAssertEqual(try loadRelease(fixture, context: decodePathContext(fixture.context)).throughputDeltaPPM, 42_000)
        // No entry for this hardware: the first entry for the model, never a refusal.
        let m3 = try loadRelease(
            fixture,
            context: decodePathContext(fixture.context, decodePathDigest: otherDigest, hardwareChip: "M3 Ultra")
        )
        XCTAssertEqual(m3.throughputDeltaPPM, 41_000)
    }

    private func onDeviceSelfCheckReceipt(tokens: [Int]) -> NativeMTPSelfTestReceipt {
        NativeMTPSelfTestReceipt(
            version: NativeMTPSelfTestRunner.capability,
            tupleSHA256: String(repeating: "1", count: 64),
            challengeID: "challenge-1",
            challengeBankSHA256: String(repeating: "2", count: 64),
            servedSnapshotGeneration: 1,
            proposalDepth: 1,
            maxCompletionTokens: 8,
            promptTokenIDs: [1, 2, 3],
            generatedTokenIDs: tokens,
            terminalReason: .stop,
            acceptedTokens: 2,
            rejectedTokens: 0,
            bonusTokens: 1,
            committedTokens: tokens.count - 1,
            committedStateDigestSHA256: String(repeating: "3", count: 64),
            actualDecodePath: .nativeMTP,
            fallbackUsed: false
        )
    }

    /// SPEC-048 0.1.81: a decode-path digest that differs from the signed
    /// entry still admits the model, and a passing MTP-16 on-device
    /// self-check then serves native MTP.
    func testDigestMismatchWithPassingSelfCheckServesNative() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = DecodePathIdentity.digest
            entry["metallib_sha256"] = Self.decodePathMetallib
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let admitted = try loadRelease(
            fixture,
            context: decodePathContext(fixture.context, decodePathDigest: String(repeating: "e", count: 64))
        )
        XCTAssertEqual(admitted.modelID, fixture.context.modelID)

        let tokens = [11, 12, 13, 14]
        let verdict = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: tokens, mtpSeconds: 0.5, ordinaryTokens: tokens, ordinarySeconds: 1.0
        )
        XCTAssertTrue(ModelRuntime.nativeMTPSelfCheckServes(
            verdict: verdict, receipt: onDeviceSelfCheckReceipt(tokens: tokens)
        ))
    }

    /// The same admitted model with a failing self-check (token mismatch or
    /// no net gain) falls back to ordinary decode for that load.
    func testDigestMismatchWithFailingSelfCheckFallsBackToOrdinary() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = DecodePathIdentity.digest
            entry["metallib_sha256"] = Self.decodePathMetallib
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        _ = try loadRelease(
            fixture,
            context: decodePathContext(fixture.context, decodePathDigest: String(repeating: "e", count: 64))
        )

        let tokens = [11, 12, 13, 14]
        let mismatch = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: [11, 12, 99, 14], mtpSeconds: 0.5, ordinaryTokens: tokens, ordinarySeconds: 1.0
        )
        XCTAssertFalse(ModelRuntime.nativeMTPSelfCheckServes(
            verdict: mismatch, receipt: onDeviceSelfCheckReceipt(tokens: [11, 12, 99, 14])
        ))
        let slower = NativeMTPOnDeviceSelfCheck.decide(
            mtpTokens: tokens, mtpSeconds: 1.5, ordinaryTokens: tokens, ordinarySeconds: 1.0
        )
        XCTAssertFalse(ModelRuntime.nativeMTPSelfCheckServes(
            verdict: slower, receipt: onDeviceSelfCheckReceipt(tokens: tokens)
        ))
    }

    /// SPEC-048 0.1.81: a passing self-check logs its challenge output in
    /// the bank record shape a same-architecture variant's entry takes.
    func testPassingSelfCheckLogsABankReadyRecord() throws {
        let line = try XCTUnwrap(ModelRuntime.nativeMTPSelfCheckRecordLogLine(onDeviceSelfCheckReceipt(tokens: [11, 12])))
        XCTAssertTrue(line.hasPrefix("event=native_mtp_self_check_record challenge_id=challenge-1 record="))
        let json = try XCTUnwrap(line.split(separator: " ", maxSplits: 2).last?.dropFirst("record=".count))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(record["expected_token_ids"] as? [Int], [11, 12])
        XCTAssertEqual(record["expected_terminal_reason"] as? String, "stop")
        XCTAssertEqual(record["expected_committed_state_sha256"] as? String, String(repeating: "3", count: 64))
        XCTAssertEqual((record["expected_counters"] as? [String: Int])?["committed"], 1)
    }

    /// The binding is both fields or neither.
    func testDecodePathBindingRequiresDigestAndMetallibTogether() throws {
        let digestOnly = try makeReleaseEnvelopeFixture(entryEdit: { $0["decode_path_digest"] = DecodePathIdentity.digest })
        defer { try? FileManager.default.removeItem(at: digestOnly.base.root) }
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(digestOnly, context: decodePathContext(digestOnly.context)),
            .missingField("$.entries[0].metallib_sha256")
        )
        let metallibOnly = try makeReleaseEnvelopeFixture(entryEdit: { $0["metallib_sha256"] = Self.decodePathMetallib })
        defer { try? FileManager.default.removeItem(at: metallibOnly.base.root) }
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(metallibOnly, context: decodePathContext(metallibOnly.context)),
            .missingField("$.entries[0].decode_path_digest")
        )
        let malformed = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = "not-a-digest"
            entry["metallib_sha256"] = Self.decodePathMetallib
        })
        defer { try? FileManager.default.removeItem(at: malformed.base.root) }
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(malformed, context: decodePathContext(malformed.context)),
            .invalidValue("$.entries[0].decode_path_digest")
        )
    }

    /// Old-format entries (no decode-path fields, as published for CLI
    /// 1.8.258-1.8.260) keep the 0.1.32 model-keyed rule on a new CLI.
    func testOldFormatEntryStaysModelKeyedOnANewCLI() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let context = decodePathContext(
            fixture.context,
            decodePathDigest: String(repeating: "e", count: 64),
            metallibSHA256: nil,
            upstreamMLXSwiftLMRevision: String(repeating: "f", count: 40)
        )
        XCTAssertNoThrow(try loadRelease(fixture, context: context))
    }

    /// Exact revocation still blocks a decode-path entry.
    func testRevokedDecodePathEntryIsRefused() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["decode_path_digest"] = DecodePathIdentity.digest
            entry["metallib_sha256"] = Self.decodePathMetallib
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let tuple = try loadRelease(fixture, context: decodePathContext(fixture.context)).tupleSHA256
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(
                fixture,
                context: decodePathContext(fixture.context, revokedTupleSHA256: [tuple])
            ),
            .tupleRevoked(tuple)
        )
    }

    func testReleaseEnvelopeBindsNativeActiveRowBoundIntoTupleIdentity() throws {
        let gated = try makeReleaseEnvelopeFixture(entryEdit: { $0["max_native_active_rows"] = 1 })
        defer { try? FileManager.default.removeItem(at: gated.base.root) }
        let ungated = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: ungated.base.root) }

        let gatedCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: gated.sidecarData,
            signatureData: gated.signatureData,
            snapshotRoot: gated.base.snapshot,
            context: gated.context,
            trustedKeyring: gated.base.trustedKeyring,
            resolvedArtifactAuthority: gated.authority
        )
        let ungatedCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: ungated.sidecarData,
            signatureData: ungated.signatureData,
            snapshotRoot: ungated.base.snapshot,
            context: ungated.context,
            trustedKeyring: ungated.base.trustedKeyring,
            resolvedArtifactAuthority: ungated.authority
        )

        XCTAssertEqual(gatedCapability.maxNativeActiveRows, 1)
        XCTAssertEqual(ungatedCapability.maxNativeActiveRows, 8)
        XCTAssertNotEqual(gatedCapability.tupleSHA256, ungatedCapability.tupleSHA256)
    }

    func testReleaseEnvelopeSampledRequestProfileAdmitsSamplingInsideTupleIdentity() throws {
        let sampled = try makeReleaseEnvelopeFixture(entryEdit: {
            $0["request_feature_profile"] = "native_mtp_sampled_text_v1"
        })
        defer { try? FileManager.default.removeItem(at: sampled.base.root) }
        let greedy = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: greedy.base.root) }

        let sampledCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: sampled.sidecarData,
            signatureData: sampled.signatureData,
            snapshotRoot: sampled.base.snapshot,
            context: sampled.context,
            trustedKeyring: sampled.base.trustedKeyring,
            resolvedArtifactAuthority: sampled.authority
        )
        let greedyCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: greedy.sidecarData,
            signatureData: greedy.signatureData,
            snapshotRoot: greedy.base.snapshot,
            context: greedy.context,
            trustedKeyring: greedy.base.trustedKeyring,
            resolvedArtifactAuthority: greedy.authority
        )

        XCTAssertTrue(sampledCapability.supportsSampling)
        XCTAssertFalse(greedyCapability.supportsSampling)
        XCTAssertNotEqual(sampledCapability.tupleSHA256, greedyCapability.tupleSHA256)

        for profile in ["native_mtp_sampled_text_v2", "native_mtp_greedy_text", ""] {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: { $0["request_feature_profile"] = profile })
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(
                try rejectedReleaseEnvelopeError(fixture),
                .invalidValue("$.entries[0].request_feature_profile"),
                profile
            )
        }
    }

    /// Cross-language golden: the Python sidecar generator
    /// (scripts/native_mtp_admission_sidecar.py) and this consumer compute the
    /// same native_mtp_admission_tuple_sha256 for the same sidecar bytes.
    func testGoldenSidecarTupleIdentityMatchesPythonGenerator() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/tests/fixtures/native_mtp_admission_golden.json")
        let data = try Data(contentsOf: url)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reserialized = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        XCTAssertEqual(reserialized, data, "generator bytes are not the canonical sorted form")
        XCTAssertEqual(
            try NativeMTPAdmissionSidecar.admissionTupleSHA256ForTesting(object),
            "eac0736b406e032013a6fd7893a306be1b57b6a8a374e655c3ce209770d3d0b4"
        )
    }

    func testReleaseEnvelopeBindsSignedPromptBoundIntoCapabilityAndTupleIdentity() throws {
        let capped = try makeReleaseEnvelopeFixture(entryEdit: { $0["max_prompt_tokens"] = 4096 })
        defer { try? FileManager.default.removeItem(at: capped.base.root) }
        let uncapped = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: uncapped.base.root) }

        let cappedCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: capped.sidecarData,
            signatureData: capped.signatureData,
            snapshotRoot: capped.base.snapshot,
            context: capped.context,
            trustedKeyring: capped.base.trustedKeyring,
            resolvedArtifactAuthority: capped.authority
        )
        let uncappedCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: uncapped.sidecarData,
            signatureData: uncapped.signatureData,
            snapshotRoot: uncapped.base.snapshot,
            context: uncapped.context,
            trustedKeyring: uncapped.base.trustedKeyring,
            resolvedArtifactAuthority: uncapped.authority
        )

        XCTAssertEqual(cappedCapability.maxPromptTokens, 4096)
        XCTAssertEqual(uncappedCapability.maxPromptTokens, 32768)
        XCTAssertNotEqual(cappedCapability.tupleSHA256, uncappedCapability.tupleSHA256)

        let cases: [(String, (inout [String: Any]) -> Void, NativeMTPAdmissionSidecarError)] = [
            ("missing", { $0.removeValue(forKey: "max_prompt_tokens") },
             .missingField("$.entries[0].max_prompt_tokens")),
            ("zero", { $0["max_prompt_tokens"] = 0 },
             .invalidValue("$.entries[0].max_prompt_tokens")),
            ("above schema maximum", { $0["max_prompt_tokens"] = 1_048_577 },
             .invalidValue("$.entries[0].max_prompt_tokens")),
            ("string", { $0["max_prompt_tokens"] = "4096" },
             .wrongType("$.entries[0].max_prompt_tokens")),
        ]
        for (name, edit, expected) in cases {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: edit)
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), expected, name)
        }
    }

    func testReleaseEnvelopeRejectsNativeActiveRowBoundOutsideQualifiedSlots() throws {
        let cases: [(String, (inout [String: Any]) -> Void, NativeMTPAdmissionSidecarError)] = [
            ("missing", { $0.removeValue(forKey: "max_native_active_rows") },
             .missingField("$.entries[0].max_native_active_rows")),
            ("zero", { $0["max_native_active_rows"] = 0 },
             .invalidValue("$.entries[0].max_native_active_rows")),
            ("above schema maximum", { $0["max_native_active_rows"] = 9 },
             .invalidValue("$.entries[0].max_native_active_rows")),
            ("string", { $0["max_native_active_rows"] = "1" },
             .wrongType("$.entries[0].max_native_active_rows")),
            ("above qualified slots", { entry in
                entry["qualified_slots"] = 4
                var baseline = entry["ordinary_baseline"] as! [String: Any]
                baseline["qualified_slots"] = 4
                entry["ordinary_baseline"] = baseline
                entry["max_native_active_rows"] = 5
            }, .invalidValue("$.entries[0].max_native_active_rows")),
        ]
        for (name, edit, expected) in cases {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: edit)
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), expected, name)
        }
    }

    /// SPEC-023-R024 / SPEC-048 0.1.23: a native verification row carries
    /// `proposal_depth + 1` tokens and must stay inside the fused MoE envelope
    /// of seven tokens per row, so every depth bound stops at six.
    func testProposalDepthBoundsStayInsideTheFusedRowEnvelope() throws {
        XCTAssertEqual(nativeMTPMaximumProposalDepth, 6)
        let envelope = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["proposal_depth"] = 7
            entry["complete_window_bytes_by_depth"] = [1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072]
        })
        defer { try? FileManager.default.removeItem(at: envelope.base.root) }
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(envelope),
            .invalidValue("$.entries[0].proposal_depth")
        )

        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for key in ["max_proposal_depth", "adaptation_max_depth"] {
            XCTAssertEqual(
                try rejectedError(fixture.mutatingRoot({ root in
                    var mtp = root["mtp"] as! [String: Any]
                    mtp[key] = 7
                    root["mtp"] = mtp
                }), fixture: fixture),
                .invalidValue("$.mtp.\(key)"),
                key
            )
        }
    }

    func testReleaseEnvelopeRejectsLegacySHA256HashAlgorithm() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["hash_algorithm"] = "sha256"
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture),
            .invalidValue("$.entries[0].hash_algorithm")
        )
    }

    func testReleaseEnvelopeAcceptsClosedMLXAffineQuantization() throws {
        let digest = String(repeating: "a", count: 64)
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["quantization"] = [
                "kind": "mlx_affine",
                "packed_data_dtype": "uint32",
                "packed_layout": "mlx_array_native_v1",
                "scale_dtype": "bfloat16",
                "scale_layout": "per_block",
                "block_size_elements": 64,
                "alignment_bytes": NSNull(),
                "padding_rule": "none",
                "unquantized_exceptions": ["mtp/layers.0.norm"],
                "per_layer_exceptions": ["target/model.layers.0.mlp.gate"],
                "representation_manifest_sha256": digest,
            ]
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        )

        XCTAssertEqual(capability.quantization.target, "mlx_affine_4bit")
        XCTAssertEqual(capability.quantization.mtp, "mlx_affine_4bit")
        XCTAssertEqual(capability.quantization.representationManifestSHA256, digest)
        XCTAssertEqual(capability.quantization.unquantizedExceptions, ["mtp/layers.0.norm"])
        XCTAssertEqual(capability.quantization.perLayerExceptions, ["target/model.layers.0.mlp.gate"])
    }

    /// SPEC-048-R002 (0.1.111): for `gemma4_mtp_v1` the release `mlx_affine`
    /// kind names an 8-bit target and a bfloat16 assistant; every other
    /// adapter keeps the 4-bit pair.
    func testReleaseEnvelopeMapsGemma4MLXAffineToAnEightBitTargetAndBF16Assistant() throws {
        let digest = String(repeating: "a", count: 64)
        let fixture = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { entry in
                entry["mtp_family_adapter"] = "gemma4_mtp_v1"
                entry["max_native_active_rows"] = 1
                entry["quantization"] = [
                    "kind": "mlx_affine",
                    "packed_data_dtype": "uint32",
                    "packed_layout": "mlx_array_native_v1",
                    "scale_dtype": "bfloat16",
                    "scale_layout": "per_block",
                    "block_size_elements": 64,
                    "alignment_bytes": NSNull(),
                    "padding_rule": "none",
                    "unquantized_exceptions": [],
                    "per_layer_exceptions": [],
                    "representation_manifest_sha256": digest,
                ]
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        )
        XCTAssertEqual(capability.familyAdapter, "gemma4_mtp_v1")
        XCTAssertEqual(capability.quantization.target, "mlx_affine_8bit")
        XCTAssertEqual(capability.quantization.mtp, "bf16")
        XCTAssertEqual(capability.quantization.blockSizeElements, 64)
        XCTAssertEqual(capability.quantization.representationManifestSHA256, digest)
    }

    /// SPEC-048 (0.1.130) `inkling2_dspark_v1`: a serial native tuple. The
    /// release `mlx_oq4e` kind names the oQ4e target and the bf16 draft; the
    /// entry signs one qualified slot, one native row, the greedy profile and
    /// three draft layers, and the capability's cache class is
    /// `serial_native`.
    private static func inkling2Quantization(_ edit: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
        var value: [String: Any] = [
            "kind": "mlx_oq4e",
            "packed_data_dtype": "uint32",
            "packed_layout": "mlx_array_native_v1",
            "scale_dtype": "bfloat16",
            "scale_layout": "per_block",
            "block_size_elements": 64,
            "alignment_bytes": NSNull(),
            "padding_rule": "none",
            "unquantized_exceptions": [],
            "per_layer_exceptions": [],
            "representation_manifest_sha256": String(repeating: "b", count: 64),
        ]
        edit(&value)
        return value
    }

    private static func inkling2Entry(_ entry: inout [String: Any]) {
        entry["mtp_family_adapter"] = "inkling2_dspark_v1"
        entry["mtp_head_count"] = 3
        entry["mtp_state_class"] = "hybrid_stageable_rewindable"
        entry["cache_state_classes"] = ["hybrid_stageable_rewindable"]
        entry["qualified_slots"] = 1
        entry["max_native_active_rows"] = 1
        entry["request_feature_profile"] = "native_mtp_greedy_text_v1"
        entry["quantization"] = inkling2Quantization()
        var baseline = entry["ordinary_baseline"] as! [String: Any]
        baseline["qualified_slots"] = 1
        entry["ordinary_baseline"] = baseline
    }

    func testReleaseEnvelopeAdmitsTheInkling2SerialNativeTuple() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { Self.inkling2Entry(&$0) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        )
        XCTAssertEqual(capability.familyAdapter, "inkling2_dspark_v1")
        XCTAssertEqual(capability.sourceLayout, "checkpoint_mtp")
        XCTAssertEqual(capability.cacheClass, NativeMTPAdmissionSidecar.serialNativeCacheClass)
        XCTAssertEqual(capability.stateClass, "hybrid_stageable_rewindable")
        XCTAssertEqual(capability.predictionLayerCount, 3)
        XCTAssertEqual(capability.maxNativeActiveRows, 1)
        XCTAssertEqual(capability.quantization.target, "mlx_oq4e")
        XCTAssertEqual(capability.quantization.mtp, "bf16")
        XCTAssertEqual(capability.quantization.blockSizeElements, 64)
        XCTAssertEqual(capability.quantization.representationManifestSHA256, String(repeating: "b", count: 64))
        XCTAssertTrue(NativeMTPAdmissionSidecar.isSerialNativeFamilyAdapter("inkling2_dspark_v1"))
        for adapter in ["glm5_next_mtp_v1", "deepseek_v4_dspark_v1", "gemma4_mtp_v1", "qwen3_5_mtp_v1"] {
            XCTAssertFalse(NativeMTPAdmissionSidecar.isSerialNativeFamilyAdapter(adapter), adapter)
        }
        XCTAssertEqual(NativeMTPAdmissionSidecar.maxNativeActiveRowsBound(familyAdapter: "inkling2_dspark_v1"), 1)
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "inkling2_dspark_v1"), "checkpoint_mtp")
        XCTAssertEqual(
            NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: "inkling2_dspark_v1"),
            [NativeMTPAdmissionSidecar.greedyRequestFeatureProfile]
        )
    }

    func testReleaseEnvelopeRejectsInkling2TuplesOutsideTheSerialShape() throws {
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("two slots", { entry in
                entry["qualified_slots"] = 2
                var baseline = entry["ordinary_baseline"] as! [String: Any]
                baseline["qualified_slots"] = 2
                entry["ordinary_baseline"] = baseline
            }),
            ("two native rows", { $0["max_native_active_rows"] = 2 }),
            ("baseline slots differ", { entry in
                var baseline = entry["ordinary_baseline"] as! [String: Any]
                baseline["qualified_slots"] = 2
                entry["ordinary_baseline"] = baseline
            }),
            ("sampled profile", { $0["request_feature_profile"] = "native_mtp_sampled_text_v1" }),
            ("four draft layers", { $0["mtp_head_count"] = 4 }),
            ("base quantization", { entry in
                entry["quantization"] = Self.inkling2Quantization {
                    $0["kind"] = "base"
                    $0["packed_data_dtype"] = "none"
                    $0["packed_layout"] = "none"
                    $0["scale_dtype"] = "none"
                    $0["scale_layout"] = "none"
                    $0["block_size_elements"] = NSNull()
                }
            }),
            ("oq4e block 32", { $0["quantization"] = Self.inkling2Quantization { $0["block_size_elements"] = 32 } }),
            ("oq4e f16 scales", { $0["quantization"] = Self.inkling2Quantization { $0["scale_dtype"] = "float16" } }),
            ("oq4e exceptions", { $0["quantization"] = Self.inkling2Quantization {
                $0["per_layer_exceptions"] = ["target/model.layers.0.mlp.gate"]
            } }),
        ]
        for (label, edit) in cases {
            let fixture = try makeReleaseEnvelopeFixture(
                prepareSnapshot: { base in try Self.embeddedLayout(base) },
                entryEdit: { entry in
                    Self.inkling2Entry(&entry)
                    edit(&entry)
                }
            )
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertThrowsError(try NativeMTPAdmissionSidecar.load(
                sidecarData: fixture.sidecarData,
                signatureData: fixture.signatureData,
                snapshotRoot: fixture.base.snapshot,
                context: fixture.context,
                trustedKeyring: fixture.base.trustedKeyring,
                resolvedArtifactAuthority: fixture.authority
            ), label)
        }
    }

    /// SPEC-048 (0.1.130): the `mlx_oq4e` kind and a one-slot tuple stay
    /// Inkling-only; every other adapter keeps two to eight slots.
    func testReleaseEnvelopeKeepsOQ4eAndOneSlotInklingOnly() throws {
        let oq4e = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { entry in
                entry["mtp_family_adapter"] = "glm5_next_mtp_v1"
                entry["max_native_active_rows"] = 1
                entry["quantization"] = Self.inkling2Quantization()
            }
        )
        defer { try? FileManager.default.removeItem(at: oq4e.base.root) }
        XCTAssertEqual(try rejectedReleaseEnvelopeError(oq4e), .invalidValue("$.entries[0].quantization"))

        let oneSlot = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { entry in
                entry["mtp_family_adapter"] = "glm5_next_mtp_v1"
                entry["max_native_active_rows"] = 1
                entry["qualified_slots"] = 1
                var baseline = entry["ordinary_baseline"] as! [String: Any]
                baseline["qualified_slots"] = 1
                entry["ordinary_baseline"] = baseline
            }
        )
        defer { try? FileManager.default.removeItem(at: oneSlot.base.root) }
        XCTAssertEqual(try rejectedReleaseEnvelopeError(oneSlot), .invalidValue("$.entries[0].qualified_slots"))
    }

    func testReleaseEnvelopeRejectsInvalidMLXAffineExceptionsAndRepresentationFields() throws {
        func affine(_ edit: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
            var value: [String: Any] = [
                "kind": "mlx_affine",
                "packed_data_dtype": "uint32",
                "packed_layout": "mlx_array_native_v1",
                "scale_dtype": "bfloat16",
                "scale_layout": "per_block",
                "block_size_elements": 64,
                "alignment_bytes": NSNull(),
                "padding_rule": "none",
                "unquantized_exceptions": [],
                "per_layer_exceptions": ["mtp/layers.0.mlp.gate", "target/model.layers.0.mlp.gate"],
                "representation_manifest_sha256": String(repeating: "a", count: 64),
            ]
            edit(&value)
            return value
        }
        let cases: [([String: Any], NativeMTPAdmissionSidecarError)] = [
            (affine { $0["per_layer_exceptions"] = ["target/z", "mtp/a"] }, .invalidValue("$.entries[0].quantization.per_layer_exceptions")),
            (affine { $0["per_layer_exceptions"] = ["target/a", "target/a"] }, .invalidValue("$.entries[0].quantization.per_layer_exceptions")),
            // SPEC-023 v0.22.27: at most 1024 entries.
            (affine { $0["per_layer_exceptions"] = (0...1024).map { String(format: "target/module.%04d", $0) } }, .invalidValue("$.entries[0].quantization.per_layer_exceptions")),
            (affine { $0["unquantized_exceptions"] = ["model.layers.0.mlp.down_proj"] }, .invalidValue("$.entries[0].quantization.unquantized_exceptions")),
            (affine { $0["packed_data_dtype"] = "uint8" }, .invalidValue("$.entries[0].quantization")),
            (affine { $0["packed_layout"] = "none" }, .invalidValue("$.entries[0].quantization")),
            (affine { $0["scale_dtype"] = "float16" }, .invalidValue("$.entries[0].quantization")),
            (affine { $0["scale_layout"] = "none" }, .invalidValue("$.entries[0].quantization")),
            (affine { $0["block_size_elements"] = 16 }, .invalidValue("$.entries[0].quantization")),
            (affine { $0["alignment_bytes"] = 16 }, .invalidValue("$.entries[0].quantization")),
        ]

        for (quantization, expected) in cases {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: { $0["quantization"] = quantization })
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), expected)
        }
    }

    func testMLXAffineScaleDTypeDoesNotBroadenLegacyMXFP8Grammar() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["quantization"] = [
                "kind": "mlx_mxfp8",
                "packed_data_dtype": "uint8",
                "packed_layout": "mlx_array_native_v1",
                "scale_dtype": "bfloat16",
                "scale_layout": "per_block",
                "block_size_elements": 32,
                "alignment_bytes": 16,
                "padding_rule": "zero_pad_to_alignment",
                "unquantized_exceptions": [],
                "per_layer_exceptions": [],
                "representation_manifest_sha256": String(repeating: "a", count: 64),
            ]
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture),
            .invalidValue("$.entries[0].quantization")
        )
    }

    func testBaseAndMXFP8ExceptionArraysAreFailClosed() throws {
        func quantization(kind: String, unquantized: [String], perLayer: [String]) -> [String: Any] {
            let isBase = kind == "base"
            return [
                "kind": kind,
                "packed_data_dtype": isBase ? "none" : "uint8",
                "packed_layout": isBase ? "none" : "mlx_array_native_v1",
                "scale_dtype": isBase ? "none" : "float16",
                "scale_layout": isBase ? "none" : "per_block",
                "block_size_elements": isBase ? NSNull() : 32,
                "alignment_bytes": isBase ? NSNull() : 16,
                "padding_rule": isBase ? "none" : "zero_pad_to_alignment",
                "unquantized_exceptions": unquantized,
                "per_layer_exceptions": perLayer,
                "representation_manifest_sha256": String(repeating: "a", count: 64),
            ]
        }
        let cases: [([String: Any], NativeMTPAdmissionSidecarError)] = [
            // `base` admits no exceptions at all, even well-formed ones.
            (quantization(kind: "base", unquantized: ["target/model.norm"], perLayer: []), .invalidValue("$.entries[0].quantization")),
            (quantization(kind: "base", unquantized: [], perLayer: ["mtp/fc"]), .invalidValue("$.entries[0].quantization")),
            // R024 prefix grammar applies to every kind, not only mlx_affine.
            (quantization(kind: "base", unquantized: ["model.norm"], perLayer: []), .invalidValue("$.entries[0].quantization.unquantized_exceptions")),
            (quantization(kind: "mlx_mxfp8", unquantized: [], perLayer: ["model.layers.0.mlp.gate"]), .invalidValue("$.entries[0].quantization.per_layer_exceptions")),
            (quantization(kind: "mlx_mxfp8", unquantized: ["target/a/b"], perLayer: []), .invalidValue("$.entries[0].quantization.unquantized_exceptions")),
        ]
        for (value, expected) in cases {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: { $0["quantization"] = value })
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), expected)
        }
    }

    /// SPEC-023 v0.22.27: an exceptions array of up to 1024 entries parses
    /// (the GLM-5.3-Flash artifact records 554 per-module overrides).
    func testReleaseEnvelopeAcceptsUpTo1024QuantizationExceptions() throws {
        let names = (0..<1024).map { String(format: "target/language_model.model.layers.%04d.mlp.down_proj", $0) }
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["quantization"] = [
                "kind": "mlx_affine",
                "packed_data_dtype": "uint32",
                "packed_layout": "mlx_array_native_v1",
                "scale_dtype": "bfloat16",
                "scale_layout": "per_block",
                "block_size_elements": 64,
                "alignment_bytes": NSNull(),
                "padding_rule": "none",
                "unquantized_exceptions": [],
                "per_layer_exceptions": names,
                "representation_manifest_sha256": String(repeating: "a", count: 64),
            ]
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        )
        XCTAssertEqual(capability.quantization.perLayerExceptions.count, 1024)
    }

    func testReleaseEnvelopeAcceptsDeepseekThreeStagesAtIndependentProposalDepth() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { entry in
                entry["mtp_family_adapter"] = "deepseek_v4_dspark_v1"
                entry["mtp_head_count"] = 3
                entry["proposal_depth"] = 5
                entry["complete_window_bytes_by_depth"] = [1024, 2048, 4096, 8192, 16384, 32768]
                entry["request_feature_profile"] = "native_mtp_greedy_text_v1"
                entry["quantization"] = [
                    "kind": "mlx_mxfp4_mxfp8", "packed_data_dtype": "uint32",
                    "packed_layout": "mlx_array_native_v1", "scale_dtype": "uint8",
                    "scale_layout": "per_block", "block_size_elements": 32,
                    "alignment_bytes": NSNull(), "padding_rule": "none",
                    "unquantized_exceptions": ["target/embed", "target/head"],
                    "per_layer_exceptions": ["target/mtp.0.main_proj"],
                    "representation_manifest_sha256": String(repeating: "a", count: 64),
                ]
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData, signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot, context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring, resolvedArtifactAuthority: fixture.authority
        )
        XCTAssertEqual(capability.sourceLayout, "checkpoint_mtp")
        XCTAssertEqual(capability.predictionLayerCount, 3)
        XCTAssertEqual(capability.maxProposalDepth, 5)
        XCTAssertEqual(capability.quantization.target, "mlx_mxfp4_mxfp8")
        XCTAssertEqual(capability.quantization.blockSizeElements, 32)
    }

    func testReleaseEntrySourceLayoutIsDerivedFromTheAdapter() {
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "glm5_next_mtp_v1"), "checkpoint_mtp")
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "qwen3_5_mtp_v1"), "separate_artifact")
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "qwen3_mtp_v1"), "separate_artifact")
    }

    /// SPEC-048-R002 `checkpoint_mtp`: the MTP member is the target directory
    /// itself, its manifest is the target's config.json, and capture copies the
    /// directory once.
    func testReleaseEnvelopeAcceptsEmbeddedCheckpointMTPAndCapturesTheTargetOnce() throws {
        let fixture = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: { $0["mtp_family_adapter"] = "glm5_next_mtp_v1"; $0["max_native_active_rows"] = 1 }
        )
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority,
            captureArtifacts: true
        )
        XCTAssertEqual(capability.sourceLayout, "checkpoint_mtp")
        XCTAssertEqual(capability.mtpArtifactSHA256, capability.targetArtifactSHA256)
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertEqual(captured.mtpURL, captured.targetURL)
        XCTAssertEqual(captured.manifestURL, captured.targetURL.appendingPathComponent("config.json"))
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, fixture.authority.hash)
    }

    /// Greedy GLM proposals use exact target-sample matching. Only a signed
    /// sampled profile grants sampled admission; the greedy profile keeps it off.
    func testEmbeddedGLMAdapterAdmitsTheSignedSampledProfile() throws {
        let sampled = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: {
                $0["mtp_family_adapter"] = "glm5_next_mtp_v1"; $0["max_native_active_rows"] = 1
                $0["request_feature_profile"] = "native_mtp_sampled_text_v1"
            }
        )
        defer { try? FileManager.default.removeItem(at: sampled.base.root) }
        let sampledCapability = try NativeMTPAdmissionSidecar.load(
            sidecarData: sampled.sidecarData,
            signatureData: sampled.signatureData,
            snapshotRoot: sampled.base.snapshot,
            context: sampled.context,
            trustedKeyring: sampled.base.trustedKeyring,
            resolvedArtifactAuthority: sampled.authority
        )
        XCTAssertTrue(sampledCapability.supportsSampling)
        XCTAssertEqual(sampledCapability.maxNativeActiveRows, 1)

        let greedy = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: {
                $0["mtp_family_adapter"] = "glm5_next_mtp_v1"; $0["max_native_active_rows"] = 1
                $0["request_feature_profile"] = "native_mtp_greedy_text_v1"
            }
        )
        defer { try? FileManager.default.removeItem(at: greedy.base.root) }
        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: greedy.sidecarData,
            signatureData: greedy.signatureData,
            snapshotRoot: greedy.base.snapshot,
            context: greedy.context,
            trustedKeyring: greedy.base.trustedKeyring,
            resolvedArtifactAuthority: greedy.authority
        )
        XCTAssertFalse(capability.supportsSampling)

        XCTAssertEqual(
            NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: "glm5_next_mtp_v1"),
            ["native_mtp_greedy_text_v1", "native_mtp_sampled_text_v1"]
        )
        XCTAssertEqual(
            NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: "qwen3_5_mtp_v1"),
            ["native_mtp_greedy_text_v1", "native_mtp_sampled_text_v1"]
        )
    }

    func testEmbeddedArtifactLayoutDoesNotConflateRequestProfiles() {
        let sampledProfiles: Set<String> = ["native_mtp_greedy_text_v1", "native_mtp_sampled_text_v1"]
        for family in ["glm5_next_mtp_v1", "qwen3_5_mtp_v1"] {
            XCTAssertEqual(NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: family), sampledProfiles)
        }
        XCTAssertEqual(
            NativeMTPAdmissionSidecar.allowedRequestFeatureProfiles(familyAdapter: "deepseek_v4_dspark_v1"),
            ["native_mtp_greedy_text_v1"]
        )
        for family in ["glm5_next_mtp_v1", "deepseek_v4_dspark_v1"] {
            XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: family), "checkpoint_mtp")
        }
    }

    func testEmbeddedGLMImplementationCeilingAllowsFutureSignedTwoAndFourRowBounds() throws {
        for bound in [1, 2, 4] {
            let fixture = try makeReleaseEnvelopeFixture(
                prepareSnapshot: { base in try Self.embeddedLayout(base) },
                entryEdit: {
                    $0["mtp_family_adapter"] = "glm5_next_mtp_v1"
                    $0["max_native_active_rows"] = bound
                }
            )
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            let capability = try NativeMTPAdmissionSidecar.load(
                sidecarData: fixture.sidecarData, signatureData: fixture.signatureData,
                snapshotRoot: fixture.base.snapshot, context: fixture.context,
                trustedKeyring: fixture.base.trustedKeyring, resolvedArtifactAuthority: fixture.authority)
            XCTAssertEqual(capability.maxNativeActiveRows, bound)
            let config = try XCTUnwrap(capability.adaptationConfig)
            XCTAssertEqual(config.qualifiedMaximumDepth, capability.maxProposalDepth)
            XCTAssertEqual(config.decreaseThresholdPPM, 1)
            XCTAssertEqual(config.increaseThresholdPPM, 2)
            XCTAssertEqual(config.maxVerificationPositionsPerCommittedMilli, 1000)
        }
        let wide = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            entryEdit: {
                $0["mtp_family_adapter"] = "glm5_next_mtp_v1"
                $0["max_native_active_rows"] = 5
            }
        )
        defer { try? FileManager.default.removeItem(at: wide.base.root) }
        XCTAssertEqual(try rejectedReleaseEnvelopeError(wide), .invalidValue("$.entries[0].max_native_active_rows"))
        XCTAssertEqual(NativeMTPAdmissionSidecar.maxNativeActiveRowsBound(familyAdapter: "glm5_next_mtp_v1"), 4)
        XCTAssertNil(NativeMTPAdmissionSidecar.maxNativeActiveRowsBound(familyAdapter: "qwen3_5_mtp_v1"))
        XCTAssertEqual(NativeMTPAdmissionSidecar.maxNativeActiveRowsBound(familyAdapter: "gemma4_mtp_v1"), 1)
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "gemma4_mtp_v1"), "checkpoint_mtp")
        XCTAssertEqual(NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: "qwen3_5_mtp_v1"), "separate_artifact")
    }

    func testReleaseEnvelopeRejectsEmbeddedAdapterWithASeparateMTPMember() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { $0["mtp_family_adapter"] = "glm5_next_mtp_v1"; $0["max_native_active_rows"] = 1 })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        XCTAssertEqual(try rejectedReleaseEnvelopeError(fixture), .invalidValue("$.artifacts.mtp"))

        let wrongManifest = try makeReleaseEnvelopeFixture(
            prepareSnapshot: { base in try Self.embeddedLayout(base) },
            mutateProjectionArtifacts: { artifacts in
                artifacts["manifest"] = artifacts["tokenizer"]
            },
            entryEdit: { $0["mtp_family_adapter"] = "glm5_next_mtp_v1"; $0["max_native_active_rows"] = 1 }
        )
        defer { try? FileManager.default.removeItem(at: wrongManifest.base.root) }
        XCTAssertThrowsError(try NativeMTPAdmissionSidecar.load(
            sidecarData: wrongManifest.sidecarData,
            signatureData: wrongManifest.signatureData,
            snapshotRoot: wrongManifest.base.snapshot,
            context: wrongManifest.context,
            trustedKeyring: wrongManifest.base.trustedKeyring,
            resolvedArtifactAuthority: wrongManifest.authority
        ))
    }

    /// SPEC-048-R002 (0.1.35): a sidecar naming two models carries the v2
    /// projection keyed by model_key; the v1 form serves only one model.
    func testMultiModelSidecarReadsTheV2ProjectionByModelKey() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let snapshot = fixture.base.snapshot
        let digests = fixture.base.digests
        let layout = ReleaseLayout(
            targetPath: "target.safetensors",
            targetSHA256: digests["target.safetensors"]!,
            mtpPath: "mtp.safetensors",
            mtpSHA256: digests["mtp.safetensors"]!,
            tokenizerPath: "tokenizer.json",
            tokenizerSHA256: digests["tokenizer.json"]!,
            manifestPath: "mtp-manifest.json",
            manifestSHA256: digests["mtp-manifest.json"]!
        )
        let artifacts: [String: Any] = [
            "target": ["path": layout.targetPath, "sha256": layout.targetSHA256],
            "mtp": ["path": layout.mtpPath, "sha256": layout.mtpSHA256],
            "tokenizer": ["path": layout.tokenizerPath, "sha256": layout.tokenizerSHA256],
            "manifest": ["path": layout.manifestPath, "sha256": layout.manifestSHA256],
        ]
        let otherKey = "zai-org/glm-5.3-flash"
        func load(projection: [String: Any]) throws -> NativeMTPAdmissionCapability {
            let projectionData = try Self.jsonData(projection)
            try projectionData.write(to: snapshot.appendingPathComponent("native-mtp-artifact-manifest.json"))
            var first = Self.releaseEntry(
                layout: layout,
                artifactManifestSHA256: Self.sha256Hex(projectionData),
                challengeBankSHA256: fixture.base.selfTestBankSHA256
            )
            first["max_native_active_rows"] = 8
            var second = first
            second["model_key"] = otherKey
            second["artifact_hash"] = String(repeating: "9", count: 64)
            var baseline = second["ordinary_baseline"] as! [String: Any]
            baseline["artifact_hash"] = String(repeating: "9", count: 64)
            second["ordinary_baseline"] = baseline
            let keyID = fixture.base.trustedKeyring.requiredKeyID
            let sidecarData = try Self.jsonData([
                "schema_version": NativeMTPAdmissionSidecar.schemaVersion,
                "release_id": Self.releaseID,
                "issued_at": Self.iso8601Seconds(Date().addingTimeInterval(-3600)),
                "expires_at": Self.iso8601Seconds(Date().addingTimeInterval(3600)),
                "signer_key_id": keyID,
                "challenge_bank_signer_key_id": fixture.base.selfTestSignerKeyID,
                "revocation_signer_key_id": keyID,
                "entries": [first, second],
            ])
            return try NativeMTPAdmissionSidecar.load(
                sidecarData: sidecarData,
                signatureData: fixture.base.signature(for: sidecarData),
                snapshotRoot: snapshot,
                context: fixture.context,
                trustedKeyring: fixture.base.trustedKeyring,
                resolvedArtifactAuthority: fixture.authority
            )
        }
        let v2: [String: Any] = [
            "schema_version": NativeMTPAdmissionSidecar.artifactProjectionSchemaV2,
            "models": [fixture.authority.modelKey: artifacts, otherKey: artifacts],
        ]
        let capability = try load(projection: v2)
        XCTAssertEqual(capability.modelID, fixture.authority.modelKey)
        XCTAssertEqual(capability.targetArtifactSHA256, layout.targetSHA256)

        let v1: [String: Any] = [
            "schema_version": NativeMTPAdmissionSidecar.artifactProjectionSchemaV1,
            "artifacts": artifacts,
        ]
        XCTAssertThrowsError(try load(projection: v1)) { error in
            XCTAssertEqual(error as? NativeMTPAdmissionSidecarError, .invalidValue("$.artifact_manifest.schema_version"))
        }
        let missingModel: [String: Any] = [
            "schema_version": NativeMTPAdmissionSidecar.artifactProjectionSchemaV2,
            "models": [fixture.authority.modelKey: artifacts],
        ]
        XCTAssertThrowsError(try load(projection: missingModel)) { error in
            XCTAssertEqual(error as? NativeMTPAdmissionSidecarError, .invalidValue("$.artifact_manifest.models"))
        }
        let extraKey: [String: Any] = [
            "schema_version": NativeMTPAdmissionSidecar.artifactProjectionSchemaV2,
            "models": [fixture.authority.modelKey: artifacts, otherKey: artifacts],
            "artifacts": artifacts,
        ]
        XCTAssertThrowsError(try load(projection: extraKey))
    }

    /// A single-model sidecar keeps reading the v1 projection unchanged.
    func testSingleModelSidecarStillReadsTheV1Projection() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        ))
    }

    private static func embeddedLayout(_ base: Fixture) throws -> ReleaseLayout {
        let targetDirectory = base.snapshot.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: base.snapshot.appendingPathComponent("target.safetensors"),
            to: targetDirectory.appendingPathComponent("model-00001-of-00002.safetensors")
        )
        try FileManager.default.moveItem(
            at: base.snapshot.appendingPathComponent("mtp.safetensors"),
            to: targetDirectory.appendingPathComponent("model-00002-of-00002.safetensors")
        )
        try FileManager.default.moveItem(
            at: base.snapshot.appendingPathComponent("tokenizer.json"),
            to: targetDirectory.appendingPathComponent("tokenizer.json")
        )
        try FileManager.default.moveItem(
            at: base.snapshot.appendingPathComponent("mtp-manifest.json"),
            to: targetDirectory.appendingPathComponent("config.json")
        )
        let targetDigest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
        return ReleaseLayout(
            targetPath: "target",
            targetSHA256: targetDigest,
            mtpPath: "target",
            mtpSHA256: targetDigest,
            tokenizerPath: "target/tokenizer.json",
            tokenizerSHA256: base.digests["tokenizer.json"]!,
            manifestPath: "target/config.json",
            manifestSHA256: base.digests["mtp-manifest.json"]!
        )
    }

    func testReleaseEnvelopeBindsSignedTokenizerDigestToProjection() throws {
        let fixture = try makeReleaseEnvelopeFixture(entryEdit: { entry in
            entry["tokenizer_sha256"] = String(repeating: "e", count: 64)
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture),
            .artifactDigestMismatch("$.entries.tokenizer_sha256")
        )
    }

    func testReleaseEnvelopeEnforcesSignedCacheStateClasses() throws {
        let cases: [[String]] = [
            // The admitted state class is absent from the signed classes.
            ["hybrid_stageable_rewindable"],
            // A class the runtime cannot stage and rewind.
            ["kv_quantized", "stageable_rewindable"],
        ]
        for classes in cases {
            let fixture = try makeReleaseEnvelopeFixture(entryEdit: { $0["cache_state_classes"] = classes })
            defer { try? FileManager.default.removeItem(at: fixture.base.root) }
            XCTAssertEqual(
                try rejectedReleaseEnvelopeError(fixture),
                .invalidValue("$.entries[0].cache_state_classes"),
                "\(classes)"
            )
        }

        let fixture = try makeReleaseEnvelopeFixture(entryEdit: {
            $0["cache_state_classes"] = ["hybrid_stageable_rewindable", "stageable_rewindable"]
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        XCTAssertNoThrow(try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority
        ))
    }

    func testReleaseEnvelopeRejectsTargetRootAndHashMismatch() throws {
        let fixture = try makeReleaseEnvelopeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(
                fixture,
                authority: fixture.authority(targetURLPath: fixture.base.root.appendingPathComponent("other-target").path)
            ),
            .liveTupleMismatch("$.artifact_authority.target_url")
        )
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: fixture.authority(targetSHA256: String(repeating: "8", count: 64))),
            .artifactDigestMismatch("$.artifact_authority.target_sha256")
        )
    }

    func testReleaseEnvelopeRejectsProjectionManifestReplacingTargetAuthority() throws {
        let fixture = try makeReleaseEnvelopeFixture(mutateProjectionArtifacts: { artifacts in
            artifacts["target"] = ["path": "invented-target.safetensors", "sha256": String(repeating: "7", count: 64)]
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture),
            .liveTupleMismatch("$.artifact_authority.target_url")
        )
    }

    func testReleaseEnvelopeAcceptsVerifiedMemberWithContainedAuxiliaryLayout() throws {
        let fixture = try makeReleaseEnvelopeFixture(prepareSnapshot: { base in
            let targetDirectory = base.snapshot.appendingPathComponent("target", isDirectory: true)
            let mtpDirectory = base.snapshot.appendingPathComponent("mtp", isDirectory: true)
            try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: mtpDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(
                at: base.snapshot.appendingPathComponent("target.safetensors"),
                to: targetDirectory.appendingPathComponent("model.safetensors")
            )
            try FileManager.default.moveItem(
                at: base.snapshot.appendingPathComponent("tokenizer.json"),
                to: targetDirectory.appendingPathComponent("tokenizer.json")
            )
            try FileManager.default.moveItem(
                at: base.snapshot.appendingPathComponent("mtp.safetensors"),
                to: mtpDirectory.appendingPathComponent("model.safetensors")
            )
            try FileManager.default.moveItem(
                at: base.snapshot.appendingPathComponent("mtp-manifest.json"),
                to: mtpDirectory.appendingPathComponent("config.json")
            )
            let targetDigest = try MLXSnapshotIdentity.compute(directory: targetDirectory).digest
            let mtpDigest = try MLXSnapshotIdentity.compute(directory: mtpDirectory).digest
            return ReleaseLayout(
                targetPath: "target",
                targetSHA256: targetDigest,
                mtpPath: "mtp",
                mtpSHA256: mtpDigest,
                tokenizerPath: "target/tokenizer.json",
                tokenizerSHA256: base.digests["tokenizer.json"]!,
                manifestPath: "mtp/config.json",
                manifestSHA256: base.digests["mtp-manifest.json"]!
            )
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: fixture.authority,
            captureArtifacts: true
        )

        XCTAssertEqual(capability.modelID, fixture.authority.modelKey)
        XCTAssertEqual(capability.targetArtifactSHA256, fixture.authority.hash)
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertTrue(captured.tokenizerURL.path.hasPrefix(captured.targetURL.path + "/"))
        XCTAssertTrue(captured.manifestURL.path.hasPrefix(captured.mtpURL.path + "/"))
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, fixture.authority.hash)
    }

    /// SPEC-023 §12.5 Stage A store layout: a fetched set keeps its members in
    /// a private directory, and its projection names the target and the
    /// drafter by content-addressed durable-store path.
    func testReleaseEnvelopeResolvesAStoreLayoutProjectionAgainstTheArtifactRoot() throws {
        var storeRoot = URL(fileURLWithPath: "/")
        var targetPath = ""
        let revision = String(repeating: "e", count: 40)
        let fixture = try makeReleaseEnvelopeFixture(prepareSnapshot: { base in
            storeRoot = base.root.appendingPathComponent("store", isDirectory: true)
            func place(_ repoID: String, _ files: [(String, String)]) throws -> (path: String, sha256: String) {
                let staging = base.root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                for (from, to) in files {
                    try FileManager.default.moveItem(
                        at: base.snapshot.appendingPathComponent(from),
                        to: staging.appendingPathComponent(to)
                    )
                }
                let digest = try MLXSnapshotIdentity.compute(directory: staging).digest
                let path = "\(repoID.replacingOccurrences(of: "/", with: "--"))/\(revision)/\(digest)"
                let destination = storeRoot.appendingPathComponent(path, isDirectory: true)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: staging, to: destination)
                return (path, digest)
            }
            let target = try place("mlx-community/Qwen3-MTP", [
                ("target.safetensors", "model.safetensors"), ("tokenizer.json", "tokenizer.json"),
            ])
            let drafter = try place("mlx-community/Qwen3-MTP-drafter", [
                ("mtp.safetensors", "model.safetensors"), ("mtp-manifest.json", "config.json"),
            ])
            targetPath = target.path
            return ReleaseLayout(
                targetPath: target.path,
                targetSHA256: target.sha256,
                mtpPath: drafter.path,
                mtpSHA256: drafter.sha256,
                tokenizerPath: target.path + "/tokenizer.json",
                tokenizerSHA256: base.digests["tokenizer.json"]!,
                manifestPath: drafter.path + "/config.json",
                manifestSHA256: base.digests["mtp-manifest.json"]!
            )
        })
        defer { try? FileManager.default.removeItem(at: fixture.base.root) }
        let authority = fixture.authority(
            targetURLPath: storeRoot.appendingPathComponent(targetPath, isDirectory: true).standardizedFileURL.path
        )

        // Resolved against the member directory, the store paths do not exist.
        XCTAssertEqual(
            try rejectedReleaseEnvelopeError(fixture, authority: authority),
            .liveTupleMismatch("$.artifact_authority.target_url")
        )

        let capability = try NativeMTPAdmissionSidecar.load(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.base.snapshot,
            artifactRoot: storeRoot,
            context: fixture.context,
            trustedKeyring: fixture.base.trustedKeyring,
            resolvedArtifactAuthority: authority,
            captureArtifacts: true
        )
        XCTAssertEqual(capability.targetArtifactSHA256, authority.hash)
        let captured = try XCTUnwrap(capability.capturedArtifacts)
        XCTAssertEqual(try MLXSnapshotIdentity.compute(directory: captured.targetURL).digest, authority.hash)
        XCTAssertTrue(captured.manifestURL.path.hasPrefix(captured.mtpURL.path + "/"))
        XCTAssertFalse(captured.targetURL.path.hasPrefix(storeRoot.path + "/"), "loads only the private capture")
    }

    private func rejectedError(
        _ data: Data,
        signatureData: Data? = nil,
        fixture: Fixture,
        context: NativeMTPAdmissionSidecar.RuntimeContext? = nil,
        trustedKeyring: NativeMTPAdmissionSidecar.TrustedKeyring? = nil
    ) throws -> NativeMTPAdmissionSidecarError {
        do {
            _ = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
                sidecarData: data,
                signatureData: signatureData ?? fixture.signature(for: data),
                snapshotRoot: fixture.snapshot,
                context: context ?? fixture.context,
                trustedKeyring: trustedKeyring ?? fixture.trustedKeyring
            )
            XCTFail("sidecar should reject")
            return .invalidValue("test did not reject")
        } catch let error as NativeMTPAdmissionSidecarError {
            return error
        }
    }

    private func rejectedReleaseEnvelopeError(
        _ fixture: ReleaseEnvelopeFixture,
        authority: NativeMTPResolvedArtifactAuthority? = nil,
        includeAuthority: Bool = true,
        context: NativeMTPAdmissionSidecar.RuntimeContext? = nil
    ) throws -> NativeMTPAdmissionSidecarError {
        do {
            _ = try NativeMTPAdmissionSidecar.load(
                sidecarData: fixture.sidecarData,
                signatureData: fixture.signatureData,
                snapshotRoot: fixture.base.snapshot,
                context: context ?? fixture.context,
                trustedKeyring: fixture.base.trustedKeyring,
                resolvedArtifactAuthority: includeAuthority ? (authority ?? fixture.authority) : nil
            )
            XCTFail("release envelope should reject")
            return .invalidValue("test did not reject")
        } catch let error as NativeMTPAdmissionSidecarError {
            return error
        }
    }

    private func rejectedCaptureError(
        _ data: Data,
        fixture: Fixture
    ) throws -> NativeMTPAdmissionSidecarError {
        do {
            _ = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
                sidecarData: data,
                signatureData: fixture.signature(for: data),
                snapshotRoot: fixture.snapshot,
                context: fixture.context,
                trustedKeyring: fixture.trustedKeyring,
                captureArtifacts: true
            )
            XCTFail("sidecar should reject")
            return .invalidValue("test did not reject")
        } catch let error as NativeMTPAdmissionSidecarError {
            return error
        }
    }

    private func loadCapturedArtifacts(_ fixture: Fixture) throws -> NativeMTPAdmissionCapturedArtifacts {
        let capability = try NativeMTPAdmissionSidecar.loadLegacyObjectForTesting(
            sidecarData: fixture.sidecarData,
            signatureData: fixture.signatureData,
            snapshotRoot: fixture.snapshot,
            context: fixture.context,
            trustedKeyring: fixture.trustedKeyring,
            captureArtifacts: true
        )
        return try XCTUnwrap(capability.capturedArtifacts)
    }

    private func rejectedURLError(
        sidecarURL: URL,
        signatureURL: URL,
        fixture: Fixture
    ) throws -> NativeMTPAdmissionSidecarError {
        do {
            _ = try NativeMTPAdmissionSidecar.load(
                sidecarURL: sidecarURL,
                signatureURL: signatureURL,
                snapshotRoot: fixture.snapshot,
                context: fixture.context,
                trustedKeyring: fixture.trustedKeyring
            )
            XCTFail("sidecar should reject")
            return .invalidValue("test did not reject")
        } catch let error as NativeMTPAdmissionSidecarError {
            return error
        }
    }

    private static func volumeIsAPFS(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!) == "apfs"
        }
    }

    /// `ATTR_CMNEXT_CLONEID` lives in `forkattr` and is returned only when
    /// `FSOPT_ATTR_CMN_EXTENDED` is set. The buffer is a packed `u_int32_t`
    /// length followed by the `u_int64_t` id; a Swift struct would insert
    /// padding and read the wrong bytes.
    private static func apfsCloneID(_ path: String) -> UInt64? {
        var list = attrlist()
        memset(&list, 0, MemoryLayout<attrlist>.size)
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
        var buffer = [UInt8](repeating: 0, count: 16)
        let options = UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)
        let rc = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &list, raw.baseAddress, raw.count, options)
        }
        guard rc == 0 else { return nil }
        let length = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
        }
        guard length >= 12 else { return nil }
        return buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: 4, as: UInt64.self)
        }
    }

    private func permissions(_ url: URL) throws -> Int {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NativeMTPAdmissionSidecarError.artifactNotFound(url.lastPathComponent)
        }
        return Int(st.st_mode)
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-mtp-sidecar-\(UUID().uuidString)", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshot", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let files: [String: Data] = [
            "target.safetensors": Data("target weights".utf8),
            "mtp.safetensors": Data("mtp weights".utf8),
            "tokenizer.json": Data(#"{"kind":"tokenizer"}"#.utf8),
            "mtp-manifest.json": Data(#"{"layout":"mtp"}"#.utf8),
        ]
        var digests: [String: String] = [:]
        for (name, data) in files {
            try data.write(to: snapshot.appendingPathComponent(name))
            digests[name] = Self.sha256Hex(data)
        }
        let selfTestBankData = Data(#"{"schema":"native_mtp_selftest_bank.v1","release_id":"native-mtp-selftest-2026-09-28","prompts":[[1,2,3]]}"#.utf8)
        try selfTestBankData.write(to: snapshot.appendingPathComponent("native-mtp-selftest-bank.json"))
        let selfTestSigner = Curve25519.Signing.PrivateKey()
        let selfTestSignerKeyID = "native-mtp-selftest-release"
        let selfTestSignatureData = Self.signatureData(
            payload: selfTestBankData,
            signer: selfTestSigner,
            keyID: selfTestSignerKeyID
        )
        try selfTestSignatureData.write(to: snapshot.appendingPathComponent("native-mtp-selftest-bank.json.sig"))
        let placeholderSHA = String(repeating: "1", count: 64)
        let placeholderObject = try Self.sidecarObject(
            digests: digests,
            tupleSHA: placeholderSHA,
            selfTestBankSHA256: Self.sha256Hex(selfTestBankData),
            selfTestSignerKeyID: selfTestSignerKeyID,
            selfTestSignatureSHA256: Self.sha256Hex(selfTestSignatureData)
        )
        let tupleSHA = try NativeMTPAdmissionSidecar.admissionTupleSHA256ForTesting(placeholderObject)
        let rootObject = try Self.sidecarObject(
            digests: digests,
            tupleSHA: tupleSHA,
            selfTestBankSHA256: Self.sha256Hex(selfTestBankData),
            selfTestSignerKeyID: selfTestSignerKeyID,
            selfTestSignatureSHA256: Self.sha256Hex(selfTestSignatureData)
        )
        let sidecarData = try Self.jsonData(rootObject)
        let signer = Curve25519.Signing.PrivateKey()
        let keyID = "native-mtp-release"
        let releaseLayout = ReleaseLayout(
            targetPath: "target.safetensors",
            targetSHA256: digests["target.safetensors"]!,
            mtpPath: "mtp.safetensors",
            mtpSHA256: digests["mtp.safetensors"]!,
            tokenizerPath: "tokenizer.json",
            tokenizerSHA256: digests["tokenizer.json"]!,
            manifestPath: "mtp-manifest.json",
            manifestSHA256: digests["mtp-manifest.json"]!
        )
        let releaseProjectionData = try Self.projectionData(layout: releaseLayout)
        try releaseProjectionData.write(to: snapshot.appendingPathComponent("native-mtp-artifact-manifest.json"))
        let releaseSidecarData = try Self.releaseEnvelopeData(
            layout: releaseLayout,
            artifactManifestSHA256: Self.sha256Hex(releaseProjectionData),
            challengeBankSHA256: Self.sha256Hex(selfTestBankData),
            signerKeyID: keyID,
            challengeBankSignerKeyID: selfTestSignerKeyID
        )
        let releaseContext = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: "mlx-community/Qwen3-MTP",
            modelRevision: releaseLayout.targetSHA256,
            upstreamMLXSwiftLMRevision: Self.upstreamRevision,
            hardwareChip: "M2 Ultra",
            ramGB: 256,
            osVersion: "macOS 15.6",
            slotCount: 8,
            revokedTupleSHA256: []
        )
        let releaseAuthority = NativeMTPResolvedArtifactAuthority.uncheckedForTesting(
            releaseID: Self.releaseID,
            signerKeyID: keyID,
            feedSHA256: String(repeating: "5", count: 64),
            modelKey: "mlx-community/Qwen3-MTP",
            artifactID: "primary",
            hashAlgorithm: NativeMTPResolvedArtifactAuthority.nativeMTPHashAlgorithm,
            hash: releaseLayout.targetSHA256,
            verificationStatus: "verified",
            targetURLPath: snapshot.appendingPathComponent(releaseLayout.targetPath).standardizedFileURL.path,
            targetSHA256: releaseLayout.targetSHA256
        )
        return Fixture(
            root: root,
            snapshot: snapshot,
            rootObject: rootObject,
            sidecarData: sidecarData,
            signatureData: Self.signatureData(payload: sidecarData, signer: signer, keyID: keyID),
            releaseSidecarData: releaseSidecarData,
            releaseContext: releaseContext,
            releaseAuthority: releaseAuthority,
            digests: digests,
            tupleSHA: tupleSHA,
            signer: signer,
            selfTestBankSHA256: Self.sha256Hex(selfTestBankData),
            selfTestSignerKeyID: selfTestSignerKeyID,
            trustedKeyring: NativeMTPAdmissionSidecar.TrustedKeyring(
                publicKeysByKeyID: [
                    keyID: signer.publicKey.rawRepresentation.base64EncodedString(),
                    selfTestSignerKeyID: selfTestSigner.publicKey.rawRepresentation.base64EncodedString(),
                ],
                requiredKeyID: keyID
            ),
            context: NativeMTPAdmissionSidecar.RuntimeContext(
                modelID: "mlx-community/Qwen3-MTP",
                modelRevision: Self.modelRevision,
                upstreamMLXSwiftLMRevision: Self.upstreamRevision,
                hardwareChip: "M2 Ultra",
                ramGB: 256,
                osVersion: "macOS 15.6",
                slotCount: 8,
                revokedTupleSHA256: []
            )
        )
    }

    private func makeReleaseEnvelopeFixture(
        prepareSnapshot: ((Fixture) throws -> ReleaseLayout)? = nil,
        mutateProjectionArtifacts: ((inout [String: Any]) -> Void)? = nil,
        issuedAt: Date = Date().addingTimeInterval(-3600),
        expiresAt: Date = Date().addingTimeInterval(3600),
        entryEdit: ((inout [String: Any]) -> Void)? = nil,
        precedingEntryEdits: [(inout [String: Any]) -> Void] = []
    ) throws -> ReleaseEnvelopeFixture {
        let base = try makeFixture()
        let layout = try prepareSnapshot?(base) ?? ReleaseLayout(
            targetPath: "target.safetensors",
            targetSHA256: base.digests["target.safetensors"]!,
            mtpPath: "mtp.safetensors",
            mtpSHA256: base.digests["mtp.safetensors"]!,
            tokenizerPath: "tokenizer.json",
            tokenizerSHA256: base.digests["tokenizer.json"]!,
            manifestPath: "mtp-manifest.json",
            manifestSHA256: base.digests["mtp-manifest.json"]!
        )
        var projectionArtifacts: [String: Any] = [
            "target": ["path": layout.targetPath, "sha256": layout.targetSHA256],
            "mtp": ["path": layout.mtpPath, "sha256": layout.mtpSHA256],
            "tokenizer": ["path": layout.tokenizerPath, "sha256": layout.tokenizerSHA256],
            "manifest": ["path": layout.manifestPath, "sha256": layout.manifestSHA256],
        ]
        mutateProjectionArtifacts?(&projectionArtifacts)
        let projectionData = try Self.projectionData(artifacts: projectionArtifacts)
        try projectionData.write(to: base.snapshot.appendingPathComponent("native-mtp-artifact-manifest.json"))
        let keyID = base.trustedKeyring.requiredKeyID
        let sidecarData = try Self.releaseEnvelopeData(
            layout: layout,
            artifactManifestSHA256: Self.sha256Hex(projectionData),
            challengeBankSHA256: base.selfTestBankSHA256,
            signerKeyID: keyID,
            challengeBankSignerKeyID: base.selfTestSignerKeyID,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            entryEdit: entryEdit,
            precedingEntryEdits: precedingEntryEdits
        )
        let context = NativeMTPAdmissionSidecar.RuntimeContext(
            modelID: "mlx-community/Qwen3-MTP",
            modelRevision: layout.targetSHA256,
            upstreamMLXSwiftLMRevision: Self.upstreamRevision,
            hardwareChip: "M2 Ultra",
            ramGB: 256,
            osVersion: "macOS 15.6",
            slotCount: 8,
            revokedTupleSHA256: []
        )
        let authority = NativeMTPResolvedArtifactAuthority.uncheckedForTesting(
            releaseID: Self.releaseID,
            signerKeyID: keyID,
            feedSHA256: String(repeating: "5", count: 64),
            modelKey: "mlx-community/Qwen3-MTP",
            artifactID: "primary",
            hashAlgorithm: NativeMTPResolvedArtifactAuthority.nativeMTPHashAlgorithm,
            hash: layout.targetSHA256,
            verificationStatus: "verified",
            targetURLPath: base.snapshot.appendingPathComponent(layout.targetPath).standardizedFileURL.path,
            targetSHA256: layout.targetSHA256
        )
        return ReleaseEnvelopeFixture(
            base: base,
            sidecarData: sidecarData,
            signatureData: base.signature(for: sidecarData),
            context: context,
            authority: authority
        )
    }

    private struct Fixture {
        let root: URL
        let snapshot: URL
        let rootObject: [String: Any]
        let sidecarData: Data
        let signatureData: Data
        let releaseSidecarData: Data
        let releaseContext: NativeMTPAdmissionSidecar.RuntimeContext
        let releaseAuthority: NativeMTPResolvedArtifactAuthority
        let digests: [String: String]
        let tupleSHA: String
        let signer: Curve25519.Signing.PrivateKey
        let selfTestBankSHA256: String
        let selfTestSignerKeyID: String
        let trustedKeyring: NativeMTPAdmissionSidecar.TrustedKeyring
        let context: NativeMTPAdmissionSidecar.RuntimeContext

        func mutatingRoot(_ edit: (inout [String: Any]) -> Void, recomputeTuple: Bool = false) throws -> Data {
            var copy = rootObject
            edit(&copy)
            if recomputeTuple {
                let tupleSHA = try NativeMTPAdmissionSidecar.admissionTupleSHA256ForTesting(copy)
                copy["tuple_sha256"] = tupleSHA
                var spec023 = copy["spec023"] as! [String: Any]
                spec023["native_mtp_admission_tuple_sha256"] = tupleSHA
                copy["spec023"] = spec023
            }
            return try NativeMTPAdmissionSidecarTests.jsonData(copy)
        }

        func replacingArtifactPath(_ name: String, with path: String) throws -> Data {
            try mutatingRoot { root in
                var artifacts = root["artifacts"] as! [String: Any]
                var artifact = artifacts[name] as! [String: Any]
                artifact["path"] = path
                artifacts[name] = artifact
                root["artifacts"] = artifacts
            }
        }

        func signature(for payload: Data) -> Data {
            NativeMTPAdmissionSidecarTests.signatureData(
                payload: payload,
                signer: signer,
                keyID: trustedKeyring.requiredKeyID
            )
        }
    }

    private struct ReleaseLayout {
        let targetPath: String
        let targetSHA256: String
        let mtpPath: String
        let mtpSHA256: String
        let tokenizerPath: String
        let tokenizerSHA256: String
        let manifestPath: String
        let manifestSHA256: String
    }

    private struct ReleaseEnvelopeFixture {
        let base: Fixture
        let sidecarData: Data
        let signatureData: Data
        let context: NativeMTPAdmissionSidecar.RuntimeContext
        let authority: NativeMTPResolvedArtifactAuthority

        func authority(
            releaseID: String? = nil,
            signerKeyID: String? = nil,
            feedSHA256: String? = nil,
            modelKey: String? = nil,
            artifactID: String? = nil,
            hashAlgorithm: String? = nil,
            hash: String? = nil,
            verificationStatus: String? = nil,
            targetURLPath: String? = nil,
            targetSHA256: String? = nil
        ) -> NativeMTPResolvedArtifactAuthority {
            NativeMTPResolvedArtifactAuthority.uncheckedForTesting(
                releaseID: releaseID ?? authority.releaseID,
                signerKeyID: signerKeyID ?? authority.signerKeyID,
                feedSHA256: feedSHA256 ?? authority.feedSHA256,
                modelKey: modelKey ?? authority.modelKey,
                artifactID: artifactID ?? authority.artifactID,
                hashAlgorithm: hashAlgorithm ?? authority.hashAlgorithm,
                hash: hash ?? authority.hash,
                verificationStatus: verificationStatus ?? authority.verificationStatus,
                targetURLPath: targetURLPath ?? authority.targetURLPath,
                targetSHA256: targetSHA256 ?? authority.targetSHA256
            )
        }
    }

    private static let modelRevision = String(repeating: "a", count: 40)
    private static let providerRevision = String(repeating: "b", count: 40)
    private static let upstreamRevision = String(repeating: "c", count: 40)
    private static let evidenceSHA = String(repeating: "d", count: 64)
    private static let liveExecutableCDHash = String(repeating: "4", count: 40)
    private static let releaseID = "native-mtp-release-2026-09-28"

    private static func sidecarObject(
        digests: [String: String],
        tupleSHA: String,
        selfTestBankSHA256: String,
        selfTestSignerKeyID: String,
        selfTestSignatureSHA256: String
    ) throws -> [String: Any] {
        [
            "schema_version": NativeMTPAdmissionSidecar.schemaVersion,
            "tuple_sha256": tupleSHA,
            "decode_path": "native_mtp",
            "admission_enabled": true,
            "model": [
                "id": "mlx-community/Qwen3-MTP",
                "revision": modelRevision,
                "family_adapter": "qwen3_mtp_v1",
            ],
            "artifacts": [
                "target": ["path": "target.safetensors", "sha256": digests["target.safetensors"]!],
                "mtp": ["path": "mtp.safetensors", "sha256": digests["mtp.safetensors"]!],
                "tokenizer": ["path": "tokenizer.json", "sha256": digests["tokenizer.json"]!],
                "manifest": ["path": "mtp-manifest.json", "sha256": digests["mtp-manifest.json"]!],
            ],
            "mtp": [
                "manifest_sha256": digests["mtp-manifest.json"]!,
                "source_layout": "separate_artifact",
                "prediction_layer_count": 4,
                "max_proposal_depth": 4,
                "complete_window_bytes_by_depth": [1024, 2048, 4096, 8192, 16384],
                "throughput_delta_ppm": 42_000,
                "adaptation_enabled": true,
                "adaptation_max_depth": 4,
            ],
            "quantization": [
                "target": "mlx_mxfp8",
                "mtp": "mlx_mxfp8",
            ],
            "cache_state": [
                "cache_class": "paged_kv",
                "state_class": "stageable_rewindable",
            ],
            "revisions": [
                "provider": providerRevision,
                "upstream_mlx_swift_lm": upstreamRevision,
            ],
            "hardware": [
                "chip": "m2-ultra",
                "ram_gb": 256,
                "os_version": "macOS 15.6",
                "qualified_slots": 8,
                "max_slots": 8,
            ],
            "request_profile": [
                "text_only": true,
                "streaming": true,
                "tools": false,
                "structured_outputs": false,
                "logprobs": false,
                "penalties": false,
                "conversation_cache": false,
                "disk_cache": false,
                "max_prompt_tokens": 1_048_576,
                "max_completion_tokens": 1_048_576,
            ],
            "spec023": [
                "release_id": "native-mtp-release-2026-09-28",
                "source_commit": providerRevision,
                "reproducible_build_sha256": String(repeating: "2", count: 64),
                "live_executable_cdhash": liveExecutableCDHash,
                "benchmark_policy_sha256": String(repeating: "3", count: 64),
                "native_mtp_admission_tuple_sha256": tupleSHA,
                "evidence_artifact_sha256": Array(repeating: evidenceSHA, count: 7),
            ],
            "selftest": [
                "release_id": "native-mtp-selftest-2026-09-28",
                "challenge_bank_path": "native-mtp-selftest-bank.json",
                "challenge_bank_sha256": selfTestBankSHA256,
                "signature_path": "native-mtp-selftest-bank.json.sig",
                "signer_key_id": selfTestSignerKeyID,
                "signature_sha256": selfTestSignatureSHA256,
            ],
            "flags": [
                "admission_allowed": true,
            ],
        ]
    }

    private static func releaseEntry(
        layout: ReleaseLayout,
        artifactManifestSHA256: String,
        challengeBankSHA256: String
    ) -> [String: Any] {
        [
            "model_key": "mlx-community/Qwen3-MTP",
            "artifact_id": "primary",
            "hash_algorithm": NativeMTPResolvedArtifactAuthority.nativeMTPHashAlgorithm,
            "artifact_hash": layout.targetSHA256,
            "artifact_manifest_sha256": artifactManifestSHA256,
            "tokenizer_sha256": layout.tokenizerSHA256,
            "decode_path": "native_mtp",
            "mtp_manifest_sha256": layout.manifestSHA256,
            "mtp_family_adapter": "qwen3_mtp_v1",
            "mtp_state_class": "stageable_rewindable",
            "mtp_head_count": 4,
            "proposal_depth": 4,
            "complete_window_bytes_by_depth": [1024, 2048, 4096, 8192, 16384],
            "runtime_revision": upstreamRevision,
            "provider_revision": providerRevision,
            "source_commit": providerRevision,
            "reproducible_build_sha256": String(repeating: "2", count: 64),
            "live_executable_cdhash": liveExecutableCDHash,
            "cache_state_classes": ["stageable_rewindable"],
            "hardware_class": "m2-ultra",
            "ram_bytes": 256 * 1_073_741_824,
            "qualified_slots": 8,
            "max_native_active_rows": 8,
            "request_feature_profile": "native_mtp_greedy_text_v1",
            "max_prompt_tokens": 32768,
            "decrease_threshold_ppm": 1,
            "increase_threshold_ppm": 2,
            "max_verification_positions_per_committed_milli": 1000,
            "throughput_delta_ppm": 42_000,
            "benchmark_policy_sha256": String(repeating: "3", count: 64),
            "challenge_bank_sha256": challengeBankSHA256,
            "fit_evidence_sha256": evidenceSHA,
            "quality_evidence_sha256": evidenceSHA,
            "correctness_evidence_sha256": evidenceSHA,
            "state_rollback_evidence_sha256": evidenceSHA,
            "batch_evidence_sha256": evidenceSHA,
            "performance_evidence_sha256": evidenceSHA,
            "security_negative_evidence_sha256": evidenceSHA,
            "quantization": [
                "kind": "base",
                "packed_data_dtype": "none",
                "packed_layout": "none",
                "scale_dtype": "none",
                "scale_layout": "none",
                "block_size_elements": NSNull(),
                "alignment_bytes": NSNull(),
                "padding_rule": "none",
                "unquantized_exceptions": [],
                "per_layer_exceptions": [],
                "representation_manifest_sha256": String(repeating: "7", count: 64),
            ],
            "ordinary_baseline": [
                "decode_path": "ordinary",
                "runtime_revision": upstreamRevision,
                "provider_revision": providerRevision,
                "artifact_hash": layout.targetSHA256,
                "qualified_slots": 8,
                "measurement_sha256": String(repeating: "8", count: 64),
                "aggregate_tps_milli": 1,
            ],
        ]
    }

    private static func projectionData(layout: ReleaseLayout) throws -> Data {
        try projectionData(artifacts: [
            "target": ["path": layout.targetPath, "sha256": layout.targetSHA256],
            "mtp": ["path": layout.mtpPath, "sha256": layout.mtpSHA256],
            "tokenizer": ["path": layout.tokenizerPath, "sha256": layout.tokenizerSHA256],
            "manifest": ["path": layout.manifestPath, "sha256": layout.manifestSHA256],
        ])
    }

    private static func projectionData(artifacts: [String: Any]) throws -> Data {
        try jsonData([
            "schema_version": "macprovider.native-mtp-artifact-projection.v1",
            "artifacts": artifacts,
        ])
    }

    private static func releaseEnvelopeData(
        layout: ReleaseLayout,
        artifactManifestSHA256: String,
        challengeBankSHA256: String,
        signerKeyID: String,
        challengeBankSignerKeyID: String,
        issuedAt: Date = Date().addingTimeInterval(-3600),
        expiresAt: Date = Date().addingTimeInterval(3600),
        entryEdit: ((inout [String: Any]) -> Void)? = nil,
        precedingEntryEdits: [(inout [String: Any]) -> Void] = []
    ) throws -> Data {
        var entry = releaseEntry(
            layout: layout,
            artifactManifestSHA256: artifactManifestSHA256,
            challengeBankSHA256: challengeBankSHA256
        )
        // Extra entries derived from the unedited base; callers keep the
        // SPEC-023 sort order (they precede the edited entry).
        let preceding: [[String: Any]] = precedingEntryEdits.map { edit in
            var extra = entry
            edit(&extra)
            return extra
        }
        entryEdit?(&entry)
        return try jsonData([
            "schema_version": NativeMTPAdmissionSidecar.schemaVersion,
            "release_id": releaseID,
            "issued_at": iso8601Seconds(issuedAt),
            "expires_at": iso8601Seconds(expiresAt),
            "signer_key_id": signerKeyID,
            "challenge_bank_signer_key_id": challengeBankSignerKeyID,
            "revocation_signer_key_id": signerKeyID,
            "entries": preceding + [entry],
        ])
    }

    private static func jsonData(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        data.append(0x0a)
        return data
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func iso8601Seconds(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func signatureData(
        payload: Data,
        signer: Curve25519.Signing.PrivateKey,
        keyID: String
    ) -> Data {
        let signature = try! signer.signature(for: payload).base64EncodedString()
        return Data("""
        {"alg":"ed25519","key_id":"\(keyID)","signature":"\(signature)"}

        """.utf8)
    }
}
