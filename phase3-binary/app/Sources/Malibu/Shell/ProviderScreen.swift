import SwiftUI

/// Provider screen copy (SPEC-025-R007). Reported values only; an absent
/// value is omitted, never shown as zero.
enum ProviderScreenPresentation {
    struct Row: Equatable {
        let title: String
        let value: String

        init(title: String, value: String) {
            self.title = title
            self.value = ShellText.display(value, maxLength: 600)
        }
    }

    static let endpointsNote = String(localized: "These endpoints answer only on this Mac (loopback). Customers reach this Mac through the Malibu network, not through these.", comment: "Provider endpoints note")

    static func continuousBatchingLine(_ engine: ProviderEngineStatus?) -> String? {
        guard let engine, let mode = engine.continuousBatchingMode else { return nil }
        if engine.continuousBatchingActive == true {
            var line = String(localized: "On", comment: "Continuous batching on")
            if let total = engine.slotsTotal, total > 0, let free = engine.slotsFree {
                // The engine's batching rows, which are not customer slots.
                let used = min(max(0, total - free), total)
                line += " · " + String(localized: "\(used) of \(total) batching rows in use", comment: "Continuous batching rows")
            }
            if let waiting = engine.waitingRequests, waiting > 0 {
                line += " · " + String(localized: "\(waiting) waiting", comment: "Continuous batching waiting")
            }
            return line
        }
        if mode == "off" {
            return String(localized: "Off: requests run one at a time per slot.", comment: "Continuous batching off")
        }
        if engine.continuousBatchingUnsupportedReason != nil {
            return String(localized: "Not active: this model or Mac did not pass the batching check.", comment: "Continuous batching unsupported")
        }
        return String(localized: "Not active yet.", comment: "Continuous batching inactive")
    }

    static func nativeMTPLine(_ engine: ProviderEngineStatus?) -> String? {
        guard let engine, let supported = engine.nativeMTPSupported else { return nil }
        guard supported else {
            return String(localized: "Not available for this model.", comment: "Native MTP unsupported")
        }
        guard let mode = engine.nativeMTPMode else { return nil }
        switch mode {
        case "active":
            if let mean = engine.nativeMTPMeanAcceptedLength, mean > 0 {
                return String(localized: "On · \(mean.formatted(.number.precision(.fractionLength(2)))) tokens accepted per step", comment: "Native MTP active with acceptance")
            }
            return String(localized: "On", comment: "Native MTP active")
        case "eligible":
            return String(localized: "Ready; turns on when the signed policy allows it.", comment: "Native MTP eligible")
        case "degraded_depth_zero":
            return String(localized: "Paused after a verification fallback; serving continues without it.", comment: "Native MTP degraded")
        default:
            return String(localized: "Off", comment: "Native MTP off")
        }
    }

