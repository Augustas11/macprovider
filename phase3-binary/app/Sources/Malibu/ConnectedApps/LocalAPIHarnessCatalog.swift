import Darwin
import Foundation

/// Safe local coding-agent launch table targeting Malibu's loopback API
/// (`http://127.0.0.1:<port>`) with the owner-only 0600 bearer key.
///
/// Harness wire mappings adapted from `sybil-solutions/local-ai-app`
/// (`server/agents.js`, MIT License, Copyright (c) 2026 Sybil Solutions).
/// Unsafe permission/sandbox bypass flags (`--dangerously-skip-permissions`
/// and `--dangerously-bypass-approvals-and-sandbox`) are deliberately omitted.
enum LocalAPIWireKind: String, CaseIterable, Codable, Sendable {
    case chat
    case responses
    case messages
}

struct LocalAPICapabilities: Equatable, Sendable {
    let model: String?
    let localOnly: Bool
    let bearerAuth: Bool
    let supportsChat: Bool
    let supportsResponses: Bool
    let supportsMessages: Bool

    func supports(_ wire: LocalAPIWireKind) -> Bool {
        switch wire {
        case .chat: return supportsChat
        case .responses: return supportsResponses
        case .messages: return supportsMessages
        }
    }

    static func parse(_ data: Data) -> LocalAPICapabilities? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let model = root["model"] as? String
        let localOnly = root["local_only"] as? Bool ?? false
        let auth = root["authorization"] as? [String: Any]
        let bearerAuth = auth?["bearer_auth"] as? Bool ?? false
        let responses = (root["responses"] as? [String: Any])?["available"] as? Bool ?? false
        let messages = (root["messages"] as? [String: Any])?["available"] as? Bool ?? false
        let chat = (model?.isEmpty == false) || responses || messages
        return LocalAPICapabilities(
            model: model,
            localOnly: localOnly,
            bearerAuth: bearerAuth,
            supportsChat: chat,
            supportsResponses: responses,
            supportsMessages: messages
        )
    }
}

struct LocalHarnessLaunchSpec: Equatable, Sendable {
    let env: [String: String]
    let command: String
    let args: [String]

    var shellOneLiner: String {
        let placeholder = LocalAPIHarness.keyFileSubshellPlaceholder
        let envPart = env.keys.sorted().map { key in
            let value = env[key] ?? ""
            if value == placeholder {
                return "\(key)=\"\(value)\""
            }
            if value.contains(placeholder) {
                let segments = value.components(separatedBy: placeholder).map { segment in
                    segment.isEmpty ? "" : Self.shellQuote(segment)
                }
                return "\(key)=\(segments.joined(separator: "\"\(placeholder)\""))"
            }
            return "\(key)=\(Self.shellQuote(value))"
        }.joined(separator: " ")
        let argsPart = args.map(Self.shellQuote).joined(separator: " ")
        return [envPart, command, argsPart].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func shellQuote(_ value: String) -> String {
        if value.range(of: #"\A[A-Za-z0-9_./:@=-]+\z"#, options: .regularExpression) != nil {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func jsonStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
           let array = String(data: data, encoding: .utf8),
           array.count >= 2 {
            return String(array.dropFirst().dropLast())
        }
        return "\"\""
    }

    static func sanitizeSingleLine(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }
}

