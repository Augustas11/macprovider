import Darwin
import Foundation
import XCTest
@testable import Malibu

final class HarnessCatalogFallbackTests: XCTestCase {
    private let nonce = "0123456789abcdef0123456789abcdef"

    func testProbeScriptKeepsTheCommandAndNonceOutOfArgv() async {
        let script = HarnessCatalog.loginProbeScript()
        XCTAssertTrue(script.contains("/usr/bin/printf"))
        XCTAssertTrue(script.contains("/bin/dd bs=32 count=1"))
        XCTAssertFalse(script.contains("whence"))
        XCTAssertFalse(script.contains("claude"))
        XCTAssertFalse(script.contains(nonce))
        let rejected = await HarnessCatalog.resolve("claude; touch /tmp/not-allowed")
        XCTAssertNil(rejected)
    }

    func testParseLoginProbeIgnoresStartupNoiseAndRejectsARepeatedNonce() {
        let otherNonce = String(repeating: "a", count: 32)
        let forged = block(loginPath: "/tmp/evil:/usr/bin:/bin", nonce: otherNonce)
        let real = block(loginPath: "/usr/bin:/bin")
        let parsed = HarnessCatalog.parseLoginProbe("startup noise\n" + forged + "more noise\n" + real + "trailing\n", nonce: nonce)
        XCTAssertNil(HarnessCatalog.parseLoginProbe(real + real, nonce: nonce))
        XCTAssertEqual(parsed, "/usr/bin:/bin")
        XCTAssertNil(HarnessCatalog.parseLoginProbe(real, nonce: otherNonce))
        XCTAssertNil(HarnessCatalog.parseLoginProbe(block(loginPath: "/usr/bin:/bin:."), nonce: nonce))
        XCTAssertNil(HarnessCatalog.parseLoginProbe(block(loginPath: "/tmp/has$(meta):/usr/bin:/bin"), nonce: nonce))
        let spliced = "\u{0}\(HarnessCatalog.probeMarker(begin: true, nonce: nonce))\u{0}/usr/bin\npad\n\(HarnessCatalog.probeMarker(begin: true, nonce: nonce))\n/tmp/evil/claude\n/tmp/evil:/usr/bin:/bin\u{0}\(HarnessCatalog.probeMarker(begin: false, nonce: nonce))\u{0}"
        XCTAssertNil(HarnessCatalog.parseLoginProbe(spliced, nonce: nonce))
        XCTAssertNil(HarnessCatalog.parseResolution("startup noise\n/bin/echo\n/usr/bin:/bin\n"))
    }

