import SwiftUI

enum QuickAskPresentation {
    static let title = String(localized: "Quick ask", comment: "Quick ask panel title")
    static let placeholder = String(localized: "Ask this Mac", comment: "Quick ask prompt placeholder")

    static func status(model: String?, notice: String?) -> String {
        if let notice { return notice }
        guard let model else {
            return String(localized: "Looking for the model on this Mac…", comment: "Quick ask before the model is known")
        }
        let name = ShellText.display(ShellSidebarPresentation.shortModelName(model), maxLength: 80)
        return String(localized: "\(name) on this Mac · not saved", comment: "Quick ask status line")
    }

    /// Sends the question and returns what stays in the field: nothing once it
    /// was taken, or the same text while a reply runs or when it was refused.
    @MainActor
    static func send(_ draft: String, to store: ChatStore) -> String {
        guard !store.isRunning else { return draft }
        store.send(draft)
        return store.isRunning ? "" : draft
    }
}

/// One prompt field and the answer; nothing is saved.
struct QuickAskView: View {
    static let size = CGSize(width: 600, height: 360)

    @ObservedObject var store: ChatStore
    let close: () -> Void
    @State private var draft = ""
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField(QuickAskPresentation.placeholder, text: $draft)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($promptFocused)
                    .onSubmit { draft = QuickAskPresentation.send(draft, to: store) }
                    .accessibilityIdentifier("malibu.quick-ask.prompt")
                if store.isRunning {
                    Button("Stop", systemImage: "stop.fill") { store.stop() }
                        .labelStyle(.iconOnly)
                        .help("Stop")
                        .accessibilityIdentifier("malibu.quick-ask.stop")
                }
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)")
                    .accessibilityIdentifier("malibu.quick-ask.close")
            }
            .buttonStyle(.borderless)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(store.turns) { turn in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(turn.prompt)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.secondary)
                                if !turn.answer.isEmpty { ChatAnswerView(text: turn.answer) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(turn.id)
                        }
                    }
                }
                .onChange(of: store.turns.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
            }
            HStack(spacing: 6) {
                if store.isRunning { ProgressView().controlSize(.mini) }
                Text(QuickAskPresentation.status(model: store.capability?.model, notice: store.notice))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("malibu.quick-ask.status")
            }
        }
        .padding(16)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: MalibuDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MalibuDesign.cardRadius, style: .continuous)
                .stroke(MalibuDesign.hairline)
        }
        .onAppear { promptFocused = true }
        .task {
            while !Task.isCancelled {
                await store.refresh(port: ProviderConfig.readDirectInferencePort())
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .accessibilityIdentifier("malibu.quick-ask")
    }
}
