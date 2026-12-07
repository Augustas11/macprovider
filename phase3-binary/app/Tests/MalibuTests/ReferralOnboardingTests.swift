import CryptoKit
import Darwin
import XCTest
@testable import Malibu

final class ReferralOnboardingTests: XCTestCase {
    private let validCode = "MAL1-S-key_1-issuer_1-" + String(repeating: "A", count: 26)

    func testNormalizesExactCodeAndCanonicalJoinLink() throws {
        XCTAssertEqual(try ReferralOnboardingInput.normalize(validCode), validCode)
        XCTAssertEqual(
            try ReferralOnboardingInput.normalize("https://malibu.tech/j#/\(validCode)"),
            validCode
        )
        XCTAssertEqual(
            try ReferralOnboardingInput.normalize(
                "https://malibu.tech/j#/\(validCode)?c=\(String(repeating: "a", count: 64))"
            ),
            validCode
        )
        XCTAssertNil(try ReferralOnboardingInput.normalize("  \n"))
    }

    func testRejectsNonCanonicalOrAuthorityChangingLinks() {
        for input in [
            "http://malibu.tech/j/\(validCode)",
            "https://evil.example/j/\(validCode)",
            "https://coordinator.malibu.tech/j/\(validCode)",
            "https://user@malibu.tech/j/\(validCode)",
            "https://malibu.tech:443/j/\(validCode)",
            "https://malibu.tech/j#/\(validCode)?next=evil",
            "https://malibu.tech/j#/\(validCode)?c=\(String(repeating: "a", count: 64))&next=evil",
            "https://malibu.tech/j#/\(validCode)?c=\(String(repeating: "A", count: 64))",
            "https://malibu.tech/j#/%4D\(validCode.dropFirst())",
            "https://malibu.tech//j/\(validCode)",
            "https://malibu.tech/j#/\(validCode)/",
            validCode.lowercased(),
        ] {
            XCTAssertThrowsError(try ReferralOnboardingInput.normalize(input), input)
        }
    }

    func testInstallContractAcceptsExactRegularFiles() throws {
        let fixture = try Fixture(script: Data("#!/bin/bash\nexit 0\n".utf8))
        defer { fixture.remove() }

        XCTAssertNoThrow(
            try BundledInstallContractVerifier.verify(
                scriptURL: fixture.script,
                manifestURL: fixture.manifest,
                publicKeyPEM: fixture.publicKeyPEM
            )
        )
    }

    func testInstallContractRejectsMismatchAndSymlink() throws {
        let fixture = try Fixture(script: Data("#!/bin/bash\nexit 0\n".utf8))
        defer { fixture.remove() }
        try Data("tampered\n".utf8).write(to: fixture.script)
        XCTAssertThrowsError(
            try BundledInstallContractVerifier.verify(
                scriptURL: fixture.script,
                manifestURL: fixture.manifest,
                publicKeyPEM: fixture.publicKeyPEM
            )
        )

        let target = fixture.root.appendingPathComponent("target.sh")
        try Data("#!/bin/bash\nexit 0\n".utf8).write(to: target)
        let link = fixture.root.appendingPathComponent("linked.sh")
        XCTAssertEqual(symlink(target.path, link.path), 0)
        XCTAssertThrowsError(
            try BundledInstallContractVerifier.verify(
                scriptURL: link,
                manifestURL: fixture.manifest,
                publicKeyPEM: fixture.publicKeyPEM
            )
        )
    }

