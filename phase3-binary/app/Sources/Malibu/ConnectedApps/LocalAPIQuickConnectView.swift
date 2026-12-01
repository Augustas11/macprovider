import AppKit
import SwiftUI

/// Quick-connect panel for pointing local coding tools (Claude Code, Codex,
/// OpenCode, Pi, Hermes, Cursor) directly at this Mac's loopback API.
/// Polished under Impeccable Operate mode + better-ui.
struct LocalAPIQuickConnectView: View {
    @State private var selectedHarness: LocalAPIHarness = .claudeCode
    @State private var selectedSnippet: LocalAPISnippetKind = .curl
    @State private var revealKey = false
    @State private var capabilities: LocalAPICapabilities?
    @State private var localKey: String? = LocalAPIKeyReader.readLocalKey()
    @State private var copiedTarget: String?

    private var port: Int { ProviderConfig.readHTTPPort() ?? 8080 }
    private var baseURL: String { "http://127.0.0.1:\(port)" }
    private var modelID: String {
        capabilities?.model ?? ProviderConfig.readModel() ?? LocalStarterModel.recommended().id
    }

    var body: some View {
        ShellPanel("This Mac — Local API (no buyer key required)") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Base URL")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    Text("\(baseURL)/v1")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    copyButton(id: "url", label: "Copy URL", text: "\(baseURL)/v1")
                }

                HStack(spacing: 8) {
                    Text("Local Key")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    if let localKey {
                        Text(revealKey ? localKey : String(repeating: "•", count: 18))
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(revealKey ? "Hide" : "Reveal") { revealKey.toggle() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        copyButton(id: "key", label: "Copy Key", text: localKey)
                    } else {
                        Text("Generated automatically when local-only engine starts (~/.config/macprovider/local-api.key)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // Live wire-protocol capability chips
                HStack(spacing: 8) {
                    Text("Endpoints")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    capabilityChip("Chat", available: capabilities?.supportsChat ?? false)
                    capabilityChip("Responses", available: capabilities?.supportsResponses ?? false)
                    capabilityChip("Messages", available: capabilities?.supportsMessages ?? false)
                    Spacer()
                }

                Divider()

                HStack {
                    Text("Launch coding agent against this Mac")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Picker("Agent", selection: $selectedHarness) {
                        ForEach(LocalAPIHarness.allCases) { harness in
                            let supported = capabilities?.supports(harness.requiredWire) ?? true
                            Text(supported ? harness.displayName : "\(harness.displayName) (endpoint unavailable)")
                                .tag(harness)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }

                let localBearerReady = capabilities?.bearerAuth == true && localKey != nil
                if localBearerReady {
                    let spec = selectedHarness.launchSpec(
                        baseURL: baseURL,
                        model: modelID,
                        apiKey: ""
                    )
                    HStack(alignment: .top, spacing: 8) {
                        Text(spec.shellOneLiner)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        copyButton(id: "harness", label: "Copy", text: spec.shellOneLiner)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                } else {
                    Text("Start Malibu in Local AI mode (or set local_api_key_path) to enable direct bearer-authenticated local tool launches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DisclosureGroup("Code snippets (curl / Python / TypeScript)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Language", selection: $selectedSnippet) {
                            ForEach(LocalAPISnippetKind.allCases) { kind in
                                Text(kind.rawValue).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 260)

                        let snippet = selectedSnippet.code(
                            baseURL: baseURL,
                            model: modelID,
                            apiKey: ""
                        )
                        Text(snippet)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        copyButton(id: "snippet", label: "Copy snippet", text: snippet)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
            }
        }
        .task {
            localKey = LocalAPIKeyReader.readLocalKey()
            await probeCapabilities()
        }
        .accessibilityIdentifier("malibu.local-api-quick-connect")
    }

    private func capabilityChip(_ name: String, available: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(available ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 6, height: 6)
            Text(name)
                .font(.caption2)
                .foregroundStyle(available ? .primary : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.10), in: Capsule())
    }

    private func copyButton(id: String, label: String, text: String) -> some View {
        let isCopied = copiedTarget == id
        return Button {
            copy(id: id, text: text)
        } label: {
            Label(isCopied ? "Copied" : label, systemImage: isCopied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(isCopied ? .green : .accentColor)
    }

    private func probeCapabilities() async {
        guard let url = URL(string: "\(baseURL)/v1/capabilities") else { return }
        let config = LocalChatTransport.sessionConfiguration()
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if let (data, resp) = try? await session.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode == 200 {
            capabilities = LocalAPICapabilities.parse(data)
        }
    }

    private func copy(id: String, text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if id == "key" {
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        pasteboard.writeObjects([item])
        copiedTarget = id
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedTarget == id {
                copiedTarget = nil
            }
        }
    }
}
