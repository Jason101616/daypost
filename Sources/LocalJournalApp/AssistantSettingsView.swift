// Me › Assistant: what the Assistant may use, the email account, past chats.
import LocalJournalCore
import SwiftUI

struct AssistantSettingsSection: View {
    @Environment(JournalAppModel.self) private var model
    @State private var showing = false

    var body: some View {
        GroupBox("Assistant") {
            Button { showing = true } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Assistant").font(.body.weight(.semibold))
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-assistant")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("me-row-assistant")
        .sheet(isPresented: $showing) {
            AssistantSettingsView { showing = false }
                .environment(model)
                .aiSheetSize()
        }
    }

    private var summary: String {
        let count = AssistantHub.shared.preferences.enabledScopes.count
        return count == 0 ? "Uses no personal data until you allow it" : "\(count) kind\(count == 1 ? "" : "s") of data allowed"
    }
}

struct AssistantSettingsView: View {
    var onClose: () -> Void

    @Environment(JournalAppModel.self) private var model
    @State private var scopes: Set<AssistantScope> = AssistantHub.shared.preferences.enabledScopes
    @State private var account: MailAccount? = AssistantHub.shared.preferences.mailAccount
    @State private var addingMail = false
    @State private var chats: [AssistantStore.Summary] = []
    @State private var confirmingDelete = false
    @State private var syncsChats = AssistantHub.shared.preferences.syncsChats
    @State private var helperModel = AssistantHub.shared.preferences.helperModel
    @State private var userAsk = AssistantHub.shared.preferences.userAskEnabled
    @State private var userAskTimeout = AssistantHub.shared.preferences.userAskTimeout

    private var preferences: AssistantPreferences { AssistantHub.shared.preferences }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(AssistantPreferences.optionalScopes, id: \.self) { scope in
                        Toggle(isOn: binding(scope)) {
                            Label(AssistantCopy.title(scope), systemImage: AssistantCopy.symbol(scope))
                        }
                        .disabled(scope == .email && account == nil)
                        .accessibilityIdentifier("assistant-scope-\(scope.rawValue)")
                    }
                } header: {
                    Text("What the Assistant may use")
                } footer: {
                    Text("Off until you turn it on. In each chat the Assistant still asks before it first reads a kind of data, and it asks every time before it saves an entry, adds an event or reminder, or puts an email in the composer. What it reads is sent to your own AI provider, not to Daypost.")
                }

                if !AssistantPreferences.deviceScopes.isEmpty {
                    Section {
                        ForEach(AssistantPreferences.deviceScopes, id: \.self) { scope in
                            Toggle(isOn: binding(scope)) {
                                Label(AssistantCopy.title(scope), systemImage: AssistantCopy.symbol(scope))
                            }
                            .accessibilityIdentifier("assistant-scope-\(scope.rawValue)")
                        }
                    } header: {
                        Text("Device")
                    } footer: {
                        Text("Off until you turn it on, and asked for in each chat. Your location, the Health data it reads, what you copied, what's playing, Home accessory names and states, and what an NFC tag holds go to your AI provider. Maps searches go to Apple Maps, and Weather places to Apple Weather; text analysis and speech stay on this iPhone. Copying, controlling music, changing your home, writing a tag, and setting or cancelling an alarm or notification are asked every time.")
                    }
                }

                Section {
                    HStack {
                        TextField("Helper model", text: $helperModel, prompt: Text("Same as the chat"))
                            .autocorrectionDisabled()
                            .onSubmit { preferences.helperModel = helperModel }
                            .onChange(of: helperModel) { _, value in preferences.helperModel = value }
                            .accessibilityIdentifier("assistant-helper-model")
                        let suggestions = DiaryAISettings.shared.provider.suggestedModels
                        if !suggestions.isEmpty {
                            Menu {
                                Button("Same as the chat") { helperModel = "" }
                                ForEach(suggestions, id: \.self) { model in Button(model) { helperModel = model } }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                            }
                            .accessibilityIdentifier("assistant-helper-model-menu")
                        }
                    }
                } header: {
                    Text("Helper model")
                } footer: {
                    Text("When a chat grows long, its older messages are summarized to make room. A lighter model on your provider (for Claude, claude-haiku-5-5) does this faster and for less; if it fails, the chat's own model does it.")
                }

