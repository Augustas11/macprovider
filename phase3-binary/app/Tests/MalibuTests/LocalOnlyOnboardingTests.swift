import Foundation
import XCTest
@testable import Malibu

@MainActor
final class LocalOnlyOnboardingTests: XCTestCase {
    func testLocalStarterModelRecommendationPrefersUncensoredWhenRAMFits() {
        XCTAssertEqual(LocalStarterModel.recommended(forRAMGB: 16).id, "mlx-community/Qwen3-8B-4bit")
        XCTAssertEqual(LocalStarterModel.recommended(forRAMGB: 32).id, "mlx-community/Inkling-2-Mini-oQ4e-mtp")
        XCTAssertEqual(LocalStarterModel.recommended(forRAMGB: 64).id, "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2")
        XCTAssertEqual(LocalStarterModel.recommended(forRAMGB: 256).id, "aug11/DeepSeek-V4-Flash-0731-MXFP4-MLX-abliterated")
    }

    func testLaunchLocalOnlySucceedsWithoutInviteOrProviderRegistration() async {
        var startedModel: String?
        let deps = LaunchProviderController.Dependencies(
            localInstallSucceeded: { false },
            restartSafeIncumbentPresent: { false },
            referralInputAvailable: { false },
            registerLoginItem: {},
            runCLIInstall: { _, _, _, _ in
                XCTFail("Local-only setup must not invoke invite-gated CLI install.sh")
            },
            importCLIConfigAfterInstall: {
                XCTFail("Local-only setup must not require coordinator credential handoff")
            },
            waitForInstalledProviderHealth: { true },
            attachInstalledProviderAfterInstall: { true },
            readConfigModel: { "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2" },
            providerStartFailure: { nil },
            appIdentityConfigured: { true },
            waitBeforeImportRetry: {},
            runLocalOnlySetup: { model, onLogLine in
                startedModel = model
                onLogLine("[malibu-local] started \(model)")
            }
        )

        let controller = LaunchProviderController(dependencies: deps)
        await controller.launchLocalOnly(model: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2")

        XCTAssertEqual(startedModel, "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2")
        XCTAssertEqual(controller.stage, .live(model: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2", tier: .provisional))
    }

    func testLaunchAgentPlistIncludesLocalOnlyFlag() throws {
        let data = try LocalOnlySetupRunner.launchAgentPlistData(
            cliPath: "/Applications/Malibu.app/Contents/MacOS/macprovider-cli",
            configPath: "/Users/test/.config/macprovider/config.yaml",
            logDirectory: "/Users/test/Library/Logs/macprovider"
        )
        let parsed = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let args = parsed?["ProgramArguments"] as? [String] ?? []
        XCTAssertEqual(args, [
            "/Applications/Malibu.app/Contents/MacOS/macprovider-cli",
            "serve",
            "--local-only",
            "--config",
            "/Users/test/.config/macprovider/config.yaml",
        ])
    }
}
