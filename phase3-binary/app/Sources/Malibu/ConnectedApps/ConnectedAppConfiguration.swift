import Foundation

enum ConnectedApp: String, CaseIterable, Identifiable, Codable {
    case codex = "Codex", openCode = "OpenCode", cursor = "Cursor", goose = "Goose", crush = "Crush"
    var id: String { rawValue }
    var api: ConnectedAPI { self == .codex ? .responses : .chatCompletions }
    var slug: String { rawValue.lowercased() }
    /// Agent identifier accepted by `POST /v1/signup/instant` (SPEC-006-R031).
    var instantSignupAgent: String {
        switch self {
        case .codex: "codex"
        case .openCode: "opencode"
        case .cursor: "cursor"
        case .goose, .crush: "other"
        }
    }
    var documentation: URL {
        let address = switch self {
        case .codex: "https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway"
        case .openCode: "https://opencode.ai/docs/config/"
        case .cursor: "https://cursor.com/help/models-and-usage/api-keys"
        case .goose: "https://github.com/aaif-goose/goose/blob/main/documentation/docs/getting-started/providers.md"
        case .crush: "https://github.com/charmbracelet/crush/blob/main/docs/config/README.md"
        }
        return URL(string: address)!
    }
}

enum ConnectedAPI: String, Codable { case responses = "Responses", chatCompletions = "Chat Completions" }

struct ConnectedModel: Identifiable, Equatable {
    let id: String
    /// Optional human-readable display name published by the gateway (`display_name`).
    let displayName: String?
    let contextWindow: Int?
    let maxOutputTokens: Int?
    /// The gateway's `capabilities.tools` for this model (#2107); false when
    /// the gateway publishes no capability metadata.
    let supportsTools: Bool
    /// True when the gateway advertises `capabilities.ehbp` (#2696).
    let supportsEHBP: Bool
    /// True when the gateway advertises `capabilities.vision`.
    let supportsVision: Bool

    var humanReadableName: String {
        ModelDisplayName.format(id, explicitDisplayName: displayName)
    }

    init(
        id: String,
        displayName: String? = nil,
        contextWindow: Int?,
        maxOutputTokens: Int?,
        supportsTools: Bool = false,
        supportsEHBP: Bool = false,
        supportsVision: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.supportsTools = supportsTools
        self.supportsEHBP = supportsEHBP
        self.supportsVision = supportsVision
    }
}

