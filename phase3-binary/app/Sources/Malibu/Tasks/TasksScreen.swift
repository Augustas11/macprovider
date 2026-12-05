import SwiftUI

@MainActor
struct TasksScreen: View {
    @ObservedObject var store: TaskStore
    @ObservedObject var scheduler: TaskScheduler
    @ObservedObject var agents: AgentStore
    @ObservedObject var swarms: SwarmStore
    @State private var selectedID: UUID?
    @State private var editing: ScheduledTask?
    @State private var error: String?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Tasks").font(.title2.weight(.semibold))
                    Spacer()
                    Button("New task", systemImage: "plus") {
                        if let agent = agents.agents.first { editing = ScheduledTask(agentID: agent.id) }
                        else { error = "Create an agent before adding a task." }
                    }
                }
                List(selection: $selectedID) {
                    ForEach(store.tasks) { task in
                        VStack(alignment: .leading) {
                            Text(task.name)
                            Text(task.enabled ? "Enabled" : "Disabled").font(.caption).foregroundStyle(.secondary)
                        }.tag(task.id)
                    }
                }
                Text("Tasks run while Malibu is open. A missed schedule runs once when Malibu next opens.")
                    .font(.caption).foregroundStyle(.secondary)
                if let notice = error ?? store.notice { Text(notice).foregroundStyle(.red).font(.caption) }
            }.padding(20).frame(minWidth: 220, idealWidth: 280)
            if let task = store.tasks.first(where: { $0.id == selectedID }) {
                detail(task)
            } else {
                MalibuEmptyState(systemImage: "checklist", title: "Choose a task",
                                 message: "Schedule an agent or swarm, or run it when you need it.")
                    // As in AgentsScreen: keeps the split view within the window.
                    .frame(minWidth: 300, minHeight: 0, maxHeight: .infinity)
            }
        }
        .sheet(item: $editing) { task in
            TaskEditor(task: task, agents: agents.agents, swarms: swarms.swarms.filter(\.canRunAsTask), error: error) { updated in
                do { try store.save(updated, original: task); selectedID = updated.id; editing = nil; error = nil }
                catch { self.error = "The task could not be saved. Check its name and prompt." }
            }
        }
        .accessibilityIdentifier("malibu.tasks.screen")
    }

    private func detail(_ task: ScheduledTask) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(task.name).font(.title2)
                    Spacer()
                    Button("Edit") { editing = task }
                    Button("Run now") { scheduler.runNow(task) }.disabled(scheduler.runningTaskID != nil)
                    Button("Delete", role: .destructive) {
                        do { try store.remove(task.id); selectedID = nil }
                        catch { self.error = "The task could not be deleted." }
                    }.disabled(scheduler.runningTaskID == task.id)
                }
                Text(task.prompt).textSelection(.enabled)
                if scheduler.runningTaskID == task.id { ProgressView("Running…") }
                if let next = task.nextFire, task.enabled { Text("Next run: \(next.formatted())").font(.caption) }
                Divider()
                Text("Run history").font(.headline)
                ForEach(store.history(taskID: task.id)) { run in
                    DisclosureGroup {
                        Text("Started: \(run.startedAt.formatted()) · Ended: \(run.endedAt.formatted())").font(.caption)
                        if let reason = run.reason { Text(reason).foregroundStyle(.secondary) }
                        Text(run.transcript).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text("\(run.startedAt.formatted()) · \(run.status.rawValue.capitalized)")
                    }
                }
            }.padding(24)
        }.frame(minWidth: 420)
    }
}

