import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SwarmInspectorTab: String, CaseIterable, Identifiable {
    case board, output, council, results, synthesis
    var id: String { rawValue }
    var title: String {
        switch self {
        case .board: return "Board"
        case .output: return "Seat output"
        case .council: return "Council"
        case .results: return "Diffs"
        case .synthesis: return "Final output"
        }
    }

    /// Only the tabs this run can fill.
    static func available(for topology: SwarmTopology, council: Bool) -> [SwarmInspectorTab] {
        var tabs: [SwarmInspectorTab] = [.board, .output]
        if council { tabs.append(.council) }
        if topology == .legion { tabs.append(.results) }
        if topology == .team || topology == .flow { tabs.append(.synthesis) }
        return tabs
    }
}

@MainActor
struct SwarmsScreen: View {
    @ObservedObject var store: SwarmStore
    @ObservedObject var runner: SwarmRunner
    @ObservedObject var agents: AgentStore

    @Binding var selection: UUID?
    @State private var editing: SwarmDefinition?
    @State private var goalPrompt = ""
    @State private var selectedSeatID: UUID?
    @State private var inspectorTab: SwarmInspectorTab = .board
    @State private var isApplyingDiff = false
    @State private var diffSeatID: UUID?
    @State private var pendingDelete: SwarmDefinition?
    @State private var errorMessage: String?

