import Darwin
import Foundation
import XCTest
@testable import MacProviderCLILib

final class DurableModelArtifactStoreTests: XCTestCase {
    func testAdoptCopiesRegularFilesAndRejectsSymlinks() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let staging = try tempDir()
        try Data("weights".utf8).write(to: staging.appendingPathComponent("weights.bin"))
        try Data("{}".utf8).write(to: staging.appendingPathComponent("config.json"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        let revision = String(repeating: "a", count: 40)

        let adopted = try store.adoptVerifiedStaging(
            staging: staging,
            modelID: "namespace/model",
            revision: revision,
            sha256: sha
        )
        XCTAssertTrue(store.contains(adopted.path))
        XCTAssertEqual(try ModelArtifactVerifier.canonicalArtifactHash(directory: adopted), sha)
        XCTAssertEqual(
            try String(contentsOf: adopted.appendingPathComponent("weights.bin")),
            "weights"
        )

        let linked = try tempDir()
        try Data("weights".utf8).write(to: linked.appendingPathComponent("weights.bin"))
        XCTAssertEqual(symlink("weights.bin", linked.appendingPathComponent("link.bin").path), 0)
        XCTAssertThrowsError(
            try store.adoptVerifiedStaging(
                staging: linked,
                modelID: "namespace/symlink",
                revision: revision,
                sha256: sha
            )
        )
    }

    /// #2468: adopted files are 0400 so the native-MTP capture can clone
    /// them. Replacement and GC still work on 0400 files.
    func testAdoptSealsFilesReadOnlyAndGCAndReplacementStillWork() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let staging = try tempDir()
        let nested = staging.appendingPathComponent("shards", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: nested.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: staging.appendingPathComponent("config.json"))
        XCTAssertEqual(chmod(nested.appendingPathComponent("model.safetensors").path, 0o600), 0)
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        let revision = String(repeating: "e", count: 40)

        let adopted = try store.adoptVerifiedStaging(staging: staging, modelID: "namespace/model", revision: revision, sha256: sha)
        for relative in ["shards/model.safetensors", "config.json"] {
            XCTAssertEqual(try Self.mode(adopted.appendingPathComponent(relative)), 0o400, relative)
        }
        XCTAssertEqual(try ModelArtifactVerifier.canonicalArtifactHash(directory: adopted), sha)

        // A tree adopted before the seal (0600) is sealed on the next adopt.
        XCTAssertEqual(chmod(adopted.appendingPathComponent("config.json").path, 0o600), 0)
        _ = try store.adoptVerifiedStaging(staging: staging, modelID: "namespace/model", revision: revision, sha256: sha)
        XCTAssertEqual(try Self.mode(adopted.appendingPathComponent("config.json")), 0o400)

        // A corrupt sealed tree is still replaced by a verified one.
        XCTAssertEqual(chmod(adopted.appendingPathComponent("config.json").path, 0o600), 0)
        try Data("corrupt".utf8).write(to: adopted.appendingPathComponent("config.json"))
        XCTAssertEqual(chmod(adopted.appendingPathComponent("config.json").path, 0o400), 0)
        let repaired = try store.adoptVerifiedStaging(staging: staging, modelID: "namespace/model", revision: revision, sha256: sha)
        XCTAssertEqual(try ModelArtifactVerifier.canonicalArtifactHash(directory: repaired), sha)
        XCTAssertEqual(try Self.mode(repaired.appendingPathComponent("config.json")), 0o400)

        // GC removes a sealed inactive tree.
        let other = try tempDir()
        try Data("other".utf8).write(to: other.appendingPathComponent("weights.bin"))
        let otherSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: other)
        let stale = try store.adoptVerifiedStaging(staging: other, modelID: "namespace/other", revision: revision, sha256: otherSHA)
        XCTAssertEqual(try Self.mode(stale.appendingPathComponent("weights.bin")), 0o400)
        try store.gcInactive(keeping: [repaired.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repaired.path))
    }

    private static func mode(_ url: URL) throws -> mode_t {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return st.st_mode & 0o7777
    }

    func testFailedSwapRestoresPriorDestination() throws {
        let root = try tempDir()
        let revision = String(repeating: "b", count: 40)
        let fresh = try tempDir()
        try Data("fresh".utf8).write(to: fresh.appendingPathComponent("weights.bin"))
        let freshSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: fresh)
        // A corrupt tree already sits under the expected hash path.
        let seed = DurableModelArtifactStore(root: root)
        let destination = try seed.artifactURL(modelID: "namespace/model", revision: revision, sha256: freshSHA)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: destination.appendingPathComponent("weights.bin"))
        let staleSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: destination)
        XCTAssertNotEqual(staleSHA, freshSHA)

        let failing = FailingMoveFileManager(failDestination: destination)
        let store = DurableModelArtifactStore(root: root, fileManager: failing)

        XCTAssertThrowsError(
            try store.adoptVerifiedStaging(staging: fresh, modelID: "namespace/model", revision: revision, sha256: freshSHA)
        )
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("weights.bin")), "stale")
        XCTAssertEqual(try ModelArtifactVerifier.canonicalArtifactHash(directory: destination), staleSHA)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".tmp-") }
        XCTAssertEqual(leftovers, [], "failed swap must not leave temp or backup trees behind")

        // Once the swap can succeed, the verified tree replaces the corrupt one.
        let adopted = try seed.adoptVerifiedStaging(staging: fresh, modelID: "namespace/model", revision: revision, sha256: freshSHA)
        XCTAssertEqual(try String(contentsOf: adopted.appendingPathComponent("weights.bin")), "fresh")
    }

    func testCorruptedCopyIsRefusedBeforePublication() throws {
        let root = try tempDir()
        let revision = String(repeating: "c", count: 40)
        let staging = try tempDir()
        try Data("verified".utf8).write(to: staging.appendingPathComponent("weights.bin"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        let store = DurableModelArtifactStore(root: root, fileManager: CorruptingCopyFileManager())

        XCTAssertThrowsError(
            try store.adoptVerifiedStaging(staging: staging, modelID: "namespace/model", revision: revision, sha256: sha)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("durable copy hash mismatch"), "\(error)")
        }
        let destination = try store.artifactURL(modelID: "namespace/model", revision: revision, sha256: sha)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "unverified bytes must never be published")
        XCTAssertFalse(store.isModelMaterialized(modelID: "namespace/model"))
    }

    func testGCKeepsActiveArtifactAndRemovesSiblings() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let first = try tempDir()
        try Data("one".utf8).write(to: first.appendingPathComponent("weights.bin"))
        let firstSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: first)
        let second = try tempDir()
        try Data("two".utf8).write(to: second.appendingPathComponent("weights.bin"))
        let secondSHA = try ModelArtifactVerifier.canonicalArtifactHash(directory: second)
        let revision = String(repeating: "b", count: 40)

        let kept = try store.adoptVerifiedStaging(
            staging: first,
            modelID: "namespace/model",
            revision: revision,
            sha256: firstSHA
        )
        let stale = try store.adoptVerifiedStaging(
            staging: second,
            modelID: "namespace/other",
            revision: revision,
            sha256: secondSHA
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path))

        try store.gcInactive(keeping: [kept.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    func testEscapedComponentRejectsPathTraversal() {
        let store = DurableModelArtifactStore(root: URL(fileURLWithPath: "/tmp"))
        XCTAssertThrowsError(
            try store.artifactURL(
                modelID: "foo/../bar",
                revision: String(repeating: "c", count: 40),
                sha256: String(repeating: "a", count: 64)
            )
        )
    }

    func testDetectsHuggingFaceCachePaths() {
        XCTAssertTrue(
            DurableModelArtifactStore.isHuggingFaceCachePath(
                "/Users/tester/.cache/huggingface/hub/models--x--y/snapshots/abc"
            )
        )
        XCTAssertFalse(
            DurableModelArtifactStore.isHuggingFaceCachePath(
                "/Users/tester/Library/Application Support/macprovider/models/x/abc"
            )
        )
    }

    func testIsModelMaterializedAfterAdopt() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let staging = try tempDir()
        try Data("weights".utf8).write(to: staging.appendingPathComponent("weights.bin"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        XCTAssertFalse(store.isModelMaterialized(modelID: "namespace/model"))
        _ = try store.adoptVerifiedStaging(
            staging: staging,
            modelID: "namespace/model",
            revision: String(repeating: "d", count: 40),
            sha256: sha
        )
        XCTAssertTrue(store.isModelMaterialized(modelID: "namespace/model"))
        XCTAssertFalse(store.isModelMaterialized(modelID: "namespace/other"))
    }

    func testAdoptRepairsCorruptDurableDestinationFromHealthyStaging() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let staging = try tempDir()
        try Data("healthy".utf8).write(to: staging.appendingPathComponent("weights.bin"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        let revision = String(repeating: "e", count: 40)
        let destination = try store.artifactURL(
            modelID: "namespace/model",
            revision: revision,
            sha256: sha
        )
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertEqual(symlink("missing.bin", destination.appendingPathComponent("broken.bin").path), 0)

        let adopted = try store.adoptVerifiedStaging(
            staging: staging,
            modelID: "namespace/model",
            revision: revision,
            sha256: sha
        )
        XCTAssertEqual(adopted.path, destination.path)
        XCTAssertEqual(try ModelArtifactVerifier.canonicalArtifactHash(directory: adopted), sha)
        XCTAssertEqual(try String(contentsOf: adopted.appendingPathComponent("weights.bin")), "healthy")
    }

    func testContainsRejectsSymlinkInDurablePath() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let outside = try tempDir()
        try Data("escaped".utf8).write(to: outside.appendingPathComponent("weights.bin"))
        let link = root.appendingPathComponent("escape-link")
        XCTAssertEqual(symlink(outside.path, link.path), 0)
        XCTAssertFalse(store.contains(link.path))
        XCTAssertFalse(store.contains(link.appendingPathComponent("weights.bin").path))
    }

    func testAdoptRejectsExistingDestinationReachedThroughSymlinkAncestor() throws {
        let root = try tempDir()
        let store = DurableModelArtifactStore(root: root)
        let staging = try tempDir()
        try Data("weights".utf8).write(to: staging.appendingPathComponent("weights.bin"))
        let sha = try ModelArtifactVerifier.canonicalArtifactHash(directory: staging)
        let revision = String(repeating: "f", count: 40)
        let destination = try store.artifactURL(
            modelID: "namespace/model",
            revision: revision,
            sha256: sha
        )
        let modelDir = destination.deletingLastPathComponent().deletingLastPathComponent()
        let outside = try tempDir()
        let escaped = outside.appendingPathComponent(modelDir.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: destination.appendingPathComponent("weights.bin"))
        try FileManager.default.moveItem(at: modelDir, to: escaped)
        XCTAssertEqual(symlink(escaped.path, modelDir.path), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        XCTAssertThrowsError(
            try store.adoptVerifiedStaging(
                staging: staging,
                modelID: "namespace/model",
                revision: revision,
                sha256: sha
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("symlink"), "\(error)")
        }
        XCTAssertThrowsError(try store.validatedContainedDirectory(destination.path))
    }

    private func tempDir() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DurableModelArtifactStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }
}

private final class FailingMoveFileManager: FileManager {
    let failDestination: URL

    init(failDestination: URL) {
        self.failDestination = failDestination
        super.init()
    }

    private func shouldFail(src: String, dst: String) -> Bool {
        let srcLeaf = URL(fileURLWithPath: src).lastPathComponent
        return URL(fileURLWithPath: dst).standardizedFileURL.path == failDestination.standardizedFileURL.path
            && srcLeaf.hasPrefix(".tmp-")
            && !srcLeaf.hasPrefix(".tmp-replaced-")
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if shouldFail(src: srcURL.path, dst: dstURL.path) {
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }

    override func moveItem(atPath srcPath: String, toPath dstPath: String) throws {
        if shouldFail(src: srcPath, dst: dstPath) {
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(atPath: srcPath, toPath: dstPath)
    }
}

private final class CorruptingCopyFileManager: FileManager {
    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        try Data("corrupted".utf8).write(to: dstURL)
    }

    override func copyItem(atPath srcPath: String, toPath dstPath: String) throws {
        try Data("corrupted".utf8).write(to: URL(fileURLWithPath: dstPath))
    }
}