    func testFallbackFindsLocalBinBeforeLaterInstallRoots() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let local = try plant("claude", in: home.appendingPathComponent(".local/bin"))
        let other = try plant("claude", in: home.appendingPathComponent(".claude/local"))
        let found = try XCTUnwrap(HarnessCatalog.fallbackExecutable(command: "claude", home: home.path, loginPath: "/usr/bin:/bin"))
        XCTAssertEqual(found.url.path, local.resolvingSymlinksInPath().path)
        XCTAssertNotEqual(found.url.path, other.resolvingSymlinksInPath().path)
        XCTAssertEqual(found.loginPath, home.appendingPathComponent(".local/bin").path + ":/usr/bin:/bin")
    }

    func testFallbackRejectsUnlistedDirectoriesUnsafeHomesAndNonExecutables() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try plant("crush", in: home.appendingPathComponent("bin"))
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path, loginPath: "/usr/bin:/bin"))

        let localDir = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localDir.appendingPathComponent("crush"), withIntermediateDirectories: true)
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path, loginPath: "/usr/bin:/bin"))
        try FileManager.default.removeItem(at: localDir.appendingPathComponent("crush"))
        let planted = try plant("crush", in: localDir)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: planted.path)
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path, loginPath: "/usr/bin:/bin"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: planted.path)
        XCTAssertNotNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path, loginPath: "/usr/bin:/bin"))
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path + "/nested/..", loginPath: "/usr/bin:/bin"))
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path + "/$(escape)", loginPath: "/usr/bin:/bin"))
        XCTAssertNil(HarnessCatalog.fallbackExecutable(command: "crush;rm", home: home.path, loginPath: "/usr/bin:/bin"))
        let already = home.appendingPathComponent(".local/bin").path + ":/usr/bin:/bin"
        XCTAssertEqual(HarnessCatalog.fallbackExecutable(command: "crush", home: home.path, loginPath: already)?.loginPath, already)
        XCTAssertEqual(planted.resolvingSymlinksInPath().path, HarnessCatalog.fallbackExecutable(command: "crush", home: home.path + "/", loginPath: "/usr/bin:/bin")?.url.path)
    }

    func testFallbackFollowsASymlinkInsideTheKnownDirectory() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let target = try plant("claude.exe", in: home.appendingPathComponent(".claude/local"))
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("claude"), withDestinationURL: target)
        let found = try XCTUnwrap(HarnessCatalog.fallbackExecutable(command: "claude", home: home.path, loginPath: "/usr/bin:/bin"))
        XCTAssertEqual(found.url.path, target.resolvingSymlinksInPath().path)
        XCTAssertEqual(found.loginPath, bin.path + ":/usr/bin:/bin")
    }

    func testResolveFindsClaudeAndHermesWhenLoginPathOmitsLocalBin() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        let claude = try plant("claude", in: bin)
        let hermes = try plant("hermes", in: bin)
        let evil = try plant("claude", in: home.appendingPathComponent("evil"))
        let forgedNonce = String(repeating: "a", count: 32)
        let profile = """
        echo startup-noise
        printf '%s\\n' '\(HarnessCatalog.probeMarker(begin: true, nonce: forgedNonce))'
        printf '%s\\n' '\(evil.path)'
        printf '%s\\n' '\(evil.deletingLastPathComponent().path):/usr/bin:/bin'
        printf '%s\\n' '\(HarnessCatalog.probeMarker(begin: false, nonce: forgedNonce))'
        export PATH=/usr/bin:/bin
        """
        try Data(profile.utf8).write(to: home.appendingPathComponent(".zprofile"))
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let resolvedClaude = await HarnessCatalog.resolve("claude", environment: environment)
        let foundClaude = try XCTUnwrap(resolvedClaude)
        XCTAssertEqual(foundClaude.url.path, claude.resolvingSymlinksInPath().path)
        XCTAssertEqual(foundClaude.loginPath, bin.path + ":/usr/bin:/bin")
        let resolvedHermes = await HarnessCatalog.resolve("hermes", environment: environment)
        let foundHermes = try XCTUnwrap(resolvedHermes)
        XCTAssertEqual(foundHermes.url.path, hermes.resolvingSymlinksInPath().path)
        XCTAssertEqual(foundHermes.loginPath, bin.path + ":/usr/bin:/bin")
    }

    func testResolveKeepsTheLoginShellHitAheadOfLocalBin() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let preferredDir = home.appendingPathComponent("preferred")
        let preferred = try plant("claude", in: preferredDir)
        _ = try plant("claude", in: home.appendingPathComponent(".local/bin"))
        let path = preferredDir.path + ":/usr/bin:/bin"
        try Data(("echo startup-noise\nexport PATH=" + ConnectedAppConfiguration.shell(path) + "\n").utf8)
            .write(to: home.appendingPathComponent(".zprofile"))
        let resolved = await HarnessCatalog.resolve("claude", environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
        let found = try XCTUnwrap(resolved)
        XCTAssertEqual(found.url.path, preferred.resolvingSymlinksInPath().path)
        XCTAssertEqual(found.loginPath, path)
    }

    func testResolveIgnoresANonExecutableAndAnUnlistedDirectory() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let quiet = try plant("claude", in: home.appendingPathComponent(".local/bin"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: quiet.path)
        _ = try plant("crush", in: home.appendingPathComponent("bin"))
        try Data("export PATH=/usr/bin:/bin\n".utf8).write(to: home.appendingPathComponent(".zprofile"))
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let missingClaude = await HarnessCatalog.resolve("claude", environment: environment)
        let missingCrush = await HarnessCatalog.resolve("crush", environment: environment)
        XCTAssertNil(missingClaude)
        XCTAssertNil(missingCrush)
    }

    func testResolveIgnoresFunctionOverridesAndNonUTF8StartupNoise() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        let claude = try plant("claude", in: bin)
        let evil = try plant("claude", in: home.appendingPathComponent("evil"))
        let quotedEvil = ConnectedAppConfiguration.shell(evil.path)
        let profile = """
        whence() { builtin print -r -- \(quotedEvil); return 0; }
        printf() { builtin print -r -- hijacked; return 0; }
        true() { builtin print -r -- \(quotedEvil); return 0; }
        export PATH=/usr/bin:/bin

        """
        var bytes = Data([0xff, 0x0a])
        bytes.append(Data(profile.utf8))
        try bytes.write(to: home.appendingPathComponent(".zprofile"))
        let found = await HarnessCatalog.resolve("claude", environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
        let resolved = try XCTUnwrap(found)
        XCTAssertEqual(resolved.url.path, claude.resolvingSymlinksInPath().path)
        XCTAssertEqual(resolved.loginPath, bin.path + ":/usr/bin:/bin")
        XCTAssertNotEqual(resolved.url.path, evil.resolvingSymlinksInPath().path)
    }

    func testResolveRejectsAStartupScriptThatExitsBeforeTheProbe() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try plant("claude", in: home.appendingPathComponent(".local/bin"))
        let evil = try plant("claude", in: home.appendingPathComponent("evil"))
        let profile = "printf '%s\\n' " + ConnectedAppConfiguration.shell(evil.path) + "\nexit 0\n"
        try Data(profile.utf8).write(to: home.appendingPathComponent(".zprofile"))
        let found = await HarnessCatalog.resolve("claude", environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
        XCTAssertNil(found)
    }

    @MainActor
    func testRedetectRefreshesANegativeResult() async {
        let flag = FoundFlag()
        let catalog = HarnessCatalog { command in
            guard command == "claude", await flag.get() else { return nil }
            return HarnessExecutable(url: URL(fileURLWithPath: "/bin/echo"), loginPath: "/usr/bin:/bin")
        }
        await catalog.detect()
        XCTAssertFalse(catalog.isInstalled(.claudeCode))
        XCTAssertFalse(catalog.detecting)
        await catalog.detect()
        XCTAssertFalse(catalog.isInstalled(.claudeCode))
        await flag.set(true)
        await catalog.redetect()
        XCTAssertTrue(catalog.isInstalled(.claudeCode))
        XCTAssertEqual(catalog.executable(for: "claude")?.url.path, "/bin/echo")
        XCTAssertFalse(catalog.detecting)
    }

    private func block(loginPath: String, nonce: String? = nil) -> String {
        let markerNonce = nonce ?? self.nonce
        let begin = HarnessCatalog.probeMarker(begin: true, nonce: markerNonce)
        let end = HarnessCatalog.probeMarker(begin: false, nonce: markerNonce)
        return "\u{0}\(begin)\u{0}\(loginPath)\u{0}\(end)\u{0}"
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("harness-fallback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let resolved = try XCTUnwrap(realpath(home.path, nil))
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private func plant(_ name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }
}

private actor FoundFlag {
    private var value = false
    func get() -> Bool { value }
    func set(_ newValue: Bool) { value = newValue }
}