    private var selected: SwarmDefinition? { store.swarms.first { $0.id == selection } }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading) {
                HStack {
                    Text("Swarms").font(.title2.weight(.semibold))
                    Spacer()
                    Menu {
                        Button("New swarm") { editing = defaultNewSwarm() }
                        Divider()
                        ForEach(SwarmStarterTemplate.allCases) { tpl in
                            Button(tpl.title) { start(from: tpl) }
                        }
                        Divider()
                        Button("Import spec…") { importSwarmSpec() }
                    } label: {
                        Label("New swarm", systemImage: "plus").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("New swarm, template or import")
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
            .frame(minWidth: 190, idealWidth: 220, maxWidth: 250)

            if let selected {
                swarmDetail(selected)
            } else {
                emptyState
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
        .confirmationDialog(
            "Delete this swarm?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { swarm in
            Button("Delete", role: .destructive) {
                do { try store.remove(swarm); selection = nil }
                catch { errorMessage = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { swarm in
            Text("“\(swarm.name)” and its setup are removed. Scheduled tasks that use it will fail.")
        }
        .onChange(of: selection) { _, _ in inspectorTab = .board }
        // Seat ids repeat between runs: a new run starts on its own winner.
        .onChange(of: runner.activeSwarmID) { _, run in
            guard run != nil else { return }
            diffSeatID = nil
            inspectorTab = .board
        }
        .accessibilityIdentifier("malibu.swarms.screen")
    }

    private var emptyState: some View {
        ScrollView {
            MalibuEmptyState(
                systemImage: "point.3.connected.trianglepath.dotted",
                title: "Start from a template",
                message: "A swarm puts several agents or coding tools on one goal."
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(SwarmStarterTemplate.allCases) { tpl in
                        Button { start(from: tpl) } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tpl.title).font(.body.weight(.medium))
                                    Text(tpl.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("malibu.swarms.template.\(tpl.rawValue)")
                        Divider()
                    }
                    Button("New blank swarm") { editing = defaultNewSwarm() }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("malibu.swarms.empty")
    }

    private func start(from template: SwarmStarterTemplate) {
        editing = template.makeDefinition(defaultAgentID: agents.agents.first?.id)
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
            HStack(alignment: .firstTextBaseline) {
                Text(swarm.name).font(.title2.weight(.semibold))
                Text(swarm.topology.title)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("Edit…") { editing = swarm }
                    Divider()
                    Button("Export spec…") { exportSwarmSpec(swarm, as: .json) }
                    Button("Export spec as YAML…") { exportSwarmSpec(swarm, as: .yaml) }
                    Button("Export for the hosted Swarms API…") { exportSwarmSpec(swarm, as: .hosted) }
                    if runner.activeDefinitionID == swarm.id && !runner.boardEvents.isEmpty {
                        Button("Export run (ATIF v2.0)…") { exportATIF() }
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { pendingDelete = swarm }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(runner.isRunning)
                .accessibilityLabel("Swarm actions")
            }
            if let stages = stages(of: swarm) {
                stageStrip(stages)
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
                MalibuSegmentedPicker("Inspector", selection: $inspectorTab) {
                    ForEach(SwarmInspectorTab.available(
                        for: runner.activeTopology ?? swarm.topology,
                        council: !swarm.councilSeatIDs.isEmpty || runner.councilSummary != nil
                    )) { tab in
                        Text(tab.title).tag(tab)
                    }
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
                        Text("\(swarm.seats.count) seats, up to \(swarm.maxConcurrency) at once")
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
                                Text(swarm.topology == .legion && seat.isJudge ? "Judge" : seat.underTest ? "Primary" : "Supporting")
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
                        laneSeverity(lane)
                    }
                }
            }
            .accessibilityIdentifier("malibu.swarms.council-lanes")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func laneSeverity(_ lane: SwarmCouncilLaneVerdict) -> some View {
        if lane.valid {
            HStack(spacing: 6) {
                severityTag("CRITICAL", lane.critical, .red)
                severityTag("HIGH", lane.high, .red)
                severityTag("MEDIUM", lane.medium, .orange)
                severityTag("LOW", lane.low, .secondary)
            }
        } else {
            Text(lane.severitySummary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func severityTag(_ label: String, _ count: Int, _ color: Color) -> some View {
        Text("\(count) \(label)")
            .font(.caption2.weight(count > 0 ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(count > 0 ? color : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill((count > 0 ? color : .secondary).opacity(0.12)))
    }

    /// Compiled stages of a Flow swarm; nil for other topologies or a broken flow.
    private func stages(of swarm: SwarmDefinition) -> [[String]]? {
        guard swarm.topology == .flow, let flow = swarm.flowExpression else { return nil }
        return try? SwarmFlowCompiler.compile(flow: flow, validSeatIDs: Set(swarm.seats.map(\.seatID)))
    }

    private func stageStrip(_ stages: [[String]]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(stages.enumerated()), id: \.offset) { index, members in
                    if index > 0 {
                        Image(systemName: "arrow.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Text(members.joined(separator: ", "))
                        .font(.caption.monospaced())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MalibuDesign.quietFill, in: Capsule())
                        .accessibilityLabel("Stage \(index + 1): \(members.joined(separator: ", "))")
                }
            }
        }
        .accessibilityIdentifier("malibu.swarms.stages")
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
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor(seat.status))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text(seat.seatID).font(.caption.monospaced().weight(.medium))
                            Text("\(seat.runsOn) · \(seat.status.label)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .help(seat.isCLI ? seat.agentName : "\(seat.agentName) · \(seat.target.title)")
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var inspectorBody: some View {
        if inspectorTab == .results, !runner.gradeResults.isEmpty {
            diffReview
        } else {
            scrollingInspector
        }
    }

    private var scrollingInspector: some View {
        ScrollView {
            switch inspectorTab {
            case .council:
                if let council = runner.councilSummary {
                    councilVerdict(council)
                } else {
                    MalibuEmptyState(systemImage: "checkmark.shield", message: "Lane verdicts appear here when every seat has finished.")
                }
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
                MalibuEmptyState(systemImage: "plus.forwardslash.minus", message: "Graded candidates and their diffs appear here after a Legion run completes.")
            case .synthesis:
                if let synthesis = runner.finalSynthesis, !synthesis.isEmpty {
                    ChatAnswerView(text: synthesis)
                } else {
                    MalibuEmptyState(systemImage: "doc.text", message: "The final output appears here when the swarm completes.")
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

    private var diffReview: some View {
        let graded = runner.seatStates.filter { runner.gradeResults[$0.id] != nil }
        let shown = graded.first { $0.id == diffSeatID }
            ?? graded.first { $0.seatID == runner.winnerSeatID }
            ?? graded.first
        return HSplitView {
            List(selection: Binding(get: { shown?.id }, set: { diffSeatID = $0 })) {
                ForEach(graded) { seat in
                    if let grade = runner.gradeResults[seat.id] { gradeRow(seat, grade).tag(seat.id) }
                }
            }
            .frame(minWidth: 110, idealWidth: 190, maxWidth: 280)
            if let shown, let grade = runner.gradeResults[shown.id] {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(shown.seatID).font(.headline.monospaced())
                        Text(grade.council.map { "\($0.passedLanes)/\($0.laneCount) judges passed it" } ?? "exit \(grade.exitCode)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !grade.diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Apply to workspace") { applyDiff(from: shown.seatID) }
                                .disabled(runner.isRunning || isApplyingDiff)
                        }
                    }
                    if let council = grade.council {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                if !council.lanes.isEmpty { councilVerdict(council) }
                                Text(grade.output)
                                    .font(.caption)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(maxHeight: 180)
                    }
                    if grade.diff.isEmpty {
                        MalibuEmptyState(systemImage: "doc", message: "No file changes.")
                            .frame(maxHeight: .infinity)
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(grade.diff)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.leading, 12)
                .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxHeight: .infinity)
        .accessibilityIdentifier("malibu.swarms.diff-review")
    }

    private func gradeRow(_ seat: SwarmSeatRunState, _ grade: SwarmGradeResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(seat.seatID + (seat.seatID == runner.winnerSeatID ? " · Winner" : ""))
                .font(.callout.weight(.medium))
            HStack(spacing: 6) {
                Text(grade.passed ? "Passed" : "Failed")
                    .foregroundStyle(grade.passed ? .green : .red)
                if let score = grade.score {
                    Text(String(format: "score %.3f", score)).foregroundStyle(.secondary)
                }
            }
            .font(.caption.monospacedDigit())
        }
    }

    private func applyDiff(from seatID: String) {
        guard !isApplyingDiff else { return }
        isApplyingDiff = true
        Task {
            defer { isApplyingDiff = false }
            do { try await runner.applyWinningDiff(seatID: seatID) }
            catch { errorMessage = error.localizedDescription }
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

    private enum SpecFormat: String {
        case json = "swarm.json"
        case yaml = "swarm.yaml"
        case hosted = "hosted-swarm.json"
    }

    private func exportSwarmSpec(_ swarm: SwarmDefinition, as format: SpecFormat) {
        do {
            let lookup = Dictionary(uniqueKeysWithValues: agents.agents.map { ($0.id, $0) })
            let spec = SwarmSpecPortable.from(definition: swarm, agentsLookup: lookup)
            let data: Data
            switch format {
            case .json: data = Data(try spec.encodePrettyJSON().utf8)
            case .yaml: data = Data(try SwarmSpecYAML.text(for: spec).utf8)
            case .hosted: data = try SwarmHostedRequest.make(from: swarm, agents: agents.agents, task: goalPrompt).encodePrettyJSON()
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(swarm.name.lowercased().replacingOccurrences(of: " ", with: "-")).\(format.rawValue)"
            panel.allowedContentTypes = [format == .yaml ? .yaml : .json]
            if format == .hosted, swarm.topology == .team {
                panel.message = "The hosted Team stops if one worker fails. On this Mac, the lead still writes the answer."
            }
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
        panel.allowedContentTypes = [.json, .yaml]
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

            MalibuSegmentedPicker("Topology", selection: $swarm.topology) {
                ForEach(SwarmTopology.allCases) { topo in
                    Text(topo.title).tag(topo)
                }
            }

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
                        panel.directoryURL = ProjectFolderStore.shared.activeFolder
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
                if swarm.seats.contains(where: \.isJudge) {
                    Text(swarm.judgeSeatIDs.isEmpty
                        ? "The check command decides, so the judges do not run."
                        : "Judges read each diff, on the model their agent uses. A diff can win only if every judge passes it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
                                if next == .cliHarness { seat.isJudge = false }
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
                        if swarm.topology == .legion, seat.runtime == .namedAgent {
                            Toggle("Judge", isOn: $seat.isJudge)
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
        .onAppear { swarm.offerWorkspace(ProjectFolderStore.shared.activeFolder?.path) }
        .onChange(of: swarm.topology) { _, _ in
            swarm.offerWorkspace(ProjectFolderStore.shared.activeFolder?.path)
        }
    }
}
