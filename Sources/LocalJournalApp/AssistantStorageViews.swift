// Me › Assistant › Storage, after OpenMinis's StorageManagementView (GPL-3.0,
// commit 1a71df0): what the Assistant keeps on this device by kind, upstream's
// cache clearing and orphan cleanup, and each chat with its files, to clear
// or delete. The journal's storage is not part of this screen.
import LocalJournalCore
import SwiftUI

struct AssistantStorageView: View {
    private let hub = AssistantHub.shared
    @State private var usage: AssistantStorage.Usage?
    @State private var chats: [AssistantStorage.ChatUsage] = []
    @State private var orphans = AssistantStorage.Orphans.none
    @State private var pending: Pending?
    @State private var confirmingCaches = false
    @State private var confirmingOrphans = false

    struct Pending: Identifiable {
        enum Action { case clearFiles, delete }
        let id = UUID()
        let action: Action
        let chat: AssistantStorage.ChatUsage
    }

    private static var caches: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0] }

    static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var body: some View {
        Form {
            Section {
                if let usage {
                    ForEach(AssistantBackup.Category.allCases) { category in
                        LabeledContent(category.title, value: Self.format(usage.categories[category] ?? 0))
                    }
                    LabeledContent("Model Lists", value: Self.format(usage.caches))
                    LabeledContent("Total", value: Self.format(usage.total))
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("assistant-storage-total")
                } else {
                    ProgressView()
                }
            } header: {
                Text("Overview")
            } footer: {
                Text("What the Assistant keeps on this device. Your journal's own storage is not counted here.")
            }

            Section {
                Button("Clear Model Lists", role: .destructive) { confirmingCaches = true }
                    .disabled((usage?.caches ?? 0) == 0)
                    .accessibilityIdentifier("assistant-storage-clear-caches")
                if !orphans.folders.isEmpty {
                    Button("Clean Up \(Self.format(orphans.bytes)) Left by Deleted Chats", role: .destructive) { confirmingOrphans = true }
                        .accessibilityIdentifier("assistant-storage-orphans")
                }
            } footer: {
                Text("Model lists are fetched again when needed. Files left by deleted chats are tool output that no chat can reach. Chats, files, skills and memory are not affected.")
            }

            Section("Chats") {
                if chats.isEmpty { Text("No chats yet.").foregroundStyle(.secondary) }
                ForEach(chats) { chat in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chat.title.isEmpty ? "New Chat" : chat.title).lineLimit(1)
                        Text(chat.fileBytes > 0
                             ? "\(Self.format(chat.total)) · files \(Self.format(chat.fileBytes))"
                             : Self.format(chat.total))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { pending = .init(action: .delete, chat: chat) }
                        if chat.fileBytes > 0 {
                            Button("Clear Files") { pending = .init(action: .clearFiles, chat: chat) }.tint(.orange)
                        }
                    }
                    .contextMenu {
                        if chat.fileBytes > 0 {
                            Button("Clear Files", systemImage: "doc.badge.ellipsis") { pending = .init(action: .clearFiles, chat: chat) }
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { pending = .init(action: .delete, chat: chat) }
                    }
                }
            }
        }
        .navigationTitle("Storage")
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("Clear the model lists?", isPresented: $confirmingCaches, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                AssistantStorage.clearCaches(Self.caches)
                Task { await reload() }
            }
        }
        .confirmationDialog("Clean up \(Self.format(orphans.bytes))?", isPresented: $confirmingOrphans, titleVisibility: .visible) {
            Button("Clean Up", role: .destructive) {
                AssistantStorage.remove(orphans)
                Task { await reload() }
            }
        } message: {
            Text("This cannot be undone.")
        }
        .confirmationDialog(title(pending), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { item in
            Button(item.action == .delete ? "Delete" : "Clear Files", role: .destructive) { run(item) }
        } message: { item in
            Text(item.action == .delete
                 ? "The chat and \(Self.format(item.chat.fileBytes)) of its files will be deleted. This cannot be undone."
                 : "This deletes \(Self.format(item.chat.fileBytes)) of tool output the chat saved; the chat stays. This cannot be undone.")
        }
    }

    private func title(_ item: Pending?) -> String {
        item?.action == .delete ? String(localized: "Delete Chat?") : String(localized: "Clear Chat Files?")
    }

    private func run(_ item: Pending) {
        let id = item.chat.id
        Task {
            if DaypostLock.shared.chatLockEnabled, DaypostLock.shared.hasLock(id),
               !(await DaypostLock.shared.unlock(id)) { return }
            switch item.action {
            case .clearFiles: AssistantStorage.clearFiles(of: id, workspace: hub.workspace)
            case .delete: hub.delete(id)
            }
            await reload()
        }
    }

    private func reload() async {
        let root = AssistantHub.supportDirectory
        let caches = Self.caches
        let store = hub.store
        let workspace = hub.workspace
        let result = await Task.detached {
            (AssistantStorage.usage(root: root, caches: caches),
             AssistantStorage.chats(store: store, workspace: workspace),
             AssistantStorage.orphans(store: store, workspace: workspace))
        }.value
        usage = result.0
        chats = result.1
        orphans = result.2
    }
}
