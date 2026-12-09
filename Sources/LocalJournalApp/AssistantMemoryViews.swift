// Me › AI › Assistant › Soul and › Memory. Adapted from OpenMinis's
// SoulSettingsView and MemoryManagementView (GPL-3.0,
// https://github.com/OpenMinis/OpenMinis): SOUL.md's name, icon, style and
// personality with the 2000-word limit and Restore Default; GLOBAL.md written
// by the user; the Assistant's daily logs to read, edit or delete.
import LocalJournalCore
import SwiftUI

struct AssistantSoulView: View {
    private var soul: AssistantSoul { AssistantHub.shared.soul }
    @State private var name = ""
    @State private var icon = ""
    @State private var style = ""
    @State private var personality = ""
    @State private var lang = "auto"
    @State private var error: String?
    @State private var saved = false
    @State private var confirmingRestore = false

    private var check: SoulBodyLimitCheck { AssistantSoul.isOverLimit(personality) }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text(SoulMetadata.default.name))
                    .accessibilityIdentifier("soul-name")
                TextField("Icon (an emoji)", text: $icon, prompt: Text("✨"))
                    .accessibilityIdentifier("soul-icon")
            } footer: {
                Text("What the Assistant calls itself in chats.")
            }

            Section {
                TextField("Style", text: $style, prompt: Text("e.g. concise, warm, no Markdown"), axis: .vertical)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("soul-style")
            } header: {
                Text("Response style")
            } footer: {
                Text("Applied to every reply unless you ask otherwise in a chat.")
            }

            Section {
                TextEditor(text: $personality)
                    .frame(minHeight: 160)
                    .accessibilityIdentifier("soul-personality")
            } header: {
                Text("Personality")
            } footer: {
                switch check {
                case .ok:
                    Text("\(AssistantSoul.tokenCount(personality)) / \(AssistantSoul.bodyTokenLimit) words. Character and voice, sent to your AI provider at the start of each chat.")
                case let .overLimit(count, cap):
                    Text("\(count) / \(cap) words: too long to save.").foregroundStyle(.red)
                }
            }

            Section {
                Button("Save") { save() }
                    .disabled(check.isOverLimit)
                    .accessibilityIdentifier("soul-save")
                if saved { Text("Saved. New chats use it.").foregroundStyle(.secondary).accessibilityIdentifier("soul-saved") }
                if let error { Text(error).foregroundStyle(.red) }
                Button("Restore Default", role: .destructive) { confirmingRestore = true }
            }
        }
        .navigationTitle("Soul")
        .onAppear(perform: load)
        .confirmationDialog("Restore the default Soul?", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("Restore Default", role: .destructive) {
                try? soul.restoreDefault()
                AssistantHub.shared.soulChanged()
                load()
            }
        }
    }

    private func load() {
        let file = soul.load() ?? SoulMDParser.parse(AssistantSoul.defaultContent)
        name = file.metadata.name
        icon = file.metadata.icon
        style = file.metadata.style
        lang = file.metadata.lang
        personality = file.body
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = SoulFile(
            metadata: SoulMetadata(
                name: trimmedName.isEmpty ? SoulMetadata.default.name : trimmedName,
                style: style.trimmingCharacters(in: .whitespacesAndNewlines),
                lang: lang,
                icon: String(icon.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4))
            ),
            body: personality
        )
        do {
            try soul.save(file)
            AssistantHub.shared.soulChanged()
            error = nil
            saved = true
        } catch {
            self.error = error.localizedDescription
            saved = false
        }
    }
}

struct AssistantMemoryView: View {
    private var memory: AssistantMemory { AssistantHub.shared.memory }
    private var preferences: AssistantPreferences { AssistantHub.shared.preferences }
    @State private var global = ""
    @State private var globalSaved = false
    @State private var files: [URL] = []
    @State private var asks = AssistantHub.shared.preferences.memoryAsks
    @State private var confirmingDelete = false

    var body: some View {
        Form {
            Section {
                Toggle("Ask before saving memories", isOn: $asks)
                    .onChange(of: asks) { _, on in preferences.memoryAsks = on }
                    .accessibilityIdentifier("memory-asks")
            } footer: {
                Text("Turn on \"Memory\" above to let the Assistant read these notes and save new ones. They are put at the start of each chat and sent to your own AI provider.")
            }

            Section {
                TextEditor(text: $global)
                    .frame(minHeight: 120)
                    .accessibilityIdentifier("memory-global")
                Button(globalSaved ? "Saved" : "Save") {
                    try? memory.saveGlobal(global)
                    globalSaved = true
                }
                .accessibilityIdentifier("memory-global-save")
            } header: {
                Text("Global memory")
            } footer: {
                Text("Things the Assistant should always know about you. Only you edit this; the Assistant reads it.")
            }

            Section("Daily logs") {
                if files.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(files, id: \.self) { url in
                    NavigationLink {
                        AssistantMemoryFileView(url: url)
                    } label: {
                        Text(url.deletingPathExtension().lastPathComponent).monospacedDigit()
                    }
                    .accessibilityIdentifier("memory-file-\(url.deletingPathExtension().lastPathComponent)")
                }
                .onDelete { offsets in
                    for index in offsets { try? memory.delete(files[index]) }
                    reload()
                }
            }

            if !files.isEmpty || !global.isEmpty {
                Section {
                    Button("Delete All Memories", role: .destructive) { confirmingDelete = true }
                }
            }
        }
        .navigationTitle("Memory")
        .onAppear {
            global = memory.global()
            reload()
        }
        .onChange(of: global) { globalSaved = false }
        .confirmationDialog("Delete all of the Assistant's memories?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                try? memory.deleteAll()
                global = ""
                reload()
            }
        } message: {
            Text("Global memory and every daily log are removed from this device.")
        }
    }

    private func reload() { files = memory.dailyFiles() }
}

private struct AssistantMemoryFileView: View {
    let url: URL
    private var memory: AssistantMemory { AssistantHub.shared.memory }
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saved = false

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .font(.callout.monospaced())
                    .frame(minHeight: 300)
                    .accessibilityIdentifier("memory-file-text")
            }
            Section {
                Button(saved ? "Saved" : "Save") {
                    try? memory.save(text, to: url)
                    saved = true
                }
                Button("Delete Log", role: .destructive) {
                    try? memory.delete(url)
                    dismiss()
                }
            }
        }
        .navigationTitle(url.deletingPathExtension().lastPathComponent)
        .onAppear { text = memory.read(url) }
        .onChange(of: text) { saved = false }
    }
}
