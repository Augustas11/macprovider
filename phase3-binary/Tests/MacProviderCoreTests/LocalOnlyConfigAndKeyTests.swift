import Darwin
import Foundation
import XCTest
@testable import MacProviderCore

final class LocalOnlyConfigAndKeyTests: XCTestCase {
    func testLocalAPIKeyStoreGeneratesPersistsAndRejectsUnsafePermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-local-key-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keyURL = dir.appendingPathComponent("local-api.key")

        let created = try LocalAPIKeyStore.loadOrCreate(path: keyURL.path)
        XCTAssertTrue(created.hasPrefix(LocalAPIKeyStore.keyPrefix))
        XCTAssertTrue(LocalAPIKeyStore.isValidKey(created))

        let reloaded = try LocalAPIKeyStore.loadOrCreate(path: keyURL.path)
        XCTAssertEqual(created, reloaded)

        var info = stat()
        XCTAssertEqual(Darwin.lstat(keyURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)

        // Broad permissions must be refused fail-closed.
        XCTAssertEqual(Darwin.chmod(keyURL.path, 0o644), 0)
        XCTAssertThrowsError(try LocalAPIKeyStore.loadIfPresent(at: keyURL)) { error in
            guard case LocalAPIKeyStore.StoreError.unsafeFile = error else {
                XCTFail("Expected unsafeFile error, got \(error)")
                return
            }
        }

        // Symlinks must be refused fail-closed.
        let linkURL = dir.appendingPathComponent("symlink.key")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: keyURL)
        XCTAssertThrowsError(try LocalAPIKeyStore.loadIfPresent(at: linkURL)) { error in
            guard case LocalAPIKeyStore.StoreError.unsafeFile = error else {
                XCTFail("Expected unsafeFile error for symlink, got \(error)")
                return
            }
        }
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(LocalAPIKeyStore.constantTimeEqual("mlbu_local_abc123", "mlbu_local_abc123"))
        XCTAssertFalse(LocalAPIKeyStore.constantTimeEqual("mlbu_local_abc123", "mlbu_local_abc124"))
        XCTAssertFalse(LocalAPIKeyStore.constantTimeEqual("mlbu_local_abc123", "mlbu_local_abc12"))
        XCTAssertFalse(LocalAPIKeyStore.constantTimeEqual("", ""))
    }

    func testConfigLoaderParsesLocalOnlyFromYAMLAndEnvAndCLI() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-local-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yamlURL = dir.appendingPathComponent("config.yaml")
        try """
        port: 8081
        model: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2"
        local_only: true
        local_api_key_path: "\(dir.path)/custom.key"
        """.write(to: yamlURL, atomically: true, encoding: .utf8)

        let fromYAML = try ConfigLoader.load(
            cli: CLIOverrides(configPath: yamlURL.path),
            environment: [:]
        )
        XCTAssertTrue(fromYAML.localOnly)
        XCTAssertEqual(fromYAML.localAPIKeyPath, "\(dir.path)/custom.key")

        let emptyURL = dir.appendingPathComponent("empty.yaml")
        try "{}\n".write(to: emptyURL, atomically: true, encoding: .utf8)

        let fromEnv = try ConfigLoader.load(
            cli: CLIOverrides(configPath: emptyURL.path),
            environment: [
                "MACPROVIDER_LOCAL_ONLY": "true",
                "MACPROVIDER_LOCAL_API_KEY_PATH": "/tmp/env-local.key",
            ]
        )
        XCTAssertTrue(fromEnv.localOnly)
        XCTAssertEqual(fromEnv.localAPIKeyPath, "/tmp/env-local.key")

        let fromCLI = try ConfigLoader.load(
            cli: CLIOverrides(
                configPath: emptyURL.path,
                localOnly: true,
                localAPIKeyPath: "/tmp/cli-local.key"
            ),
            environment: [:]
        )
        XCTAssertTrue(fromCLI.localOnly)
        XCTAssertEqual(fromCLI.localAPIKeyPath, "/tmp/cli-local.key")
    }
}