    func testInstallContractRejectsUnsignedOrNonCanonicalManifest() throws {
        let fixture = try Fixture(script: Data("#!/bin/bash\nexit 0\n".utf8))
        defer { fixture.remove() }
        var envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fixture.manifest)) as? [String: Any]
        )
        envelope["signatures"] = []
        let unsigned = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) + Data([0x0a])
        try unsigned.write(to: fixture.manifest)

        XCTAssertThrowsError(
            try BundledInstallContractVerifier.verify(
                scriptURL: fixture.script,
                manifestURL: fixture.manifest,
                publicKeyPEM: fixture.publicKeyPEM
            )
        )
    }

    func testInstallContractAcceptsStageBManifestAndRejectsUnknownComponent() throws {
        let stageBFixture = try Fixture(script: Data("#!/bin/bash\nexit 0\n".utf8), includeEngine: true)
        defer { stageBFixture.remove() }
        XCTAssertNoThrow(
            try BundledInstallContractVerifier.verify(
                scriptURL: stageBFixture.script,
                manifestURL: stageBFixture.manifest,
                publicKeyPEM: stageBFixture.publicKeyPEM
            )
        )

        let unknownFixture = try Fixture(
            script: Data("#!/bin/bash\nexit 0\n".utf8),
            includeEngine: true,
            extraComponent: "unexpected_component"
        )
        defer { unknownFixture.remove() }
        XCTAssertThrowsError(
            try BundledInstallContractVerifier.verify(
                scriptURL: unknownFixture.script,
                manifestURL: unknownFixture.manifest,
                publicKeyPEM: unknownFixture.publicKeyPEM
            )
        )
    }

    func testReferralCodeFileIsOwnerOnlyRegularAndContainsOnlyCode() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("referral-code-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let url = try ReferralCodeFile.create(code: validCode, directory: root)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), validCode)
    }

    func testInstallerEnvironmentPassesOnlyReferralFilePath() throws {
        let referralURL = URL(fileURLWithPath: "/tmp/referral-secret")
        let environment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: [
                "MACPROVIDER_REFERRAL_CODE_FILE": "/tmp/attacker",
                "MACPROVIDER_REFERRAL_CODE": validCode,
            ],
            installPort: nil,
            pinnedVersion: nil,
            referralCodeFile: referralURL
        )

        XCTAssertEqual(environment["MACPROVIDER_REFERRAL_CODE_FILE"], referralURL.path)
        XCTAssertNil(environment["MACPROVIDER_REFERRAL_REPLACE_INCUMBENT"])
        XCTAssertNil(environment["MACPROVIDER_REFERRAL_CODE"])
        XCTAssertFalse(environment.values.contains(validCode))
    }

    func testInstallerEnvironmentPassesReplacementIntentOnlyWithReferralFile() throws {
        let referralURL = URL(fileURLWithPath: "/tmp/referral-secret")
        let replacementEnvironment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: [:],
            installPort: nil,
            pinnedVersion: nil,
            referralCodeFile: referralURL,
            replacingIncumbentProvider: true
        )
        XCTAssertEqual(replacementEnvironment["MACPROVIDER_REFERRAL_CODE_FILE"], referralURL.path)
        XCTAssertEqual(replacementEnvironment["MACPROVIDER_REFERRAL_REPLACE_INCUMBENT"], "1")

        let noReferralEnvironment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: [:],
            installPort: nil,
            pinnedVersion: nil,
            referralCodeFile: nil,
            replacingIncumbentProvider: true
        )
        XCTAssertNil(noReferralEnvironment["MACPROVIDER_REFERRAL_REPLACE_INCUMBENT"])
    }

    func testInstallerEnvironmentPassesRepairIntentOnlyWhenRequested() throws {
        let bundledCLI = URL(fileURLWithPath: "/Applications/Malibu.app/Contents/MacOS/macprovider-cli")
        let bundledApp = URL(fileURLWithPath: "/Applications/Malibu.app")
        let repairEnvironment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: ["MACPROVIDER_REPAIR_EXISTING_INSTALL": "1"],
            installPort: nil,
            pinnedVersion: nil,
            repairExistingInstall: true,
            bundledCLIPath: bundledCLI,
            bundledAppPath: bundledApp
        )
        XCTAssertEqual(repairEnvironment["MACPROVIDER_REPAIR_EXISTING_INSTALL"], "1")
        XCTAssertEqual(repairEnvironment["MACPROVIDER_BUNDLED_CLI"], bundledCLI.path)
        XCTAssertEqual(repairEnvironment["MACPROVIDER_BUNDLED_APP"], bundledApp.path)

        XCTAssertThrowsError(
            try CLIInstallRunner.installerEnvironment(
                parentEnvironment: [:],
                installPort: nil,
                pinnedVersion: nil,
                repairExistingInstall: true
            )
        ) { error in
            guard case CLIInstallRunner.Error.bundledCLINotFound = error else {
                return XCTFail("repair without a bundled CLI must fail closed: \(error)")
            }
        }

        let normalEnvironment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: ["MACPROVIDER_REPAIR_EXISTING_INSTALL": "1"],
            installPort: nil,
            pinnedVersion: nil
        )
        XCTAssertNil(normalEnvironment["MACPROVIDER_REPAIR_EXISTING_INSTALL"])
        XCTAssertNil(normalEnvironment["MACPROVIDER_BUNDLED_CLI"])
    }

    func testRepairResolvesPinnedVersionToBundledRelease() throws {
        XCTAssertEqual(
            try CLIInstallRunner.resolvedPinnedVersion(
                pinnedVersion: nil,
                repairExistingInstall: true,
                bundledVersion: "1.8.105"
            ),
            "1.8.105"
        )
        XCTAssertNil(
            try CLIInstallRunner.resolvedPinnedVersion(
                pinnedVersion: nil,
                repairExistingInstall: false,
                bundledVersion: "1.8.105"
            )
        )
        let repairEnvironment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: [:],
            installPort: nil,
            pinnedVersion: try CLIInstallRunner.resolvedPinnedVersion(
                pinnedVersion: nil,
                repairExistingInstall: true,
                bundledVersion: "1.8.105"
            ),
            repairExistingInstall: true,
            bundledCLIPath: URL(fileURLWithPath: "/Applications/Malibu.app/Contents/MacOS/macprovider-cli"),
            bundledAppPath: URL(fileURLWithPath: "/Applications/Malibu.app")
        )
        XCTAssertEqual(repairEnvironment["MACPROVIDER_VERSION"], "v1.8.105")
        XCTAssertEqual(repairEnvironment["MACPROVIDER_REPAIR_EXISTING_INSTALL"], "1")
        XCTAssertEqual(
            repairEnvironment["MACPROVIDER_BUNDLED_CLI"],
            "/Applications/Malibu.app/Contents/MacOS/macprovider-cli"
        )
        XCTAssertEqual(repairEnvironment["MACPROVIDER_BUNDLED_APP"], "/Applications/Malibu.app")
    }

    func testRepairInstallExitsDoNotMapToInviteCopy() {
        switch CLIInstallRunner.classifiedInstallError(exitCode: 20, repairExistingInstall: false) {
        case .referralFailure(.required)?:
            break
        default:
            XCTFail("new-join exit 20 must stay invite-required")
        }
        switch CLIInstallRunner.classifiedInstallError(exitCode: 20, repairExistingInstall: true) {
        case .repairEvidenceMissing?:
            break
        default:
            XCTFail("repair exit 20 must not reuse invite copy")
        }
        switch CLIInstallRunner.classifiedInstallError(exitCode: 28, repairExistingInstall: true) {
        case .repairEvidenceMissing?:
            break
        default:
            XCTFail("repair exit 28 must be missing evidence, not an invite")
        }
        XCTAssertNil(CLIInstallRunner.classifiedInstallError(exitCode: 0, repairExistingInstall: true))
    }

    func testExit8MapsToDeveloperToolsRequiredNotInvite() {
        // install.sh die 8 = no usable python3 (CLT stub and bootstrap failed).
        // It must surface an actionable Developer Tools / retry message, never
        // the invite-required copy, in both new-join and repair flows. (#1285/#1575)
        for repair in [false, true] {
            switch CLIInstallRunner.classifiedInstallError(exitCode: 8, repairExistingInstall: repair) {
            case .developerToolsRequired?:
                break
            default:
                XCTFail("exit 8 must map to developerToolsRequired (repair=\(repair))")
            }
        }
        let description = CLIInstallRunner.Error.developerToolsRequired.errorDescription ?? ""
        XCTAssertTrue(
            description.localizedCaseInsensitiveContains("Developer Tools"),
            "developerToolsRequired message must name the Command Line Developer Tools"
        )
    }

    func testInstallerEnvironmentCarriesManifestSelectedInstallDirectory() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-custom-home-\(UUID().uuidString)")
        let manifest = home.appendingPathComponent(
            "Library/Application Support/macprovider/install_manifest.json"
        )
        try FileManager.default.createDirectory(
            at: manifest.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let customProgram = home.appendingPathComponent("provider-support/macprovider-cli")
        try JSONSerialization.data(withJSONObject: [
            "install_prefix": customProgram.deletingLastPathComponent().path,
            "binary_path": customProgram.path,
        ])
            .write(to: manifest)
        defer { try? FileManager.default.removeItem(at: home) }

        let environment = try CLIInstallRunner.installerEnvironment(
            parentEnvironment: [:],
            installPort: nil,
            pinnedVersion: nil,
            homeDirectory: home
        )

        XCTAssertEqual(
            environment["MACPROVIDER_INSTALL_DIR"],
            customProgram.deletingLastPathComponent().path
        )
        XCTAssertEqual(environment["HOME"], home.path)
    }

    func testBundledInstallerEnablesReceiptsOnlyForFreshReferralBootstrap() throws {
        let scriptURL = try CLIInstallRunner.resolveInstallScriptURL()
        let script = try String(contentsOf: scriptURL, encoding: .utf8)

        XCTAssertTrue(script.contains("FRESH_REFERRAL_BOOTSTRAP=0"))
        XCTAssertTrue(script.contains("enable_fresh_referral_receipts"))
        XCTAssertTrue(
            script.contains(#"[ "$FRESH_REFERRAL_BOOTSTRAP" -eq 1 ] || return 0"#)
        )
        XCTAssertTrue(script.contains(#""enable_receipts"] = "true""#))
        XCTAssertTrue(script.contains("MACPROVIDER_BUNDLED_APP"))
        XCTAssertTrue(script.contains("Repairing from Malibu.app bundled provider CLI"))
        XCTAssertTrue(script.contains("existing-install repair requires MACPROVIDER_BUNDLED_APP from Malibu.app"))
        XCTAssertTrue(script.contains("stage_bundled_repair_payload"))
        XCTAssertTrue(script.contains("matching compatibility set without downloading GitHub"))
    }

    private struct Fixture {
        let root: URL
        let script: URL
        let manifest: URL
        let publicKeyPEM: String

        init(script data: Data, includeEngine: Bool = false, extraComponent: String? = nil) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("install-contract-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            script = root.appendingPathComponent("install.sh")
            manifest = root.appendingPathComponent("compatibility-set.json")
            try data.write(to: script, options: .atomic)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let signingKey = P256.Signing.PrivateKey()
            publicKeyPEM = signingKey.publicKey.pemRepresentation
            var components: [String: Any] = [
                "catalog": [:],
                "coordinator_admission": [:],
                "launchd": [
                    "activation": "local",
                    "contract": "macprovider.launch-agent.v1",
                    "install_contract": [
                        "path": "compatibility-set-local/install.sh",
                        "sha256": digest,
                    ],
                    "label": "live.malibu.provider",
                    "plist_template": [:],
                ],
                "malibu_app": [:],
                "provider_cli": [:],
                "updater_rollback": [:],
                "watchdog": [:],
            ]
            if includeEngine {
                components["malibu_engine"] = [:]
            }
            if let extraComponent {
                components[extraComponent] = [:]
            }
            let signed: [String: Any] = [
                "artifact_binding": [:],
                "compatibility_set_id": "Augustas11/macprovider:v1.8.41@" + String(repeating: "a", count: 40),
                "components": components,
                "release": [:],
                "schema_version": "macprovider.compatibility-set.v1",
                "transaction": [:],
            ]
            var signedBytes = try JSONSerialization.data(
                withJSONObject: signed,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            signedBytes.append(0x0a)
            let signature = try signingKey.signature(for: SHA256.hash(data: signedBytes))
            let envelope: [String: Any] = [
                "schema_version": "macprovider.compatibility-set-envelope.v1",
                "signatures": [[
                    "algorithm": "ecdsa-p256-sha256",
                    "key_id": "macprovider-release-p256-v1",
                    "signature": signature.derRepresentation.base64EncodedString(),
                ]],
                "signed": signed,
            ]
            var manifestData = try JSONSerialization.data(
                withJSONObject: envelope,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            manifestData.append(0x0a)
            try manifestData.write(to: manifest, options: .atomic)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