enum LocalAPIHarness: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "claude"
    case codex = "codex"
    case openCode = "opencode"
    case pi = "pi"
    case hermes = "hermes"
    case cursor = "cursor"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .openCode: return "OpenCode"
        case .pi: return "Pi"
        case .hermes: return "Hermes"
        case .cursor: return "Cursor"
        }
    }

    var requiredWire: LocalAPIWireKind {
        switch self {
        case .claudeCode: return .messages
        case .codex: return .responses
        case .openCode, .pi, .hermes, .cursor: return .chat
        }
    }

    static let keyFileSubshellPlaceholder = "$(cat ~/.config/macprovider/local-api.key)"

    /// Builds safe environment variables and arguments targeting the local Mac
    /// server. Never emits permission or sandbox bypass flags, and references
    /// the 0600 key file via subshell when `apiKey` is empty so shell history
    /// never captures plaintext secrets.
    func launchSpec(baseURL: String, model: String, apiKey: String = "", contextWindow: Int = 65_536) -> LocalHarnessLaunchSpec {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let v1 = trimmedBase.hasSuffix("/v1") ? trimmedBase : "\(trimmedBase)/v1"
        let root = trimmedBase.hasSuffix("/v1") ? String(trimmedBase.dropLast(3)) : trimmedBase
        let token = apiKey.isEmpty ? Self.keyFileSubshellPlaceholder : apiKey
        let cleanModel = LocalHarnessLaunchSpec.sanitizeSingleLine(model)

        switch self {
        case .claudeCode:
            return LocalHarnessLaunchSpec(
                env: [
                    "ANTHROPIC_BASE_URL": root,
                    "ANTHROPIC_AUTH_TOKEN": token,
                    "ANTHROPIC_MODEL": cleanModel,
                    "ANTHROPIC_DEFAULT_SONNET_MODEL": cleanModel,
                    "ANTHROPIC_DEFAULT_OPUS_MODEL": cleanModel,
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL": cleanModel,
                ],
                command: "claude",
                args: ["--model", cleanModel]
            )
        case .codex:
            return LocalHarnessLaunchSpec(
                env: ["MALIBU_LOCAL_API_KEY": token],
                command: "codex",
                args: [
                    "-c", "model_providers.malibu_local.name=Malibu Local",
                    "-c", "model_providers.malibu_local.base_url=\(v1)",
                    "-c", "model_providers.malibu_local.wire_api=responses",
                    "-c", "model_providers.malibu_local.env_key=MALIBU_LOCAL_API_KEY",
                    "-c", "model_provider=malibu_local",
                    "-c", "model=\(cleanModel)",
                    "-c", "model_context_window=\(contextWindow)",
                ]
            )
        case .openCode:
            let cfg: [String: Any] = [
                "model": "malibu-local/\(cleanModel)",
                "small_model": "malibu-local/\(cleanModel)",
                "provider": [
                    "malibu-local": [
                        "npm": "@ai-sdk/openai-compatible",
                        "name": "Malibu Local",
                        "options": ["baseURL": v1, "apiKey": token],
                        "models": [cleanModel: ["name": cleanModel, "limit": ["context": contextWindow, "output": contextWindow]]],
                    ],
                ],
            ]
            let json = (try? JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return LocalHarnessLaunchSpec(
                env: [
                    "OPENCODE_CONFIG_CONTENT": json,
                    "OPENCODE_DISABLE_PROJECT_CONFIG": "1",
                    "OPENCODE_CONFIG_PROJECT_DISABLE": "1",
                ],
                command: "opencode",
                args: ["--model", "malibu-local/\(cleanModel)"]
            )
        case .pi:
            return LocalHarnessLaunchSpec(
                env: [
                    "OPENAI_BASE_URL": v1,
                    "OPENAI_API_KEY": token,
                ],
                command: "pi",
                args: ["--model", cleanModel]
            )
        case .hermes:
            return LocalHarnessLaunchSpec(
                env: [
                    "OPENAI_BASE_URL": v1,
                    "OPENAI_API_BASE": v1,
                    "OPENAI_API_KEY": token,
                    "OPENAI_MODEL": cleanModel,
                ],
                command: "hermes",
                args: []
            )
        case .cursor:
            return LocalHarnessLaunchSpec(
                env: [:],
                command: "# Cursor Settings → Models → Override OpenAI Base URL: \(LocalHarnessLaunchSpec.sanitizeSingleLine(v1)) | Model: \(cleanModel)",
                args: []
            )
        }
    }
}

enum LocalAPISnippetKind: String, CaseIterable, Identifiable {
    case curl = "curl"
    case python = "Python"
    case typescript = "TypeScript"
    var id: String { rawValue }