    static func kvDiskTierLine(_ engine: ProviderEngineStatus?) -> String? {
        guard let engine, let enabled = engine.kvDiskEnabled else { return nil }
        guard enabled else { return String(localized: "Off", comment: "KV disk tier disabled") }
        var parts: [String]
        if engine.kvDiskUnsupportedReason == "unsupported_cache_class" {
            parts = [String(localized: "Not available for this model: its cache format cannot be saved to disk.", comment: "KV disk tier unsupported model")]
        } else if engine.kvDiskActivated == true {
            parts = [String(localized: "On", comment: "KV disk tier active")]
        } else {
            parts = [String(localized: "Enabled, waiting to activate", comment: "KV disk tier enabled but inactive")]
        }
        if let used = engine.kvDiskBytesUsed, let cap = engine.kvDiskMaxBytes, cap > 0 {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB, .useTB]
            formatter.countStyle = .file
            parts.append(String(localized: "\(formatter.string(fromByteCount: Int64(used))) used of \(formatter.string(fromByteCount: Int64(cap)))", comment: "KV disk tier usage"))
        }
        return parts.joined(separator: " · ")
    }

    static func restartReason(_ reason: String) -> String {
        switch reason {
        case "launchd_service_started":
            return String(localized: "Provider started", comment: "Provider restart reason")
        case "maintenance_handoff_restart":
            return String(localized: "Provider software updated", comment: "Provider restart reason")
        case "watchdog_recovery_restart":
            return String(localized: "Provider stopped responding and recovered", comment: "Provider restart reason")
        default:
            return String(localized: "Provider service restarted", comment: "Provider restart reason")
        }
    }

    static func restartLine(_ restart: ProviderEngineStatus.Restart) -> String {
        let time = restart.at.formatted(date: .abbreviated, time: .shortened)
        let version = restart.version.map { "v\($0)" }
            ?? String(localized: "Unknown version", comment: "Provider restart unknown version")
        return "\(time) · \(restartReason(restart.reason)) · \(version)"
    }

    static func rows(_ s: AgentSnapshot, activity: EarnLiveActivity? = nil) -> [Row] {
        var rows: [Row] = []
        if let lifecycle = AgentSnapshotPresenter.lifecycleLine(s) {
            rows.append(Row(title: String(localized: "Provider status", comment: "Provider row"), value: lifecycle))
        }
        rows.append(Row(title: String(localized: "Customer slots", comment: "Provider row"), value: AgentSnapshotPresenter.advertisedCapacityLine(s, activity: activity)))
        if let cb = continuousBatchingLine(s.providerEngine) {
            rows.append(Row(title: String(localized: "Continuous batching", comment: "Provider row"), value: cb))
        }
        if let mtp = nativeMTPLine(s.providerEngine) {
            rows.append(Row(title: String(localized: "Native MTP (speculative decoding)", comment: "Provider row"), value: mtp))
        }
        if let kv = kvDiskTierLine(s.providerEngine) {
            rows.append(Row(title: String(localized: "KV disk tier", comment: "Provider row"), value: kv))
        }
        if let tier = s.providerEngine?.verificationTier {
            rows.append(Row(title: String(localized: "Verification tier", comment: "Provider row"), value: tier))
        }
        if let probed = s.providerEngine?.probedCapabilities, !probed.isEmpty {
            rows.append(Row(title: String(localized: "Probed capabilities", comment: "Provider row"), value: probed.joined(separator: ", ")))
        }
        if let scope = s.providerEngine?.tokenScope {
            rows.append(Row(title: String(localized: "Token scope", comment: "Provider row"), value: scope))
        }
        let chips = AgentSnapshotPresenter.diagnosticChips(s)
        if !chips.isEmpty {
            rows.append(Row(title: String(localized: "Right now", comment: "Provider row"), value: chips.joined(separator: " · ")))
        }
        rows.append(Row(title: String(localized: "Requests", comment: "Provider row"), value: AgentSnapshotPresenter.requestsLine(s)))
        rows.append(Row(title: String(localized: "Tokens", comment: "Provider row"), value: AgentSnapshotPresenter.tokenLine(s)))
        rows.append(Row(title: String(localized: "Current run", comment: "Provider row"), value: AgentSnapshotPresenter.runLine(s)))
        if let engine = s.engineRuntime {
            rows.append(Row(title: String(localized: "Engine", comment: "Provider split engine row"), value: engineSummaryLine(engine)))
            rows.append(Row(title: String(localized: "Control plane", comment: "Provider control plane row"), value: controlPlaneSummaryLine(s)))
        }
        return rows
    }

    static func engineSummaryLine(_ engine: InstalledProviderMonitor.EngineRuntimeStatus) -> String {
        var parts: [String] = []
        if let pid = engine.pid { parts.append("PID \(pid)") }
        if let state = engine.state { parts.append(state) }
        if let uptime = engine.uptimeSeconds { parts.append("\(uptime)s uptime") }
        if let warm = engine.kvCacheWarm {
            let entries = engine.kvCacheEntries ?? 0
            parts.append(warm ? "KV warm (\(entries))" : "KV cold")
        }
        if let extSlots = engine.externalSlotsOccupied, extSlots > 0 {
            parts.append("external slots \(extSlots)")
        }
        if let port = engine.enginePort { parts.append(":\(port)") }
        return parts.isEmpty ? "Connected" : parts.joined(separator: " · ")
    }

    static func controlPlaneSummaryLine(_ s: AgentSnapshot) -> String {
        var parts: [String] = []
        if let pid = s.servicePID { parts.append("PID \(pid)") }
        if let version = s.cliVersion { parts.append("v\(version)") }
        parts.append(s.coordinatorConnected == true ? "coordinator connected" : "local")
        return parts.joined(separator: " · ")
    }

    static let endpoints = ["POST /v1/chat/completions", "POST /v1/responses"]

    static func screenStrings(_ s: AgentSnapshot) -> [String] {
        var strings = [
            String(localized: "Provider", comment: "Provider screen title"),
            AgentSnapshotPresenter.statusPill(s).label,
        ]
        for row in rows(s) {
            strings.append("\(row.title): \(row.value)")
        }
        if let restarts = s.providerEngine?.recentRestarts {
            strings.append(String(localized: "Recent restarts", comment: "Provider recent restarts title"))
            if restarts.isEmpty {
                strings.append(String(localized: "No recorded restarts.", comment: "Provider no recent restarts"))
            } else {
                strings.append(contentsOf: restarts.map(restartLine))
            }
        }
        strings.append(String(localized: "Endpoints (this Mac only)", comment: "Provider endpoints title"))
        strings.append(contentsOf: endpoints)
        strings.append(endpointsNote)
        return strings
    }

    /// Pause is offered while serving, Resume while paused; nothing otherwise.
    enum PauseAction: Equatable { case pause, resume, none }

    static let pauseTitle = String(localized: "Pause customer work on this Mac?", comment: "Provider pause confirmation title")
    static let pauseMessage = String(localized: "This Mac stops taking new customer requests until you resume. Requests already running finish. No paid customer work runs while paused.", comment: "Provider pause confirmation message")

    static func pauseAction(_ s: AgentSnapshot) -> PauseAction {
        switch s.state {
        case .serving, .reconnecting: return .pause
        case .paused: return .resume
        default: return .none
        }
    }
}