                Section {
                    NavigationLink {
                        AssistantSoulView()
                    } label: {
                        LabeledContent("Soul", value: AssistantHub.shared.soulName)
                    }
                    .accessibilityIdentifier("assistant-soul")
                    NavigationLink {
                        AssistantMemoryView()
                    } label: {
                        Text("Memory")
                    }
                    .accessibilityIdentifier("assistant-memory")
                    NavigationLink {
                        AssistantSubAgentsView()
                    } label: {
                        LabeledContent("Sub Agents", value: "\(AssistantHub.shared.subAgents.agents.count)")
                    }
                    .accessibilityIdentifier("assistant-subagents-settings")
                    NavigationLink {
                        AssistantSkillsView()
                    } label: {
                        LabeledContent("Skills", value: "\(AssistantHub.shared.skills.skills.filter(\.isEnabled).count)")
                    }
                    .accessibilityIdentifier("assistant-skills")
                    NavigationLink {
                        AssistantBrowserSettingsView()
                    } label: {
                        Text("Browser")
                    }
                    .accessibilityIdentifier("assistant-browser-settings")
                    NavigationLink {
                        AssistantFilesView()
                    } label: {
                        Text("Files")
                    }
                    .accessibilityIdentifier("assistant-files")
                    NavigationLink {
                        AssistantScheduledView(model: model, onOpen: onClose)
                    } label: {
                        LabeledContent("Scheduled Tasks", value: scheduledSummary)
                    }
                    .accessibilityIdentifier("assistant-scheduled")
                    NavigationLink {
                        AssistantThinkingView()
                    } label: {
                        LabeledContent("Thinking", value: AssistantThinkingCopy.name(preferences.thinkingLevel))
                    }
                    .accessibilityIdentifier("assistant-thinking")
                    NavigationLink {
                        AssistantQuotaView()
                    } label: {
                        LabeledContent("Balance & Quota", value: AssistantHub.shared.quota.headline ?? "")
                    }
                    .accessibilityIdentifier("assistant-quota")
                    NavigationLink("Usage") { AssistantUsageView() }
                        .accessibilityIdentifier("assistant-usage")
                    NavigationLink("Logs") { AssistantLogsView() }
                        .accessibilityIdentifier("assistant-logs")
                    #if os(iOS)
                    NavigationLink {
                        DaypostLockSettingsView()
                    } label: {
                        LabeledContent("\(DaypostBiometrics.name) Lock", value: DaypostLock.shared.appLockEnabled ? "On" : "Off")
                    }
                    .accessibilityIdentifier("assistant-lock")
                    NavigationLink {
                        AssistantVoiceSettingsView()
                    } label: {
                        LabeledContent("Voice", value: AssistantSpeaker.shared.readsReplies ? "Reads Replies" : "")
                    }
                    .accessibilityIdentifier("assistant-voice")
                    #endif
                    #if os(iOS)
                    Toggle("Keep Screen On During Tasks", isOn: Binding(
                        get: { AssistantAlwaysOnController.shared.keepsScreenOn },
                        set: { AssistantAlwaysOnController.shared.keepsScreenOn = $0 }
                    ))
                    .accessibilityIdentifier("assistant-keep-awake")
                    Picker("Screen Saver", selection: Binding(
                        get: { AssistantAlwaysOnController.shared.idleSeconds },
                        set: { AssistantAlwaysOnController.shared.idleSeconds = $0 }
                    )) {
                        ForEach(AssistantAlwaysOn.idleChoices, id: \.self) { seconds in
                            Text(seconds == 0 ? "Off" : seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min").tag(seconds)
                        }
                    }
                    .accessibilityIdentifier("assistant-screen-saver")
                    Toggle("Show Chats at Work on the Lock Screen", isOn: Binding(
                        get: { AssistantLiveActivity.shared.isEnabled },
                        set: { AssistantLiveActivity.shared.isEnabled = $0 }
                    ))
                    .accessibilityIdentifier("assistant-live-activity")
                    #endif
                } footer: {
                    Text("The Assistant's name, voice and personality, the notes it keeps between chats, the sub agents it can hand work to, the skills it can follow, its browser, the files it keeps, and the tasks it scheduled.")
                }

                Section {
                    Toggle("Ask on Cards", isOn: $userAsk)
                        .onChange(of: userAsk) { _, on in AssistantHub.shared.preferences.userAskEnabled = on }
                        .accessibilityIdentifier("assistant-user-ask")
                    if userAsk {
                        Picker("Wait for an answer", selection: $userAskTimeout) {
                            ForEach(UserAskTool.timeoutChoices, id: \.self) { minutes in
                                Text(minutes == 0 ? "Until answered" : "\(minutes) min").tag(minutes)
                            }
                        }
                        .onChange(of: userAskTimeout) { _, minutes in AssistantHub.shared.preferences.userAskTimeout = minutes }
                        .accessibilityIdentifier("assistant-user-ask-timeout")
                    }
                } footer: {
                    Text("Lets the assistant ask you to choose between options, or to confirm a risky action before doing it, on a card in the chat. Only in chats you are in — never for sub agents, Shortcuts or scheduled tasks. When off, the assistant decides for itself and does not take risky actions without your go-ahead.")
                }

                Section {
                    NavigationLink {
                        AssistantMCPServersView()
                    } label: {
                        LabeledContent("MCP Servers", value: mcpSummary)
                    }
                    .accessibilityIdentifier("assistant-mcp")
                } footer: {
                    Text("Remote tools over the Model Context Protocol. Turn on \"MCP servers\" above to let the Assistant use them.")
                }

                Section {
                    if let account {
                        LabeledContent("Account", value: account.address)
                        LabeledContent("Server", value: "\(account.host):\(account.port)")
                        Button("Remove account", role: .destructive) {
                            preferences.removeMail()
                            self.account = nil
                            scopes = preferences.enabledScopes
                        }
                    } else {
                        Button("Add email account") { addingMail = true }
                            .accessibilityIdentifier("assistant-add-mail")
                    }
                } header: {
                    Text("Email")
                } footer: {
                    Text("Read-only over IMAP with an app password from your provider (iCloud, Gmail, Outlook, QQ…). Messages are never marked read, and the Assistant cannot send: replies open in Mail for you to send. The password stays in this device's Keychain.")
                }

                Section {
                    Toggle("Sync chats with iCloud", isOn: $syncsChats)
                        .onChange(of: syncsChats) { _, on in
                            preferences.syncsChats = on
                            AssistantChatSyncBootstrap.restart()
                        }
                        .accessibilityIdentifier("assistant-sync-chats")
                } footer: {
                    Text(AssistantChatSyncBootstrap.isAvailable
                        ? "Chats, with what the Assistant read for them, go to your own iCloud and your other devices signed in to it, encrypted. Deleting a chat deletes it everywhere."
                        : "This build does not sync chats.")
                }

                Section {
                    NavigationLink {
                        AssistantBackupView()
                    } label: {
                        Text("Backup & Restore")
                    }
                    .accessibilityIdentifier("assistant-backup")
                    NavigationLink {
                        AssistantStorageView()
                    } label: {
                        Text("Storage")
                    }
                    .accessibilityIdentifier("assistant-storage")
                } footer: {
                    Text("Save the Assistant's chats, files, skills, memory and settings to a file, encrypted if you like, and restore them on any device.")
                }

                Section("Past chats") {
                    NavigationLink {
                        AssistantChatsView(model: model, onOpen: onClose)
                    } label: {
                        LabeledContent("Chats", value: chats.isEmpty ? "None" : "\(chats.count)")
                    }
                    .accessibilityIdentifier("assistant-chats")
                    if !chats.isEmpty {
                        Button("Delete all chats", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .navigationTitle("Assistant")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
            }
            .task {
                chats = AssistantHub.shared.store.list()
                await AssistantChatSyncBootstrap.syncNow()
                chats = AssistantHub.shared.store.list()
            }
            .sheet(isPresented: $addingMail) {
                AssistantMailAccountView { saved in
                    addingMail = false
                    if saved {
                        account = preferences.mailAccount
                        scopes = preferences.enabledScopes
                    }
                }
            }
            .confirmationDialog(syncsChats ? "Delete all Assistant chats on every device?" : "Delete all Assistant chats on this device?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete all", role: .destructive) {
                    AssistantHub.shared.deleteAll()
                    chats = []
                }
            } message: {
                Text("This cannot be undone. Your journal is not affected.")
            }
        }
    }

