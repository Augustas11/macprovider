import ArgumentParser
import Foundation

/// Prints the canonical Malibu agent-onboarding skill URL, metadata, or
/// embedded quickstart so coding agents and headless fleet operators can
/// discover onboarding and diagnostics directly from `malibu-cli`
/// (Related: #2560 Track 5b).
struct SkillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Print the canonical Malibu agent-onboarding skill URL or quickstart."
    )

    static let canonicalSkillURL = "https://get.malibu.tech/skill.md"
    static let discoveryIndexURL = "https://get.malibu.tech/.well-known/skills/index.json"
    static let skillName = "malibu-provider-api-onboarding"

    @Flag(name: .long, help: "Print only the canonical skill URL.")
    var url: Bool = false

    @Flag(name: .long, help: "Emit machine-readable JSON metadata.")
    var json: Bool = false

    func run() throws {
        if url {
            print(Self.canonicalSkillURL)
            return
        }
        if json {
            let payload: [String: Any] = [
                "name": Self.skillName,
                "canonical_url": Self.canonicalSkillURL,
                "discovery_index_url": Self.discoveryIndexURL,
                "cli_version": CoordinatorClient.binaryVersion,
                "headless_install_env": [
                    "MACPROVIDER_HEADLESS=1",
                    "MACPROVIDER_HEADLESS_USER=<non-root-user>",
                ],
                "recommended_diagnostics": [
                    "malibu-cli status --json",
                    "malibu-cli doctor --offline",
                    "malibu-cli autotune --recommend --check-only --no-submit-hardware-evidence --json",
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return
        }

        print("""
        # Malibu Provider & API Onboarding Skill

        Canonical URL:       \(Self.canonicalSkillURL)
        Discovery index URL: \(Self.discoveryIndexURL)
        CLI version:         \(CoordinatorClient.binaryVersion)

        Quickstart for coding agents & headless Mac mini fleets:
          1. Fetch & review the canonical skill:
             curl -fsSL --proto '=https' --tlsv1.2 \(Self.canonicalSkillURL)
          2. GUI setup (Mac at desk):
             https://malibu.tech/host (Malibu.app — invite-free local-only mode + network hosting)
          3. Headless SSH fleet install (preview before running):
             MACPROVIDER_HEADLESS=1 MACPROVIDER_HEADLESS_USER="$USER" bash install.sh
          4. Verify serving & diagnostics:
             malibu-cli status --json
             malibu-cli doctor --offline
             malibu-cli autotune --recommend --check-only --no-submit-hardware-evidence --json
        """)
    }
}