enum ConnectedAppsError: Error, LocalizedError, Equatable {
    case unsafeFile, conflict, invalidConfiguration, unavailableMetadata, credential, invalidResponse
    case openCodeSetupUpgrade, launcherSetupUpgrade
    case privacyUnavailable, privacyIdentityUnavailable, privacyBudgetInvalid, privacyConfigurationChanged, privacySetupUpgrade
    case ehbpUnavailable
    case unsupportedMedia, payloadTooLarge, visionUnavailable
    case instantSignupInvalidEmail, instantSignupEmailNotAccepted, instantSignupSignInRequired, instantSignupDisabled, instantSignupRateLimited, instantSignupKeychainSaveFailed, instantSignupExistingKeyPresent
    case http(Int), network
    var errorDescription: String? {
        switch self {
        case .privacyUnavailable: "The private buyer endpoint could not start. Update Malibu and check whether another local consumer is using port 11435. Requests were not sent in ordinary mode."
        case .privacyIdentityUnavailable: "This Malibu installation has no trusted privacy identity key. Install a release with the operator’s pinned key before launching a coding app."
        case .privacyBudgetInvalid: "Enter a positive buyer session cap in USD, with at most six decimal places."
        case .privacyConfigurationChanged: "The private endpoint is already running with different buyer settings. Existing sessions keep their original cap; quit Malibu before changing those settings."
        case .privacySetupUpgrade: "This managed profile uses the ordinary gateway. Restore setup, then Preview setup and Set up to use the private endpoint."
        case .ehbpUnavailable: "End-to-end encrypted key discovery failed for this model. Check connectivity or retry without stale cached keys."
        case .unsupportedMedia: "This model does not support images. Switch to a vision-capable model."
        case .payloadTooLarge: "Image attachment is too large for the gateway. Try a smaller image."
        case .visionUnavailable: "No vision capacity is currently available for this model. Try again shortly."
        case .instantSignupInvalidEmail: "Enter a valid email address."
        case .instantSignupEmailNotAccepted: "Use a permanent email address."
        case .instantSignupSignInRequired: "This email already has a Malibu account. Sign in at Malibu Console to create a key."
        case .instantSignupDisabled: "Instant signup is currently unavailable. Sign in at Malibu Console to create a key."
        case .instantSignupRateLimited: "Signup limit reached. Try again later or sign in at Malibu Console."
        case .instantSignupKeychainSaveFailed: "Your free Malibu account was created, but the key could not be saved in Keychain. Check Keychain access or manage keys in Malibu Console."
        case .instantSignupExistingKeyPresent: "A buyer API key is already saved in Keychain. Forget the existing key first before running Instant Signup."
        case .unsafeFile: "Configuration is not a bounded, user-owned regular file in a safe directory."
        case .conflict: "Configuration changed since preview or setup. No restore was performed; preserve your newer edits."
        case .launcherSetupUpgrade: "This managed launcher predates Malibu’s protected key handoff. Choose Restore setup, then Preview setup and Set up before launching. Your buyer key stays in Keychain."
        case .openCodeSetupUpgrade: "This OpenCode setup predates Malibu's managed tool instructions. Choose Restore setup, then Preview setup and Set up to upgrade. Your buyer key stays in Keychain."
        case .invalidConfiguration: "This configuration syntax cannot be changed safely. Use the documented manual setup."
        case .unavailableMetadata: "The gateway does not publish the model metadata this client requires. Automated setup is unavailable."
        case .credential: "The buyer key could not be read or saved in Keychain."
        case .invalidResponse: "The gateway returned an unsupported or incomplete response."
        case .http(401), .http(403): "The gateway rejected this buyer key."
        case .http(402): "The buyer account needs credit."
        case .http(404), .http(405), .http(501): "The selected API or model is unavailable on this gateway."
        case .http(429): "The gateway rate limit or buyer quota was reached."
        case .http: "The gateway could not complete the request."
        case .network: "The request failed, was cancelled, or timed out. No server response details were recorded."
        }
    }
}

