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
        let envPart = env.keys.sorted().map { key in
            "\(key)=\(Self.shellQuote(env[key] ?? ""))"
        }.joined(separator: " ")
        let argsPart = args.map(Self.shellQuote).joined(separator: " ")
        return [envPart, command, argsPart].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func shellQuote(_ value: String) -> String {
        if value.range(of: #"^[A-Za-z0-9_./:@=-]+$"#, options: .regularExpression) != nil {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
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

    /// Builds safe environment variables and arguments targeting the local Mac
    /// server. Never emits permission or sandbox bypass flags.
    func launchSpec(baseURL: String, model: String, apiKey: String, contextWindow: Int = 65_536) -> LocalHarnessLaunchSpec {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let v1 = trimmedBase.hasSuffix("/v1") ? trimmedBase : "\(trimmedBase)/v1"
        let root = trimmedBase.hasSuffix("/v1") ? String(trimmedBase.dropLast(3)) : trimmedBase
        let token = apiKey.isEmpty ? "malibu-local" : apiKey

        switch self {
        case .claudeCode:
            return LocalHarnessLaunchSpec(
                env: [
                    "ANTHROPIC_BASE_URL": root,
                    "ANTHROPIC_AUTH_TOKEN": token,
                    "ANTHROPIC_MODEL": model,
                    "ANTHROPIC_DEFAULT_SONNET_MODEL": model,
                    "ANTHROPIC_DEFAULT_OPUS_MODEL": model,
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL": model,
                ],
                command: "claude",
                args: ["--model", model]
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
                    "-c", "model=\(model)",
                    "-c", "model_context_window=\(contextWindow)",
                ]
            )
        case .openCode:
            let cfg: [String: Any] = [
                "model": "malibu-local/\(model)",
                "small_model": "malibu-local/\(model)",
                "provider": [
                    "malibu-local": [
                        "npm": "@ai-sdk/openai-compatible",
                        "name": "Malibu Local",
                        "options": ["baseURL": v1, "apiKey": token],
                        "models": [model: ["name": model, "limit": ["context": contextWindow, "output": contextWindow]]],
                    ],
                ],
            ]
            let json = (try? JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return LocalHarnessLaunchSpec(
                env: ["OPENCODE_CONFIG_CONTENT": json],
                command: "opencode",
                args: ["--model", "malibu-local/\(model)"]
            )
        case .pi:
            return LocalHarnessLaunchSpec(
                env: [
                    "OPENAI_BASE_URL": v1,
                    "OPENAI_API_KEY": token,
                ],
                command: "pi",
                args: ["--model", model]
            )
        case .hermes:
            return LocalHarnessLaunchSpec(
                env: [
                    "OPENAI_BASE_URL": v1,
                    "OPENAI_API_BASE": v1,
                    "OPENAI_API_KEY": token,
                    "OPENAI_MODEL": model,
                ],
                command: "hermes",
                args: []
            )
        case .cursor:
            return LocalHarnessLaunchSpec(
                env: [:],
                command: "# Cursor Settings → Models → Override OpenAI Base URL: \(v1) | Model: \(model)",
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

    func code(baseURL: String, model: String, apiKey: String) -> String {
        let v1 = baseURL.hasSuffix("/v1") ? baseURL : "\(baseURL)/v1"
        let key = apiKey.isEmpty ? "$(cat ~/.config/macprovider/local-api.key)" : apiKey
        switch self {
        case .curl:
            return """
            curl \(v1)/chat/completions \\
              -H "Content-Type: application/json" \\
              -H "Authorization: Bearer \(key)" \\
              -d '{"model":"\(model)","messages":[{"role":"user","content":"Hello"}]}'
            """
        case .python:
            return """
            from openai import OpenAI
            client = OpenAI(base_url="\(v1)", api_key="\(key)")
            resp = client.chat.completions.create(
                model="\(model)",
                messages=[{"role": "user", "content": "Hello"}],
            )
            print(resp.choices[0].message.content)
            """
        case .typescript:
            return """
            import OpenAI from "openai";
            const client = new OpenAI({ baseURL: "\(v1)", apiKey: "\(key)" });
            const resp = await client.chat.completions.create({
              model: "\(model)",
              messages: [{ role: "user", content: "Hello" }],
            });
            console.log(resp.choices[0].message.content);
            """
        }
    }
}

enum LocalAPIKeyReader {
    static func readLocalKey(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let url = homeDirectory.appendingPathComponent(".config/macprovider/local-api.key")
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW) }
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              info.st_size > 0, info.st_size <= 4096 else {
            return nil
        }
        var buf = [UInt8](repeating: 0, count: Int(info.st_size))
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard n == Int(info.st_size),
              let raw = String(bytes: buf, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