    func code(baseURL: String, model: String, apiKey: String = "") -> String {
        let v1 = baseURL.hasSuffix("/v1") ? baseURL : "\(baseURL)/v1"
        let cleanModel = LocalHarnessLaunchSpec.sanitizeSingleLine(model)
        let bodyObj: [String: Any] = [
            "model": cleanModel,
            "messages": [["role": "user", "content": "Hello"]],
        ]
        let bodyJSON = (try? JSONSerialization.data(withJSONObject: bodyObj, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let v1Literal = LocalHarnessLaunchSpec.jsonStringLiteral(v1)
        let modelLiteral = LocalHarnessLaunchSpec.jsonStringLiteral(cleanModel)

        switch self {
        case .curl:
            let authHeader = apiKey.isEmpty
                ? "\"Authorization: Bearer $(cat ~/.config/macprovider/local-api.key)\""
                : LocalHarnessLaunchSpec.shellQuote("Authorization: Bearer \(apiKey)")
            return """
            curl \(LocalHarnessLaunchSpec.shellQuote("\(v1)/chat/completions")) \\
              -H 'Content-Type: application/json' \\
              -H \(authHeader) \\
              -d \(LocalHarnessLaunchSpec.shellQuote(bodyJSON))
            """
        case .python:
            let keyExpr = apiKey.isEmpty
                ? "open(__import__('os').path.expanduser('~/.config/macprovider/local-api.key')).read().strip()"
                : LocalHarnessLaunchSpec.jsonStringLiteral(apiKey)
            return """
            from openai import OpenAI
            client = OpenAI(base_url=\(v1Literal), api_key=\(keyExpr))
            resp = client.chat.completions.create(
                model=\(modelLiteral),
                messages=[{"role": "user", "content": "Hello"}],
            )
            print(resp.choices[0].message.content)
            """
        case .typescript:
            let keyExpr = apiKey.isEmpty
                ? "fs.readFileSync(path.join(os.homedir(), '.config/macprovider/local-api.key'), 'utf8').trim()"
                : LocalHarnessLaunchSpec.jsonStringLiteral(apiKey)
            let imports = apiKey.isEmpty
                ? "import fs from \"node:fs\";\nimport os from \"node:os\";\nimport path from \"node:path\";\nimport OpenAI from \"openai\";"
                : "import OpenAI from \"openai\";"
            return """
            \(imports)
            const client = new OpenAI({ baseURL: \(v1Literal), apiKey: \(keyExpr) });
            const resp = await client.chat.completions.create({
              model: \(modelLiteral),
              messages: [{ role: "user", content: "Hello" }],
            });
            console.log(resp.choices[0].message.content);
            """
        }
    }
}

enum LocalAPIKeyReader {
    static func keyFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        configuredPath: String? = nil
    ) -> URL {
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let rawConfig: String?
        if let configuredPath {
            rawConfig = configuredPath
        } else if homeDirectory.standardizedFileURL.path == defaultHome {
            rawConfig = ProviderConfig.readLocalAPIKeyPath()
        } else {
            rawConfig = nil
        }
        let defaultURL = homeDirectory.appendingPathComponent(".config/macprovider/local-api.key")
        guard let trimmed = rawConfig?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return defaultURL
        }
        if trimmed == "~" {
            return homeDirectory.standardizedFileURL
        }
        if trimmed.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        return homeDirectory
            .appendingPathComponent(".config/macprovider")
            .appendingPathComponent(trimmed)
            .standardizedFileURL
    }

    static func readLocalKey(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        configuredPath: String? = nil
    ) -> String? {
        let url = keyFileURL(homeDirectory: homeDirectory, configuredPath: configuredPath)
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW) }
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        errno = 0
        let hasACL: Bool = {
            if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
                acl_free(UnsafeMutableRawPointer(acl))
                return true
            }
            return errno != 0 && errno != ENOENT
        }()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              info.st_nlink == 1,
              !hasACL,
              info.st_size > 0, info.st_size <= 4096 else {
            return nil
        }
        var buf = [UInt8](repeating: 0, count: Int(info.st_size))
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard n == Int(info.st_size),
              let raw = String(bytes: buf, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count >= 32, trimmed.utf8.count <= 256,
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39)
                      || ($0.value >= 0x41 && $0.value <= 0x5A)
                      || ($0.value >= 0x61 && $0.value <= 0x7A)
                      || $0 == "_" || $0 == "-"
              }) else {
            return nil
        }
        return trimmed
    }
}