@MainActor
private struct TaskEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var task: ScheduledTask
    let agents: [AgentDefinition]
    let swarms: [SwarmDefinition]
    let error: String?
    let save: (ScheduledTask) -> Void
    @State private var tools: [MCPTool] = []
    @State private var discoveryClients: [MCPClient] = []
    @State private var discovery: Task<Void, Never>?
    @State private var discoveryID = UUID()
    @State private var discovering = false
    @State private var toolError: String?
    /// The agents this task runs: one agent, or every seat of the selected swarm.
    private var selectedAgents: [AgentDefinition] {
        guard let swarmID = task.swarmID else { return agents.filter { $0.id == task.agentID } }
        let seatAgents = Set(swarms.first { $0.id == swarmID }?.seats.map(\.agentID) ?? [])
        return agents.filter { seatAgents.contains($0.id) }
    }
    private var target: Binding<UUID> {
        Binding(get: { task.swarmID ?? task.agentID }, set: { id in
            if swarms.contains(where: { $0.id == id }) { task.swarmID = id }
            else { task.swarmID = nil; task.agentID = id }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Task").font(.title2)
            Form {
                TextField("Name", text: $task.name)
                Picker("Run", selection: target) {
                    if let swarmID = task.swarmID, !swarms.contains(where: { $0.id == swarmID }) {
                        Text("Unavailable swarm").tag(swarmID)
                    }
                    Section("Agents") { ForEach(agents) { agent in Text(agent.name).tag(agent.id) } }
                    if !swarms.isEmpty {
                        Section("Swarms") { ForEach(swarms) { swarm in Text(swarm.name).tag(swarm.id) } }
                    }
                }.onChange(of: target.wrappedValue) { _, _ in
                    stopDiscovery(); tools = []; task.preapprovedTools = []; toolError = nil
                }
                Text("Prompt")
                TextEditor(text: $task.prompt).frame(height: 90)
                Picker("Schedule", selection: $task.schedule.kind) {
                    Text("Once").tag(TaskSchedule.Kind.once)
                    Text("Hourly").tag(TaskSchedule.Kind.hourly)
                    Text("Daily").tag(TaskSchedule.Kind.daily)
                    Text("Weekdays").tag(TaskSchedule.Kind.weekdays)
                }
                if task.schedule.kind == .once {
                    DatePicker("Date and time", selection: $task.schedule.date)
                } else if task.schedule.kind != .hourly {
                    HStack {
                        Stepper("Hour: \(task.schedule.hour)", value: $task.schedule.hour, in: 0...23)
                        Stepper("Minute: \(task.schedule.minute)", value: $task.schedule.minute, in: 0...59)
                    }
                }
                Text("Times use this device's timezone (\(TimeZone.current.identifier)).").font(.caption)
                Toggle("Enabled", isOn: $task.enabled)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pre-approved MCP tools").font(.headline)
                    Text("Choose each tool this task may call unattended. Tools outside this list fail the run.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button(discovering ? "Loading tools…" : "Load MCP tools") { discoverTools() }
                        .disabled(discovering || selectedAgents.allSatisfy(\.servers.isEmpty))
                    if let toolError { Text(toolError).font(.caption).foregroundStyle(.red) }
                    ForEach(tools, id: \.name) { tool in
                        Toggle(isOn: Binding(get: { task.preapprovedTools.contains(tool.name) }, set: { approved in
                            if approved { task.preapprovedTools.insert(tool.name) }
                            else { task.preapprovedTools.remove(tool.name) }
                        })) {
                            VStack(alignment: .leading) {
                                Text("\(tool.serverName) · \(tool.originalName)")
                                Text(tool.name).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    ForEach(task.preapprovedTools.filter { name in !tools.contains(where: { $0.name == name }) }.sorted(), id: \.self) { name in
                        HStack { Text(name).font(.caption); Spacer(); Button("Remove approval") { task.preapprovedTools.remove(name) } }
                    }
                }
                Text(selectedAgents.contains { $0.target == .network }
                     ? "Malibu network runs are billed to your saved buyer key."
                     : "This Mac runs are local work and never earnings.")
                    .font(.caption)
                Text("Each \(task.swarmID == nil ? "run" : "seat session") is limited to 50 rounds and 200 tool calls, and each round to the agent's max tokens (up to 2,048).").font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save(task) }.keyboardShortcut(.defaultAction)
                    .disabled(task.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || task.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 590)
        .onDisappear { stopDiscovery() }
    }

    private func stopDiscovery() {
        discoveryID = UUID(); discovery?.cancel(); discovery = nil
        discoveryClients.forEach { $0.stop() }; discoveryClients = []; discovering = false
    }

    private func discoverTools() {
        stopDiscovery()
        var servers: [MCPServerConfiguration] = []
        for server in selectedAgents.flatMap(\.servers) where !servers.contains(where: { $0.id == server.id }) {
            servers.append(server)
        }
        let token = discoveryID
        discovering = true; toolError = nil
        discovery = Task {
            var found: [MCPTool] = []
            do {
                for configuration in servers {
                    try Task.checkCancellation()
                    let client = MCPClient(configuration: configuration)
                    discoveryClients.append(client)
                    found += try await client.start()
                    client.stop()
                }
                try Task.checkCancellation()
                guard discoveryID == token else { return }
                tools = found
            } catch {
                guard discoveryID == token else { return }
                toolError = "The MCP tools could not be loaded. Check the agent's server settings."
            }
            guard discoveryID == token else { return }
            discoveryClients.forEach { $0.stop() }; discoveryClients = []; discovering = false; discovery = nil
        }
    }
}
