#if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
import AppKit
import LocalJournalCore
import os
import SwiftUI

@MainActor
enum DiaryChatGPTDrafts {
    static let plan = DiaryChatGPTPlan()
    static let accounts = DiaryChatGPTAccounts(
        service: "\(Bundle.main.bundleIdentifier ?? "LocalJournal").chatgpt-plan"
    )

    struct Selection: Equatable {
        let account: String
        let model: String
    }

    static var selection: Selection? {
        get {
            guard let saved = UserDefaults.standard.dictionary(forKey: "diaryAI.chatGPTDraft"),
                  let account = saved["account"] as? String, let model = saved["model"] as? String
            else { return nil }
            return Selection(account: account, model: model)
        }
        set {
            UserDefaults.standard.set(newValue.map { ["account": $0.account, "model": $0.model] },
                                      forKey: "diaryAI.chatGPTDraft")
        }
    }

    private static var hostID: String {
        let key = "diaryAI.chatGPTHost"
        if let stored = UserDefaults.standard.string(forKey: key) { return stored }
        let id = "urn:uuid:\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    static func hasConsented(_ account: String) -> Bool {
        UserDefaults.standard.bool(forKey: "diaryAI.chatGPTConsent.v1.\(account)")
    }

    static func setConsent(_ allowed: Bool, account: String) {
        UserDefaults.standard.set(allowed, forKey: "diaryAI.chatGPTConsent.v1.\(account)")
    }

    static func connect(_ account: DiaryChatGPTPlan.Account?) async throws -> DiaryChatGPTPlan.Account {
        let state = OSAllocatedUnfairLock(initialState: String?.none)
        let events = try DiaryChatGPTLoopback.events { state.withLock { $0 } }
        let host = hostID
        let client = plan
        let result = try await withThrowingTaskGroup(of: DiaryChatGPTPlan.Account.self) { group in
            group.addTask { @Sendable in
                var authorization: DiaryChatGPTPlan.Authorization?
                for try await event in events {
                    try Task.checkCancellation()
                    switch event {
                    case let .ready(port):
                        let pending = client.begin(port: port, hostID: host, account: account)
                        authorization = pending
                        state.withLock { $0 = pending.state }
                        let opened = await MainActor.run { NSWorkspace.shared.open(pending.url) }
                        guard opened else {
                            throw DiaryChatGPTPlan.Failure.invalidAuthorization
                        }
                    case let .callback(url):
                        guard let authorization else { throw DiaryChatGPTPlan.Failure.invalidAuthorization }
                        return try await client.finish(url, authorization: authorization)
                    }
                }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(180))
                throw DiaryChatGPTPlan.Failure.sessionExpired
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
        try Task.checkCancellation()
        try await accounts.save(result)
        return result
    }
}

struct DiaryChatGPTPlanView: View {
    var onClose: () -> Void

