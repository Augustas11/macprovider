import AppKit
import SwiftUI

@MainActor
final class ConnectedAppsStore: ObservableObject {
    @Published var app: ConnectedApp = .openCode { didSet { executable = nil; invalidatePreview() } }
    @Published var modelID = "" { didSet { invalidatePreview() } }
    @Published var models: [ConnectedModel] = []
    @Published var executable: URL? { didSet { invalidatePreview() } }
    @Published var previewText: String?
    @Published var status = "Not configured. Client compatibility has not been tested."
    @Published var busy = false
    @Published var endpointTested: String?
    @Published private(set) var localEndpointToken: String?
    /// SPEC-025-R012: the model list needs a saved key; its result or error
    /// is shown beside the load action.
    @Published private(set) var hasBuyerKey: Bool
    @Published private(set) var modelsMessage: String?
    @Published private(set) var modelsLoadFailed = false
    @Published private(set) var instantSignupMessage: String?
    @Published private(set) var instantSignupFailed = false
    @Published private(set) var instantSignupNeedsConsoleSignIn = false
    private let keyExists: () -> Bool
    private var pending: [(ConnectedConfigPreview, String, Bool)] = []
    private var operation: Task<Void, Never>?
    private let home: URL
    private let root: URL
    private let transactions: ConnectedConfigTransaction
    private let loadGatewayModels: (String) async throws -> [ConnectedModel]
    private let instantSignupRequest: (String, String) async throws -> ConnectedGatewayClient.InstantSignupResult
    private let readKey: () throws -> String
    private let storeKey: (String) throws -> Void
    private let loadOpenCodePlugin: () throws -> Data

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        keyExists: @escaping () -> Bool = { ConnectedBuyerKeychain.exists() },
        loadGatewayModels: @escaping (String) async throws -> [ConnectedModel] = { try await ConnectedGatewayClient().models(key: $0) },
        instantSignupRequest: @escaping (String, String) async throws -> ConnectedGatewayClient.InstantSignupResult = {
            try await ConnectedGatewayClient().instantSignup(email: $0, agent: $1)
        },
        readKey: @escaping () throws -> String = { try ConnectedBuyerKeychain.read() },
        saveKey: @escaping (String) throws -> Void = { try ConnectedBuyerKeychain.save($0) },
        loadOpenCodePlugin: @escaping () throws -> Data = { try ConnectedAppConfiguration.openCodePlugin() }
    ) {
        self.home = home
        self.keyExists = keyExists
        self.loadGatewayModels = loadGatewayModels
        self.instantSignupRequest = instantSignupRequest
        self.readKey = readKey
        self.storeKey = saveKey
        self.loadOpenCodePlugin = loadOpenCodePlugin
        hasBuyerKey = keyExists()
        root = home.appendingPathComponent("Library/Application Support/Malibu/ConnectedApps", isDirectory: true)
        transactions = ConnectedConfigTransaction(receiptDirectory: root.appendingPathComponent("backups"))
    }

    var selectedModel: ConnectedModel? { models.first { $0.id == modelID } }
    var canSetup: Bool { !pending.isEmpty && !busy }

    private func invalidatePreview() {
        pending = []
        previewText = nil
        endpointTested = nil
        status = "Client compatibility has not been tested. Use Preview to inspect setup status."
    }

    func saveKey(_ key: String) {
        var saved = false
        perform {
            try self.storeKey(key)
            self.models = []
            self.modelID = ""
            self.hasBuyerKey = true
            self.instantSignupMessage = nil
            self.instantSignupFailed = false
            self.instantSignupNeedsConsoleSignIn = false
            self.status = "Buyer key saved in Keychain. Loading gateway models…"
            saved = true
        }
        // SPEC-025-R012: loading follows a saved key.
        if saved { loadModels() }
    }

    /// Creates a free-tier Malibu account via `POST /v1/signup/instant` (SPEC-006-R031),
    /// stores the returned key directly in Keychain, and loads gateway models.
    func instantSignup(email: String, agent: String? = nil) {
        guard !busy else { return }
        instantSignupMessage = nil
        instantSignupFailed = false
        instantSignupNeedsConsoleSignIn = false
        // Re-check Keychain before minting so stale store state never clobbers an existing key.
        if keyExists() {
            hasBuyerKey = true
            let message = ConnectedAppsError.instantSignupExistingKeyPresent.localizedDescription
            instantSignupFailed = true
            instantSignupMessage = message
            status = message
            // The views switch to the key-present branch; load its model list so the picker is not stuck.
            loadModels()
            return
        }
        let normalizedEmail: String
        do {
            normalizedEmail = try ConnectedGatewayClient.normalizedInstantSignupEmail(email)
        } catch {
            let message = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.instantSignupInvalidEmail.localizedDescription
            instantSignupFailed = true
            instantSignupMessage = message
            status = message
            return
        }
        let targetAgent = ConnectedGatewayClient.normalizedInstantSignupAgent(agent ?? app.instantSignupAgent)
        modelsMessage = nil
        modelsLoadFailed = false
        var keySaved = false
        run(onError: { message in
            guard !keySaved else { return }
            self.instantSignupFailed = true
            self.instantSignupMessage = message
        }) {
            do {
                let result = try await self.instantSignupRequest(normalizedEmail, targetAgent)
                // Re-check Keychain right before writing in case a key was saved concurrently.
                if self.keyExists() {
                    self.hasBuyerKey = true
                    self.instantSignupNeedsConsoleSignIn = true
                    // The views switch to the key-present branch; fill its model picker.
                    await self.loadModelsForExistingKey()
                    throw ConnectedAppsError.instantSignupExistingKeyPresent
                }
                do {
                    try self.storeKey(result.apiKey)
                } catch {
                    self.instantSignupNeedsConsoleSignIn = true
                    throw ConnectedAppsError.instantSignupKeychainSaveFailed
                }
                keySaved = true
                self.hasBuyerKey = true
                self.models = []
                self.modelID = ""
                let quotaNote = Self.formattedFreeQuota(result.freeDailyTokens)
                self.instantSignupFailed = false
                self.instantSignupNeedsConsoleSignIn = false
                self.instantSignupMessage = quotaNote.map { "Free key saved in Keychain (\($0))." } ?? "Free key saved in Keychain."
                self.status = "Free API key saved in Keychain. Loading gateway models…"

                do {
                    let loaded = try await self.loadGatewayModels(result.apiKey)
                    self.models = loaded
                    if let preferred = result.defaultModel,
                       let match = loaded.first(where: { $0.id == preferred }) {
                        self.modelID = match.id
                    } else {
                        self.modelID = loaded.first?.id ?? ""
                    }
                    self.modelsLoadFailed = loaded.isEmpty
                    self.modelsMessage = loaded.isEmpty
                        ? Self.noModelsServed
                        : (loaded.count == 1 ? "1 model available." : "\(loaded.count) models available.")
                    self.status = loaded.isEmpty ? Self.noModelsServed : "Free API key saved and gateway models loaded."
                } catch is CancellationError {
                    // The key is saved; only the model list is missing. Ask for a reload, not a new signup.
                    self.modelsLoadFailed = true
                    self.modelsMessage = "Model loading was cancelled. Reload to try again."
                    self.status = "Free API key saved in Keychain. Model loading was cancelled."
                } catch {
                    let modelError = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.network.localizedDescription
                    self.modelsLoadFailed = true
                    self.modelsMessage = modelError
                    self.status = "Free API key saved in Keychain, but models could not be loaded: \(modelError)"
                }
            } catch let error as ConnectedAppsError {
                self.instantSignupNeedsConsoleSignIn = (
                    error == .instantSignupSignInRequired
                        || error == .instantSignupDisabled
                        || error == .instantSignupKeychainSaveFailed
                        || error == .instantSignupExistingKeyPresent
                        || error == .instantSignupRateLimited
                )
                throw error
            } catch is CancellationError {
                // A cancelled attempt is not a failed signup: leave the form clear.
                if !keySaved { self.status = "Instant signup cancelled." }
            }
        }
    }

    private static func formattedFreeQuota(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        if tokens >= 1_000_000 && tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)M free tokens/day"
        }
        if tokens >= 1_000 && tokens % 1_000 == 0 {
            return "\(tokens / 1_000)K free tokens/day"
        }
        return "\(tokens) free tokens/day"
    }

    func forgetKey() {
        perform {
            try ConnectedBuyerKeychain.delete()
            ManagedPrivacyConsumer.shared.stop()
            self.localEndpointToken = nil
            ConnectedApp.allCases.forEach { ConnectedBuyerKeychain.removeLaunchHandoff(self.keyHandoffURL($0)) }
            self.models = []
            self.modelID = ""
            self.hasBuyerKey = self.keyExists()
            self.modelsMessage = nil
            self.modelsLoadFailed = false
            self.instantSignupMessage = nil
            self.instantSignupFailed = false
            self.instantSignupNeedsConsoleSignIn = false
            self.status = "Buyer key removed. Connected launchers cannot authenticate until a key is saved."
        }
    }

    static let noModelsServed = "No tool-capable model with at least 32,768 tokens of context is being served right now. Try again later."
    static let saveKeyFirst = "Save a buyer key first."

    func loadModels() {
        hasBuyerKey = keyExists()
        guard hasBuyerKey else {
            modelsLoadFailed = true
            modelsMessage = Self.saveKeyFirst
            return
        }
        modelsMessage = nil
        modelsLoadFailed = false
        run(onError: { message in
            self.modelsLoadFailed = true
            self.modelsMessage = message
        }) {
            let key = try self.readKey()
            let models = try await self.loadGatewayModels(key)
            self.models = models
            self.modelID = models.first?.id ?? ""
            self.modelsLoadFailed = models.isEmpty
            self.modelsMessage = models.isEmpty
                ? Self.noModelsServed
                : (models.count == 1 ? "1 model available." : "\(models.count) models available.")
            self.status = models.isEmpty ? Self.noModelsServed : "Gateway model list loaded. No inference or client compatibility has been tested."
        }
    }

    /// Loads the model list for the key already in Keychain inside a running operation; never throws.
    private func loadModelsForExistingKey() async {
        do {
            let loaded = try await loadGatewayModels(try readKey())
            models = loaded
            modelID = loaded.first?.id ?? ""
            modelsLoadFailed = loaded.isEmpty
            modelsMessage = loaded.isEmpty
                ? Self.noModelsServed
                : (loaded.count == 1 ? "1 model available." : "\(loaded.count) models available.")
        } catch {
            modelsLoadFailed = true
            modelsMessage = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.network.localizedDescription
        }
    }

    func testEndpoint() {
        guard let model = selectedModel, app != .cursor else { return }
        let selectedApp = app
        run {
            let endpoint = try await self.privateEndpoint()
            try await ConnectedGatewayClient(baseURL: ManagedPrivacyEndpoint.baseURL).test(api: selectedApp.api, model: model.id, key: endpoint.localToken)
            self.endpointTested = "Endpoint tested: \(selectedApp.api.rawValue) · \(model.id) · tool call and result round trip. Client streaming and the client's own compatibility are not tested."
            self.status = "A bounded private buyer-funded tool round trip completed."
        }
    }

    func cancel() { operation?.cancel() }

    func preview() {
        perform {
            guard let model = self.selectedModel, let executable = self.executable, self.app != .cursor else {
                throw ConnectedAppsError.invalidConfiguration
            }
            let app = self.app
            let target = self.configurationURL(app)
            var entries: [(ConnectedConfigPreview, String, Bool)] = []
            var managedCatalog: URL?
            var managedPlugin: URL?
            if app == .codex {
                let bytes = try ConnectedAppConfiguration.codexCatalog(model: model)
                let destination = self.root.appendingPathComponent("codex/models.json")
                entries.append((try self.transactions.preview(target: destination, proposed: bytes), "codex-catalog", false))
                managedCatalog = destination
            }
            if app == .openCode {
                self.pending = []
                self.previewText = nil
                try self.checkOpenCodeSetupUpgrade()
                let destination = self.root.appendingPathComponent("opencode/" + ConnectedAppConfiguration.openCodePluginFilename)
                let existingPlugin = try ConnectedConfigTransaction.read(destination)
                let previousPlugin = try self.transactions.receipt(named: "opencode-plugin")
                if existingPlugin.bytes != nil && previousPlugin == nil {
                    throw ConnectedAppsError.conflict
                }
                entries.append((try self.transactions.preview(target: destination, proposed: self.loadOpenCodePlugin()), "opencode-plugin", false))
                managedPlugin = destination
            }
            // Profiles are intentionally isolated. An existing unowned file is refused,
            // not treated as a vendor config that can be rewritten without parsing.
            let existing = try ConnectedConfigTransaction.read(target)
            let previous = try self.transactions.receipt(named: app.slug + "-config")
            if existing.bytes != nil && previous == nil { throw ConnectedAppsError.conflict }
            let config = try ConnectedAppConfiguration.configuration(app: app, model: model, original: nil,
                                                                    catalog: managedCatalog, plugin: managedPlugin)
            entries.append((try self.transactions.preview(target: target, proposed: config), app.slug + "-config", false))
            let launcher = try ConnectedAppConfiguration.launcher(app: app, executable: executable, config: target, model: model,
                                                                  keyHandoff: self.keyHandoffURL(app))
            entries.append((try self.transactions.preview(target: self.launcherURL(app), proposed: launcher), app.slug + "-launch", true))
            self.pending = entries
            self.previewText = "App: \(app.rawValue)\nModel: \(model.id)\nAPI: \(app.api.rawValue)\nConfiguration: \(target.path)\nLauncher: \(self.launcherURL(app).path)\nCredential: local endpoint token handed to each Launch through a private one-time file. Buyer key goes only to the private consumer. \(ConnectedAppConfiguration.keyExposure)\(app == .crush ? "\n" + ConnectedAppConfiguration.crushProjectConfigWarning : "")\nBackups: private app storage; exact original bytes retained.\n\n" + String(decoding: config, as: UTF8.self)
            self.status = previous == nil ? "Preview ready. Set up explicitly to write these files." : "Existing setup found. Identical setup is safe to repeat; restore before changing the model or executable."
        }
    }

    func setup() {
        perform {
            guard !self.pending.isEmpty else { throw ConnectedAppsError.invalidConfiguration }
            _ = try self.readKey()
            var applied: [String] = []
            do {
                for (preview, name, executable) in self.pending {
                    let existed = try self.transactions.receipt(named: name) != nil
                    try self.transactions.apply(preview, named: name, executable: executable)
                    if !existed { applied.append(name) }
                }
            } catch {
                // Keep failed/conflicting receipts available for guarded Restore.
                for name in applied.reversed() { try? self.transactions.restore(named: name) }
                throw error
            }
            self.pending = []
            self.previewText = nil
            self.status = "Configured. Use Launch for Keychain authentication. The client itself has not been tested."
        }
    }

    func restore() {
        perform {
            let slug = self.app.slug
            for name in [slug + "-launch", slug + "-config", slug + "-catalog", slug + "-plugin"] {
                try self.transactions.restore(named: name)
            }
            self.invalidatePreview()
            self.status = "Managed setup restored where unchanged. Buyer key remains in Keychain; Forget buyer key removes it."
        }
    }

    /// True when either the primary config or launch receipt already exists.
    func hasExistingManagedSetup(for app: ConnectedApp) -> Bool {
        (try? transactions.receipt(named: app.slug + "-config")) != nil
            || (try? transactions.receipt(named: app.slug + "-launch")) != nil
    }

    /// True only when existing managed receipts pass integrity checks and
    /// match the currently selected gateway model (if one is chosen).
    func isManagedSetupReady(for app: ConnectedApp, expectedModelID: String?) -> Bool {
        guard (try? validateManagedLaunch(app)) != nil else { return false }
        guard let expectedModelID, !expectedModelID.isEmpty else { return true }
        guard let config = try? transactions.receipt(named: app.slug + "-config") else {
            return false
        }
        switch app {
        case .cursor:
            return false
        case .codex:
            let tomlLines = String(decoding: config.installed, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard tomlLines.contains("model = \(ConnectedAppConfiguration.quoted(expectedModelID))"),
                  let catalog = try? transactions.receipt(named: "codex-catalog"),
                  let root = try? JSONSerialization.jsonObject(with: catalog.installed) as? [String: Any],
                  let models = root["models"] as? [[String: Any]] else {
                return false
            }
            return (models.first?["slug"] as? String) == expectedModelID
        case .openCode:
            guard let root = try? JSONSerialization.jsonObject(with: config.installed) as? [String: Any],
                  (root["model"] as? String) == "malibu/\(expectedModelID)",
                  let providers = root["provider"] as? [String: Any],
                  let malibu = providers["malibu"] as? [String: Any],
                  let models = malibu["models"] as? [String: Any] else {
                return false
            }
            return models[expectedModelID] != nil
        case .goose:
            guard let root = try? JSONSerialization.jsonObject(with: config.installed) as? [String: Any],
                  let models = root["models"] as? [[String: Any]] else {
                return false
            }
            return (models.first?["name"] as? String) == expectedModelID
        case .crush:
            let crushLines = String(decoding: config.installed, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let targetLine = "model large \(ConnectedAppConfiguration.shell("malibu/" + expectedModelID))"
            return crushLines.contains(targetLine)
        }
    }

    /// The embedded terminal uses the same receipt and key-handoff gates as Launch.
    func validateManagedLaunch(_ app: ConnectedApp) throws -> (launcher: URL, text: String) {
        guard let launcher = try transactions.receipt(named: app.slug + "-launch"),
              let config = try transactions.receipt(named: app.slug + "-config"),
              try ConnectedConfigTransaction.read(URL(fileURLWithPath: launcher.path)).bytes == launcher.installed,
              try ConnectedConfigTransaction.read(URL(fileURLWithPath: config.path)).bytes == config.installed else {
            throw ConnectedAppsError.conflict
        }
        // Receipt integrity alone does not make an older generated launcher safe.
        // Refuse it before reading Keychain or producing either launch handoff.
        guard let launcherText = String(data: launcher.installed, encoding: .utf8),
              launcherText.hasPrefix(ConnectedAppConfiguration.handoffPrefix(keyHandoffURL(app))) else {
            throw ConnectedAppsError.launcherSetupUpgrade
        }
        if let catalog = try transactions.receipt(named: app.slug + "-catalog") {
            guard try ConnectedConfigTransaction.read(URL(fileURLWithPath: catalog.path)).bytes == catalog.installed else { throw ConnectedAppsError.conflict }
        }
        if app == .openCode {
            try validateOpenCodePlugin()
        }
        guard String(decoding: config.installed, as: UTF8.self).contains(ManagedPrivacyEndpoint.baseURL.absoluteString) else {
            throw ConnectedAppsError.privacySetupUpgrade
        }
        return (URL(fileURLWithPath: launcher.path), launcherText)
    }

    func prepareEmbeddedLaunch(_ app: ConnectedApp, isolated: Bool = false, endpoint: ManagedPrivacyEndpoint? = nil) throws -> (launcher: URL, handoff: URL, cleanupDirectory: URL?) {
        let validated = try validateManagedLaunch(app)
        guard let endpoint else { throw ConnectedAppsError.privacyUnavailable }
        let launcherText = validated.text
        let key = endpoint.localToken
        if isolated {
            let directory = root.appendingPathComponent("terminal/" + UUID().uuidString, isDirectory: true)
            let handoff = directory.appendingPathComponent("buyer.key")
            let script = directory.appendingPathComponent("Launch.command")
            let oldLine = "KEY_FILE=" + ConnectedAppConfiguration.shell(keyHandoffURL(app).path)
            guard launcherText.components(separatedBy: oldLine).count == 2 else { throw ConnectedAppsError.conflict }
            let bytes = Data(launcherText.replacingOccurrences(of: oldLine,
                with: "KEY_FILE=" + ConnectedAppConfiguration.shell(handoff.path)).utf8)
            do {
                try ConnectedConfigTransaction.replace(script, expected: ConnectedConfigSnapshot(bytes: nil, mode: nil), bytes: bytes, mode: 0o700)
                try ConnectedBuyerKeychain.writeLaunchHandoff(key, to: handoff)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            return (script, handoff, directory)
        }
        try ConnectedBuyerKeychain.writeLaunchHandoff(key, to: keyHandoffURL(app))
        return (validated.launcher, keyHandoffURL(app), nil)
    }

    func privateEndpoint() async throws -> ManagedPrivacyEndpoint {
        let endpoint = try await ManagedPrivacyConsumer.shared.start(buyerKey: readKey())
        localEndpointToken = endpoint.localToken
        return endpoint
    }

    func startPrivateEndpoint() {
        run {
            _ = try await self.privateEndpoint()
            self.status = "Private endpoint ready. Its local token is available for manual setup. No inference has run."
        }
    }

    func copyLocalEndpointToken() {
        guard let token = localEndpointToken else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }

    func launch() {
        // Validate legacy receipts synchronously, before a Keychain read or
        // starting a process. A historical plaintext profile cannot launch.
        do { _ = try validateManagedLaunch(app) }
        catch { status = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.conflict.localizedDescription; return }
        let selected = app
        run {
            let endpoint = try await self.privateEndpoint()
            let prepared = try self.prepareEmbeddedLaunch(selected, endpoint: endpoint)
            do {
                _ = try await NSWorkspace.shared.open([prepared.launcher],
                                        withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                        configuration: NSWorkspace.OpenConfiguration())
            } catch {
                ConnectedBuyerKeychain.removeLaunchHandoff(prepared.handoff)
                throw error
            }
            self.status = "Private launch requested. Confirm the selected provider/model in the client. Client compatibility is unverified."
        }
    }

    func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Select the installed \(app.rawValue) CLI executable. Malibu will launch it only when you choose Launch."
        if panel.runModal() == .OK, let url = panel.url {
            let resolved = url.resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: resolved.path) else {
                status = "Select an executable CLI file."
                return
            }
            executable = resolved
        }
    }

    private func configurationURL(_ app: ConnectedApp) -> URL {
        switch app {
        case .codex: root.appendingPathComponent("codex/config.toml")
        case .openCode: root.appendingPathComponent("opencode/opencode.json")
        case .goose: home.appendingPathComponent(".config/goose/custom_providers/malibu.json")
        case .crush: root.appendingPathComponent("crush/config/crush/crushrc")
        case .cursor: root.appendingPathComponent("unused")
        }
    }
    private func launcherURL(_ app: ConnectedApp) -> URL { root.appendingPathComponent(app.slug + "/Launch.command") }
    // Legacy recovery is an explicit Restore workflow, never an overwrite exception.
    // Missing plugin receipts alone do not identify a legacy install: newer configs
    // already declare the plugin and must retain the ordinary conflict refusal.
    private func checkOpenCodeSetupUpgrade() throws {
        let target = root.appendingPathComponent("opencode/" + ConnectedAppConfiguration.openCodePluginFilename)
        let currentPlugin = try ConnectedConfigTransaction.read(target)
        if let plugin = try transactions.receipt(named: "opencode-plugin") {
            guard plugin.path == target.path, currentPlugin.bytes == plugin.installed else {
                throw ConnectedAppsError.conflict
            }
            return
        }
        guard currentPlugin.bytes == nil else { throw ConnectedAppsError.conflict }
        let config = try transactions.receipt(named: "opencode-config")
        let launcher = try transactions.receipt(named: "opencode-launch")
        if config == nil && launcher == nil { return }
        guard let config, let launcher,
              config.path == configurationURL(.openCode).path,
              launcher.path == launcherURL(.openCode).path,
              try ConnectedConfigTransaction.read(configurationURL(.openCode)).bytes == config.installed,
              try ConnectedConfigTransaction.read(launcherURL(.openCode)).bytes == launcher.installed else {
            throw ConnectedAppsError.conflict
        }
        do {
            try MalibuStrictJSON.rejectDuplicateKeys(config.installed)
            guard let parsed = try JSONSerialization.jsonObject(with: config.installed) as? [String: Any],
                  parsed["plugin"] == nil else { throw ConnectedAppsError.conflict }
        } catch {
            throw ConnectedAppsError.conflict
        }
        throw ConnectedAppsError.openCodeSetupUpgrade
    }
    // Missing or edited managed code must fail before handing the buyer key to OpenCode.
    func validateOpenCodePlugin() throws {
        try checkOpenCodeSetupUpgrade()
        let target = root.appendingPathComponent("opencode/" + ConnectedAppConfiguration.openCodePluginFilename)
        guard let plugin = try transactions.receipt(named: "opencode-plugin"), plugin.path == target.path,
              try ConnectedConfigTransaction.read(target).bytes == plugin.installed else {
            throw ConnectedAppsError.conflict
        }
    }
    private func keyHandoffURL(_ app: ConnectedApp) -> URL { root.appendingPathComponent("handoff/" + app.slug + ".key") }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { status = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.invalidConfiguration.localizedDescription }
    }
    private func run(
        onError: (@MainActor (String) -> Void)? = nil,
        _ action: @escaping @MainActor () async throws -> Void
    ) {
        guard !busy else { return }
        busy = true
        operation = Task {
            defer { self.busy = false; self.operation = nil }
            do { try await action() }
            catch {
                let message = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.network.localizedDescription
                self.status = message
                onError?(message)
            }
        }
    }

    /// Waits for the running request, for tests.
    func waitForOperation() async { await operation?.value }
}