/// Strict JSON only: refusing JSONC is intentional, so comments are never lost.
/// Codex and Crush use isolated managed profiles, leaving arbitrary TOML/Bash intact.
enum ConnectedAppConfiguration {
    static let gateway = URL(string: "https://api.malibu.tech/v1")!
    static let privateGateway = ManagedPrivacyEndpoint.baseURL
    /// The local token authorizes spending only through the consumer's cap.
    static let keyExposure = "Use a dedicated, spend-limited buyer key: it stays in Malibu and its private consumer, while the launched app, its repository configuration and the commands its agent runs can read its local endpoint token."
    static let privacyScope = "Content is hidden from network relays. The serving provider runtime reads it. Metadata remains visible; this does not protect against a root or kernel compromise."
    /// The handoff mechanics and profile scope, behind Details.
    static let setupDetails = "Malibu keeps the buyer key in Keychain and hands it only to the private consumer. Each Launch receives a local endpoint token through a one-time file restricted to your account. Setup writes a managed profile and a Terminal launcher for the command-line app, so always launch from here. Project settings or managed policy can override the profile; check the provider and model inside the app. Desktop apps are not set up."
    static let crushProjectConfigWarning = "Crush also loads configuration from the directory you launch it in (for example ./.crushrc) and has no switch to ignore it. A repository's Crush configuration can redirect requests or read its local endpoint token. Launch Crush only in repositories you trust."
    static let cursorDisclosure = "BYOK covers supported chat models; Tab uses Cursor models. Verify custom endpoint support in your installed Cursor version."
    static let cursorSetup = "Open Cursor Settings → Models → API Keys. Start the private endpoint here, then paste its local endpoint token under OpenAI and enable Use OpenAI API Key. Enable Override OpenAI Base URL and enter http://127.0.0.1:11435/v1. Add the exact gateway model ID shown here, then select it in a new chat. Malibu does not edit Cursor's settings. To undo setup, remove the local token and custom model and turn off the base URL override."
    static let piProviderPackage = "@malibu-ai/pi-provider"
    static let piInstallCommand = "pi install npm:@malibu-ai/pi-provider"
    static let piLoginCommand = "/login malibu"
    static let piProviderSummary = "Install the official @malibu-ai/pi-provider package to connect pi directly to Malibu Network (https://api.malibu.tech/v1) with live 36-model catalog sync and a TEE: Intel TDX footer indicator on confidential TEE routes."
    static let piProviderDocsURL = URL(string: "https://malibu.tech/docs")!
    static let piProviderPackageURL = URL(string: "https://www.npmjs.com/package/@malibu-ai/pi-provider")!
    static let piModelsURL = URL(string: "https://malibu.tech/models")!
    static let piVerifyURL = URL(string: "https://malibu.tech/verify/")!
    static let piConsoleKeysURL = MalibuConsoleLink.keys.url
    static let openCodeToolDisclosure = "For Qwen3 Coder 30B A3B Instruct and Qwen3 30B A3B Instruct 2507, launch with OpenCode 1.17.9 and Malibu's managed profile for model-scoped sampling and tool instructions. Custom agent prompts are preserved. Check the session's actual tool activity before relying on file access or edits. Managed-profile checks do not verify production gateway tool use."
    /// Each Qwen model's gateway IDs: the clean public ID (MalibuAI/malibu-core#117),
    /// the catalog key, and the served MLX artifact. Keep in step with malibu-qwen-system.mjs.
    private static let openCodeQwenCoderModelIDs: Set<String> = [
        "qwen3-coder-30b", "qwen3-coder-30b-a3b-instruct",
        "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit"
    ]
    private static let openCodeQwenModelIDs: Set<String> = openCodeQwenCoderModelIDs.union([
        "qwen3-30b-2507", "qwen3-30b-a3b-instruct-2507",
        "mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit"
    ])

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
    }

    static let openCodePluginFilename = "malibu-qwen-system.mjs"

    static func openCodePlugin(bundle: Bundle = .main) throws -> Data {
        guard let url = bundle.url(forResource: "malibu-qwen-system", withExtension: "mjs") else {
            throw ConnectedAppsError.invalidConfiguration
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= ConnectedConfigTransaction.maximumBytes else {
            throw ConnectedAppsError.invalidConfiguration
        }
        return data
    }

    static func configuration(app: ConnectedApp, model: ConnectedModel, original: Data?, catalog: URL? = nil,
                              plugin: URL? = nil) throws -> Data {
        guard !model.id.isEmpty, model.id.utf8.count < 512,
              !model.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ConnectedAppsError.invalidConfiguration
        }
        let base = privateGateway.absoluteString
        switch app {
        case .cursor: throw ConnectedAppsError.invalidConfiguration
        case .codex:
            // Codex requires its own model-catalog schema, not OpenAI /models.
            // Metadata is generated from the gateway with conservative client policies.
            guard let catalog else { throw ConnectedAppsError.unavailableMetadata }
            guard original == nil || original?.isEmpty == true else { throw ConnectedAppsError.invalidConfiguration }
            return Data("""
            model = \(quoted(model.id))
            model_provider = "malibu"
            model_catalog_json = \(quoted(catalog.path))
            [model_providers.malibu]
            name = "Malibu"
            base_url = \(quoted(base))
            wire_api = "responses"
            env_key = "MALIBU_API_KEY"

            """.utf8)
        case .openCode:
            guard let context = model.contextWindow, context > 0 else { throw ConnectedAppsError.unavailableMetadata }
            // The gateway's advertised output limit, leaving prompt room (#2769).
            let output = outputBudget(context: context, model: model)
            var root: [String: Any] = [:]
            if let original, !original.isEmpty {
                try MalibuStrictJSON.rejectDuplicateKeys(original)
                guard let parsed = try JSONSerialization.jsonObject(with: original) as? [String: Any] else { throw ConnectedAppsError.invalidConfiguration }
                root = parsed
            }
            if root["provider"] != nil && !(root["provider"] is [String: Any]) { throw ConnectedAppsError.invalidConfiguration }
            var providers = root["provider"] as? [String: Any] ?? [:]
            guard providers["malibu"] == nil else { throw ConnectedAppsError.conflict }
            var entry: [String: Any] = ["name": model.id, "limit": ["context": context, "output": output]]
            if openCodeQwenModelIDs.contains(model.id) {
                // OpenCode gates agent temperature on this capability; the compatible
                // adapter forwards model options using their HTTP request field names.
                entry["temperature"] = true
                var sampling: [String: Double] = ["temperature": 0.7, "top_p": 0.8, "top_k": 20]
                if openCodeQwenCoderModelIDs.contains(model.id) {
                    sampling["repetition_penalty"] = 1.05
                }
                entry["options"] = sampling
            }
            providers["malibu"] = ["npm": "@ai-sdk/openai-compatible", "name": "Malibu",
                                   "options": ["baseURL": base, "apiKey": "{env:MALIBU_API_KEY}"],
                                   "models": [model.id: entry]]
            root["provider"] = providers
            root["model"] = "malibu/\(model.id)"
            if let plugin {
                guard plugin.isFileURL, plugin.path.hasPrefix("/") else { throw ConnectedAppsError.invalidConfiguration }
                guard root["plugin"] == nil || root["plugin"] is [Any] else { throw ConnectedAppsError.invalidConfiguration }
                var plugins = root["plugin"] as? [Any] ?? []
                // OpenCode also accepts [specifier, options] entries; retain them intact.
                guard plugins.allSatisfy({ entry in
                    if entry is String { return true }
                    guard let pair = entry as? [Any], pair.count == 2 else { return false }
                    return pair[0] is String && pair[1] is [String: Any]
                }) else { throw ConnectedAppsError.invalidConfiguration }
                if !plugins.contains(where: {
                    ($0 as? String) == plugin.absoluteString || (($0 as? [Any])?.first as? String) == plugin.absoluteString
                }) {
                    plugins.append(plugin.absoluteString)
                }
                root["plugin"] = plugins
            }
            return try json(root)
        case .goose:
            guard original == nil || original?.isEmpty == true else { throw ConnectedAppsError.conflict }
            guard let context = model.contextWindow, context > 0 else { throw ConnectedAppsError.unavailableMetadata }
            return try json(["name": "malibu", "engine": "openai", "display_name": "Malibu",
                             "description": "Malibu buyer gateway", "api_key_env": "MALIBU_API_KEY",
                             "base_url": base + "/chat/completions", "requires_auth": true,
                             "supports_streaming": true, "models": [["name": model.id, "context_limit": context]]])
        case .crush:
            guard original == nil || original?.isEmpty == true else { throw ConnectedAppsError.invalidConfiguration }
            guard let context = model.contextWindow, context > 0 else { throw ConnectedAppsError.unavailableMetadata }
            // The gateway's advertised output limit, leaving prompt room (#2769).
            let output = outputBudget(context: context, model: model)
            return Data("""
            provider add malibu --type openai-compat --base-url \(shell(base)) --api-key "$MALIBU_API_KEY"
            model add \(shell("malibu/" + model.id)) --name \(shell(model.id)) --context-window \(context) --default-max-tokens \(output)
            model large \(shell("malibu/" + model.id))

            """.utf8)
        }
    }

    /// Output budget used when the gateway does not advertise `max_output_tokens`.
    static let fallbackOutputTokens = 4096

    /// #2769: pass the gateway's `max_output_tokens` through; without one, a
    /// conservative fallback. Clients reserve the output budget out of the
    /// context, so it never takes more than half and the prompt keeps room.
    static func outputBudget(context: Int, model: ConnectedModel) -> Int {
        let declared = model.maxOutputTokens.flatMap { $0 > 0 ? $0 : nil } ?? fallbackOutputTokens
        return max(1, min(context / 2, declared))
    }

    /// Schema verified against Codex CLI 0.163.0. Context is gateway metadata;
    /// truncation and tool mode are conservative client policy, not capability claims.
    static func codexCatalog(model: ConnectedModel) throws -> Data {
        guard let context = model.contextWindow, context > 0 else { throw ConnectedAppsError.unavailableMetadata }
        return try json(["models": [[
            "slug": model.id, "display_name": model.id,
            "description": "Malibu gateway model; client compatibility unverified",
            "model_messages": ["instructions_template": "You are a coding assistant. Use the available tools to complete the user's request and verify your work."],
            "supported_reasoning_levels": [], "shell_type": "unified_exec", "visibility": "list",
            "supported_in_api": true, "priority": 1, "support_verbosity": false,
            "truncation_policy": ["mode": "tokens", "limit": min(10000, context)],
            "experimental_supported_tools": [],
            // #2769: advertise image input only when the gateway reports vision.
            "input_modalities": model.supportsVision ? ["text", "image"] : ["text"],
            "context_window": context, "max_context_window": context,
            "upgrade": NSNull(), "apply_patch_tool_type": NSNull(),
            "supports_reasoning_summary_parameter": false, "tool_mode": "direct",
            "node_repl_disabled": true, "use_responses_lite": false
        ]]])
    }

    static func quoted(_ value: String) -> String {
        // JSON strings are valid TOML basic strings for these validated values.
        String(data: try! JSONEncoder().encode(value), encoding: .utf8)!.replacingOccurrences(of: "\\/", with: "/")
    }
    static func shell(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func launcher(app: ConnectedApp, executable: URL, config: URL, model: ConnectedModel, keyHandoff: URL) throws -> Data {
        guard app != .cursor else { throw ConnectedAppsError.invalidConfiguration }
        var environment = ""
        var arguments = ""
        switch app {
        case .codex: environment = "export CODEX_HOME=\(shell(config.deletingLastPathComponent().path))\n"
        case .openCode:
            // Ignore a repository's opencode.json / .opencode so it cannot
            // re-point the Malibu provider and capture the key. OpenCode reads
            // OPENCODE_CONFIG_PROJECT_DISABLE ?? OPENCODE_DISABLE_PROJECT_CONFIG
            // (anomalyco/opencode packages/cli/src/server-process.ts).
            environment = "export OPENCODE_CONFIG=\(shell(config.path))\nexport OPENCODE_DISABLE_PROJECT_CONFIG=1\nexport OPENCODE_CONFIG_PROJECT_DISABLE=1\n"
        case .goose:
            environment = "export XDG_CONFIG_HOME=\(shell(config.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path))\n"
            arguments = " session start --provider malibu --model \(shell(model.id))"
        case .crush: environment = "export XDG_CONFIG_HOME=\(shell(config.deletingLastPathComponent().deletingLastPathComponent().path))\n"
        case .cursor: break
        }
        let versionGuard: String
        if app == .codex {
            versionGuard = "test \"$(\(shell(executable.path)) --version)\" = 'codex-cli 0.163.0' || { echo 'This setup requires Codex CLI 0.163.0.' >&2; exit 1; }\n"
        } else if app == .openCode && openCodeQwenModelIDs.contains(model.id) {
            versionGuard = "test \"$(\(shell(executable.path)) --version)\" = '1.17.9' || { echo 'This Qwen managed profile requires OpenCode 1.17.9.' >&2; exit 1; }\n"
        } else {
            versionGuard = ""
        }
        // Malibu's Launch writes the key to a private 0600 file in a 0700
        // directory; this reads it once and deletes it, so no other program
        // needs Keychain access and the key never appears in arguments or here.
        return Data((handoffPrefix(keyHandoff) + """
        \(versionGuard)\(environment)exec \(shell(executable.path))\(arguments)

        """).utf8)
    }

    /// Launch refuses historical receipts unless they contain this exact prefix.
    static func handoffPrefix(_ keyHandoff: URL) -> String {
        """
        #!/bin/sh
        # Malibu private consumer v1
        set +x
        set -eu
        KEY_FILE=\(shell(keyHandoff.path))
        if [ ! -f "$KEY_FILE" ] || [ -L "$KEY_FILE" ]; then echo 'Use Launch in Malibu to deliver the local endpoint token.' >&2; exit 1; fi
        MALIBU_API_KEY=$(/bin/cat -- "$KEY_FILE") || { /bin/rm -f -- "$KEY_FILE"; exit 1; }
        /bin/rm -f -- "$KEY_FILE"
        test -n "$MALIBU_API_KEY"
        export MALIBU_API_KEY

        """
    }
}