    @State private var accounts: [DiaryChatGPTPlan.Account] = []
    @State private var selectedID: String?
    @State private var models: [DiaryChatGPTPlan.Model] = []
    @State private var selectedModel = ""
    @State private var selection = DiaryChatGPTDrafts.selection
    @State private var work: Task<Void, Never>?
    @State private var status: String?
    @State private var browserPending = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Continue with ChatGPT") { connect(nil) }
                        .disabled(work != nil)
                    if browserPending {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Finish signing in in your browser.")
                            Button("Cancel") { work?.cancel() }
                        }
                    }
                    if let status { Text(status).foregroundStyle(.secondary) }
                } footer: {
                    Text("Use an eligible ChatGPT plan to draft diary entries on this Mac.")
                }
                if !accounts.isEmpty {
                    Section("ChatGPT accounts") {
                        ForEach(accounts) { account in
                            VStack(alignment: .leading) {
                                Text(account.email ?? "ChatGPT account")
                                Text("Connection \(account.id.suffix(6))")
                                    .font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    if account.hasPlanPermission {
                                        Button("Choose Model") { loadModels(account) }
                                    }
                                    Button(account.isSignedIn ? "Reauthorize" : "Sign In") { connect(account) }
                                    if account.isSignedIn {
                                        Button("Sign Out", role: .destructive) { signOut(account) }
                                    }
                                }
                                .buttonStyle(.borderless)
                                .disabled(work != nil)
                            }
                        }
                    }
                }
                if let selectedID, !models.isEmpty {
                    Section("Model for diary drafts") {
                        Picker("Model", selection: $selectedModel) {
                            ForEach(models) { model in Text(model.displayName).tag(model.slug) }
                        }
                        Button("Use for Diary Drafts") {
                            selection = .init(account: selectedID, model: selectedModel)
                            DiaryChatGPTDrafts.selection = selection
                        }
                        .disabled(selectedModel.isEmpty || work != nil)
                    }
                }
                if let selection {
                    Section("Active for diary drafts") {
                        Text(accounts.first(where: { $0.id == selection.account })?.email ?? "ChatGPT")
                        Text(selection.model).foregroundStyle(.secondary)
                        Button("Stop Using ChatGPT for Drafts") {
                            DiaryChatGPTDrafts.selection = nil
                            self.selection = nil
                        }
                    }
                }
                Link("Manage ChatGPT Usage", destination: URL(string: "https://chatgpt.com/settings/usage")!)
            }
            .formStyle(.grouped)
            .navigationTitle("ChatGPT Plan")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
            }
        }
        .task { await reload() }
        .onDisappear { work?.cancel() }
        .aiSheetSize()
    }

    private func reload() async {
        do {
            accounts = try await DiaryChatGPTDrafts.accounts.accounts()
        } catch {
            status = "The ChatGPT accounts could not be read from Keychain."
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        status = nil
        work = Task {
            defer { work = nil; browserPending = false }
            do {
                try await action()
            } catch is CancellationError {
                return
            } catch let error as DiaryChatGPTPlan.Failure {
                status = error.localizedDescription
            } catch {
                status = "The ChatGPT connection could not be updated. Please try again."
            }
        }
    }

    private func connect(_ account: DiaryChatGPTPlan.Account?) {
        perform {
            browserPending = true
            let connected = try await DiaryChatGPTDrafts.connect(account)
            browserPending = false
            await reload()
            if connected.hasPlanPermission {
                try await fetchModels(connected)
            } else {
                if selection?.account == connected.id {
                    DiaryChatGPTDrafts.selection = nil
                    selection = nil
                }
                status = DiaryChatGPTPlan.Failure.planNotGranted.errorDescription
            }
        }
    }

    private func loadModels(_ account: DiaryChatGPTPlan.Account) {
        perform { try await fetchModels(account) }
    }

    private func fetchModels(_ account: DiaryChatGPTPlan.Account) async throws {
        selectedID = nil
        models = []
        let active = try await DiaryChatGPTDrafts.accounts.ready(account.id)
        let models = try await DiaryChatGPTDrafts.plan.models(active)
        try Task.checkCancellation()
        selectedModel = models.first(where: { selection?.account == account.id && $0.slug == selection?.model })?.slug
            ?? models[0].slug
        selectedID = account.id
        self.models = models
    }

    private func signOut(_ account: DiaryChatGPTPlan.Account) {
        perform {
            do {
                try await DiaryChatGPTDrafts.accounts.signOut(account.id)
            } catch {
                let signedOut = try await DiaryChatGPTDrafts.accounts.accounts()
                    .first(where: { $0.id == account.id })?.isSignedIn == false
                guard signedOut else { throw error }
                status = "Signed out on this Mac. OpenAI did not confirm revocation. You can disconnect Daypost in ChatGPT settings."
            }
            DiaryChatGPTDrafts.setConsent(false, account: account.id)
            if selection?.account == account.id {
                DiaryChatGPTDrafts.selection = nil
                selection = nil
            }
            if selectedID == account.id {
                selectedID = nil
                models = []
            }
            await reload()
        }
    }
}
#endif
