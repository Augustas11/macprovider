import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ChatScreen: View {
    @ObservedObject var agent: MalibuAgent
    /// Owned by the main window so the open chat survives switching tabs.
    @ObservedObject var store: ChatStore
    @ObservedObject private var projects = ProjectFolderStore.shared
    @ObservedObject private var preferences = AppPreferences.shared
    @State private var draft = ""
    @State private var showingHistory = false
    @State private var showingSettings = false
    @State private var pendingDelete: ChatSummary?
    /// The turn whose prompt is in the composer, waiting to be sent again.
    @State private var editingTurn: UUID?
    @State private var hoveredTurnID: UUID?
    @State private var expandedThinkingTurns: Set<UUID> = []
    @FocusState private var composerFocused: Bool
    @StateObject private var dictation = ChatDictation()
    @StateObject private var speaker = ChatSpeaker()
    @State private var shareHold = ChatShareHold()
    @State private var announcedAnswer = ""

    private var providerIdentity: ChatProviderIdentity { ChatProviderIdentity(agent.snapshot) }
    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            conversation
            Divider()
            composer
        }
        .accessibilityIdentifier("malibu.chat.screen")
        .task(id: providerIdentity) {
            store.providerChanged(to: providerIdentity)
            await store.refreshNetworkModels()
            while !Task.isCancelled {
                await store.refresh(port: ProviderConfig.readDirectInferencePort())
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onDisappear {
            dictation.stop()
            speaker.stop()
            store.close()
        }
        // Also covers a new chat started from the ⌘K palette.
        .onChange(of: store.conversationID) { _, _ in
            dictation.stop()
            speaker.stop()
            announcedAnswer = ""
            editingTurn = nil
            // The project may have changed while the previous chat had turns.
            store.useProjectFolder(projects.activeFolder)
        }
        .onChange(of: projects.selected) { _, _ in
            store.useProjectFolder(projects.activeFolder)
        }
        // Text typed for one chat is not carried into a new one.
        .onChange(of: store.newChatCount) { _, _ in draft = "" }
        .onChange(of: store.isRunning) { was, now in
            guard was, !now, let turn = store.turns.last, turn.complete, !turn.answer.isEmpty else { return }
            let announcement = "Answer. " + String(turn.answer.prefix(400))
            guard announcement != announcedAnswer else { return }
            announcedAnswer = announcement
            AccessibilityNotification.Announcement(announcement).post()
        }
        .task(id: speaker.speakingID) {
            guard speaker.speakingID != nil else { return }
            while !Task.isCancelled && speaker.speakingID != nil {
                try? await Task.sleep(for: .milliseconds(200))
                speaker.noteIfFinished()
            }
        }
    }

    private var isLocalProviderLoading: Bool {
        if case .thisMac = store.route, store.capability == nil {
            return AgentSnapshotPresenter.isStartingOrLoadingModel(agent.snapshot)
        }
        return false
    }

    private var ehbpBadge: (label: String, icon: String, help: String)? {
        guard case .network = store.route else { return nil }
        if store.isSelectedNetworkEHBPCapable {
            if store.isNetworkEHBPActive {
                return (
                    label: "HPKE Encrypted",
                    icon: "lock.shield.fill",
                    help: "Request and response bodies are HPKE-encrypted to the advertised endpoint key. Hardware attestation pinning is not yet enabled."
                )
            }
            return (
                label: "EHBP Off",
                icon: "lock.open",
                help: "HPKE body encryption (EHBP) is turned off in Chat settings."
            )
        }
        return (
            label: "Unencrypted",
            icon: "lock.open",
            help: "This network model does not advertise EHBP encryption; requests are sent over TLS only."
        )
    }

    private var activeNetworkSupportsVision: Bool {
        guard case .network(let modelID) = store.route else { return false }
        return store.networkModels.first(where: { $0.id == modelID })?.supportsVision == true
    }

    private var activeModelTooltip: String {
        switch store.route {
        case .thisMac:
            return store.capability?.model ?? "Model loaded on this Mac"
        case .network(let modelID):
            return modelID
        }
    }

    private var header: some View {
        let networkLabels = ModelDisplayName.pickerLabels(for: store.networkModels)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Picker("Model", selection: $store.route) {
                    Text(
                        store.capability?.model.map { ModelDisplayName.format($0) }
                            ?? (isLocalProviderLoading ? "Loading model…" : "No model on this Mac")
                    ).tag(ChatRoute.thisMac)
                    ForEach(store.networkModels) { model in
                        Text(networkLabels[model.id] ?? model.humanReadableName)
                            .tag(ChatRoute.network(model.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(store.isRunning)
                .help(activeModelTooltip)
                .accessibilityLabel("Model")
                .accessibilityIdentifier("malibu.chat.model-picker")

                if isLocalProviderLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Loading the model on this Mac")
                }

                if let badge = ehbpBadge {
                    Label(badge.label, systemImage: badge.icon)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                        .help(badge.help)
                        .accessibilityIdentifier("malibu.chat.ehbp-badge")
                }

                if activeNetworkSupportsVision {
                    Label("Vision", systemImage: "eye")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                        .help("This model supports image attachments")
                        .accessibilityIdentifier("malibu.chat.vision-badge")
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button("Settings", systemImage: "slider.horizontal.3") { showingSettings.toggle() }
                        .labelStyle(.iconOnly)
                        .help("Chat settings")
                        .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
                            ChatSettingsForm(settings: $store.settings, save: store.saveSettings)
                        }
                        .accessibilityIdentifier("malibu.chat.settings")
                    Button("History", systemImage: "clock.arrow.circlepath") { showingHistory.toggle() }
                        .labelStyle(.iconOnly)
                        .help("Chat history")
                        .popover(isPresented: $showingHistory, arrowEdge: .bottom) { historyList }
                        .accessibilityIdentifier("malibu.chat.history")
                    Button("New chat", systemImage: "square.and.pencil") {
                        dictation.stop()
                        speaker.stop()
                        announcedAnswer = ""
                        editingTurn = nil
                        draft = ""
                        store.newConversation()
                    }
                        .labelStyle(.iconOnly)
                        .help("New chat (⌘N)")
                        .keyboardShortcut("n", modifiers: .command)
                        .accessibilityIdentifier("malibu.chat.new")
                    Menu {
                        Button("Export… (⇧⌘E)") { exportChat() }
                            .accessibilityIdentifier("malibu.chat.export")
                        Button("Share…") { shareChat() }
                            .accessibilityIdentifier("malibu.chat.share")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(store.isRunning || store.turns.isEmpty)
                    .accessibilityLabel("Chat actions")
                    .accessibilityIdentifier("malibu.chat.more")
                    // A closed menu does not register shortcuts.
                    Button("Export chat") { exportChat() }
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                        .disabled(store.isRunning || store.turns.isEmpty)
                        .accessibilityHidden(true)
                        .frame(width: 0, height: 0)
                        .opacity(0)
                    Button("Read latest answer") {
                        if let target = store.turns.last(where: { $0.complete && !$0.answer.isEmpty }) {
                            speaker.toggle(target.answer, id: target.id)
                        }
                    }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(store.isRunning || store.turns.last(where: { $0.complete && !$0.answer.isEmpty }) == nil)
                    .accessibilityHidden(true)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                }
                .buttonStyle(.borderless)
            }

            if let used = store.contextUsedTokens, let limit = store.contextLimitTokens, limit > 0 {
                ProgressView(value: Double(min(used, limit)), total: Double(limit))
                    .accessibilityLabel("Context \(min(used, limit)) of \(limit) tokens")
                    .accessibilityIdentifier("malibu.chat.context-meter")
            }
            if let contextNote = store.contextNote {
                Text(contextNote).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("malibu.chat.context-note")
            }
            if case .thisMac = store.route, store.capability != nil, store.capability?.guaranteedTools != true {
                Text("Agent mode needs a model with guaranteed tool selection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if store.turns.isEmpty {
                    MalibuEmptyState(
                        systemImage: store.agentMode ? "folder.badge.questionmark" : "bubble.left.and.bubble.right",
                        title: store.agentMode ? "Explore a folder, safely" : "A conversation on your Mac",
                        message: store.agentMode
                            ? "Choose a folder, then ask for a summary or help finding something."
                            : "Ask a question using the model already loaded by your provider.",
                        note: "Chats are saved on this Mac only. Local usage is separate from earnings."
                    )
                    .padding(.vertical, 20)
                } else {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(store.turns) { turn in
                            VStack(alignment: .leading, spacing: 10) {
                                if !turn.prompt.isEmpty { message(text: turn.prompt, user: true) }
                                ForEach(turn.attachments) { item in
                                    Label(item.name, systemImage: item.imageDataURL == nil ? "doc" : "photo")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        .accessibilityIdentifier("malibu.chat.attachment")
                                }
                                if !turn.reasoning.isEmpty {
                                    thinkingBlock(for: turn)
                                }
                                if !turn.tools.isEmpty { ChatToolActivity(lines: turn.tools) }
                                if !turn.answer.isEmpty {
                                    message(text: turn.answer, user: false, streaming: !turn.complete)
                                        .contextMenu {
                                            Button("Copy") {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(turn.answer, forType: .string)
                                            }
                                            readAloud(turn)
                                        }
                                }
                                ForEach(Array(turn.citations.enumerated()), id: \.offset) { _, name in
                                    Text(name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .accessibilityIdentifier("malibu.chat.citation")
                                }
                                if preferences.developerModeEnabled,
                                   let stats = ChatStats.line(completionTokens: turn.completionTokens, tokensPerSecond: turn.tokensPerSecond) {
                                    Text(stats).font(.caption.monospaced()).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("malibu.chat.stats")
                                }
                                if let note = turn.note, note != store.notice {
                                    Label(note, systemImage: "exclamationmark.circle")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if turn.truncated && turn.id == store.turns.last?.id && !store.isRunning {
                                    Button("Continue", systemImage: "arrow.down.forward") { store.continueAnswer() }
                                        .disabled(!store.canAddressModel)
                                        .accessibilityIdentifier("malibu.chat.continue")
                                }
                                turnFooter(for: turn)
                            }
                            .frame(maxWidth: 740, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .id(turn.id)
                            .onHover { hovering in
                                if hovering { hoveredTurnID = turn.id }
                                else if hoveredTurnID == turn.id { hoveredTurnID = nil }
                            }
                        }
                        Color.clear.frame(height: 1).id("chat-bottom")
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
            }
            .onChange(of: store.turns.last?.answer) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: store.turns.last?.tools.count) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: store.turns.count) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
        }
    }

    private func thinkingBlock(for turn: ChatTurn) -> some View {
        let isExpanded = expandedThinkingTurns.contains(turn.id)
        let label = (!turn.complete && turn.answer.isEmpty) ? "Thinking…" : "Thought"
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if isExpanded { expandedThinkingTurns.remove(turn.id) }
                else { expandedThinkingTurns.insert(turn.id) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                    Text(label)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("malibu.chat.thinking")

            if isExpanded {
                HStack(alignment: .top, spacing: 10) {
                    Rectangle()
                        .fill(MalibuDesign.hairline)
                        .frame(width: 2)
                    ChatAnswerView(text: turn.reasoning, showsCopy: false)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
            }
        }
    }

    @ViewBuilder
    private func turnFooter(for turn: ChatTurn) -> some View {
        let ready = turn.complete && !store.isRunning
        let showActions = ready && (hoveredTurnID == turn.id || NSWorkspace.shared.isVoiceOverEnabled)
        HStack(spacing: 12) {
            if ready {
                HStack(spacing: 12) {
                    if !turn.answer.isEmpty {
                        Button("Copy", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(turn.answer, forType: .string)
                        }
                    }
                    Button("Edit", systemImage: "pencil") {
                        editingTurn = turn.id
                        draft = turn.prompt
                        store.stageForEdit(turn.attachments)
                        composerFocused = true
                    }
                    .accessibilityIdentifier("malibu.chat.edit")
                    Button("Regenerate", systemImage: "arrow.clockwise") {
                        editingTurn = nil
                        store.regenerate(turn.id)
                    }
                    .disabled(!store.canAddressModel)
                    .accessibilityIdentifier("malibu.chat.regenerate")
                    if !turn.answer.isEmpty {
                        Menu {
                            readAloud(turn)
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("More actions")
                    }
                }
                .opacity(showActions ? 1 : 0)
                .allowsHitTesting(showActions)
            }
            if ready && turn.versions.count > 1 {
                HStack(spacing: 6) {
                    Button { store.selectVersion(turn.id, index: turn.activeVersion - 1) } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(turn.activeVersion <= 0)
                    .accessibilityLabel("Previous answer")
                    .accessibilityIdentifier("malibu.chat.branch.previous")
                    Text("\(turn.activeVersion + 1) / \(turn.versions.count)")
                        .font(.caption.monospaced())
                        .accessibilityIdentifier("malibu.chat.branch")
                    Button { store.selectVersion(turn.id, index: turn.activeVersion + 1) } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(turn.activeVersion + 1 >= turn.versions.count)
                    .accessibilityLabel("Next answer")
                    .accessibilityIdentifier("malibu.chat.branch.next")
                }
            }
            Spacer()
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(minHeight: 22)
    }

    private func message(text: String, user: Bool, streaming: Bool = false) -> some View {
        Group {
            if user {
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            } else {
                // Answers render as markdown. Links stay text and are not opened.
                ChatAnswerView(text: text)
            }
        }
        .accessibilityElement(children: .combine)
        .modifier(ChatStreamingTrait(enabled: streaming))
    }

    @ViewBuilder
    private func readAloud(_ turn: ChatTurn) -> some View {
        if turn.complete && !turn.answer.isEmpty {
            speakControl(turn)
        }
    }

    private func speakControl(_ turn: ChatTurn) -> some View {
        Button(speaker.speakingID == turn.id ? "Stop reading" : "Read aloud",
               systemImage: speaker.speakingID == turn.id ? "speaker.slash" : "speaker.wave.2") {
            speaker.toggle(turn.answer, id: turn.id)
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .accessibilityIdentifier("malibu.chat.speak")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let approval = store.pendingApproval {
                AgentToolApprovalView(server: approval.server, tool: approval.tool, arguments: approval.arguments,
                                      diff: approval.diff, allowsSession: approval.allowsSession,
                                      decide: store.resolveApproval)
                    .accessibilityIdentifier("malibu.chat.mcp-approval")
            }
            if isLocalProviderLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("The local provider is starting or loading its model. Chat will be ready when it finishes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("malibu.chat.notice")
            } else if let notice = store.notice {
                Label(notice, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("malibu.chat.notice")
            }
            HStack(spacing: 8) {
                MalibuComposerChip(
                    title: "Agent mode",
                    systemImage: "wrench.and.screwdriver",
                    isActive: store.agentMode,
                    disabled: store.isRunning || !store.agentToolsAvailable
                ) {
                    store.agentMode.toggle()
                    store.useProjectFolder(projects.activeFolder)
                }
                .accessibilityIdentifier("malibu.chat.agent-mode")
                if store.agentMode {
                    MalibuComposerChip(
                        title: store.folderName ?? "Choose folder…",
                        systemImage: "folder",
                        isActive: store.folderName != nil,
                        disabled: store.isRunning
                    ) {
                        chooseFolder()
                    }
                    .accessibilityIdentifier("malibu.chat.choose-folder")
                    if store.canUndo {
                        Button("Undo") { store.undoLastChange() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(store.isRunning)
                            .keyboardShortcut("z", modifiers: .command)
                            .accessibilityIdentifier("malibu.chat.undo")
                    }
                }
                MalibuComposerChip(
                    title: store.knowledgeName ?? "Knowledge",
                    systemImage: "text.book.closed",
                    isActive: store.knowledgeName != nil,
                    disabled: store.isRunning
                ) {
                    chooseKnowledge()
                }
                .accessibilityIdentifier("malibu.chat.knowledge")
                MalibuComposerChip(
                    title: "Web search",
                    systemImage: "globe",
                    isActive: store.webSearch,
                    disabled: store.isRunning
                ) {
                    store.setWebSearch(!store.webSearch)
                }
                .help("Web search — queries leave this Mac. Inference stays local.")
                .accessibilityHint("Queries leave this Mac. Inference stays local.")
                .accessibilityIdentifier("malibu.chat.web-search")
                Spacer(minLength: 0)
            }
            if store.webSearch {
                Text("Web search is on: queries leave this Mac. Inference stays local.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let activity = store.activity {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(activity).font(.caption) }
                    .accessibilityIdentifier("malibu.chat.activity")
            }
            if !store.pendingAttachments.isEmpty {
                HStack(spacing: 8) {
                    ForEach(store.pendingAttachments) { item in
                        HStack(spacing: 4) {
                            Label(item.name, systemImage: item.imageDataURL == nil ? "doc" : "photo")
                                .lineLimit(1)
                            Button { store.removePending(item.id) } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(item.name)")
                        }
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                        .accessibilityIdentifier("malibu.chat.attachment")
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 12) {
                Button("Focus message") { composerFocused = true }
                    .keyboardShortcut("l", modifiers: .command)
                    .accessibilityIdentifier("malibu.chat.focus")
                    .accessibilityHidden(true)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                Button(dictation.isListening ? "Stop dictation" : "Dictate",
                       systemImage: dictation.isListening ? "mic.fill" : "mic") {
                    dictation.toggle(base: draft, onText: { draft = $0 }, onFailure: { store.showNotice($0) })
                }
                    .labelStyle(.iconOnly)
                    .disabled(store.isRunning)
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .accessibilityIdentifier("malibu.chat.dictate")
                Button("Attach", systemImage: "paperclip") { attachFiles() }
                    .labelStyle(.iconOnly)
                    .disabled(store.isRunning)
                    .accessibilityIdentifier("malibu.chat.attach")
                TextField("Message…", text: $draft, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.plain).padding(12)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    .focused($composerFocused)
                    // Typing stays possible while a reply streams (Return waits on canSend), so focus is
                    // never dropped; the composer takes focus as soon as the chat opens.
                    .onAppear { composerFocused = true }
                    // Return sends, as in every chat app; Shift-Return keeps a newline.
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        if canSend { send() }
                        return .handled
                    }
                    .accessibilityLabel("Message")
                    .accessibilityIdentifier("malibu.chat.composer")
                    .onDrop(of: [.fileURL, .image, .pdf, .plainText], isTargeted: nil) { providers in
                        store.take(providers)
                        return true
                    }
                    .onPasteCommand(of: [.fileURL, .image, .png, .jpeg, .pdf]) { providers in
                        store.take(providers)
                    }
                if store.isRunning {
                    Button("Stop", systemImage: "stop.fill") { store.stop() }
                        .keyboardShortcut(".", modifiers: .command)
                        .accessibilityIdentifier("malibu.chat.stop")
                } else {
                    if editingTurn != nil {
                        Button("Cancel") { editingTurn = nil; draft = "" }
                            .accessibilityIdentifier("malibu.chat.edit.cancel")
                    }
                    Button("Send", systemImage: "arrow.up") { send() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canSend)
                        .accessibilityIdentifier("malibu.chat.send")
                }
            }
            if draft.utf8.count > ChatStore.maxPromptBytes {
                Text("Message is too long. Keep it under 8 KB.").font(.caption2).foregroundStyle(.secondary)
            } else if store.agentMode && store.folderName == nil {
                Text("Choose a folder first.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(20)
    }
    private var historyList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Saved on this Mac").font(.headline).padding(12)
            Divider()
            if store.history.isEmpty {
                MalibuEmptyState(systemImage: "clock.arrow.circlepath", message: "No saved chats yet.")
                    .frame(width: 320)
            } else {
                List(store.history) { chat in
                    HStack(spacing: 8) {
                        Button {
                            dictation.stop()
                            speaker.stop()
                            store.openConversation(chat.id)
                            showingHistory = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chat.title)
                                    .fontWeight(chat.id == store.conversationID ? .semibold : .regular)
                                    .lineLimit(1)
                                Text(chat.updatedAt, format: .relative(presentation: .named))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) { pendingDelete = chat } label: { Label("Delete", systemImage: "trash") }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Delete this chat")
                            .accessibilityIdentifier("malibu.chat.history.delete")
                    }
                }
                .frame(width: 320, height: 360)
            }
        }
        .accessibilityIdentifier("malibu.chat.history.list")
        .confirmationDialog(
            "Delete this chat?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("Delete", role: .destructive) {
                if let chat = pendingDelete { store.deleteConversation(chat.id) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("It is removed from this Mac and cannot be restored.")
        }
    }
    private var canSend: Bool {
        !store.isRunning
            && hasDraft
            && draft.utf8.count <= ChatStore.maxPromptBytes
            && store.canAddressModel
    }
    private var hasDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.pendingAttachments.isEmpty
    }
    private func send() {
        dictation.stop()
        speaker.stop()
        if let editingTurn {
            store.editAndResend(editingTurn, prompt: draft)
            self.editingTurn = nil
        } else {
            store.send(draft)
        }
        if store.isRunning { draft = "" }
        composerFocused = true
    }
    private func exportChat() {
        guard let markdown = transcriptText() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "chat.md"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try ChatTranscript.write(markdown, to: url) }
        catch { store.showNotice(ChatTranscript.exportFailed) }
    }
    private func shareChat() {
        guard let markdown = transcriptText() else { return }
        guard let view = NSApp.keyWindow?.contentView else {
            store.showNotice(ChatTranscript.exportFailed)
            return
        }
        let picker = NSSharingServicePicker(items: [markdown])
        shareHold.picker = picker
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
    private func transcriptText() -> String? {
        let prompt = store.turns.first(where: { !$0.prompt.isEmpty })?.prompt ?? ""
        let markdown = ChatTranscript.markdown(title: SavedChat.title(from: prompt), turns: store.turns)
        guard markdown.utf8.count <= ChatTranscript.byteLimit else {
            store.showNotice(ChatTranscript.exportFailed)
            return nil
        }
        return markdown
    }
    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .pdf, .plainText, .utf8PlainText]
        panel.prompt = "Attach"
        if panel.runModal() == .OK { store.take(panel.urls) }
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.directoryURL = projects.activeFolder
        panel.prompt = "Choose folder"
        if panel.runModal() == .OK { store.selectFolders(panel.urls) }
    }
    private func chooseKnowledge() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose folder"
        if panel.runModal() == .OK, let url = panel.url { store.selectKnowledge(url) }
    }
}

/// Tool activity for one answer: a count that opens to every call.
private struct ChatToolActivity: View {
    let lines: [String]

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 4)
        } label: {
            Label(lines.count == 1 ? "1 tool call" : "\(lines.count) tool calls", systemImage: "wrench.and.screwdriver")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("malibu.chat.tools")
    }
}

private final class ChatShareHold: @unchecked Sendable {
    var picker: NSSharingServicePicker?
}

private struct ChatStreamingTrait: ViewModifier {
    var enabled: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled { content.accessibilityAddTraits(.updatesFrequently) }
        else { content }
    }
}

/// Serving/idle/paused transitions do not change local model identity. In
/// particular, beginning inference must never cancel its own conversation.
struct ChatProviderIdentity: Equatable {
    let model: String?
    let loaded: Bool
    let service: String?
    let disconnected: Bool
    init(_ snapshot: AgentSnapshot) {
        model = snapshot.currentModelID
        loaded = snapshot.currentModelLoaded == true
        service = snapshot.serviceInstanceID
        disconnected = snapshot.state == .reconnecting || snapshot.state == .error
    }
}