struct ConnectedAppsScreen: View {
    var showsLocalAPI = true
    @StateObject private var store = ConnectedAppsStore()
    @State private var buyerKey = ""
    @State private var instantSignupEmail = ""
    @AppStorage(ManagedPrivacyConsumer.budgetPreference) private var privacyBudgetUSD = "1.00"
    @ObservedObject private var privacy = ManagedPrivacyConsumer.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Connected apps").font(.title2.weight(.semibold))
                if showsLocalAPI { ShellPanel("Local API on this Mac") { LocalAPIQuickConnectView() } }
                Text("Private endpoint: \(ManagedPrivacyEndpoint.baseURL.absoluteString)").font(.caption)
                Text(privacy.assuranceSummary).font(.caption).accessibilityIdentifier("connected-apps-privacy-assurance")
                Text(ConnectedAppConfiguration.privacyScope).font(.caption).foregroundStyle(.secondary)
                ShellPanel("Buyer credential") {
                    if !store.hasBuyerKey {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Get a free API key in one click (no browser required)")
                                .font(.caption.weight(.semibold))
                            HStack(spacing: 8) {
                                TextField("you@example.com", text: $instantSignupEmail)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        if !instantSignupEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.busy {
                                            store.instantSignup(email: instantSignupEmail)
                                        }
                                    }
                                    .accessibilityIdentifier("connected-apps-instant-signup-email")
                                Button("Get free key") {
                                    store.instantSignup(email: instantSignupEmail)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(instantSignupEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.busy)
                                .accessibilityIdentifier("connected-apps-instant-signup-button")
                            }
                        }
                        Divider()
                    }
                    if let message = store.instantSignupMessage {
                        HStack(spacing: 8) {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(store.instantSignupFailed ? Color.red : Color.secondary)
                                .accessibilityIdentifier("connected-apps-instant-signup-message")
                            if store.instantSignupNeedsConsoleSignIn {
                                Link("Open in Malibu Console", destination: MalibuConsoleLink.keys.url)
                                    .font(.caption)
                            }
                        }
                    }
                    SecureField("Buyer API key", text: $buyerKey)
                    HStack {
                        Button("Save in Keychain") { store.saveKey(buyerKey); buyerKey = "" }.disabled(buyerKey.isEmpty || store.busy)
                        Button("Forget buyer key") { store.forgetKey() }.disabled(store.busy)
                        Link("Open in Malibu Console", destination: MalibuConsoleLink.keys.url)
                    }
                    Text("This is your buyer key, separate from provider earnings credentials.").font(.caption)
                    HStack {
                        Text("Buyer session cap (USD)")
                        TextField("1.00", text: $privacyBudgetUSD).frame(width: 100)
                    }
                    Text("The private endpoint shares this cap across coding apps until Malibu quits. Changing the cap takes effect on the next Malibu session.").font(.caption).foregroundStyle(.secondary)
                    Text(ConnectedAppConfiguration.keyExposure).font(.caption).foregroundStyle(.orange)
                    DisclosureGroup("Details") {
                        Text(ConnectedAppConfiguration.setupDetails)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
                ShellPanel("App and model") {
                    Picker("App", selection: $store.app) { ForEach(ConnectedApp.allCases) { Text($0.rawValue).tag($0) } }.disabled(store.busy)
                    HStack(alignment: .firstTextBaseline) {
                        Button("Load gateway models") { store.loadModels() }.disabled(store.busy || !store.hasBuyerKey)
                        if !store.hasBuyerKey {
                            Text(ConnectedAppsStore.saveKeyFirst).font(.caption).foregroundStyle(.secondary)
                        } else if let message = store.modelsMessage {
                            Text(message).font(.caption).foregroundStyle(store.modelsLoadFailed ? Color.red : Color.secondary)
                                .accessibilityIdentifier("connected-apps-models-message")
                        }
                    }
                    let pickerLabels = ModelDisplayName.pickerLabels(for: store.models)
                    Picker("Gateway model", selection: $store.modelID) {
                        Text("Choose a gateway model").tag("")
                        ForEach(store.models) { model in
                            Text(pickerLabels[model.id] ?? model.humanReadableName).tag(model.id)
                        }
                    }.disabled(store.busy)
                    if let selected = store.selectedModel {
                        Text("Model ID: \(selected.id)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Link("Official \(store.app.rawValue) setup documentation", destination: store.app.documentation)
                    if store.app == .cursor {
                        Text(ConnectedAppConfiguration.cursorDisclosure)
                        Text(ConnectedAppConfiguration.cursorSetup)
                        HStack {
                            Button("Start private endpoint") { store.startPrivateEndpoint() }.disabled(store.busy || !store.hasBuyerKey)
                            Button("Copy local endpoint token") { store.copyLocalEndpointToken() }.disabled(store.localEndpointToken == nil)
                        }
                        Text("Model: \(store.selectedModel.map { "\($0.humanReadableName) (\($0.id))" } ?? "Choose above")")
                        Text("Manual setup pending. Cursor API compatibility is unverified.").foregroundStyle(.secondary)
                    } else {
                        Text("API: \(store.app.api.rawValue) · Client compatibility not tested").font(.caption)
                        HStack {
                            Button("Select installed CLI…") { store.chooseExecutable() }
                            Text(store.executable?.lastPathComponent ?? "No CLI selected").font(.caption)
                        }.disabled(store.busy)
                        if store.app == .crush {
                            Text(ConnectedAppConfiguration.crushProjectConfigWarning).font(.caption).foregroundStyle(.orange)
                        }
                        if store.app == .openCode {
                            Text(ConnectedAppConfiguration.openCodeToolDisclosure).font(.caption).foregroundStyle(.orange)
                        }
                        if store.app == .codex {
                            Text("Codex CLI 0.163.0: Malibu generates a text-only catalog from the gateway model and published context size. Other CLI versions require format validation before setup. Responses, tools and streaming still require client acceptance testing.").font(.caption)
                        }
                        HStack {
                            Button("Preview setup") { store.preview() }.disabled(store.selectedModel == nil || store.executable == nil || store.busy)
                            Button("Set up") { store.setup() }.disabled(!store.canSetup)
                            Button("Launch") { store.launch() }.disabled(store.busy)
                            Button("Restore setup") { store.restore() }.disabled(store.busy)
                        }
                        Button("Test endpoint (uses buyer credit)") { store.testEndpoint() }.disabled(store.selectedModel == nil || store.busy)
                    }
                }
                if let preview = store.previewText {
                    ShellPanel("Setup preview — no key included") { Text(preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                }
                if let tested = store.endpointTested { Text(tested).font(.caption) }
                Text(store.status).font(.callout).accessibilityIdentifier("connected-apps-status")
                if store.busy { HStack { ProgressView().controlSize(.small); Button("Cancel request") { store.cancel() } } }
            }
            .padding(20)
        }
        .onDisappear { store.cancel() }
    }
}
