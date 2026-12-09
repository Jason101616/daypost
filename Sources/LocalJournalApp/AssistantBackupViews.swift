// Me › Assistant › Backup & Restore, after OpenMinis's BackupSettingsView and
// BackupRestoreView (GPL-3.0, commit 1a71df0): choose what goes in, an
// optional passphrase, then save the package wherever Files can (iCloud
// Drive, On My iPhone, a USB drive). Restore reads a package from Files,
// shows what it holds before asking for the passphrase, and merges.
import LocalJournalCore
import SwiftUI
import UniformTypeIdentifiers

struct AssistantBackupView: View {
    private let hub = AssistantHub.shared
    @State private var chosen = Set(AssistantBackup.Category.allCases)
    @State private var counts: [AssistantBackup.Category: AssistantBackup.Count] = [:]
    @State private var encrypts = false
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var working = false
    @State private var made: URL?
    @State private var saving = false
    @State private var picking = false
    @State private var restoring: PickedPackage?
    @State private var message: String?

    struct PickedPackage: Identifiable {
        let id = UUID()
        let url: URL
        let summary: AssistantBackup.Summary
    }

    private var passphraseProblem: String? {
        guard encrypts else { return nil }
        if passphrase.count < 8 { return "Use at least 8 characters." }
        if passphrase != confirmation { return "The passphrases don't match." }
        return nil
    }

    var body: some View {
        Form {
            Section {
                ForEach(AssistantBackup.Category.allCases) { category in
                    Toggle(isOn: Binding(
                        get: { chosen.contains(category) },
                        set: { if $0 { chosen.insert(category) } else { chosen.remove(category) } }
                    )) {
                        LabeledContent(category.title, value: Self.describe(counts[category]))
                    }
                    .accessibilityIdentifier("assistant-backup-\(category.rawValue)")
                }
            } header: {
                Text("Back Up")
            } footer: {
                Text("API keys, sign-ins and MCP passwords are not in a backup: they stay in iCloud Keychain, and a device without them shows \"Needs sign-in\". Your journal has its own export.")
            }

            Section {
                Toggle("Encrypt with a Passphrase", isOn: $encrypts)
                    .accessibilityIdentifier("assistant-backup-encrypt")
                if encrypts {
                    SecureField("Passphrase", text: $passphrase)
                        .accessibilityIdentifier("assistant-backup-passphrase")
                    SecureField("Passphrase Again", text: $confirmation)
                        .accessibilityIdentifier("assistant-backup-passphrase-again")
                }
                Button {
                    backUp()
                } label: {
                    HStack {
                        Text("Back Up Now")
                        if working { Spacer(); ProgressView() }
                    }
                }
                .disabled(working || chosen.isEmpty || passphraseProblem != nil)
                .accessibilityIdentifier("assistant-backup-now")
            } footer: {
                Text(passphraseProblem ?? (encrypts
                    ? "Without the passphrase this backup cannot be opened, by you or anyone else. Daypost does not keep it."
                    : "Anyone with the file can read it. Turn on encryption for a backup you keep in the cloud."))
            }

            Section {
                Button("Restore from a Backup…") { picking = true }
                    .disabled(working || hub.isAnswering)
                    .accessibilityIdentifier("assistant-restore")
            } footer: {
                Text(hub.isAnswering
                    ? "Wait for the Assistant to finish answering."
                    : "Restoring adds what is missing and never deletes. Anything changed here since the backup was made is kept.")
            }

            if let message {
                Section {
                    Text(message).accessibilityIdentifier("assistant-backup-message")
                }
            }
        }
        .navigationTitle("Backup & Restore")
        .task { await refreshCounts() }
        .fileMover(isPresented: $saving, file: made) { result in
            switch result {
            case .success: message = "Backup saved."
            case .failure(let error): message = error.localizedDescription
            }
            if let made { try? FileManager.default.removeItem(at: made.deletingLastPathComponent()) }
            made = nil
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            pick(result)
        }
        .sheet(item: $restoring) { picked in
            AssistantRestoreSheet(picked: picked) { report in
                restoring = nil
                if let report {
                    hub.didRestore(report)
                    message = "Restored: \(report.summary)."
                    Task { await refreshCounts() }
                }
                try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent())
            }
        }
    }

    static func describe(_ count: AssistantBackup.Count?) -> String {
        guard let count, count.files > 0 else { return "Empty" }
        let size = ByteCountFormatter.string(fromByteCount: count.bytes, countStyle: .file)
        return count.files == 1 ? "1 file, \(size)" : "\(count.files) files, \(size)"
    }

    private func refreshCounts() async {
        let root = AssistantHub.supportDirectory
        counts = await Task.detached { AssistantBackup.counts(root: root) }.value
    }

    private func backUp() {
        working = true
        message = nil
        let categories = chosen
        let secret = encrypts ? passphrase : nil
        let root = AssistantHub.supportDirectory
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let device = Self.deviceName
        Task {
            let result = await Task.detached { () -> Result<URL, Error> in
                do {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-backup-out-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent(AssistantBackup.fileName())
                    try AssistantBackup.export(root: root, categories: categories, passphrase: secret, to: url,
                                               deviceName: device, appVersion: version, build: build)
                    return .success(url)
                } catch {
                    return .failure(error)
                }
            }.value
            working = false
            switch result {
            case .success(let url):
                made = url
                saving = true
            case .failure(let error):
                message = error.localizedDescription
            }
        }
    }

    private func pick(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            message = error.localizedDescription
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-restore-in-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: copy)
                do {
                    restoring = PickedPackage(url: copy, summary: try AssistantBackup.summary(of: copy))
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private static var deviceName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }
}