    private var scheduledSummary: String {
        let count = AssistantHub.shared.scheduler.jobs.filter { $0.isEnabled && !$0.isFinished }.count
        return count == 0 ? "None" : "\(count) on"
    }

    private var mcpSummary: String {
        let count = AssistantHub.shared.mcp.servers.filter(\.enabled).count
        return count == 0 ? "None" : "\(count) on"
    }

    private func binding(_ scope: AssistantScope) -> Binding<Bool> {
        Binding {
            scopes.contains(scope)
        } set: { on in
            preferences.setScope(scope, enabled: on)
            scopes = preferences.enabledScopes
        }
    }
}

struct AssistantMailAccountView: View {
    var onDone: (_ saved: Bool) -> Void

    @State private var address = ""
    @State private var host = ""
    @State private var port = "993"
    @State private var username = ""
    @State private var password = ""
    @State private var checking = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Email address", text: $address)
                        .textContentType(.emailAddress)
                        #if os(iOS)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .onChange(of: address) { _, value in
                            if let suggested = MailAccount.suggestedHost(for: value) { host = suggested }
                            if username.isEmpty || value.hasPrefix(username) { username = value }
                        }
                    SecureField("App password", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("Use an app password, not your normal one: Apple ID › Sign-In and Security › App-Specific Passwords; Google Account › Security › App passwords (needs 2-Step Verification); for QQ and 163 the IMAP authorisation code.")
                }
                Section("Server") {
                    TextField("IMAP server", text: $host)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Port", text: $port)
                    TextField("User name", text: $username)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle("Email account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone(false) } }
                ToolbarItem(placement: .confirmationAction) {
                    if checking {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(host.isEmpty || username.isEmpty || password.isEmpty)
                    }
                }
            }
        }
    }

    /// Logs in once before saving, so a wrong password is caught here.
    private func save() async {
        checking = true
        defer { checking = false }
        error = nil
        let account = MailAccount(host: host.trimmingCharacters(in: .whitespaces), port: Int(port) ?? 993,
                                  username: username.trimmingCharacters(in: .whitespaces), address: address)
        let password = password
        let access = MailAccess(account: account, password: { password }, connect: { try await MailAccess.tls($0) }, compose: { _ in false })
        do {
            try await access.check()
            try AssistantHub.shared.preferences.saveMail(account, password: password)
            AssistantHub.shared.preferences.setScope(.email, enabled: true)
            onDone(true)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
