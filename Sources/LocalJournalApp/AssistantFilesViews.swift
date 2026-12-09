// Written for Daypost, after OpenMinis's workspace browser
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): the files the Assistant
// keeps with file_write / file_edit, which the user can open, share and
// delete, and whether saving them asks first.
import SwiftUI
import UniformTypeIdentifiers
import LocalJournalCore

struct AssistantFilesView: View {
    var path = "/"
    @State private var entries: [AssistantWorkspace.Entry] = []
    @State private var asks = AssistantHub.shared.preferences.filesAsk
    private var workspace: AssistantWorkspace { AssistantHub.shared.workspace }

    var body: some View {
        List {
            if path == "/" {
                Section {
                    Toggle("Ask before the Assistant saves files", isOn: $asks)
                        .onChange(of: asks) { _, on in AssistantHub.shared.preferences.filesAsk = on }
                        .accessibilityIdentifier("files-ask")
                } footer: {
                    Text("The Assistant keeps notes, drafts and data it makes in its own folder on this device. Nothing here is part of your journal; deleting a file always asks.")
                }
                AssistantMountsSection(onChange: reload)
                AssistantWebAppsSection()
            }
            Section {
                if entries.isEmpty {
                    Text("No files yet.").foregroundStyle(.secondary)
                        .accessibilityIdentifier("files-empty")
                }
                ForEach(entries) { entry in
                    NavigationLink {
                        if entry.isDirectory {
                            AssistantFilesView(path: entry.path)
                        } else {
                            AssistantFileView(entry: entry)
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file) + " · " + entry.modified.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: entry.isDirectory ? "folder"
                                  : MediaPlayerTool.videoExtensions.contains((entry.name as NSString).pathExtension.lowercased()) ? "film"
                                  : MediaPlayerTool.audioExtensions.contains((entry.name as NSString).pathExtension.lowercased()) ? "waveform" : "doc.text")
                        }
                    }
                    .accessibilityIdentifier("file-\(entry.name)")
                }
                .onDelete { offsets in
                    for index in offsets { try? workspace.delete(entries[index].path) }
                    reload()
                }
            }
        }
        .navigationTitle(path == "/" ? "Files" : (path as NSString).lastPathComponent)
        .onAppear(perform: reload)
        .refreshable { reload() }
    }

    private func reload() { entries = workspace.list(path) ?? [] }
}

private struct AssistantFileView: View {
    let entry: AssistantWorkspace.Entry
    @State private var savingWebApp = false
    private var url: URL? { AssistantHub.shared.workspace.resolve(entry.path) }

    var body: some View {
        if let url, AssistantMediaPlayback.isMedia(url) {
            AssistantInlineMediaView(url: url)
                .navigationTitle(entry.name)
                .toolbar { ToolbarItem { ShareLink(item: url).accessibilityIdentifier("file-share") } }
        } else {
            textBody
        }
    }

    private var textBody: some View {
        ScrollView {
            if let url, let text = try? String(contentsOf: url, encoding: .utf8) {
                Group {
                    if url.pathExtension.lowercased() == "md" {
                        AssistantMarkdownView(text)
                    } else {
                        Text(text).font(.callout.monospaced())
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            } else {
                Text("This file isn't text.").foregroundStyle(.secondary).padding()
            }
        }
        .navigationTitle(entry.name)
        .toolbar {
            if let url {
                if AssistantWebApp.isHTML(entry.path) {
                    ToolbarItem {
                        Button("Save as Web App", systemImage: "app.badge.checkmark") { savingWebApp = true }
                            .accessibilityIdentifier("file-save-webapp")
                    }
                }
                ToolbarItem { ShareLink(item: url).accessibilityIdentifier("file-share") }
            }
        }
        .sheet(isPresented: $savingWebApp) {
            if let url { AssistantSaveWebAppSheet(path: entry.path, url: url) { savingWebApp = false } }
        }
    }
}

/// Folders the user added (OpenMinis's mounted folders): the Assistant sees
/// them at /mounts/<name>. Reading asks once per chat; changes ask each time.
private struct AssistantMountsSection: View {
    var onChange: () -> Void
    @State private var entries = AssistantHub.shared.mounts.entries
    @State private var picking = false
    @State private var problem: String?
    private var store: AssistantMountStore { AssistantHub.shared.mounts }

    var body: some View {
        Section {
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("/mounts/\(entry.name)")
                            Text(store.resolve(entry) == nil ? String(localized: "Can't open this folder. Remove it and add it again.") : entry.sourceDisplayName)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "folder.badge.person.crop")
                    }
                    Toggle("Allow changes", isOn: Binding(
                        get: { entry.effectiveWritable },
                        set: { store.setAllowWrite(entry.id, $0); reload() }
                    ))
                    .disabled(!entry.isWritable)
                    .font(.subheadline)
                    .accessibilityIdentifier("mount-write-\(entry.name)")
                }
                .accessibilityIdentifier("mount-\(entry.name)")
            }
            .onDelete { offsets in
                for index in offsets { store.remove(entries[index].id) }
                reload()
            }
            if entries.count < AssistantMountStore.maxCount {
                Button("Add a Folder…", systemImage: "folder.badge.plus") { picking = true }
                    .accessibilityIdentifier("mount-add")
            }
        } header: {
            Text("Your Folders")
        } footer: {
            Text("The Assistant can use folders you add, at /mounts. The first time a chat reads one it asks you, and what it reads is sent to the AI provider you set up. Every change asks first. Removing a folder here only takes away access; its files stay.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard case let .success(url) = result else { return }
            do {
                try store.add(url, name: Self.freeName(url.lastPathComponent, store: store), allowWrite: true)
            } catch {
                problem = String(localized: "Couldn't add this folder.")
            }
            reload()
        }
        .alert(problem ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func reload() {
        entries = store.entries
        onChange()
    }

    /// The folder's own name, or "Name 2", "Name 3"… when taken.
    static func freeName(_ base: String, store: AssistantMountStore) -> String {
        let cleaned = base.replacingOccurrences(of: "/", with: "-")
        let start = AssistantMountEntry.isValidName(cleaned) ? cleaned : "Folder"
        var name = start
        var number = 2
        while !store.isNameAvailable(name) {
            name = "\(start) \(number)"
            number += 1
        }
        return name
    }
}
