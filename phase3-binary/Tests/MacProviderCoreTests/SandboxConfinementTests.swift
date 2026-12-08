import Foundation
import XCTest
@testable import MacProviderCore

final class SandboxConfinementTests: XCTestCase {
    private func repoRootURL() -> URL {
        // phase3-binary/Tests/MacProviderCoreTests/SandboxConfinementTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testCanonicalSeatbeltProfileValidatesAndHashes() throws {
        let profileURL = repoRootURL()
            .appendingPathComponent("security/confinement/malibu-engine.sb")
        let profile = try String(contentsOf: profileURL, encoding: .utf8)
        try SandboxConfinement.validateSeatbeltProfile(profile)

        let digest = SandboxConfinement.profileSHA256(profile)
        XCTAssertEqual(digest.count, 64)
        XCTAssertEqual(digest, digest.lowercased())
    }

    func testWeakenedSeatbeltProfilesAreRejected() {
        let weakened = [
            "(version 1)\n(allow default)\n",
            "(version 1)\n(deny default)\n(allow file-write*)\n",
            "(version 1)\n(deny default)\n(allow network-outbound)\n",
            "(version 1)\n(deny default)\n(allow network*)\n",
            "(deny default)\n",
        ]
        for profile in weakened {
            XCTAssertThrowsError(try SandboxConfinement.validateSeatbeltProfile(profile)) { error in
                XCTAssertTrue(error is SandboxConfinementError, "unexpected error type: \(error)")
            }
        }
    }

    func testPathInjectionIsRejected() {
        let badPaths = [
            URL(fileURLWithPath: "/"),
            URL(fileURLWithPath: "/tmp/model\"(allow default)"),
            URL(fileURLWithPath: "/tmp/model\n(allow file-write*)"),
            URL(fileURLWithPath: "/tmp/model;evil"),
        ]
        let okDir = URL(fileURLWithPath: "/tmp/malibu-sock")
        for bad in badPaths {
            let policy = SandboxConfinementPolicy(modelDirectory: bad, socketDirectory: okDir)
            XCTAssertThrowsError(try SandboxConfinement.renderSeatbeltProfile(policy: policy))
        }
    }

    func testSandboxExecEnforcesNoDiskWriteAndNoExternalEgress() throws {
        #if !os(macOS)
        throw XCTSkip("sandbox-exec confinement test requires macOS")
        #else
        guard FileManager.default.isExecutableFile(atPath: SandboxConfinement.sandboxExecPath) else {
            throw XCTSkip("/usr/bin/sandbox-exec unavailable")
        }

        let tmpBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-sb-test-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        // Resolve /var -> /private/var symlink so Seatbelt subpath rules match realpath
        try FileManager.default.createDirectory(at: tmpBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }
        let realBasePath = try SandboxConfinement.validateSafePath(tmpBase)
        let realBase = URL(fileURLWithPath: realBasePath, isDirectory: true)

        let modelDir = realBase.appendingPathComponent("models", isDirectory: true)
        let sockDir = realBase.appendingPathComponent("sock", isDirectory: true)
        let outsideDir = realBase.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let weightFile = modelDir.appendingPathComponent("weights.bin")
        try Data("SAFE-WEIGHTS-V1".utf8).write(to: weightFile)

        let policy = SandboxConfinementPolicy(
            modelDirectory: modelDir,
            socketDirectory: sockDir,
            allowLoopbackHTTP: true
        )
        let profile = try SandboxConfinement.renderSeatbeltProfile(policy: policy)
        try SandboxConfinement.validateSeatbeltProfile(profile)

        let profileFile = realBase.appendingPathComponent("malibu-engine.sb")
        try Data(profile.utf8).write(to: profileFile)

        func runSandboxed(_ executable: String, _ args: [String]) throws -> (Int32, String, String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: SandboxConfinement.sandboxExecPath)
            proc.arguments = try SandboxConfinement.sandboxExecArguments(
                executablePath: executable,
                arguments: args,
                policy: policy,
                profileFilePath: profileFile.path
            )
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, outStr, errStr)
        }

        // 1. Reading pinned model weights succeeds.
        let (readCode, readOut, readErr) = try runSandboxed("/bin/cat", [weightFile.path])
        XCTAssertEqual(readCode, 0, "expected read of pinned model weights to succeed, stderr=\(readErr)")
        XCTAssertEqual(readOut, "SAFE-WEIGHTS-V1")

        // 2. Writing outside SOCKET_DIR fails closed.
        let leakFile = outsideDir.appendingPathComponent("prompt-leak.txt")
        let (writeCode, _, _) = try runSandboxed(
            "/bin/sh",
            ["-c", "printf secret > \"$1\"", "_", leakFile.path]
        )
        XCTAssertNotEqual(writeCode, 0, "expected disk write outside SOCKET_DIR to fail closed under Seatbelt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leakFile.path))

        // 3. Mutating pinned model weights fails closed.
        let (mutateCode, _, _) = try runSandboxed(
            "/bin/sh",
            ["-c", "printf tampered > \"$1\"", "_", weightFile.path]
        )
        XCTAssertNotEqual(mutateCode, 0, "expected write to read-only MODEL_DIR to fail closed")
        XCTAssertEqual(try String(contentsOf: weightFile, encoding: .utf8), "SAFE-WEIGHTS-V1")

        // 4. External network egress fails closed with EPERM.
        let (netCode, _, _) = try runSandboxed(
            "/usr/bin/python3",
            ["-c", "import socket; s=socket.socket(); s.settimeout(2); s.connect(('1.1.1.1', 80))"]
        )
        XCTAssertNotEqual(netCode, 0, "expected external network egress to fail closed under Seatbelt")
        #endif
    }
}
