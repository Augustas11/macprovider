import Foundation
import Combine

enum CreateTarget: String, CaseIterable, Identifiable {
    case thisMac = "This Mac"
    case malibuNetwork = "Malibu Network"

    var id: String { rawValue }
}

@MainActor
final class CreateStore: ObservableObject {
    @Published var target: CreateTarget = .thisMac
    @Published var prompt = ""
    @Published var size = "512x512"
    @Published var steps = 4
    @Published var seed = ""
    @Published var pendingDownloadConfirm: CreateStatus?
    @Published private(set) var status: CreateStatus?
    @Published private(set) var images: [CreateImage] = []
    @Published private(set) var isRunning = false
    @Published private(set) var notice: String?
    @Published private(set) var unavailableReason: String? = "Checking image generation availability…"
    private let transport: any CreateTransport
    private let gallery: CreateGallery
    private var task: Task<Void, Never>?
    private var activeGenerationID: UUID?
    private var endpoint: ChatEndpoint?

    init(transport: (any CreateTransport)? = nil, gallery: CreateGallery = CreateGallery()) {
        self.transport = transport ?? LocalCreateTransport(); self.gallery = gallery
        do { images = try gallery.load() }
        catch { notice = "The image gallery could not be opened. Check access to Pictures/Malibu." }
    }
    var canGenerate: Bool {
        target == .thisMac
            && unavailableReason == nil
            && status?.available == true
            && status?.phase.busy == false
            && !isRunning
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var needsModelDownloadConfirmation: Bool {
        status?.modelInstalled == false
    }
    static func availableDiskBytes(at url: URL = URL(fileURLWithPath: NSHomeDirectory())) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values?.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }
    static func estimatedDownloadTimeText(bytes: Int64) -> String {
        // Rough consumer broadband range (~200 Mbps down ≈ 25 MB/s, ~80 Mbps ≈ 10 MB/s).
        let fastMin = max(1, Int((Double(bytes) / 25_000_000.0 / 60.0).rounded(.down)))
        let slowMin = max(fastMin + 1, Int((Double(bytes) / 10_000_000.0 / 60.0).rounded(.up)))
        return "Roughly \(fastMin)–\(slowMin) min depending on connection"
    }
    func refresh(port: Int?, forceClearWhileRunning: Bool = false) async {
        do {
            guard let port else { throw CreateFailure.unavailable }
            let endpoint = try ChatEndpoint(port: port)
            let fresh = try await transport.status(at: endpoint)
            try Task.checkCancellation()
            self.endpoint = endpoint; status = fresh; unavailableReason = fresh.unavailableReason
            if !fresh.supportsLargeImages { size = "512x512" }
        } catch is CancellationError {
        } catch {
            guard forceClearWhileRunning || !isRunning else { return }
            status = nil; endpoint = nil
            unavailableReason = (error as? CreateFailure)?.localizedDescription ?? "The local provider is unavailable. Start the provider and try again."
        }
    }
    func generate() {
        guard canGenerate, let endpoint, let status else { return }
        do {
            let request = try CreateRequest(prompt: prompt, size: size, steps: steps, seed: seed, physicalMemory: status.physicalMemory)
            notice = nil
            if status.modelInstalled == false {
                pendingDownloadConfirm = status
                return
            }
            startGeneration(at: endpoint, request: request)
        } catch {
            notice = error.localizedDescription
        }
    }
    func confirmDownloadAndGenerate() {
        let confirmed = pendingDownloadConfirm
        pendingDownloadConfirm = nil
        guard let endpoint, let status else {
            if confirmed != nil {
                notice = unavailableReason ?? "The local provider became unavailable. Wait for it to reconnect and try again."
            }
            return
        }
        guard canGenerate else {
            if confirmed != nil {
                notice = unavailableReason
                    ?? (status.phase.busy
                        ? "The local provider is busy. Wait for it to finish and try again."
                        : "Unable to start image creation.")
            }
            return
        }
        do {
            let request = try CreateRequest(prompt: prompt, size: size, steps: steps, seed: seed, physicalMemory: status.physicalMemory)
            notice = nil
            startGeneration(at: endpoint, request: request)
        } catch {
            notice = error.localizedDescription
        }
    }
    private func startGeneration(at endpoint: ChatEndpoint, request: CreateRequest) {
        let runID = UUID()
        activeGenerationID = runID
        isRunning = true; notice = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeGenerationID == runID {
                    self.isRunning = false
                    self.task = nil
                    self.activeGenerationID = nil
                }
            }
            do {
                let data = try await self.transport.generate(at: endpoint, request: request)
                try Task.checkCancellation()
                let image = try self.gallery.save(data)
                self.images.insert(image, at: 0)
            } catch is CancellationError {
                self.notice = "Creation cancelled. Restoring customer work."
            } catch let error as URLError where error.code == .cancelled {
                self.notice = "Creation cancelled. Restoring customer work."
            } catch {
                self.notice = Self.creationFailureMessage(error)
            }
            await self.refresh(port: endpoint.port, forceClearWhileRunning: true)
        }
    }
    func cancel() async {
        guard let endpoint else { task?.cancel(); return }
        do {
            try await transport.cancel(at: endpoint)
            task?.cancel()
            notice = "Creation cancelled. Restoring customer work."
        } catch { notice = "Cancellation could not be confirmed. Try Stop again." }
        await refresh(port: endpoint.port)
    }
    static func creationFailureMessage(_ error: Error) -> String {
        if let failure = error as? CreateFailure { return failure.localizedDescription }
        let detail = ShellText.display(error.localizedDescription)
        if let transport = error as? URLError {
            switch transport.code {
            case .timedOut:
                return "Image creation timed out while waiting for the local provider. \(detail)"
            case .networkConnectionLost:
                return "The connection to the local provider was lost. The provider may have restarted. \(detail)"
            case .cannotConnectToHost, .cannotFindHost:
                return "The local provider could not be reached. It may be restarting. \(detail)"
            default:
                return "Image creation could not connect to the local provider. \(detail)"
            }
        }
        return "The image could not be created or saved. \(detail)"
    }
    func waitForGeneration() async { await task?.value }
}