/// R007 content shared by the Earn disclosure and standalone hosted fixtures.
struct ProviderDetailsContent: View {
    @ObservedObject var agent: MalibuAgent
    let navigate: (MalibuSection) -> Void
    var openDiagnostics: (() -> Void)? = nil
    @State private var liveProbeRunning = false
    @State private var liveProbeMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StatusPillView(pill: AgentSnapshotPresenter.statusPill(agent.snapshot))
                ShellPanel {
                    ForEach(ProviderScreenPresentation.rows(agent.snapshot, activity: agent.liveActivity), id: \.title) { row in
                        MetricRow(title: row.title, value: row.value)
                    }
                    HStack(spacing: 12) {
                        Button(liveProbeRunning
                            ? String(localized: "Testing live endpoint…", comment: "Provider live self-probe button busy")
                            : String(localized: "Test Live Endpoint", comment: "Provider live self-probe button")) {
                            runLiveEndpointProbe()
                        }
                        .disabled(liveProbeRunning)
                        if let liveProbeMessage {
                            Text(liveProbeMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 4)
                }
                if let restarts = agent.snapshot.providerEngine?.recentRestarts {
                    ShellPanel(String(localized: "Recent restarts", comment: "Provider recent restarts title")) {
                        if restarts.isEmpty {
                            Text(String(localized: "No recorded restarts.", comment: "Provider no recent restarts"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(restarts.enumerated()), id: \.offset) { _, restart in
                                Text(ProviderScreenPresentation.restartLine(restart))
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                ShellPanel(String(localized: "Endpoints (this Mac only)", comment: "Provider endpoints title")) {
                    ForEach(ProviderScreenPresentation.endpoints, id: \.self) { endpoint in
                        Text(endpoint)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                    Text(ProviderScreenPresentation.endpointsNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(String(localized: "Logs and events are in Settings → Diagnostics", comment: "Provider link to Diagnostics")) {
                    (openDiagnostics ?? { navigate(.settings) })()
                }
                .buttonStyle(.link)
        }
    }

    private func runLiveEndpointProbe() {
        liveProbeRunning = true
        liveProbeMessage = nil
        Task.detached {
            guard let cliURL = try? CLIUpdateRunner.resolveExecutableURL(),
                  FileManager.default.isExecutableFile(atPath: cliURL.path) else {
                await MainActor.run {
                    liveProbeRunning = false
                    liveProbeMessage = "Provider CLI is not installed yet. Complete onboarding first."
                }
                return
            }
            let process = Process()
            process.executableURL = cliURL
            process.arguments = ["probe", "--live"]
            process.standardInput = FileHandle.nullDevice
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            let resultMessage: String
            do {
                process.environment = try ProcessEnvironmentSanitizer.sanitized()
                try process.run()
                let deadline = DispatchTime.now() + .seconds(30)
                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: deadline, execute: timeoutWork)
                // Drain stdout and stderr concurrently to avoid >64KiB pipe buffer deadlocks.
                final class PipeBox: @unchecked Sendable { var data = Data() }
                let outBox = PipeBox()
                let errBox = PipeBox()
                let group = DispatchGroup()
                let q = DispatchQueue.global(qos: .userInitiated)
                group.enter()
                q.async {
                    outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                q.async {
                    errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                process.waitUntilExit()
                timeoutWork.cancel()
                group.wait()
                let outData = outBox.data
                let errData = errBox.data
                let out = String(data: outData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let err = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if process.terminationStatus == 0 {
                    resultMessage = out.isEmpty ? "Live self-probe passed ($0)." : out
                } else {
                    resultMessage = err.isEmpty ? "Live self-probe failed (exit \(process.terminationStatus))." : err
                }
            } catch {
                resultMessage = "Live self-probe unavailable: \(error.localizedDescription)"
            }
            await MainActor.run {
                liveProbeRunning = false
                liveProbeMessage = resultMessage
            }
        }
    }
}

/// Pause and Resume live outside the collapsed provider details.
struct ProviderPauseControl: View {
    @ObservedObject var agent: MalibuAgent
    @State private var confirmPause = false

    var body: some View {
        Group {
            switch ProviderScreenPresentation.pauseAction(agent.snapshot) {
            case .pause:
                Button(String(localized: "Pause customer work…", comment: "Provider pause action")) { confirmPause = true }
            case .resume:
                Button(String(localized: "Resume customer work", comment: "Provider resume action")) {
                    Task { await agent.resume() }
                }
            case .none:
                EmptyView()
            }
        }
        .confirmationDialog(
            ProviderScreenPresentation.pauseTitle,
            isPresented: $confirmPause
        ) {
            Button(String(localized: "Pause", comment: "Provider pause confirm")) { Task { await agent.pause() } }
            Button(String(localized: "Cancel", comment: "Provider pause cancel"), role: .cancel) {}
        } message: {
            Text(ProviderScreenPresentation.pauseMessage)
        }
        .accessibilityIdentifier("malibu.earn.pause")
    }
}
