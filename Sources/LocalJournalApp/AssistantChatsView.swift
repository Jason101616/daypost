// Written for Daypost, after OpenMinis's chat list
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): every past chat,
// pinned ones first, then folders, then the rest; search over titles, what
// was said and the tools' inputs and outputs; swipe to pin or delete; move
// to a folder, rename, and folders of their own to rename, pin or dissolve.
import SwiftUI
import LocalJournalCore

struct AssistantChatsView: View {
    let model: JournalAppModel
    var onOpen: () -> Void

    @State private var chats: [AssistantStore.Summary] = []
    @State private var query = ""
    @State private var results: [AssistantChatSearch.Result] = []
    @State private var renamingChat: AssistantStore.Summary?
    @State private var renamingFolder: AssistantFolder?
    @State private var makingFolderFor: UUID??
    @State private var newName = ""
    private var hub: AssistantHub { AssistantHub.shared }

    var body: some View {
        List {
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                searchResults
            } else {
                lists
            }
        }
        .navigationTitle("Chats")
        .searchable(text: $query, prompt: "Search chats")
        .onChange(of: query) { _, text in search(text) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newName = ""
                    makingFolderFor = .some(nil)
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("chats-new-folder")
            }
        }
        .task {
            reload()
            await AssistantChatSyncBootstrap.syncNow()
            reload()
        }
        .alert("Rename Chat", isPresented: Binding(get: { renamingChat != nil }, set: { if !$0 { renamingChat = nil } })) {
            TextField("Title", text: $newName).accessibilityIdentifier("chats-rename-field")
            Button("Rename") {
                let title = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let id = renamingChat?.id, !title.isEmpty {
                    hub.organize(id) { $0.title = String(title.prefix(80)); $0.titleSource = "user" }
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Folder", isPresented: Binding(get: { renamingFolder != nil }, set: { if !$0 { renamingFolder = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let id = renamingFolder?.id { hub.folders.rename(id, to: newName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Folder names are unique.")
        }
        .alert("New Folder", isPresented: Binding(get: { makingFolderFor != nil }, set: { if !$0 { makingFolderFor = nil } })) {
            TextField("Name", text: $newName).accessibilityIdentifier("chats-folder-name")
            Button("Create") {
                if let folder = hub.folders.create(newName), case .some(.some(let chat)) = makingFolderFor {
                    hub.organize(chat) { $0.folderID = folder.id }
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Lists

    @ViewBuilder private var lists: some View {
        let folderIDs = Set(hub.folders.folders.map(\.id))
        let pinned = chats.filter { $0.pinnedAt != nil }.sorted { $0.pinnedAt! > $1.pinnedAt! }
        let unpinned = chats.filter { $0.pinnedAt == nil }
        if chats.isEmpty && hub.folders.folders.isEmpty {
            Text("No chats yet.").foregroundStyle(.secondary).accessibilityIdentifier("chats-empty")
        }
        if !pinned.isEmpty {
            Section("Pinned") { ForEach(pinned) { row($0) } }
        }
        ForEach(hub.folders.sorted) { folder in
            Section {
                let inFolder = unpinned.filter { $0.folderID == folder.id }
                if inFolder.isEmpty {
                    Text("Empty").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(inFolder) { row($0) }
            } header: {
                folderHeader(folder)
            }
        }
        let loose = unpinned.filter { $0.folderID.map { !folderIDs.contains($0) } ?? true }
        if !loose.isEmpty {
            Section(hub.folders.folders.isEmpty ? "" : "Chats") { ForEach(loose) { row($0) } }
        }
    }

    private func folderHeader(_ folder: AssistantFolder) -> some View {
        HStack {
            Label(folder.name, systemImage: folder.isPinned ? "pin.fill" : "folder")
            Spacer()
            Menu {
                Button("Rename…") {
                    newName = folder.name
                    renamingFolder = folder
                }
                Button(folder.isPinned ? "Unpin" : "Pin") { hub.folders.togglePin(folder.id) }
                Button("Remove Folder", role: .destructive) {
                    hub.dissolve(folder.id)
                    reload()
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("Folder options")
            .accessibilityIdentifier("folder-menu-\(folder.name)")
        }
    }

    private func row(_ chat: AssistantStore.Summary) -> some View {
        Button {
            open(chat.id)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: AssistantChatsView.icon(chat.category))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if DaypostLock.shared.hasLock(chat.id), DaypostLock.shared.chatLockEnabled {
                            Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(chat.title.isEmpty ? "Untitled" : chat.title).lineLimit(1)
                    }
                    if !chat.preview.isEmpty, !(DaypostLock.shared.hasLock(chat.id) && DaypostLock.shared.chatLockEnabled) {
                        Text(chat.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text(chat.updatedAt, format: .relative(presentation: .named)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("chat-row-\(chat.title)")
        .swipeActions(edge: .leading) {
            Button(chat.pinnedAt == nil ? "Pin" : "Unpin", systemImage: chat.pinnedAt == nil ? "pin" : "pin.slash") {
                hub.organize(chat.id) { $0.pinnedAt = $0.pinnedAt == nil ? Date() : nil }
                reload()
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing) {
            Button("Delete", systemImage: "trash", role: .destructive) {
                hub.delete(chat.id)
                reload()
            }
        }
        .contextMenu {
            Button(chat.pinnedAt == nil ? "Pin" : "Unpin", systemImage: "pin") {
                hub.organize(chat.id) { $0.pinnedAt = $0.pinnedAt == nil ? Date() : nil }
                reload()
            }
            Menu("Move to Folder", systemImage: "folder") {
                ForEach(hub.folders.sorted) { folder in
                    Button(folder.name) {
                        hub.organize(chat.id) { $0.folderID = folder.id }
                        reload()
                    }
                    .disabled(chat.folderID == folder.id)
                }
                Button("New Folder…", systemImage: "folder.badge.plus") {
                    newName = ""
                    makingFolderFor = .some(chat.id)
                }
                if chat.folderID != nil {
                    Button("Remove from Folder") {
                        hub.organize(chat.id) { $0.folderID = nil }
                        reload()
                    }
                }
            }
            Button("Rename…", systemImage: "pencil") {
                newName = chat.title
                renamingChat = chat
            }
            Button("Duplicate", systemImage: "plus.square.on.square") {
                hub.duplicate(chat.id)
                reload()
            }
            #if os(iOS)
            if DaypostLock.shared.chatLockEnabled {
                if DaypostLock.shared.hasLock(chat.id) {
                    Button("Remove Lock", systemImage: "lock.open") { Task { await DaypostLock.shared.removeLock(chat.id) } }
                } else {
                    Button("Lock", systemImage: "lock") { DaypostLock.shared.lock(chat.id) }
                }
            }
            #endif
            Button("Delete", systemImage: "trash", role: .destructive) {
                hub.delete(chat.id)
                reload()
            }
        }
    }

    // MARK: - Search

    @ViewBuilder private var searchResults: some View {
        if results.isEmpty {
            Text("No chats match.").foregroundStyle(.secondary).accessibilityIdentifier("chats-no-match")
        }
        ForEach(results) { result in
            Button {
                open(result.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(highlighted(result.title.isEmpty ? "Untitled" : result.title, result.terms)).lineLimit(1)
                    if let snippet = result.snippet, !(DaypostLock.shared.hasLock(result.id) && DaypostLock.shared.chatLockEnabled) {
                        Text(highlighted(snippet, result.terms)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text(result.updatedAt, format: .relative(presentation: .named)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("chat-result-\(result.title)")
        }
    }

    private func highlighted(_ text: String, _ terms: [String]) -> AttributedString {
        var attributed = AttributedString(text)
        for range in SearchKeywords.hitRanges(in: text, terms: terms) {
            if let lower = AttributedString.Index(range.lowerBound, within: attributed),
               let upper = AttributedString.Index(range.upperBound, within: attributed) {
                attributed[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
                attributed[lower..<upper].foregroundColor = .accentColor
            }
        }
        return attributed
    }

    private func search(_ text: String) {
        results = AssistantChatSearch.search(hub.store.loadAll(), query: text)
    }

    // MARK: -

    private func reload() {
        chats = hub.store.list()
        if !query.isEmpty { search(query) }
    }

    private func open(_ id: UUID) {
        Task {
            // A locked chat asks for Face ID first (upstream's session lock).
            guard await DaypostLock.shared.unlock(id) else { return }
            hub.resume(id, model: model)
            onOpen()
        }
    }

    /// An icon for the helper's task category (`AssistantTitler.categories`).
    static func icon(_ category: String?) -> String {
        switch category {
        case "code": return "chevron.left.forwardslash.chevron.right"
        case "writing": return "pencil.line"
        case "research": return "magnifyingglass"
        case "analysis": return "chart.bar"
        case "creative": return "paintpalette"
        case "chat": return "bubble.left.and.bubble.right"
        case "math": return "function"
        case "translation": return "character.book.closed"
        case "health": return "heart"
        case "finance": return "dollarsign.circle"
        case "travel": return "airplane"
        case "education": return "graduationcap"
        case "design": return "paintbrush"
        case "productivity": return "checklist"
        case "support": return "questionmark.circle"
        default: return "bubble.left"
        }
    }
}
