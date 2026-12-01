import AppKit
import SwiftUI

/// Quick-connect panel for pointing local coding tools (Claude Code, Codex,
/// OpenCode, Pi, Hermes, Cursor) directly at this Mac's loopback API.
struct LocalAPIQuickConnectView: View {
    @State private var selectedHarness: LocalAPIHarness = .claudeCode
    @State private var selectedSnippet: LocalAPISnippetKind = .curl
    @State private var revealKey = false
    @State private var capabilities: LocalAPICapabilities?
    @State private var localKey: String? = LocalAPIKeyReader.readLocalKey()

    private var port: Int { ProviderConfig.readHTTPPort() ?? 8080 }
    private var baseURL: String { "http://127.0.0.1:\(port)" }
    private var modelID: String {
        capabilities?.model ?? ProviderConfig.readModel() ?? LocalStarterModel.recommended().id
    }

    var body: some View {
        ShellPanel("This Mac — Local API (no buyer key required)") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Base URL:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("\(baseURL)/v1")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy URL") { copy("\(baseURL)/v1") }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }

                HStack {
                    Text("Local Key:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let localKey {
                        Text(revealKey ? localKey : String(repeating: "•", count: 18))
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(revealKey ? "Hide" : "Reveal") { revealKey.toggle() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        Button("Copy Key") { copy(localKey) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    } else {
                        Text("Generated automatically when local-only engine starts (~/.config/macprovider/local-api.key)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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

                let spec = selectedHarness.launchSpec(
                    baseURL: baseURL,
                    model: modelID,
                    apiKey: localKey ?? ""
                )
                HStack(alignment: .top, spacing: 8) {
                    Text(spec.shellOneLiner)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy") { copy(spec.shellOneLiner) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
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
                            apiKey: localKey ?? ""
                        )
                        Text(snippet)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Copy snippet") { copy(snippet) }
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

    private func probeCapabilities() async {
        guard let url = URL(string: "\(baseURL)/v1/capabilities") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode == 200 {
            capabilities = LocalAPICapabilities.parse(data)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
