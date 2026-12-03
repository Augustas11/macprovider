import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum SwarmInspectorTab: String, CaseIterable, Identifiable {
    case board, output, results, synthesis
    var id: String { rawValue }
    var title: String {
        switch self {
        case .board: return "Board"
        case .output: return "Seat output"
        case .results: return "Results & Diffs"
        case .synthesis: return "Synthesis"
        }
    }
}

@MainActor
struct SwarmsScreen: View {
    @ObservedObject var store: SwarmStore
    @ObservedObject var runner: SwarmRunner
    @ObservedObject var agents: AgentStore

    @State private var selection: UUID?
    @State private var editing: SwarmDefinition?
    @State private var goalPrompt = ""
    @State private var selectedSeatID: UUID?
    @State private var inspectorTab: SwarmInspectorTab = .board
    @State private var isApplyingDiff = false
    @State private var errorMessage: String?

    private var selected: SwarmDefinition? { store.swarms.first { $0.id == selection } }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading) {
                HStack {
                    Text("Swarms").font(.title2.weight(.semibold))
                    Spacer()
                    Menu {
                        ForEach(SwarmStarterTemplate.allCases) { tpl in
                            Button(tpl.title) {
                                editing = tpl.makeDefinition(defaultAgentID: agents.agents.first?.id)
                            }
                        }
                        Divider()
                        Button("Import Spec…") { importSwarmSpec() }
                    } label: {
                        Label("Templates", systemImage: "sparkles")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    Button("New swarm", systemImage: "plus") {
                        editing = defaultNewSwarm()
                    }
                }
                .padding()

                List(selection: $selection) {
                    ForEach(store.swarms) { swarm in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(swarm.name)
                            Text("\(swarm.topology.title)\(swarm.councilEnabled ? " · Council" : "") · \(swarm.seats.count) seats")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(swarm.id)
                    }
                }

                if agents.agents.isEmpty {
                    Text("Create a Named Agent for Panel/Team/Flow swarms, or create a Legion CLI swarm directly.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
                if let notice = errorMessage ?? store.notice {
                    Text(notice).font(.caption).foregroundStyle(.red).padding()
                }
            }
            .frame(minWidth: 190, idealWidth: 230, maxWidth: 300)

            if let selected {
                swarmDetail(selected)
            } else {
                ContentUnavailableView(
                    "Choose a swarm",
                    systemImage: "person.3.sequence",
                    description: Text("Compose Named Agents or CLI coding harnesses into Panel, Team, Legion, or Flow swarms.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $editing) { swarm in
            SwarmEditorSheet(swarm: swarm, agents: agents.agents) { updated in
                try store.save(updated)
                selection = updated.id
                editing = nil
                errorMessage = nil
            }
        }
        .accessibilityIdentifier("malibu.swarms.screen")
    }

    private func defaultNewSwarm() -> SwarmDefinition {
        var swarm = SwarmDefinition()
        if let first = agents.agents.first {
            swarm.seats = [SwarmSeatDefinition(seatID: "seat-1", agentID: first.id, isLead: true, underTest: true)]
        } else {
            swarm.topology = .legion
            swarm.seats = [SwarmSeatDefinition(seatID: "cand-1", runtime: .cliHarness, cliHarness: TerminalHarness.claudeCode.rawValue, underTest: true)]
        }
        return swarm
    }

    private func swarmDetail(_ swarm: SwarmDefinition) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(swarm.name).font(.title2.weight(.semibold))
                        Text(swarm.topology.title)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                    Text("Malibu network seats use your saved buyer key. This Mac seats are local work and yield to customers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if runner.activeDefinitionID == swarm.id && !runner.boardEvents.isEmpty {
                    Button("Export ATIF v2.0", systemImage: "square.and.arrow.up") {
                        exportATIF()
                    }
                    .disabled(runner.isRunning)
                }
                Button("Import Spec") { importSwarmSpec() }
                    .disabled(runner.isRunning)
                Button("Export Spec") {
                    exportSwarmSpec(swarm)
                }
                .disabled(runner.isRunning)
                Button("Edit") { editing = swarm }
                    .disabled(runner.isRunning)
                Button("Delete", role: .destructive) {
                    do { try store.remove(swarm); selection = nil }
                    catch { errorMessage = error.localizedDescription }
                }
                .disabled(runner.isRunning)
            }

            Divider()

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Describe the swarm goal…", text: $goalPrompt, axis: .vertical)
                    .lineLimit(2 ... 5)
                    .textFieldStyle(.roundedBorder)
                    .disabled(runner.isRunning)
                if runner.isRunning && runner.activeDefinitionID == swarm.id {
                    Button("Stop All", systemImage: "stop.fill", role: .destructive) {
                        runner.stopAll()
                    }
                } else {
                    Button("Run Swarm", systemImage: "play.fill") {
                        runner.start(swarm: swarm, agents: agents.agents, goal: goalPrompt)
                        selectedSeatID = runner.seatStates.first?.id
                    }
                    .disabled(runner.isRunning || goalPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || goalPrompt.utf8.count > ChatStore.maxPromptBytes)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }

            if runner.isRunning && runner.activeDefinitionID != swarm.id {
                Text("Another swarm is currently running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let notice = runner.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }

            if runner.activeDefinitionID == swarm.id && !runner.seatStates.isEmpty {
                seatStrip
                Picker("Inspector", selection: $inspectorTab) {
                    ForEach(SwarmInspectorTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if let council = runner.councilSummary {
                    councilVerdict(council)
                }
                inspectorBody
                Divider()
                accountingBar
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(swarm.topology.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Seats (\(swarm.seats.count), max concurrency \(swarm.maxConcurrency))")
                            .font(.headline)
                        ForEach(swarm.seats) { seat in
                            let label: String = {
                                if seat.runtime == .cliHarness {
                                    return "\(seat.resolvedHarness?.title ?? "CLI Harness") (CLI Harness)"
                                }
                                let name = agents.agents.first(where: { $0.id == seat.agentID })?.name ?? "Missing agent"
                                let target = agents.agents.first(where: { $0.id == seat.agentID })?.target.title ?? "Unknown"
                                return "\(name) (\(target))"
                            }()
                            HStack {
                                Text(seat.seatID).font(.body.monospaced())
                                Text("· \(label)").foregroundStyle(.secondary)
                                Spacer()
                                if swarm.topology == .team && seat.isLead {
                                    Text("Lead").font(.caption.weight(.semibold))
                                }
                                Text(seat.underTest ? "Primary" : "Supporting")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
    }

    private func councilVerdict(_ council: SwarmCouncilSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: council.passed ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .foregroundStyle(council.passed ? .green : .red)
                Text("Council VERDICT: \(council.verdict.rawValue)")
                    .font(.caption.weight(.semibold))
                Text("\(council.totalCritical) CRITICAL · \(council.totalHigh) HIGH · \(council.totalMedium) MEDIUM · \(council.passedLanes)/\(council.laneCount) lanes")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                ForEach(council.lanes) { lane in
                    GridRow {
                        Text(lane.seatID)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(lane.verdict.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(laneColor(lane.verdict))
                        Text(lane.severitySummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("malibu.swarms.council-lanes")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill((council.passed ? Color.green : Color.red).opacity(0.10)))
    }

    private func laneColor(_ verdict: SwarmCouncilVerdictKind) -> Color {
        switch verdict {
        case .pass: return .green
        case .fail: return .red
        case .error: return .orange
        }
    }

    private var seatStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(runner.seatStates) { seat in
                    let isSelected = selectedSeatID == seat.id
                    Button {
                        selectedSeatID = seat.id
                        inspectorTab = .output
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(seat.seatID).font(.caption.monospaced().weight(.semibold))
                                Text(seat.status.label)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(statusColor(seat.status).opacity(0.18)))
                                    .foregroundStyle(statusColor(seat.status))
                            }
                            Text("\(seat.agentName) · \(seat.target.title)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var inspectorBody: some View {
        ScrollView {
            switch inspectorTab {
            case .board:
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(runner.boardEvents) { event in
                        HStack(alignment: .top, spacing: 8) {
                            Text("#\(event.seq)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let seatID = event.seatID {
                                Text(seatID)
                                    .font(.caption.monospaced().weight(.semibold))
                            }
                            Text(event.message)
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .output:
                if let seat = runner.seatStates.first(where: { $0.id == selectedSeatID }) ?? runner.seatStates.first {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(seat.seatID) · \(seat.agentName) · \(seat.status.label)")
                            .font(.headline)
                        if let error = seat.error {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                        if seat.transcript.isEmpty {
                            Text(seat.status == .running ? "Running…" : "No output yet.")
                                .foregroundStyle(.secondary)
                        } else {
                            ChatAnswerView(text: seat.transcript)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .results:
                resultsDiffInspector
            case .synthesis:
                if let synthesis = runner.finalSynthesis, !synthesis.isEmpty {
                    ChatAnswerView(text: synthesis)
                } else {
                    Text("The result appears here after a Team or Flow swarm completes.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var accountingBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                if let rollup = runner.usageRollup {
                    Text("Prompt: \(rollup.promptTokens) (cached: \(rollup.cachedPromptTokens), \(Int((rollup.cacheHitRatio * 100).rounded()))%)")
                        .font(.caption.monospaced())
                    Text("Completion: \(rollup.completionTokens)")
                        .font(.caption.monospaced())
                    if rollup.usageComplete, let completeTotal = rollup.completeTotalTokens {
                        Text("Total: \(completeTotal) tokens")
                            .font(.caption.monospaced().weight(.semibold))
                    } else {
                        Text("Total: Incomplete")
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                } else if let usageNotice = runner.usageNotice {
                    if usageNotice.hasPrefix("Incomplete") {
                        Text("Total: Incomplete")
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    Text(usageNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let swarmID = runner.activeSwarmID {
                    Text("Swarm ID: \(swarmID)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if runner.usageRollup != nil, let usageNotice = runner.usageNotice {
                Text(usageNotice)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("malibu.swarms.accounting-bar")
    }

    @ViewBuilder
    private var resultsDiffInspector: some View {
        if runner.gradeResults.isEmpty {
            Text("Legion grading results and diffs appear here after a Legion run completes.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if let winner = runner.winnerSeatID,
                   let winState = runner.seatStates.first(where: { $0.seatID == winner }),
                   let winGrade = runner.gradeResults[winState.id] {
                    HStack(spacing: 8) {
                        Text("Winner: \(winner)")
                            .font(.headline)
                        if !winGrade.diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Apply to Workspace") {
                                guard !isApplyingDiff else { return }
                                isApplyingDiff = true
                                Task {
                                    defer { isApplyingDiff = false }
                                    do { try await runner.applyWinningDiff(seatID: winner) }
                                    catch { errorMessage = error.localizedDescription }
                                }
                            }
                            .disabled(runner.isRunning || isApplyingDiff)
                        }
                    }
                }
                ForEach(runner.seatStates) { seat in
                    if let grade = runner.gradeResults[seat.id] {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(seat.seatID).font(.subheadline.monospaced().weight(.semibold))
                                Text(grade.passed ? "PASS" : "FAIL")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(grade.passed ? .green : .red)
                                if let score = grade.score {
                                    Text(String(format: "score %.3f", score)).font(.caption.monospaced())
                                }
                                Text("exit \(grade.exitCode)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                Spacer()
                                if !grade.diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("Apply diff") {
                                        guard !isApplyingDiff else { return }
                                        isApplyingDiff = true
                                        Task {
                                            defer { isApplyingDiff = false }
                                            do { try await runner.applyWinningDiff(seatID: seat.seatID) }
                                            catch { errorMessage = error.localizedDescription }
                                        }
                                    }
                                    .controlSize(.small)
                                    .disabled(runner.isRunning || isApplyingDiff)
                                }
                            }
                            if !grade.diff.isEmpty {
                                Text(grade.diff)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                            } else {
                                Text("No file changes.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func exportATIF() {
        do {
            let data = try runner.exportATIFv2()
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(runner.activeSwarmID ?? "swarm").atif.jsonl"
            panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try SwarmATIFExport.write(data, to: url)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportSwarmSpec(_ swarm: SwarmDefinition) {
        do {
            let lookup = Dictionary(uniqueKeysWithValues: agents.agents.map { ($0.id, $0) })
            let spec = SwarmSpecPortable.from(definition: swarm, agentsLookup: lookup)
            let json = try spec.encodePrettyJSON()
            guard let data = json.data(using: .utf8) else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(swarm.name.lowercased().replacingOccurrences(of: " ", with: "-")).swarm.json"
            panel.allowedContentTypes = [.json]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try SwarmATIFExport.write(data, to: url)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens the imported spec in the editor; nothing is stored until the user reviews and saves it.
    private func importSwarmSpec() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: SwarmSpecPortable.maxImportBytes + 1) ?? Data()
            editing = try SwarmSpecPortable.decode(data).makeDefinition(agents: agents.agents)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func statusColor(_ status: SwarmSeatStatus) -> Color {
        switch status {
        case .queued: return .secondary
        case .running: return .blue
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        case .preempted: return .orange
        }
    }
}

@MainActor
private struct SwarmEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var swarm: SwarmDefinition
    let agents: [AgentDefinition]
    let onSave: (SwarmDefinition) throws -> Void
    @State private var validationError: String?

    private var seatTargets: [AgentModelTarget] {
        swarm.seats.compactMap { seat in agents.first { $0.id == seat.agentID }?.target }
    }

    private func nextUnusedSeatID() -> String {
        let used = Set(swarm.seats.map(\.seatID))
        var n = 1
        while used.contains("seat-\(n)") { n += 1 }
        return "seat-\(n)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit swarm").font(.title3.weight(.semibold))

            TextField("Swarm name", text: $swarm.name)
                .textFieldStyle(.roundedBorder)

            Picker("Topology", selection: $swarm.topology) {
                ForEach(SwarmTopology.allCases) { topo in
                    Text(topo.title).tag(topo)
                }
            }
            .pickerStyle(.segmented)

            Stepper("Max concurrency: \(swarm.maxConcurrency)", value: $swarm.maxConcurrency, in: 1 ... SwarmDefinition.maxSeats)

            if swarm.topology == .legion || swarm.seats.contains(where: { $0.runtime == .cliHarness }) {
                HStack {
                    TextField("Git workspace path", text: Binding(
                        get: { swarm.workspacePath ?? "" },
                        set: { swarm.workspacePath = $0.isEmpty ? nil : $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            swarm.workspacePath = url.path
                        }
                    }
                }
            }
            if swarm.topology == .legion {
                TextField("Check / grade command (optional, e.g. swift test)", text: Binding(
                    get: { swarm.gradeCommand ?? "" },
                    set: { swarm.gradeCommand = $0.isEmpty ? nil : $0 }
                ), axis: .vertical)
                .lineLimit(1 ... 5)
                .textFieldStyle(.roundedBorder)
            }
            if swarm.topology == .flow {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Flow DSL (e.g. research -> draft_a, draft_b -> reviewer)", text: Binding(
                        get: { swarm.flowExpression ?? "" },
                        set: { swarm.flowExpression = $0.isEmpty ? nil : $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    let validIDs = Set(swarm.seats.map(\.seatID))
                    if let expr = swarm.flowExpression, !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        switch Result(catching: { try SwarmFlowCompiler.compile(flow: expr, validSeatIDs: validIDs) }) {
                        case .success(let stages):
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(stages.enumerated()), id: \.offset) { idx, members in
                                        Text("Stage \(idx + 1): \(members.joined(separator: ", "))")
                                            .font(.caption2.monospaced())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.green.opacity(0.14)))
                                            .foregroundStyle(.green)
                                        if idx < stages.count - 1 {
                                            Image(systemName: "arrow.right")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        case .failure(let err):
                            Text(err.localizedDescription)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            if swarm.topology != .legion {
                Toggle("Council-as-a-Judge (fail-closed 0 CRITICAL / 0 HIGH / 0 MEDIUM gate)", isOn: $swarm.councilEnabled)
                    .font(.caption)
            }
            if swarm.topology == .flow || swarm.topology == .team, Set(seatTargets) == [.thisMac, .network] {
                Text("Results from This Mac seats are sent to the Malibu network seats that read them.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Text("Seats (\(swarm.seats.count)/\(SwarmDefinition.maxSeats))").font(.headline)
                Spacer()
                Button("Add seat", systemImage: "plus") {
                    guard swarm.seats.count < SwarmDefinition.maxSeats else { return }
                    if let first = agents.first, swarm.topology != .legion {
                        swarm.seats.append(SwarmSeatDefinition(
                            seatID: nextUnusedSeatID(),
                            agentID: first.id,
                            runtime: .namedAgent,
                            isLead: swarm.seats.isEmpty,
                            underTest: true
                        ))
                    } else if swarm.topology == .legion {
                        swarm.seats.append(SwarmSeatDefinition(
                            seatID: nextUnusedSeatID(),
                            runtime: .cliHarness,
                            cliHarness: TerminalHarness.claudeCode.rawValue,
                            underTest: true
                        ))
                    }
                }
                .disabled((agents.isEmpty && swarm.topology != .legion) || swarm.seats.count >= SwarmDefinition.maxSeats)
            }

            List {
                ForEach($swarm.seats) { $seat in
                    VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        TextField("seat-id", text: $seat.seatID)
                            .frame(width: 96)
                            .textFieldStyle(.roundedBorder)
                        Picker("Runtime", selection: Binding(
                            get: { seat.runtime },
                            set: { next in
                                seat.runtime = next
                                if next == .cliHarness && seat.cliHarness == nil {
                                    seat.cliHarness = TerminalHarness.claudeCode.rawValue
                                }
                            }
                        )) {
                            ForEach(SwarmSeatRuntime.allCases) { rt in
                                Text(rt.title).tag(rt)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 112)
                        if seat.runtime == .namedAgent {
                            Picker("Agent", selection: $seat.agentID) {
                                if !agents.contains(where: { $0.id == seat.agentID }) {
                                    Text("Missing agent").tag(seat.agentID)
                                }
                                ForEach(agents) { agent in
                                    Text("\(agent.name) · \(agent.target.title)").tag(agent.id)
                                }
                            }
                            .labelsHidden()
                        } else {
                            Picker("Harness", selection: Binding(
                                get: { seat.cliHarness ?? TerminalHarness.claudeCode.rawValue },
                                set: { seat.cliHarness = $0 }
                            )) {
                                ForEach(SwarmCLIHarnessSeatRunner.supportedHarnesses) { h in
                                    Text(h.title).tag(h.rawValue)
                                }
                            }
                            .labelsHidden()
                        }
                        if swarm.topology == .team {
                            Toggle("Lead", isOn: $seat.isLead)
                        }
                        Toggle("Primary", isOn: $seat.underTest)
                        Button(role: .destructive) {
                            swarm.seats.removeAll { $0.id == seat.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    if seat.runtime == .namedAgent {
                        TextField("What this seat does (optional)", text: Binding(
                            get: { seat.instructions ?? "" },
                            set: { seat.instructions = $0.isEmpty ? nil : $0 }
                        ), axis: .vertical)
                        .lineLimit(1 ... 4)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    }
                    }
                }
            }
            .frame(minHeight: 160)

            if let validationError {
                Text(validationError).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let validAgentIDs = Set(agents.map(\.id))
                    guard swarm.seats.allSatisfy({ $0.runtime == .cliHarness || validAgentIDs.contains($0.agentID) }) else {
                        validationError = "Every Named Agent seat must select an existing Named Agent."
                        return
                    }
                    do {
                        try swarm.validate()
                        try onSave(swarm)
                    } catch {
                        validationError = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 520)
    }
}
