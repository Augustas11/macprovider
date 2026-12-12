import AppKit
import SwiftTerm
import SwiftUI

/// Unified App-First Coding Agents & Terminal Screen (#2672).
/// Flow:
///   1. Pick the coding app (Claude Code, Codex, OpenCode, Cursor, Pi, Hermes, Crush, Goose)
///   2. Pick where it runs (`This Mac` or `Malibu Network`)
///   3. Just-in-time activation (Local API key or Buyer key) & Launch in embedded Terminal
@MainActor
struct AppsScreen: View {
    enum RunTarget: String, CaseIterable, Identifiable {
        case thisMac = "This Mac"
        case network = "Malibu Network"
        var id: String { rawValue }
    }

    enum CodingAppChoice: String, CaseIterable, Identifiable {
        case claudeCode = "Claude Code"
        case codex = "Codex"
        case openCode = "OpenCode"
        case cursor = "Cursor"
        case pi = "Pi"
        case hermes = "Hermes"
        case crush = "Crush"
        case goose = "Goose"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .claudeCode: return "sparkles"
            case .codex: return "chevron.left.forwardslash.chevron.right"
            case .openCode: return "terminal"
            case .cursor: return "cursorarrow.rays"
            case .pi: return "function"
            case .hermes: return "paperplane"
            case .crush: return "hammer"
            case .goose: return "bird"
            }
        }

        var localHarness: LocalAPIHarness? {
            switch self {
            case .claudeCode: return .claudeCode
            case .codex: return .codex
            case .openCode: return .openCode
            case .cursor: return .cursor
            case .pi: return .pi
            case .hermes: return .hermes
            case .crush, .goose: return nil
            }
        }

        var terminalHarness: TerminalHarness? {
            switch self {
            case .claudeCode: return .claudeCode
            case .codex: return .codex
            case .openCode: return .openCode
            case .crush: return .crush
            case .goose: return .goose
            case .cursor, .pi, .hermes: return nil
            }
        }

        var connectedApp: ConnectedApp? {
            switch self {
            case .codex: return .codex
            case .openCode: return .openCode
            case .cursor: return .cursor
            case .crush: return .crush
            case .goose: return .goose
            case .claudeCode, .pi, .hermes: return nil
            }
        }

        var binaryCommand: String? {
            switch self {
            case .claudeCode: return "claude"
            case .codex: return "codex"
            case .openCode: return "opencode"
            case .pi: return "pi"
            case .hermes: return "hermes"
            case .crush: return "crush"
            case .goose: return "goose"
            case .cursor: return nil
            }
        }

        var supportsThisMac: Bool { localHarness != nil }
        var supportsNetwork: Bool { connectedApp != nil || self == .claudeCode || self == .pi }

        /// Agent identifier accepted by `POST /v1/signup/instant` (SPEC-006-R031).
        /// Config-writing apps reuse `ConnectedApp.instantSignupAgent` so the two screens cannot disagree.
        var instantSignupAgent: String {
            if let connectedApp { return connectedApp.instantSignupAgent }
            switch self {
            case .claudeCode: return "claude-code"
            case .pi: return "pi"
            case .hermes: return "hermes"
            case .codex, .openCode, .cursor, .crush, .goose: return "other"
            }
        }
    }

    @ObservedObject var workspace: TerminalWorkspace
    @ObservedObject var agent: MalibuAgent
    @ObservedObject private var tabs: TerminalTabs
    @ObservedObject private var catalog: HarnessCatalog
    @ObservedObject private var connectedStore: ConnectedAppsStore
    @ObservedObject private var privacy = ManagedPrivacyConsumer.shared
    @ObservedObject private var projects = ProjectFolderStore.shared

    @State private var capabilities: LocalAPICapabilities?
    @State private var localKey: String? = LocalAPIKeyReader.readLocalKey()
    @State private var localKeyError: String?
    @State private var revealLocalKey = false
    @State private var selectedSnippet: LocalAPISnippetKind = .curl
    @State private var copiedTarget: String?
    @State private var buyerKeyDraft = ""
    @State private var instantSignupEmail = ""
    @State private var showLocalAdvanced = false
    @State private var showNetworkAdvanced = false
    @AppStorage(ManagedPrivacyConsumer.budgetPreference) private var privacyBudgetUSD = "1.00"

    init(workspace: TerminalWorkspace, agent: MalibuAgent) {
        self.workspace = workspace
        self.agent = agent
        self.tabs = workspace.tabs
        self.catalog = workspace.catalog
        self.connectedStore = workspace.models
    }

    private var selectedApp: CodingAppChoice { workspace.selectedApp }
    private var target: RunTarget { workspace.target }
    private var port: Int { ProviderConfig.readDirectInferencePort() ?? 8080 }
    private var baseURL: String { "http://127.0.0.1:\(port)" }
    private var localModelID: String {
        capabilities?.model ?? agent.snapshot.currentModelID ?? ProviderConfig.readModel() ?? LocalStarterModel.recommended().id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if !tabs.sessions.isEmpty && !workspace.showingSetupOnly {
                activeTerminalWorkspace
            } else {
                setupScrollView
            }
        }
        .accessibilityIdentifier("malibu.apps.screen")
        .task {
            await catalog.detect()
            localKey = LocalAPIKeyReader.readLocalKey()
            await probeLocalCapabilities()
            if connectedStore.hasBuyerKey && connectedStore.models.isEmpty {
                connectedStore.loadModels()
            }
        }
        .task(id: "\(agent.snapshot.state.rawValue)-\(agent.snapshot.currentModelID ?? "")-\(agent.snapshot.currentModelLoaded ?? false)-\(port)") {
            localKey = LocalAPIKeyReader.readLocalKey()
            await probeLocalCapabilities()
        }
        .onChange(of: workspace.selectedApp) { _, chosen in
            syncConnectedApp(for: chosen)
            if workspace.target == .thisMac && !chosen.supportsThisMac {
                workspace.target = .network
            } else if workspace.target == .network && !chosen.supportsNetwork {
                workspace.target = .thisMac
            }
        }
        .onChange(of: tabs.sessions.count) { oldCount, newCount in
            if newCount > oldCount {
                workspace.showingSetupOnly = false
            } else if newCount == 0 {
                workspace.showingSetupOnly = true
            }
        }
        .onDisappear { connectedStore.cancel() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Apps")
                .font(.title2.weight(.semibold))
            if !tabs.sessions.isEmpty {
                MalibuSegmentedPicker("Apps view", selection: $workspace.showingSetupOnly) {
                    Text("Configure & Launch").tag(true)
                    Text("Terminal (\(tabs.sessions.count))").tag(false)
                }
                .fixedSize()
            }
            Spacer()
            let folder = activeWorkingDirectory
            Menu {
                Button("Choose folder…") { chooseWorkingDirectory() }
                if workspace.workingDirectory != nil {
                    Button("Follow project folder") { workspace.workingDirectory = nil }
                }
            } label: {
                Label(folder.map { ShellText.display($0.lastPathComponent, maxLength: 24) } ?? "Folder…", systemImage: "folder")
            }
            .menuStyle(.borderlessButton)
            .help(folder?.path ?? "Choose starting working folder for new terminal tabs")
            .accessibilityIdentifier("malibu.apps.working-folder")
            Button("New Shell", systemImage: "terminal") {
                if let active = tabs.add(.shell) {
                    if let folder = validatedWorkspaceFolder() {
                        active.workingDirectory = folder
                    }
                    if !active.started {
                        active.start(executable: nil, model: nil, loginPath: nil)
                    }
                }
                workspace.showingSetupOnly = false
            }
            .disabled(tabs.sessions.count >= TerminalTabs.limit)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var setupScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                step1PickApp
                step2PickTargetAndActivate
                step3Launch
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.visible)
    }

    // MARK: - Step 1: Pick the app

    private var step1PickApp: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("1. Pick an app")
                    .font(.headline)
                Spacer()
                Button(catalog.detecting ? "Checking…" : "Recheck") {
                    Task { await catalog.redetect() }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(catalog.detecting)
                .help("Look again for Claude Code, Hermes, and the other app CLIs")
                .accessibilityIdentifier("malibu.apps.recheck-harnesses")
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 10)], spacing: 10) {
                ForEach(CodingAppChoice.allCases) { app in
                    let isSelected = selectedApp == app
                    let detected = isAppInstalled(app)
                    Button {
                        workspace.selectedApp = app
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: app.systemImage)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.rawValue)
                                    .font(.callout.weight(isSelected ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                Text(app == .cursor ? "Desktop app" : (detected ? "Installed" : "Not found"))
                                    .font(.caption2)
                                    .foregroundStyle(app == .cursor ? AnyShapeStyle(.secondary) : (detected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary)))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.12) : MalibuDesign.quietFill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(isSelected ? Color.accentColor.opacity(0.55) : MalibuDesign.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("malibu.apps.choice.\(app.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))")
                }
            }
        }
    }

    // MARK: - Step 2: Pick where it runs + just-in-time activation

    private var step2PickTargetAndActivate: some View {
        ShellPanel("2. Choose where \(selectedApp.rawValue) runs") {
            VStack(alignment: .leading, spacing: 12) {
                MalibuSegmentedPicker("Run target", selection: $workspace.target) {
                    ForEach(RunTarget.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("malibu.apps.target-picker")

                if target == .thisMac {
                    if !selectedApp.supportsThisMac {
                        Text("\(selectedApp.rawValue) is configured for Malibu Network. Switch to Malibu Network above to launch it.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        thisMacActivationBody
                    }
                } else {
                    if !selectedApp.supportsNetwork {
                        Text("\(selectedApp.rawValue) connects directly to This Mac's local OpenAI endpoint. Switch to This Mac above to launch it.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if selectedApp == .pi {
                        piNetworkActivationBody
                    } else {
                        networkActivationBody
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var thisMacActivationBody: some View {
        let localBearerReady = capabilities?.bearerAuth == true && localKey != nil
        HStack(spacing: 10) {
            Circle()
                .fill(localBearerReady ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            if localBearerReady {
                Text("Local API ready on \(baseURL)/v1 · Model: \(ModelDisplayName.format(localModelID))")
                    .font(.callout)
                    .help(localModelID)
            } else if localKey == nil {
                Text("Local API key is not enabled yet on this Mac.")
                    .font(.callout)
            } else if capabilities == nil {
                Text("Local engine is starting or stopped. Local API key is ready at ~/.config/macprovider/local-api.key.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Local key is saved, but the running provider has not loaded it yet. Restart the provider or reopen Malibu, then refresh.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if localKey == nil {
                Button("Enable Local API") {
                    enableLocalAPINow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("malibu.apps.enable-local-api")
            } else if capabilities != nil && capabilities?.bearerAuth == false {
                Button("Refresh") {
                    Task { await probeLocalCapabilities() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("malibu.apps.refresh-capabilities")
            }
        }

        if let localKeyError {
            Text(localKeyError)
                .font(.caption)
                .foregroundStyle(.red)
        }

        if let localHarness = selectedApp.localHarness,
           let caps = capabilities,
           !caps.supports(localHarness.requiredWire) {
            Text("\(selectedApp.rawValue) requires the \(localHarness.requiredWire.rawValue) endpoint, which is not active on the loaded model.")
                .font(.caption)
                .foregroundStyle(.orange)
        }

        Text(ProviderConfig.readLocalOnly()
             ? "Runs locally on Apple Silicon."
             : "Customer work keeps priority; local requests never count as earnings.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var instantSignupBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Instant Signup — get a free API key with your email (no browser required)")
                .font(.callout.weight(.medium))
            HStack(spacing: 8) {
                TextField("you@example.com", text: $instantSignupEmail)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
                    .onSubmit {
                        if !instantSignupEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !connectedStore.busy {
                            connectedStore.instantSignup(email: instantSignupEmail, agent: selectedApp.instantSignupAgent)
                        }
                    }
                    .accessibilityIdentifier("malibu.apps.instant-signup.email")
                Button("Get free key") {
                    connectedStore.instantSignup(email: instantSignupEmail, agent: selectedApp.instantSignupAgent)
                }
                .buttonStyle(.borderedProminent)
                .disabled(instantSignupEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connectedStore.busy)
                .accessibilityIdentifier("malibu.apps.instant-signup.submit")
                if connectedStore.busy {
                    ProgressView().controlSize(.small)
                }
            }
            if let message = connectedStore.instantSignupMessage {
                HStack(spacing: 8) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(connectedStore.instantSignupFailed ? Color.red : Color.secondary)
                        .accessibilityIdentifier("malibu.apps.instant-signup.message")
                    if connectedStore.instantSignupNeedsConsoleSignIn {
                        Link("Open in Malibu Console", destination: MalibuConsoleLink.keys.url)
                            .font(.caption)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var piNetworkActivationBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ConnectedAppConfiguration.piProviderSummary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if !connectedStore.hasBuyerKey {
                instantSignupBlock
            } else if let message = connectedStore.instantSignupMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("malibu.apps.instant-signup.message")
            }
            HStack(spacing: 14) {
                Link("Open in Malibu Console", destination: ConnectedAppConfiguration.piConsoleKeysURL)
                Link("Models", destination: ConnectedAppConfiguration.piModelsURL)
                Link("Verify TEE", destination: ConnectedAppConfiguration.piVerifyURL)
                Link("npm package", destination: ConnectedAppConfiguration.piProviderPackageURL)
            }
            .font(.caption)
        }
        .accessibilityIdentifier("malibu.apps.pi.network-summary")
    }

    @ViewBuilder
    private var networkActivationBody: some View {
        if !connectedStore.hasBuyerKey {
            VStack(alignment: .leading, spacing: 10) {
                instantSignupBlock
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Or paste an existing Malibu Network buyer key")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        SecureField("Buyer API key", text: $buyerKeyDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 320)
                        Button("Save in Keychain") {
                            connectedStore.saveKey(buyerKeyDraft)
                            buyerKeyDraft = ""
                        }
                        .buttonStyle(.bordered)
                        .disabled(buyerKeyDraft.isEmpty || connectedStore.busy)
                        Link("Open in Malibu Console", destination: MalibuConsoleLink.keys.url)
                            .font(.callout)
                    }
                }
                Text(ConnectedAppConfiguration.keyExposure)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            let pickerLabels = ModelDisplayName.pickerLabels(for: connectedStore.models)
            HStack(spacing: 10) {
                Text("Gateway model")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Gateway model", selection: $connectedStore.modelID) {
                    Text(connectedStore.models.isEmpty ? "Loading models…" : "Choose a gateway model").tag("")
                    ForEach(connectedStore.models) { model in
                        Text(pickerLabels[model.id] ?? model.humanReadableName).tag(model.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
                .disabled(connectedStore.busy)
                Button("Refresh") { connectedStore.loadModels() }
                    .disabled(connectedStore.busy)
                if connectedStore.busy { ProgressView().controlSize(.small) }
            }
            if let selected = connectedStore.selectedModel {
                Text("Model ID: \(selected.id)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let message = connectedStore.instantSignupMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("malibu.apps.instant-signup.message")
            }
            if let message = connectedStore.modelsMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(connectedStore.modelsLoadFailed ? Color.red : Color.secondary)
                    .accessibilityIdentifier("connected-apps-models-message")
            }
            Text(ConnectedAppConfiguration.keyExposure)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Step 3: Launch

    @ViewBuilder
    private var step3Launch: some View {
        if target == .thisMac && selectedApp.supportsThisMac, let localHarness = selectedApp.localHarness {
            ShellPanel("3. Launch \(selectedApp.rawValue) on This Mac") {
                let spec = localHarness.launchSpec(baseURL: baseURL, model: localModelID, apiKey: "")
                let localBearerReady = capabilities?.bearerAuth == true && localKey != nil

                if selectedApp == .cursor {
                    Text("In Cursor Settings → Models, enable Override OpenAI Base URL, enter \(baseURL)/v1, paste your local key, and add model \(localModelID).")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        copyButton(id: "cursor-url", label: "Copy Base URL", text: "\(baseURL)/v1")
                            .buttonStyle(.bordered)
                        if let localKey {
                            copyButton(id: "cursor-key", label: "Copy Local Key", text: localKey, concealed: true)
                                .buttonStyle(.bordered)
                        }
                        copyButton(id: "cursor-model", label: "Copy Model ID", text: localModelID)
                            .buttonStyle(.bordered)
                    }
                } else {
                    let wireReady = capabilities?.model?.isEmpty == false
                        && capabilities?.supports(localHarness.requiredWire) == true
                    HStack(spacing: 10) {
                        Button("Launch in Terminal", systemImage: "play.fill") {
                            launchLocalInTerminal(localHarness)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!localBearerReady || !wireReady || resolvedExecutable(for: selectedApp) == nil)
                        .accessibilityIdentifier("malibu.apps.launch")

                        copyButton(id: "cmd", label: "Copy command", text: spec.shellOneLiner)
                            .buttonStyle(.bordered)

                        if resolvedExecutable(for: selectedApp) == nil {
                            Button("Locate \(selectedApp.rawValue) CLI…") {
                                chooseCustomExecutable(for: selectedApp)
                            }
                        }
                    }

                    Text(spec.shellOneLiner)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }

                DisclosureGroup("API endpoint & code snippets (curl / Python / TypeScript)", isExpanded: $showLocalAdvanced) {
                    localSnippetsDisclosure
                        .padding(.top, 8)
                }
                .font(.caption)
                .accessibilityIdentifier("malibu.local-api-quick-connect")
            }
        } else if target == .network && selectedApp.supportsNetwork {
            ShellPanel(selectedApp == .pi ? "3. Set up Pi on Malibu Network" : "3. Launch \(selectedApp.rawValue) on Malibu Network") {
                if selectedApp == .pi {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("1. Install the native provider")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                copyButton(id: "pi-install", label: "Copy install", text: ConnectedAppConfiguration.piInstallCommand)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("malibu.apps.pi.copy-install")
                            }
                            Text(ConnectedAppConfiguration.piInstallCommand)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("2. Authenticate inside pi (or export MALIBU_API_KEY)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                copyButton(id: "pi-login", label: "Copy /login", text: ConnectedAppConfiguration.piLoginCommand)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("malibu.apps.pi.copy-login")
                            }
                            Text(ConnectedAppConfiguration.piLoginCommand)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        }

                        HStack(spacing: 10) {
                            Button("Open Terminal", systemImage: "terminal") {
                                if let active = tabs.add(.shell, customTitle: "Pi · Network") {
                                    if let folder = validatedWorkspaceFolder() {
                                        active.workingDirectory = folder
                                    }
                                    if !active.started {
                                        active.start(executable: nil, model: nil, loginPath: nil)
                                    }
                                }
                                workspace.showingSetupOnly = false
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(tabs.sessions.count >= TerminalTabs.limit)
                            .accessibilityIdentifier("malibu.apps.pi.open-terminal")

                            if resolvedExecutable(for: .pi) == nil {
                                Button("Locate Pi CLI…") {
                                    chooseCustomExecutable(for: .pi)
                                }
                                .buttonStyle(.bordered)
                            }

                            Spacer()

                            Link("Integration guide", destination: ConnectedAppConfiguration.piProviderDocsURL)
                                .font(.caption)
                        }
                    }
                } else if selectedApp == .cursor {
                    Text(ConnectedAppConfiguration.cursorDisclosure)
                        .font(.caption)
                    Text(ConnectedAppConfiguration.cursorSetup)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Start private endpoint") { connectedStore.startPrivateEndpoint() }
                            .buttonStyle(.borderedProminent)
                            .disabled(connectedStore.busy || !connectedStore.hasBuyerKey)
                        Button("Copy local endpoint token") { connectedStore.copyLocalEndpointToken() }
                            .disabled(connectedStore.localEndpointToken == nil)
                    }
                } else {
                    if selectedApp == .crush {
                        Text(ConnectedAppConfiguration.crushProjectConfigWarning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if selectedApp == .openCode {
                        Text(ConnectedAppConfiguration.openCodeToolDisclosure)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    let managedApp = selectedApp.connectedApp
                    let networkSetupReady = managedApp.map {
                        connectedStore.isManagedSetupReady(for: $0, expectedModelID: connectedStore.selectedModel?.id)
                    } ?? true
                    if let managedApp, !networkSetupReady {
                        let hasExisting = connectedStore.hasExistingManagedSetup(for: managedApp)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                if hasExisting {
                                    Button("Restore setup") {
                                        syncConnectedApp(for: selectedApp)
                                        connectedStore.restore()
                                    }
                                        .buttonStyle(.bordered)
                                        .disabled(connectedStore.busy)
                                }
                                Button("Preview setup") {
                                    syncConnectedApp(for: selectedApp)
                                    connectedStore.executable = resolvedExecutable(for: selectedApp)
                                    connectedStore.preview()
                                }
                                .buttonStyle(.bordered)
                                .disabled(connectedStore.selectedModel == nil || resolvedExecutable(for: selectedApp) == nil || connectedStore.busy)
                                Button("Set up \(managedApp.rawValue)") { connectedStore.setup() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!connectedStore.canSetup)
                            }
                            if hasExisting {
                                Text("Restore the previous setup before switching gateway models.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 10) {
                        Button("Launch in Terminal", systemImage: "play.fill") {
                            launchNetworkInTerminal()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!connectedStore.hasBuyerKey || connectedStore.selectedModel == nil || resolvedExecutable(for: selectedApp) == nil || connectedStore.busy || !networkSetupReady)
                        .accessibilityIdentifier("malibu.apps.launch")

                        if resolvedExecutable(for: selectedApp) == nil {
                            Button("Locate \(selectedApp.rawValue) CLI…") {
                                chooseCustomExecutable(for: selectedApp)
                            }
                        }
                    }

                    DisclosureGroup("Advanced setup, session cap & buyer key", isExpanded: $showNetworkAdvanced) {
                        networkAdvancedDisclosure
                            .padding(.top, 8)
                    }
                    .font(.caption)
                }
                if selectedApp != .pi {
                    Text(connectedStore.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("connected-apps-status")
                }
            }
        }
    }

    private var localSnippetsDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Base URL").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                Text("\(baseURL)/v1").font(.caption.monospaced()).textSelection(.enabled)
                Spacer()
                copyButton(id: "url", label: "Copy URL", text: "\(baseURL)/v1")
            }
            HStack(spacing: 8) {
                Text("Local Key").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                if let localKey {
                    Text(revealLocalKey ? localKey : String(repeating: "•", count: 18))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                    Spacer()
                    Button(revealLocalKey ? "Hide" : "Reveal") { revealLocalKey.toggle() }
                        .buttonStyle(.borderless)
                    copyButton(id: "key", label: "Copy Key", text: localKey, concealed: true)
                } else {
                    Text("Not created yet").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Text("Endpoints").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                capabilityChip("Chat", available: capabilities?.supportsChat ?? false)
                capabilityChip("Responses", available: capabilities?.supportsResponses ?? false)
                capabilityChip("Messages", available: capabilities?.supportsMessages ?? false)
            }
            MalibuSegmentedPicker("Language", selection: $selectedSnippet) {
                ForEach(LocalAPISnippetKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .frame(maxWidth: 260)
            let snippet = selectedSnippet.code(baseURL: baseURL, model: localModelID, apiKey: "")
            Text(snippet)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            copyButton(id: "snippet", label: "Copy snippet", text: snippet)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private var networkAdvancedDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(privacy.assuranceSummary)
                .font(.caption)
                .accessibilityIdentifier("connected-apps-privacy-assurance")
            Text(ConnectedAppConfiguration.privacyScope)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Text("Buyer session cap (USD)")
                TextField("1.00", text: $privacyBudgetUSD).frame(width: 90)
                    .textFieldStyle(.roundedBorder)
                Spacer()
                Button("Forget buyer key", role: .destructive) { connectedStore.forgetKey() }
                    .disabled(connectedStore.busy)
            }
            if selectedApp != .claudeCode {
                let managedSetupReady = selectedApp.connectedApp.map {
                    connectedStore.isManagedSetupReady(for: $0, expectedModelID: connectedStore.selectedModel?.id)
                } ?? false
                HStack(spacing: 8) {
                    Button("Preview setup") {
                        syncConnectedApp(for: selectedApp)
                        connectedStore.executable = resolvedExecutable(for: selectedApp)
                        connectedStore.preview()
                    }
                    .disabled(connectedStore.selectedModel == nil || resolvedExecutable(for: selectedApp) == nil || connectedStore.busy)
                    Button("Set up") { connectedStore.setup() }.disabled(!connectedStore.canSetup)
                    Button("Open in Terminal.app") {
                        syncConnectedApp(for: selectedApp)
                        connectedStore.launch()
                    }
                    .disabled(!connectedStore.hasBuyerKey || connectedStore.selectedModel == nil || resolvedExecutable(for: selectedApp) == nil || connectedStore.busy || !managedSetupReady)
                    Button("Restore setup") {
                        syncConnectedApp(for: selectedApp)
                        connectedStore.restore()
                    }
                    .disabled(connectedStore.busy)
                }
                Button("Test endpoint (uses buyer credit)") { connectedStore.testEndpoint() }
                    .disabled(connectedStore.selectedModel == nil || connectedStore.busy)
            }
            if let preview = connectedStore.previewText {
                Text(preview)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .background(MalibuDesign.quietFill, in: RoundedRectangle(cornerRadius: 6))
            }
            if let tested = connectedStore.endpointTested {
                Text(tested).font(.caption)
            }
        }
    }

    // MARK: - Embedded Terminal Tabs

    private var activeTerminalWorkspace: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tabs.sessions) { session in
                            HStack(spacing: 4) {
                                Button(session.displayTitle) { tabs.selection = session.id }
                                    .buttonStyle(.plain)
                                    .font(.caption.weight(tabs.selection == session.id ? .semibold : .regular))
                                    .foregroundStyle(tabs.selection == session.id ? Color.accentColor : .secondary)
                                Button { tabs.close(session) } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .help("Close \(session.displayTitle)")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(tabs.selection == session.id ? Color.accentColor.opacity(0.12) : MalibuDesign.quietFill, in: Capsule())
                        }
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)

            if let session = tabs.sessions.first(where: { $0.id == tabs.selection }) {
                AppsTerminalSessionView(session: session)
                    .id(session.id)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
            }
        }
    }

    // MARK: - Actions & Helpers

    private func isAppInstalled(_ app: CodingAppChoice) -> Bool {
        if app == .cursor { return true }
        return resolvedExecutable(for: app) != nil
    }

    private func resolvedExecutable(for app: CodingAppChoice) -> URL? {
        if let custom = workspace.customExecutables[app] { return custom }
        if let cmd = app.binaryCommand, let found = catalog.executable(for: cmd) { return found.url }
        if let th = app.terminalHarness, let found = catalog.executables[th] { return found.url }
        return nil
    }

    private var activeWorkingDirectory: URL? {
        validatedWorkspaceFolder() ?? projects.activeFolder
    }

    private func validatedWorkspaceFolder() -> URL? {
        guard let dir = workspace.workingDirectory else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        return dir
    }

    private func resolvedLoginPath(for app: CodingAppChoice) -> String {
        if let cmd = app.binaryCommand, let found = catalog.executable(for: cmd) { return found.loginPath }
        if let th = app.terminalHarness, let found = catalog.executables[th] { return found.loginPath }
        if let envPath = ProcessInfo.processInfo.environment["PATH"],
           let validated = HarnessCatalog.validatedLoginPath(envPath) {
            return validated
        }
        return "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    }

    private func chooseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = activeWorkingDirectory
        panel.message = "Choose a working folder for new Apps terminal tabs."
        if panel.runModal() == .OK, let url = panel.url {
            workspace.workingDirectory = url
        }
    }

    private func chooseCustomExecutable(for app: CodingAppChoice) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Locate the \(app.rawValue) CLI binary."
        if panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath(),
           FileManager.default.isExecutableFile(atPath: url.path) {
            workspace.customExecutables[app] = url
        }
    }

    private func syncConnectedApp(for choice: CodingAppChoice) {
        if let app = choice.connectedApp {
            connectedStore.app = app
        }
    }

    private func enableLocalAPINow() {
        localKeyError = nil
        Task { @MainActor in
            do {
                localKey = try await ProviderConfig.enableLocalAPIKeyViaControlSocketOrLocal()
                await probeLocalCapabilities()
            } catch {
                localKeyError = "Could not create ~/.config/macprovider/local-api.key."
            }
        }
    }

    private func launchLocalInTerminal(_ localHarness: LocalAPIHarness) {
        let exec = resolvedExecutable(for: selectedApp)
        let path = resolvedLoginPath(for: selectedApp)
        let harness = selectedApp.terminalHarness ?? .shell
        guard let session = tabs.add(harness, customTitle: "\(selectedApp.rawValue) · Local") else { return }
        if let folder = validatedWorkspaceFolder() {
            session.workingDirectory = folder
        }
        session.startLocal(
            harness: localHarness,
            executable: exec,
            loginPath: path,
            baseURL: baseURL,
            model: localModelID
        )
        workspace.showingSetupOnly = false
    }

    private func launchNetworkInTerminal() {
        guard let th = selectedApp.terminalHarness else { return }
        if let app = selectedApp.connectedApp {
            connectedStore.app = app
            connectedStore.executable = resolvedExecutable(for: selectedApp)
            do {
                _ = try connectedStore.validateManagedLaunch(app)
            } catch {
                connectedStore.status = (error as? ConnectedAppsError)?.localizedDescription
                    ?? ConnectedAppsError.conflict.localizedDescription
                return
            }
            guard connectedStore.isManagedSetupReady(for: app, expectedModelID: connectedStore.selectedModel?.id) else {
                connectedStore.status = "Preview and set up \(selectedApp.rawValue) for the selected model before launching."
                return
            }
        }
        guard let session = tabs.add(th, customTitle: "\(selectedApp.rawValue) · Network") else { return }
        if let folder = validatedWorkspaceFolder() {
            session.workingDirectory = folder
        }
        session.start(
            executable: resolvedExecutable(for: selectedApp),
            model: connectedStore.selectedModel,
            loginPath: resolvedLoginPath(for: selectedApp)
        )
        workspace.showingSetupOnly = false
    }

    private func probeLocalCapabilities() async {
        guard let url = URL(string: "\(baseURL)/v1/capabilities") else {
            capabilities = nil
            return
        }
        let config = LocalChatTransport.sessionConfiguration()
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if let (data, resp) = try? await session.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode == 200 {
            capabilities = LocalAPICapabilities.parse(data)
        } else {
            capabilities = nil
        }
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

    private func copyButton(id: String, label: String, text: String, concealed: Bool = false) -> some View {
        let isCopied = copiedTarget == id
        return Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            if concealed {
                item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            }
            pasteboard.writeObjects([item])
            copiedTarget = id
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if copiedTarget == id { copiedTarget = nil }
            }
        } label: {
            Label(isCopied ? "Copied" : label, systemImage: isCopied ? "checkmark" : "doc.on.doc")
        }
        .font(.caption)
        .foregroundStyle(isCopied ? .green : .accentColor)
    }
}

private struct AppsTerminalSessionView: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = session.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let view = session.terminalView {
                AppsEmbeddedTerminal(view: view)
            } else {
                MalibuEmptyState(systemImage: "terminal", message: session.message ?? "Starting session…")
                    .frame(maxHeight: .infinity)
            }
        }
    }
}

private struct AppsEmbeddedTerminal: NSViewRepresentable {
    let view: EmbeddedProcessTerminalView
    func makeNSView(context: Context) -> EmbeddedProcessTerminalView { view }
    func updateNSView(_ nsView: EmbeddedProcessTerminalView, context: Context) {}
}
