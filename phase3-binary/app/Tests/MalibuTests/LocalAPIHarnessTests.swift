import Darwin
import Foundation
import XCTest
@testable import Malibu

@MainActor
final class LocalAPIHarnessTests: XCTestCase {
    func testAllLocalHarnessesOmitUnsafePermissionBypassFlags() {
        let key = "mlbu_local_0123456789abcdef0123456789abcdef"
        let model = "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2"
        for harness in LocalAPIHarness.allCases {
            let spec = harness.launchSpec(baseURL: "http://127.0.0.1:8080", model: model, apiKey: key)
            let oneLiner = spec.shellOneLiner
            XCTAssertFalse(oneLiner.contains("--dangerously-skip-permissions"), "\(harness) must not bypass Claude Code permissions")
            XCTAssertFalse(oneLiner.contains("--dangerously-bypass-approvals-and-sandbox"), "\(harness) must not bypass Codex approvals/sandbox")
        }

        let claude = LocalAPIHarness.claudeCode.launchSpec(baseURL: "http://127.0.0.1:8080", model: model, apiKey: key)
        XCTAssertEqual(claude.env["ANTHROPIC_BASE_URL"], "http://127.0.0.1:8080")
        XCTAssertEqual(claude.env["ANTHROPIC_AUTH_TOKEN"], key)
        XCTAssertEqual(claude.args, ["--model", model])

        let codex = LocalAPIHarness.codex.launchSpec(baseURL: "http://127.0.0.1:8080", model: model, apiKey: key)
        XCTAssertEqual(codex.env["MALIBU_LOCAL_API_KEY"], key)
        XCTAssertTrue(codex.args.contains("model_providers.malibu_local.base_url=http://127.0.0.1:8080/v1"))
        XCTAssertTrue(codex.args.contains("model_providers.malibu_local.wire_api=responses"))
    }

    func testLocalCapabilitiesParserReadsLocalOnlyAndWireSupport() throws {
        let json = """
        {
          "object": "local_capabilities",
          "model": "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
          "local_only": true,
          "authorization": { "policy": "loopback_bearer_or_local_app", "bearer_auth": true },
          "messages": { "available": true },
          "responses": { "available": false }
        }
        """
        let caps = try XCTUnwrap(LocalAPICapabilities.parse(Data(json.utf8)))
        XCTAssertTrue(caps.localOnly)
        XCTAssertTrue(caps.bearerAuth)
        XCTAssertTrue(caps.supports(.chat))
        XCTAssertTrue(caps.supports(.messages))
        XCTAssertFalse(caps.supports(.responses))
    }

    func testLocalAPIKeyReaderRespects0600Permissions() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-key-reader-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".config/macprovider", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keyURL = dir.appendingPathComponent("local-api.key")
        try "mlbu_local_secret_test_value_12345678\n".write(to: keyURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(Darwin.chmod(keyURL.path, 0o600), 0)
        XCTAssertEqual(LocalAPIKeyReader.readLocalKey(homeDirectory: home), "mlbu_local_secret_test_value_12345678")

        XCTAssertEqual(Darwin.chmod(keyURL.path, 0o644), 0)
        XCTAssertNil(LocalAPIKeyReader.readLocalKey(homeDirectory: home))
    }

    func testSnippetsAndShellOneLinerEscapeInjectedModelNames() {
        let hostileModel = "x'$(id)\"\nrm -rf /"
        let curl = LocalAPISnippetKind.curl.code(baseURL: "http://127.0.0.1:8080", model: hostileModel)
        XCTAssertFalse(curl.contains("\nrm -rf /"))
        let py = LocalAPISnippetKind.python.code(baseURL: "http://127.0.0.1:8080", model: hostileModel)
        XCTAssertFalse(py.contains("\nrm -rf /"))
        let ts = LocalAPISnippetKind.typescript.code(baseURL: "http://127.0.0.1:8080", model: hostileModel)
        XCTAssertFalse(ts.contains("\nrm -rf /"))
        let cursor = LocalAPIHarness.cursor.launchSpec(baseURL: "http://127.0.0.1:8080", model: hostileModel).shellOneLiner
        XCTAssertFalse(cursor.contains("\n"))
    }

    func testPiCodingAppSupportsMalibuNetworkNativeProvider() {
        XCTAssertTrue(AppsScreen.CodingAppChoice.pi.supportsThisMac)
        XCTAssertTrue(AppsScreen.CodingAppChoice.pi.supportsNetwork)
        XCTAssertEqual(ConnectedAppConfiguration.piProviderPackage, "@malibu-ai/pi-provider")
        XCTAssertEqual(ConnectedAppConfiguration.piInstallCommand, "pi install npm:@malibu-ai/pi-provider")
        XCTAssertEqual(ConnectedAppConfiguration.piLoginCommand, "/login malibu")
        XCTAssertEqual(ConnectedAppConfiguration.piProviderPackageURL.absoluteString, "https://www.npmjs.com/package/@malibu-ai/pi-provider")
        XCTAssertEqual(ConnectedAppConfiguration.piModelsURL.absoluteString, "https://malibu.tech/models")
        XCTAssertEqual(ConnectedAppConfiguration.piVerifyURL.absoluteString, "https://malibu.tech/verify/")
    }
}
