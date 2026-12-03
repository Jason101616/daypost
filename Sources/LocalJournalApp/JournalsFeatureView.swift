import Foundation
import LocalJournalCore
import SwiftUI

/// Switches the journal the list, calendar, media, map, search, and On This
/// Day show (issue #8).
struct JournalSwitcherMenu<Label: View>: View {
    @Environment(JournalAppModel.self) private var model
    var onManageJournals: () -> Void
    @ViewBuilder var label: () -> Label

    var body: some View {
        Menu {
            Button {
                model.selectJournalScope(.all)
            } label: {
                if model.journalScope == .all {
                    SwiftUI.Label("All Journals", systemImage: "checkmark")
                } else {
                    Text("All Journals")
                }
            }
            .accessibilityIdentifier("journal-scope-all")

            ForEach(model.activeJournals) { journal in
                Button {
                    model.selectJournalScope(.journal(journal.id))
                } label: {
                    if model.journalScope == .journal(journal.id) {
                        SwiftUI.Label(journal.name, systemImage: "checkmark")
                    } else {
                        Text(journal.name)
                    }
                }
                .accessibilityIdentifier("journal-scope-\(journal.id)")
            }

            Divider()

            Button(action: onManageJournals) {
                SwiftUI.Label("Manage Journals…", systemImage: "books.vertical")
            }
            .accessibilityIdentifier("journal-manage")
        } label: {
            label()
        }
        .accessibilityLabel("Journals")
        .accessibilityValue(model.currentScopeJournal?.name ?? "All Journals")
        .accessibilityIdentifier("journal-switcher")
    }
}

/// Picks the journal a new entry is written to, or moves an entry.
struct JournalPickerMenu: View {
    @Environment(JournalAppModel.self) private var model
    var title: String
    var selectedJournalID: String
    var accessibilityIdentifier: String
    var onSelect: (String) -> Void

    var body: some View {
        Menu {
            ForEach(model.activeJournals) { journal in
                Button {
                    onSelect(journal.id)
                } label: {
                    if journal.id == selectedJournalID {
                        Label(journal.name, systemImage: "checkmark")
                    } else {
                        Text(journal.name)
                    }
                }
                .accessibilityIdentifier("\(accessibilityIdentifier)-\(journal.id)")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "book.closed")
                Text(title)
                    .foregroundStyle(.secondary)
                Text(model.activeJournals.first { $0.id == selectedJournalID }?.name
                    ?? JournalLibrary.defaultJournalName)
                    .fontWeight(.semibold)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
            }
        }
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// Create, rename, and delete journals; each row answers whether that
/// journal is safe in iCloud.
struct JournalsManagerSheet: View {
    @Environment(JournalAppModel.self) private var model
    var onDone: () -> Void

    @State private var newJournalName = ""
    @State private var isCreating = false
    @State private var renaming: JournalBook?
    @State private var renameText = ""
    @State private var deleting: JournalBook?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.activeJournals) { journal in
                        row(journal)
                    }
                } footer: {
                    Text("Entries without a journal belong to \(model.activeJournals.first?.name ?? JournalLibrary.defaultJournalName). Photo and video originals stay in Photos.")
                }

                Section {
                    Button {
                        newJournalName = ""
                        isCreating = true
                    } label: {
                        Label("New Journal", systemImage: "plus")
                    }
                    .accessibilityIdentifier("journals-new-button")
                }
            }
            .navigationTitle("Journals")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                        .accessibilityIdentifier("journals-done-button")
                }
            }
            .alert("New Journal", isPresented: $isCreating) {
                TextField("Name", text: $newJournalName)
                    .accessibilityIdentifier("journal-name-field")
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = newJournalName
                    Task { await model.createJournal(named: name) }
                }
                .accessibilityIdentifier("journal-create-confirm")
            } message: {
                Text("For example, a trip or a project.")
            }
            .alert(
                "Rename Journal",
                isPresented: Binding(
                    get: { renaming != nil },
                    set: { if !$0 { renaming = nil } }
                ),
                presenting: renaming
            ) { journal in
                TextField("Name", text: $renameText)
                    .accessibilityIdentifier("journal-rename-field")
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let name = renameText
                    Task { await model.renameJournal(id: journal.id, to: name) }
                }
                .accessibilityIdentifier("journal-rename-confirm")
            }
            .confirmationDialog(
                deleting.map { "Delete “\($0.name)”?" } ?? "",
                isPresented: Binding(
                    get: { deleting != nil },
                    set: { if !$0 { deleting = nil } }
                ),
                titleVisibility: .visible,
                presenting: deleting
            ) { journal in
                Button("Delete Journal and Its Entries", role: .destructive) {
                    deleting = nil
                    isWorking = true
                    Task {
                        await model.deleteJournal(id: journal.id)
                        isWorking = false
                    }
                }
                .accessibilityIdentifier("journal-delete-confirm")
                Button("Cancel", role: .cancel) {
                    deleting = nil
                }
            } message: { journal in
                Text(deleteMessage(for: journal))
            }
            .overlay {
                if isWorking {
                    ProgressView()
                }
            }
        }
        .userNoticeOverlay(model)
        .accessibilityIdentifier("journals-manager-sheet")
    }

    private func row(_ journal: JournalBook) -> some View {
        let count = model.entryCount(inJournal: journal.id)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(journal.name)
                    .font(.body.weight(.semibold))
                Text(count == 1 ? "1 entry" : "\(count) entries")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            JournalSafetyStatusButton(
                scope: .journal(journal.id),
                accessibilityIdentifier: "journals-safety-\(journal.id)"
            )
            Menu {
                Button {
                    renameText = journal.name
                    renaming = journal
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .accessibilityIdentifier("journals-rename-\(journal.id)")
                if !journal.isDefault {
                    Button(role: .destructive) {
                        deleting = journal
                    } label: {
                        Label("Delete…", systemImage: "trash")
                    }
                    .disabled(!model.canDeleteJournals)
                    .accessibilityIdentifier("journals-delete-\(journal.id)")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 20))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("Actions for \(journal.name)")
            .accessibilityIdentifier("journals-actions-\(journal.id)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("journals-row-\(journal.id)")
    }

    private func deleteMessage(for journal: JournalBook) -> String {
        let count = model.entryCount(inJournal: journal.id)
        let entries = count == 1 ? "its 1 entry" : "all \(count) of its entries"
        let syncSentence: String
        switch model.journalSafetyStatus.reason {
        case .iCloudNotUsed, .iCloudUnavailable:
            syncSentence = "iCloud isn't syncing this journal right now, so the change stays on this \(JournalSafetyPresentation.deviceName)."
        default:
            syncSentence = "Because your journal syncs with iCloud, the change also reaches your other devices."
        }
        return "This deletes “\(journal.name)” and moves \(entries) to Trash, where you can still restore them. \(syncSentence) Photo and video originals in Photos are never deleted."
    }
}
