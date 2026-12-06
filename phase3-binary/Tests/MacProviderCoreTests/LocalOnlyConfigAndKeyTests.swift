import Darwin
import Foundation
import SQLite3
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

    func testLocalUsageStoreReadOnlyReadsPersistedHistoryAndRefusesSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-usage-ro-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("usage.sqlite")
        let writer = try LocalUsageStore(path: dbURL.path)
        writer.record(
            model: "mlx-community/Qwen3-8B-4bit",
            scope: .local,
            promptTokens: 120,
            cachedTokens: 60,
            outputTokens: 30,
            prefillMS: 100,
            decodeMS: 500
        )

        let reader = try XCTUnwrap(LocalUsageStore(readOnlyPath: dbURL.path))
        let snap = reader.snapshot(days: 7, model: nil, scope: nil)
        XCTAssertEqual(snap.session.requests, 0, "read-only reader has no in-memory session")
        XCTAssertEqual(snap.allTime.requests, 1)
        XCTAssertEqual(snap.allTime.promptTokens, 120)
        XCTAssertEqual(snap.allTime.cachedTokens, 60)
        XCTAssertEqual(snap.allTime.outputTokens, 30)
        XCTAssertEqual(snap.models.map(\.model), ["mlx-community/Qwen3-8B-4bit"])

        // Read-only instance must ignore mutating calls.
        reader.record(
            model: "ignored",
            scope: .local,
            promptTokens: 10,
            cachedTokens: 0,
            outputTokens: 10,
            prefillMS: 10,
            decodeMS: 10
        )
        XCTAssertEqual(reader.snapshot(days: 7).allTime.requests, 1)

        // Cleanly closed WAL database (sidecar -wal/-shm deleted on close) must still open read-only
        // via ?immutable=1 without recreating -wal/-shm.
        let closedDBURL = dir.appendingPathComponent("closed-usage.sqlite")
        try Self.writeAndCloseUsageRow(at: closedDBURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedDBURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedDBURL.path + "-shm"))
        let closedReader = try XCTUnwrap(LocalUsageStore(readOnlyPath: closedDBURL.path))
        let closedSnap = closedReader.snapshot(days: 7)
        XCTAssertEqual(closedSnap.allTime.requests, 1)
        XCTAssertEqual(closedSnap.allTime.promptTokens, 42)
        XCTAssertEqual(closedSnap.models.map(\.model), ["mlx-community/Qwen3-8B-4bit"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedDBURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: closedDBURL.path + "-shm"))

        // Missing path returns nil without creating a file.
        let missing = dir.appendingPathComponent("missing.sqlite")
        XCTAssertNil(LocalUsageStore(readOnlyPath: missing.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        // Symlink must be refused by O_NOFOLLOW.
        let link = dir.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dbURL)
        XCTAssertNil(LocalUsageStore(readOnlyPath: link.path))
    }

    private static func writeAndCloseUsageRow(at path: String) throws {
        do {
            let writer = try LocalUsageStore(path: path)
            writer.record(
                model: "mlx-community/Qwen3-8B-4bit",
                scope: .local,
                promptTokens: 42,
                cachedTokens: 10,
                outputTokens: 8,
                prefillMS: 50,
                decodeMS: 200
            )
        }
        var handle: OpaquePointer?
        if sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let opened = handle {
            _ = sqlite3_wal_checkpoint_v2(opened, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(opened)
        } else if let handle {
            sqlite3_close(handle)
        }
        try? FileManager.default.removeItem(atPath: path + "-wal")
        try? FileManager.default.removeItem(atPath: path + "-shm")
    }
}
