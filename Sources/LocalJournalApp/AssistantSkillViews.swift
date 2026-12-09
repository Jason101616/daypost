// Written for Daypost, after OpenMinis's Skills screens
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): `SkillsManagementView`
// (the list with switches, import from a GitHub link or pasted SKILL.md, the
// skill's text, delete) and `SessionSkillsView` (which skills one chat may
// use). Adapted: no file picker or archive import, and the GitHub link is
// fetched and shown before anything is saved, as upstream's preflight.
import SwiftUI
import LocalJournalCore

struct AssistantSkillsView: View {
    private var store: AssistantSkillStore { AssistantHub.shared.skills }
    @State private var importing = false
    @State private var viewing: AssistantSkill?

    var body: some View {
        Form {
            Section {
                ForEach(store.skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { skill in
                    HStack {
                        Button {
                            viewing = skill
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.name).foregroundStyle(.primary)
                                Text(skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Toggle(skill.name, isOn: Binding(
                            get: { skill.isEnabled },
                            set: { store.setEnabled(skill.id, enabled: $0) }
                        ))
                        .labelsHidden()
                        .accessibilityIdentifier("skill-toggle-\(skill.id)")
                    }
                }
                .onDelete { offsets in
                    let sorted = store.skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    for index in offsets { store.delete(sorted[index].id) }
                }
                Button("Add Skill") { importing = true }
                    .accessibilityIdentifier("skill-add")
            } footer: {
                Text("A skill is a set of instructions in a SKILL.md file. The Assistant sees each switched-on skill's name and description, and reads the whole skill when a request needs it. Only add skills you trust: the Assistant follows them.")
            }
        }
        .navigationTitle("Skills")
        .sheet(isPresented: $importing) {
            AssistantSkillImportView { importing = false }
        }
        .sheet(item: $viewing) { skill in
            AssistantSkillDetailView(skill: skill) { viewing = nil }
        }
    }
}

private struct AssistantSkillImportView: View {
    var onDone: () -> Void
    enum Mode: String, CaseIterable { case link = "GitHub Link", paste = "Paste" }
    @State private var mode = Mode.link
    @State private var link = ""
    @State private var text = ""
    @State private var fetched: (name: String, id: String, content: String)?
    @State private var fetching = false
    @State private var error: String?
    private var store: AssistantSkillStore { AssistantHub.shared.skills }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Source", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("skill-import-mode")
                if mode == .link {
                    Section {
                        TextField("github.com/owner/repo/blob/main/skill", text: $link)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .accessibilityIdentifier("skill-import-link")
                        Button(fetching ? "Fetching…" : "Fetch") { fetch() }
                            .disabled(link.isEmpty || fetching)
                            .accessibilityIdentifier("skill-import-fetch")
                    } footer: {
                        Text("A link to a SKILL.md file, or to the folder that holds one. Only the SKILL.md is downloaded.")
                    }
                    if let fetched {
                        Section(store.find(fetched.id) == nil ? "Found" : "Found (replaces the skill with this name)") {
                            Text(fetched.name).font(.headline)
                            Text(fetched.content).font(.caption.monospaced()).lineLimit(12)
                        }
                    }
                } else {
                    Section {
                        TextEditor(text: $text)
                            .font(.callout.monospaced())
                            .frame(minHeight: 220)
                            .accessibilityIdentifier("skill-import-text")
                    } footer: {
                        Text("The whole SKILL.md: front matter with a name and a description, then the instructions.")
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
            }
            .navigationTitle("Add Skill")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(mode == .link ? fetched == nil : text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("skill-import-add")
                }
            }
            .onChange(of: link) { _, _ in fetched = nil }
        }
    }

    private func fetch() {
        fetching = true
        error = nil
        Task {
            do { fetched = try await store.preflightGitHubImport(urlString: link) } catch { self.error = error.localizedDescription }
            fetching = false
        }
    }

    private func add() {
        do {
            if mode == .link, let fetched {
                try store.importSkill(content: fetched.content, source: .url(link))
            } else {
                guard SkillMD.parse(skillMD: text).name != SkillMD.defaultSkillName else {
                    error = "Add front matter with a name and a description."
                    return
                }
                try store.importSkill(content: text, source: .file)
            }
            onDone()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct AssistantSkillDetailView: View {
    let skill: AssistantSkill
    var onDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(skill.description).foregroundStyle(.secondary)
                    Text(source).font(.caption).foregroundStyle(.secondary)
                    Divider()
                    AssistantMarkdownView(SkillMD.parse(skillMD: AssistantHub.shared.skills.content(skill.id) ?? "").body)
                        .textSelection(.enabled)
                }
                .padding()
            }
            .navigationTitle(skill.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
            }
        }
    }

    private var source: String {
        let kind: String
        switch skill.importSource {
        case .bundled: kind = "Built in"
        case .session: kind = "Written by the Assistant"
        case .file: kind = "Pasted"
        case .url(let url): kind = url
        }
        return "Version \(skill.version) · \(kind) · used \(Int(skill.useCount)) times"
    }
}

/// Which skills one chat may use (OpenMinis's SessionSkillsView).
struct AssistantChatSkillsView: View {
    let conversation: UUID
    var onDone: () -> Void
    @State private var revision = 0
    private var store: AssistantSkillStore { AssistantHub.shared.skills }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.skills) { skill in
                        Toggle(isOn: Binding(
                            get: { _ = revision; return store.isEnabled(skill.id, conversation: conversation) },
                            set: { store.setOverride(skill.id, conversation: conversation, enabled: $0); revision += 1 }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.name)
                                Text(skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .accessibilityIdentifier("chat-skill-\(skill.id)")
                    }
                } footer: {
                    Text("Only for this chat. Skills are switched on or off for every chat in Me › AI › Assistant › Skills.")
                }
            }
            .navigationTitle("Skills for This Chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
            }
        }
    }
}
