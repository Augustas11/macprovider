import CryptoKit
import Foundation
import XCTest
@testable import Malibu

final class SignedCLIBootstrapperTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignedCLIBootstrapperTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    private func makeTarball(entries: [(name: String, content: Data)], symlink: (name: String, target: String)? = nil) throws -> Data {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for (name, content) in entries {
            let fileURL = src.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: fileURL)
        }
        if let symlink {
            let linkURL = src.appendingPathComponent(symlink.name)
            try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: symlink.target)
        }
        let archiveURL = root.appendingPathComponent("out.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archiveURL.path, "-C", src.path, "."]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        return try Data(contentsOf: archiveURL)
    }

    func testVerifyChecksumsSignatureAcceptsRawDERAndBase64AndRejectsTamper() throws {
        let privateKey = P256.Signing.PrivateKey()
        let publicKeyPEM = privateKey.publicKey.pemRepresentation
        let checksums = Data("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  macprovider-cli-v1.8.328-darwin-arm64.tar.gz\n".utf8)
        let signature = try privateKey.signature(for: checksums)

        XCTAssertNoThrow(
            try SignedCLIBootstrapper.verifyChecksumsSignature(
                checksumsData: checksums,
                signatureData: signature.derRepresentation,
                publicKeyPEM: publicKeyPEM
            )
        )
        let b64 = Data(signature.derRepresentation.base64EncodedString().utf8)
        XCTAssertNoThrow(
            try SignedCLIBootstrapper.verifyChecksumsSignature(
                checksumsData: checksums,
                signatureData: b64,
                publicKeyPEM: publicKeyPEM
            )
        )

        let tampered = Data("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  macprovider-cli-v1.8.328-darwin-arm64.tar.gz\n".utf8)
        XCTAssertThrowsError(
            try SignedCLIBootstrapper.verifyChecksumsSignature(
                checksumsData: tampered,
                signatureData: signature.derRepresentation,
                publicKeyPEM: publicKeyPEM
            )
        )
    }

    func testDiscoverLatestVersionRejectsDowngradeBelowFloor() async {
        let fetcher: SignedCLIBootstrapper.HTTPFetcher = { url in
            if url.host == "coordinator.malibu.tech" {
                let body = Data(#"{"recommended_binary_version":"1.8.327"}"#.utf8)
                return .init(statusCode: 200, data: body)
            }
            return .init(statusCode: 404, data: Data())
        }
        do {
            _ = try await SignedCLIBootstrapper.discoverLatestVersion(
                minimumVersion: "1.8.328",
                fetcher: fetcher
            )
            XCTFail("Expected downgrade below floor to throw")
        } catch let error as SignedCLIBootstrapper.Error {
            XCTAssertEqual(error, .versionBelowFloor(found: "1.8.327", floor: "1.8.328"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDiscoverLatestVersionReportsOfflineWhenNetworkUnavailable() async {
        let fetcher: SignedCLIBootstrapper.HTTPFetcher = { _ in
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        }
        do {
            _ = try await SignedCLIBootstrapper.discoverLatestVersion(fetcher: fetcher)
            XCTFail("Expected offline error")
        } catch let error as SignedCLIBootstrapper.Error {
            XCTAssertEqual(error, .offline)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDownloadAssetFallsBackToMirrorWhenGitHubRateLimited() async throws {
        let payload = Data("mirror-bytes".utf8)
        let fetcher: SignedCLIBootstrapper.HTTPFetcher = { url in
            if url.host == "github.com" {
                return .init(statusCode: 403, data: Data("rate limited".utf8))
            }
            if url.host == "download.malibu.tech" {
                return .init(statusCode: 200, data: payload)
            }
            return .init(statusCode: 404, data: Data())
        }
        let downloaded = try await SignedCLIBootstrapper.downloadAsset(
            tag: "v1.8.328",
            filename: "checksums.txt",
            fetcher: fetcher
        )
        XCTAssertEqual(downloaded, payload)
    }

    func testEnsureInstalledEndToEndVerifiesAndInstallsRuntime() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let privateKey = P256.Signing.PrivateKey()
        let publicKeyPEM = privateKey.publicKey.pemRepresentation
        let cliBytes = Data("#!/bin/sh\necho 1.8.328\n".utf8)
        let engineBytes = Data("#!/bin/sh\necho 1.8.328\n".utf8)
        let tarball = try makeTarball(entries: [
            ("macprovider-cli", cliBytes),
            ("malibu-engine", engineBytes),
            ("mlx.metallib", Data("fake-metallib".utf8)),
        ])
        let sha = SignedCLIBootstrapper.sha256Hex(of: tarball)
        let checksums = Data("\(sha)  macprovider-cli-v1.8.328-darwin-arm64.tar.gz\n".utf8)
        let sig = try privateKey.signature(for: checksums).derRepresentation

        let fetcher: SignedCLIBootstrapper.HTTPFetcher = { url in
            if url.host == "coordinator.malibu.tech" {
                return .init(statusCode: 200, data: Data(#"{"recommended_binary_version":"1.8.328"}"#.utf8))
            }
            if url.lastPathComponent == "checksums.txt" {
                return .init(statusCode: 200, data: checksums)
            }
            if url.lastPathComponent == "checksums.txt.sig" {
                return .init(statusCode: 200, data: sig)
            }
            if url.lastPathComponent == "macprovider-cli-v1.8.328-darwin-arm64.tar.gz" {
                return .init(statusCode: 200, data: tarball)
            }
            return .init(statusCode: 404, data: Data())
        }

        let installedCLI = try await SignedCLIBootstrapper.ensureInstalled(
            homeDirectory: home,
            publicKeyPEM: publicKeyPEM,
            minimumVersion: "1.8.328",
            fetcher: fetcher,
            codesignValidator: { _, _ in true },
            onLogLine: { _ in }
        )

        XCTAssertEqual(installedCLI.path, home.appendingPathComponent("macprovider/macprovider-cli").path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installedCLI.path))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: home.appendingPathComponent("macprovider/malibu-engine").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("macprovider/mlx.metallib").path))
    }

    func testExtractAndInstallRejectsSymlinkArchive() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let tarball = try makeTarball(
            entries: [("macprovider-cli", Data("#!/bin/sh\n".utf8))],
            symlink: ("evil-link", "/etc/passwd")
        )
        XCTAssertThrowsError(
            try SignedCLIBootstrapper.extractAndInstall(
                tarballData: tarball,
                homeDirectory: home,
                codesignValidator: { _, _ in true }
            )
        ) { error in
            guard case SignedCLIBootstrapper.Error.archiveUnsafe = error else {
                XCTFail("Expected archiveUnsafe, got \(error)")
                return
            }
        }
    }

    func testExtractAndInstallRejectsInvalidCodesign() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let tarball = try makeTarball(entries: [("macprovider-cli", Data("#!/bin/sh\n".utf8))])
        XCTAssertThrowsError(
            try SignedCLIBootstrapper.extractAndInstall(
                tarballData: tarball,
                homeDirectory: home,
                codesignValidator: { _, _ in false }
            )
        ) { error in
            guard case SignedCLIBootstrapper.Error.codesignVerificationFailed = error else {
                XCTFail("Expected codesignVerificationFailed, got \(error)")
                return
            }
        }
    }

    @MainActor
    func testMalibuAgentResolvesInstalledCLIWhenThinBundleHasNoBundledCLI() throws {
        let home = try makeTempDir()
        let emptyBundle = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: emptyBundle)
        }

        let installDir = home.appendingPathComponent("macprovider", isDirectory: true)
        try FileManager.default.createDirectory(
            at: installDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let cliURL = installDir.appendingPathComponent("macprovider-cli")
        try Data("#!/bin/sh\necho 1.8.328\n".utf8).write(to: cliURL)
        _ = Darwin.chmod(cliURL.path, 0o755)

        let resolved = try MalibuAgent.resolveCLIExecutable(
            environment: [:],
            bundleURL: emptyBundle,
            homeDirectory: home
        )
        XCTAssertEqual(resolved.path, cliURL.path)
    }
}