/// What a picked package holds, which parts to restore, and its passphrase.
struct AssistantRestoreSheet: View {
    let picked: AssistantBackupView.PickedPackage
    let done: (AssistantBackup.Report?) -> Void
    @State private var chosen: Set<AssistantBackup.Category> = []
    @State private var passphrase = ""
    @State private var working = false
    @State private var problem: String?

    private var available: [AssistantBackup.Category] {
        AssistantBackup.Category.allCases.filter { (picked.summary.categories[$0]?.files ?? 0) > 0 }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Made", value: picked.summary.createdAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("On", value: picked.summary.deviceName)
                    LabeledContent("Daypost", value: picked.summary.appVersion)
                }
                Section("Restore") {
                    if available.isEmpty { Text("This backup is empty.") }
                    ForEach(available) { category in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(category) },
                            set: { if $0 { chosen.insert(category) } else { chosen.remove(category) } }
                        )) {
                            LabeledContent(category.title, value: AssistantBackupView.describe(picked.summary.categories[category]))
                        }
                        .accessibilityIdentifier("assistant-restore-\(category.rawValue)")
                    }
                }
                if picked.summary.encrypted {
                    Section {
                        SecureField("Passphrase", text: $passphrase)
                            .accessibilityIdentifier("assistant-restore-passphrase")
                    } footer: {
                        Text("This backup is encrypted.")
                    }
                }
                if let problem {
                    Section { Text(problem).foregroundStyle(.red).accessibilityIdentifier("assistant-restore-problem") }
                }
            }
            .navigationTitle("Restore")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { done(nil) }.disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Restore") { restore() }
                            .disabled(chosen.isEmpty || (picked.summary.encrypted && passphrase.isEmpty))
                            .accessibilityIdentifier("assistant-restore-confirm")
                    }
                }
            }
            .onAppear { chosen = Set(available) }
            .interactiveDismissDisabled(working)
        }
    }

    private func restore() {
        working = true
        problem = nil
        let url = picked.url
        let categories = chosen
        let secret = picked.summary.encrypted ? passphrase : nil
        let root = AssistantHub.supportDirectory
        Task {
            let result = await Task.detached { () -> Result<AssistantBackup.Report, Error> in
                do { return .success(try AssistantBackup.restore(from: url, into: root, categories: categories, passphrase: secret)) }
                catch { return .failure(error) }
            }.value
            working = false
            switch result {
            case .success(let report): done(report)
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }
}
