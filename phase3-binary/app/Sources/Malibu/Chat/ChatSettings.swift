import Darwin
import Foundation
import SwiftUI

struct ChatPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let prompt: String
    static let all: [ChatPreset] = [
        ChatPreset(id: "helpful", name: "Helpful", prompt: "You are a helpful assistant."),
        ChatPreset(id: "precise", name: "Precise", prompt: "Answer precisely. Say when you are not sure."),
        ChatPreset(id: "code", name: "Code", prompt: "You are a coding assistant. Prefer working code and short explanations."),
    ]
    static func named(_ id: String?) -> ChatPreset? { all.first { $0.id == id } }
}

struct ChatSettings: Codable, Equatable {
    var systemPrompt = ""
    var presetID: String?
    var sampling = ChatSettings.defaultSampling
    /// Absent in settings saved before MCP. Nil and empty mean no servers.
    var servers: [MCPServerConfiguration]? = nil
    /// EHBP mode (#2696). nil = automatic: encrypt whenever the selected network
    /// model advertises EHBP, plaintext otherwise (the activity line says which).
    /// true = required: fail closed on any model without EHBP. false = off.
    var encryptEHBP: Bool? = nil

    /// Encrypt when the model supports it (automatic or required).
    var isEHBPEnabled: Bool { encryptEHBP != false }
    /// Refuse to send network prompts without EHBP.
    var isEHBPRequired: Bool { encryptEHBP == true }

    static var defaultSampling: AgentSampling {
        var sampling = AgentSampling()
        sampling.maxTokens = ChatStore.maxTokens
        return sampling
    }

    var promptIsValid: Bool {
        systemPrompt.utf8.count <= 16_384 && !systemPrompt.contains("\0")
    }

    var isValid: Bool {
        let listed = servers ?? []
        return promptIsValid && sampling.isValid && listed.count <= 8
            && listed.allSatisfy(\.isAcceptable)
            && Set(listed.map(\.id)).count == listed.count
    }

    /// The system text sent with a request. Empty means no system message.
    func systemText(toolInstructions: String?) -> String {
        let prompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let tools = toolInstructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if prompt.isEmpty { return tools }
        if tools.isEmpty { return prompt }
        return prompt + "\n\n" + tools
    }
}

enum ChatSettingsFailure: Error {
    case unsafeFile, invalid
}

/// Owner-only settings file. A corrupt file is ignored and the defaults stay.
@MainActor
final class ChatSettingsStore {
    let file: URL
    static let byteLimit = 64 * 1024

    init(directory: URL? = nil) {
        let folder = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Malibu", isDirectory: true)
        file = folder.appendingPathComponent("chat-settings.json")
    }

    func load() -> ChatSettings? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_size <= Self.byteLimit
        else { return nil }
        let data = (try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.byteLimit + 1)) ?? Data()
        guard data.count <= Self.byteLimit, let settings = try? JSONDecoder().decode(ChatSettings.self, from: data),
              settings.isValid else { return nil }
        return settings
    }

    func save(_ settings: ChatSettings) throws {
        guard settings.isValid else { throw ChatSettingsFailure.invalid }
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), chmod(directory.path, 0o700) == 0
        else { throw ChatSettingsFailure.unsafeFile }
        let data = try JSONEncoder().encode(settings)
        guard data.count <= Self.byteLimit else { throw ChatSettingsFailure.invalid }
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).json")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ChatSettingsFailure.unsafeFile }
        defer { close(fd); unlink(temporary.path) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count, fchmod(fd, 0o600) == 0, fsync(fd) == 0,
              rename(temporary.path, file.path) == 0 else { throw ChatSettingsFailure.unsafeFile }
    }
}

struct ChatSettingsForm: View {
    @Binding var settings: ChatSettings
    let save: () -> Void
    @State private var samplingExpanded = false
    @State private var showingAddMCP = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Chat settings").font(.headline)
            Picker("Preset", selection: presetSelection) {
                Text("Custom").tag(String?.none)
                ForEach(ChatPreset.all) { preset in Text(preset.name).tag(Optional(preset.id)) }
            }
            Text("System prompt").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $settings.systemPrompt)
                .font(.body).frame(minHeight: 80, maxHeight: 140)
                .accessibilityIdentifier("malibu.chat.system-prompt")

            DisclosureGroup("Advanced sampling", isExpanded: $samplingExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Spacer()
                        Button("Reset to defaults") {
                            settings.sampling = AgentSampling()
                        }
                        .font(.caption)
                    }
                    TextField("Temperature", value: $settings.sampling.temperature, format: .number)
                    TextField("Top P", value: $settings.sampling.topP, format: .number)
                    Stepper("Top K: \(settings.sampling.topK)", value: $settings.sampling.topK, in: 0...100)
                    TextField("Seed", value: $settings.sampling.seed, format: .number)
                    TextField("Stop sequences, comma separated", text: stopText)
                    Stepper("Output tokens: \(settings.sampling.maxTokens)", value: $settings.sampling.maxTokens, in: 256...ChatStore.maxTokens)
                }
                .padding(.top, 6)
            }
            .accessibilityIdentifier("malibu.chat.advanced-sampling")

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Picker("Encrypt network chat bodies (EHBP)", selection: ehbpBinding) {
                    Text("Automatic").tag(Bool?.none)
                    Text("Required").tag(Bool?.some(true))
                    Text("Off").tag(Bool?.some(false))
                }
                .accessibilityIdentifier("malibu.chat.ehbp-toggle")
                Text("Automatic HPKE-encrypts prompts and replies whenever the model advertises EHBP. Required refuses models without it. Hardware key attestation is not yet enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("MCP servers")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add server…") { showingAddMCP = true }
                        .disabled((settings.servers ?? []).count >= 8)
                        .accessibilityIdentifier("malibu.chat.mcp-add")
                }
                if (settings.servers ?? []).isEmpty {
                    Text("No MCP servers configured.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settings.servers ?? []) { server in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name).font(.callout)
                                Text(server.command.isEmpty ? server.url : server.command)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("Remove") {
                                let remaining = (settings.servers ?? []).filter { $0.id != server.id }
                                settings.servers = remaining.isEmpty ? nil : remaining
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("malibu.chat.mcp-target")

            if !settings.isValid {
                Text(settings.promptIsValid && settings.sampling.isValid
                     ? "Check the MCP server command or URL."
                     : "Check temperature, top-p, top-k, seed and stop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onChange(of: settings) { _, _ in save() }
        .sheet(isPresented: $showingAddMCP) {
            AddMCPServerSheet(existingCount: (settings.servers ?? []).count) { added in
                var listed = settings.servers ?? []
                listed.append(contentsOf: added)
                settings.servers = listed.isEmpty ? nil : Array(listed.prefix(8))
            }
        }
    }

    private var presetSelection: Binding<String?> {
        Binding(get: { settings.presetID }, set: { id in
            settings.presetID = id
            if let preset = ChatPreset.named(id) { settings.systemPrompt = preset.prompt }
        })
    }

    private var stopText: Binding<String> {
        Binding(get: { settings.sampling.stop.joined(separator: ", ") },
                set: { settings.sampling.stop = AgentSampling.stops(from: $0) })
    }

    private var ehbpBinding: Binding<Bool?> {
        Binding(get: { settings.encryptEHBP },
                set: { settings.encryptEHBP = $0 })
    }
}
