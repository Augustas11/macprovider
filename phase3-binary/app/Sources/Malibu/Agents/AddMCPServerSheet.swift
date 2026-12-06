import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Shared Cursor / LM Studio-inspired modal for adding MCP servers across
/// Chat Settings, Agent Editor, and Settings -> Tools & MCP (#2672).
@MainActor
struct AddMCPServerSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case form = "Form"
        case pasteJSON = "Paste JSON"
        var id: String { rawValue }
    }

    enum Transport: String, CaseIterable, Identifiable {
        case stdio = "Command (stdio)"
        case http = "Remote URL (HTTP)"
        var id: String { rawValue }
    }

    enum StarterTemplate: String, CaseIterable, Identifiable {
        case custom = "Custom"
        case filesystem = "Filesystem"
        case github = "GitHub"
        case fetch = "Fetch"

        var id: String { rawValue }
    }

    struct EnvRow: Identifiable, Equatable {
        let id = UUID()
        var key: String = ""
        var value: String = ""
    }

    struct ArgRow: Identifiable, Equatable {
        let id = UUID()
        var value: String = ""
    }

    @Environment(\.dismiss) private var dismiss
    let existingCount: Int
    let maxServers: Int
    let onAdd: ([MCPServerConfiguration]) -> Void

    @State private var mode: Mode = .form
    @State private var template: StarterTemplate = .custom
    @State private var name = ""
    @State private var transport: Transport = .stdio
    @State private var command = ""
    @State private var urlText = ""
    @State private var args: [ArgRow] = []
    @State private var envRows: [EnvRow] = []
    @State private var jsonInput = """
    {
      "mcpServers": {
        "filesystem": {
          "command": "/usr/local/bin/npx",
          "args": ["-y", "@modelcontextprotocol/server-filesystem", "/path/to/folder"]
        }
      }
    }
    """
    @State private var validationError: String?

    init(existingCount: Int, maxServers: Int = 8, onAdd: @escaping ([MCPServerConfiguration]) -> Void) {
        self.existingCount = existingCount
        self.maxServers = maxServers
        self.onAdd = onAdd
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Add MCP Server")
                    .font(.title3.weight(.semibold))
                Spacer()
                MalibuSegmentedPicker("Entry mode", selection: $mode) {
                    ForEach(Mode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .fixedSize()
            }

            if mode == .form {
                formBody
            } else {
                jsonBody
            }

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Each MCP tool call asks for your approval. Tool results cannot grant permission.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add server") { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("malibu.chat.mcp-add")
            }
        }
        .padding(20)
        .frame(width: 520)
        .accessibilityIdentifier("malibu.mcp.add-sheet")
    }

    private var formBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Template")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)
                    Picker("Template", selection: $template) {
                        ForEach(StarterTemplate.allCases) { tpl in
                            Text(tpl.rawValue).tag(tpl)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: template) { _, chosen in applyTemplate(chosen) }
                }

                HStack(spacing: 8) {
                    Text("Name")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)
                    TextField("e.g. Docs, Filesystem, GitHub", text: $name)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    Text("Transport")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)
                    MalibuSegmentedPicker("Transport", selection: $transport) {
                        ForEach(Transport.allCases) { t in
                            Text(t.rawValue).tag(t)
                        }
                    }
                }

                if transport == .stdio {
                    HStack(spacing: 8) {
                        Text("Command")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 82, alignment: .leading)
                        TextField("/usr/local/bin/mcp-server", text: $command)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("malibu.chat.mcp-target")
                        Button("Browse…") { browseBinary() }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Arguments")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("+ Add argument") { args.append(ArgRow()) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                        ForEach($args) { $row in
                            HStack(spacing: 6) {
                                TextField("Argument", text: $row.value)
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    args.removeAll { $0.id == row.id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Environment")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("+ Add variable") { envRows.append(EnvRow()) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                        ForEach($envRows) { $row in
                            HStack(spacing: 6) {
                                TextField("KEY", text: $row.key)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 140)
                                TextField("value", text: $row.value)
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    envRows.removeAll { $0.id == row.id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("URL")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 82, alignment: .leading)
                        TextField("https://example.com/mcp or http://127.0.0.1:8080/mcp", text: $urlText)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("malibu.chat.mcp-target")
                    }
                }
            }
        }
        .frame(maxHeight: 320)
    }

    private var jsonBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paste a standard `mcpServers` JSON snippet (Claude Desktop / Cursor format).")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $jsonInput)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 220)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(MalibuDesign.hairline))
                .accessibilityIdentifier("malibu.mcp.json-input")
            if let preview = try? Self.parseMCPServersJSON(jsonInput) {
                Text(preview.count == 1 ? "1 valid server ready: \(preview[0].name)" : "\(preview.count) valid servers ready.")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
    }

    private var canSubmit: Bool {
        if existingCount >= maxServers { return false }
        if mode == .pasteJSON {
            guard let parsed = try? Self.parseMCPServersJSON(jsonInput), !parsed.isEmpty else {
                return false
            }
            return parsed.count <= max(0, maxServers - existingCount)
        }
        return builtFormServer()?.isAcceptable == true
    }

    private func builtFormServer() -> MCPServerConfiguration? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        if transport == .http {
            let trimmedURL = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard MCPServerConfiguration.acceptedURL(trimmedURL) != nil else { return nil }
            return MCPServerConfiguration(id: UUID(), name: trimmedName, url: trimmedURL)
        }
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedCmd.hasPrefix("/") else { return nil }
        var env: [String: String] = [:]
        for row in envRows {
            let k = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if k.isEmpty && row.value.isEmpty { continue }
            guard ProcessEnvironmentSanitizer.isSafeKey(k) else { return nil }
            env[k] = row.value
        }
        guard (try? ProcessEnvironmentSanitizer.sanitized(extraEnvironment: env)) != nil else { return nil }
        let argValues = args.map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return MCPServerConfiguration(
            id: UUID(),
            name: trimmedName,
            command: trimmedCmd,
            arguments: argValues,
            environment: env
        )
    }

    private func submit() {
        validationError = nil
        if mode == .pasteJSON {
            do {
                let parsed = try Self.parseMCPServersJSON(jsonInput)
                let remaining = max(0, maxServers - existingCount)
                guard !parsed.isEmpty, parsed.count <= remaining else {
                    validationError = "You can have at most \(maxServers) MCP servers."
                    return
                }
                onAdd(parsed)
                dismiss()
            } catch {
                validationError = error.localizedDescription
            }
            return
        }
        guard let server = builtFormServer(), server.isAcceptable else {
            validationError = "Check the server name, absolute command path (or HTTPS/loopback URL), and environment values."
            return
        }
        onAdd([server])
        dismiss()
    }

    private func browseBinary() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        if panel.runModal() == .OK, let url = panel.url {
            command = url.path
        }
    }

    private func applyTemplate(_ chosen: StarterTemplate) {
        switch chosen {
        case .custom:
            break
        case .filesystem:
            name = "Filesystem"
            transport = .stdio
            command = "/opt/homebrew/bin/npx"
            args = [ArgRow(value: "-y"), ArgRow(value: "@modelcontextprotocol/server-filesystem"), ArgRow(value: NSHomeDirectory())]
            envRows = []
        case .github:
            name = "GitHub"
            transport = .stdio
            command = "/opt/homebrew/bin/npx"
            args = [ArgRow(value: "-y"), ArgRow(value: "@modelcontextprotocol/server-github")]
            envRows = [EnvRow(key: "GITHUB_PERSONAL_ACCESS_TOKEN", value: "")]
        case .fetch:
            name = "Fetch"
            transport = .stdio
            command = "/opt/homebrew/bin/uvx"
            args = [ArgRow(value: "mcp-server-fetch")]
            envRows = []
        }
    }

    static func parseMCPServersJSON(_ raw: String) throws -> [MCPServerConfiguration] {
        let data = Data(raw.utf8)
        try MalibuStrictJSON.rejectDuplicateKeys(data)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Malibu.MCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected a JSON object."])
        }
        let serversDict: [String: Any]
        if let wrapped = root["mcpServers"] as? [String: Any] {
            serversDict = wrapped
        } else {
            serversDict = root
        }
        var out: [MCPServerConfiguration] = []
        for key in serversDict.keys.sorted() {
            guard let entry = serversDict[key] as? [String: Any] else {
                throw NSError(domain: "Malibu.MCP", code: 2, userInfo: [NSLocalizedDescriptionKey: "Entry '\(key)' must be an object."])
            }
            let url = (entry["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let command = (entry["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let arguments: [String]
            if let rawArgs = entry["args"] {
                guard let typed = rawArgs as? [String] else {
                    throw NSError(domain: "Malibu.MCP", code: 6, userInfo: [NSLocalizedDescriptionKey: "Server '\(key)' 'args' must be an array of strings."])
                }
                arguments = typed
            } else {
                arguments = []
            }
            let env: [String: String]
            if let rawEnv = entry["env"] {
                guard let typed = rawEnv as? [String: String] else {
                    throw NSError(domain: "Malibu.MCP", code: 7, userInfo: [NSLocalizedDescriptionKey: "Server '\(key)' 'env' must be an object of string values."])
                }
                env = typed
            } else {
                env = [:]
            }
            if !env.isEmpty {
                for envKey in env.keys where !ProcessEnvironmentSanitizer.isSafeKey(envKey) {
                    throw NSError(domain: "Malibu.MCP", code: 5, userInfo: [NSLocalizedDescriptionKey: "Environment variable '\(envKey)' is not allowed."])
                }
                _ = try ProcessEnvironmentSanitizer.sanitized(extraEnvironment: env)
            }
            let config = MCPServerConfiguration(
                id: UUID(),
                name: key,
                command: command,
                arguments: arguments,
                environment: env,
                url: url
            )
            guard config.isAcceptable else {
                throw NSError(domain: "Malibu.MCP", code: 3, userInfo: [NSLocalizedDescriptionKey: "Server '\(key)' needs a valid absolute command or URL."])
            }
            out.append(config)
        }
        guard !out.isEmpty else {
            throw NSError(domain: "Malibu.MCP", code: 4, userInfo: [NSLocalizedDescriptionKey: "No MCP servers found in JSON."])
        }
        return out
    }
}
