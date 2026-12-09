// Sub agents in the Assistant. Adapted from OpenMinis's AgentCallbackCellView,
// HelperSheet and SubAgentsManagementView (GPL-3.0,
// https://github.com/OpenMinis/OpenMinis): the card a finished sub agent's
// result arrives as, the list of this chat's runs with each one's own
// transcript, and Me › Assistant › Sub Agents to name agents, describe when to
// use them, give them standing instructions and pin a model.
import LocalJournalCore
import SwiftUI

struct AssistantCallbackCard: View {
    let callback: AgentCallback
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: callback.kind == .scheduled ? "clock" : callback.status == "done" ? "person.2.fill" : "exclamationmark.triangle")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(callback.title).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(subtitle)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("assistant-callback")
            if expanded {
                AssistantMarkdownView(callback.body)
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    /// Upstream's card line: a scheduled firing says which run it is and
    /// when the task fires next, or that it is done.
    private var subtitle: String {
        guard callback.kind == .scheduled else {
            return [callback.agent, AssistantSubAgentCopy.status(callback.status), callback.elapsed].compactMap { $0 }.joined(separator: " · ")
        }
        var parts = [String(localized: "Scheduled task")]
        if let fire = callback.fireIndex { parts.append(String(localized: "run \(fire)")) }
        if let next = callback.nextFireAt.flatMap({ try? Date($0, strategy: .iso8601) }) {
            parts.append(String(localized: "next \(next.formatted(date: .abbreviated, time: .shortened))"))
        } else if callback.fireIndex != nil {
            parts.append(String(localized: "last run"))
        }
        return parts.joined(separator: " · ")
    }
}

enum AssistantSubAgentCopy {
    static func status(_ raw: String) -> String {
        switch raw {
        case "queued": "Queued"
        case "running": "Running"
        case "done": "Finished"
        case "cancelled": "Cancelled"
        case "timeout": "Out of time"
        case "failed": "Failed"
        default: raw
        }
    }
}

struct AssistantSubAgentJobsView: View {
    let runner: SubAgentRunner
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            List(runner.jobs.reversed()) { job in
                NavigationLink {
                    AssistantSubAgentJobView(job: job, runner: runner)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.title).lineLimit(1)
                        Text("\(job.agent) · \(job.model) · \(AssistantSubAgentCopy.status(job.status.rawValue))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Sub Agents")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
            }
        }
    }
}

private struct AssistantSubAgentJobView: View {
    let job: SubAgentJob
    let runner: SubAgentRunner

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(job.child.conversation.messages.filter { $0.role != .tool }) { message in
                    AssistantMessageRow(message: message)
                }
                if job.status == .running { ProgressView().controlSize(.small) }
            }
            .padding()
        }
        .navigationTitle(job.title)
        .toolbar {
            if job.isActive {
                ToolbarItem(placement: .primaryAction) {
                    Button("Stop", role: .destructive) { runner.cancel(job) }
                }
            }
        }
    }
}

// MARK: - Settings

struct AssistantSubAgentsView: View {
    private var store: SubAgentRosterStore { AssistantHub.shared.subAgents }
    @State private var enabled = AssistantHub.shared.preferences.subAgentsEnabled
    @State private var editing: SubAgentDefinition?

    var body: some View {
        Form {
            Section {
                Toggle("Let the Assistant use sub agents", isOn: $enabled)
                    .onChange(of: enabled) { _, on in AssistantHub.shared.preferences.subAgentsEnabled = on }
                    .accessibilityIdentifier("subagents-enabled")
            } footer: {
                Text("A sub agent works on one task in its own conversation and reports back. It can only read the kinds of data the chat already asked you for, never saves or sends anything, and each run is another request to your AI provider.")
            }
            Section("Agents") {
                ForEach(store.agents) { agent in
                    Button {
                        editing = agent
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name).foregroundStyle(.primary)
                            Text(agent.model.map { "Model: \($0)" } ?? "Model: Auto").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("subagent-\(agent.name)")
                }
                .onDelete { offsets in
                    for index in offsets { store.delete(store.agents[index].id) }
                }
                if store.canAdd {
                    Button("Add Sub Agent") { editing = SubAgentDefinition(name: "", description: "") }
                        .accessibilityIdentifier("subagent-add")
                }
            }
        }
        .navigationTitle("Sub Agents")
        .sheet(item: $editing) { agent in
            AssistantSubAgentEditor(agent: agent) { editing = nil }
        }
    }
}

private struct AssistantSubAgentEditor: View {
    @State var agent: SubAgentDefinition
    var onDone: () -> Void
    @State private var model = ""
    @State private var error: String?

    init(agent: SubAgentDefinition, onDone: @escaping () -> Void) {
        _agent = State(initialValue: agent)
        _model = State(initialValue: agent.model ?? "")
        self.onDone = onDone
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $agent.name).accessibilityIdentifier("subagent-name")
                } footer: {
                    Text("\(agent.name.count) / \(SubAgentLimits.nameMaxLength)")
                }
                Section {
                    TextField("When to use it", text: $agent.description, axis: .vertical)
                        .lineLimit(2...5)
                        .accessibilityIdentifier("subagent-description")
                } header: {
                    Text("Description")
                } footer: {
                    Text("The Assistant reads this to decide what to hand over. \(agent.description.count) / \(SubAgentLimits.descriptionMaxLength)")
                }
                Section {
                    TextEditor(text: $agent.instructions).frame(minHeight: 100)
                } header: {
                    Text("Instructions")
                } footer: {
                    Text("Given to this agent on every task.")
                }
                Section {
                    TextField("Model", text: $model, prompt: Text("Auto"))
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("subagent-model")
                } footer: {
                    Text("Empty: the Assistant chooses between your chat model and your helper model. A model id runs this agent on that model of your provider.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(agent.isBuiltIn ? "General Sub Agent" : (agent.name.isEmpty ? "New Sub Agent" : agent.name))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var saved = agent
                        saved.model = model
                        if AssistantHub.shared.subAgents.save(saved) { onDone() } else { error = "Another agent has that name, or there are already \(SubAgentLimits.maxCount)." }
                    }
                    .disabled(agent.name.trimmingCharacters(in: .whitespaces).isEmpty || agent.description.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("subagent-save")
                }
            }
        }
    }
}
