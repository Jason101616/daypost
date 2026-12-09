// Written for Daypost. The Assistant's chat sheet over `AssistantChat`
// (ThirdParty/OpenMinis, GPL-3.0): streaming replies, tool rows, the consent
// card, stop and retry, photo attachments.
import LocalJournalCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct AssistantView: View {
    @Bindable var chat: AssistantChat
    let model: JournalAppModel
    var onClose: () -> Void

    @State private var draft = ""
    @State private var clearing = false
    @State private var mentionFiles: [AssistantFileMention] = []
    @State private var mentionScannedAt: Date?
    @AppStorage("assistant.slashUsage") private var slashUsageData = Data()
    @State private var picked: [PhotosPickerItem] = []
    @State private var attachments: [AssistantImage] = []
    /// Files attached to the next message (upstream's document attachments),
    /// already copied into the Assistant's /attachments/uploads.
    @State private var attachedFiles: [AssistantAttachedFile] = []
    @State private var pickingFiles = false
    @FocusState private var composerFocused: Bool
    @State private var showingSubAgents = false
    @State private var showingSkills = false
    @State private var showingBrowser = false
    @State private var showingChats = false
    @State private var showingMCP = false
    @State private var renaming = false
    @State private var newTitle = ""
    /// The user message being edited in the composer.
    @State private var editing: UUID?
    @Environment(\.scenePhase) private var scenePhase
    private var alwaysOn: AssistantAlwaysOnController { .shared }
    #if os(iOS)
    private var speaker: AssistantSpeaker { .shared }
    #endif
    @State private var choosingModel = false
    @State private var customModel = ""

    /// The provider's suggestions, plus the model this chat is bound to.
    private var modelChoices: [String] {
        var models = DiaryAISettings.shared.provider.suggestedModels.filter { $0 != DiaryAISettings.shared.model }
        if let bound = chat.conversation.model, !models.contains(bound) { models.append(bound) }
        return models
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messages
                    .overlay { lockedCover }
                if let ask = chat.pendingAsk, ask.state == .pending {
                    AssistantAskCard(chat: chat, ask: ask)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let request = chat.pendingConsent {
                    AssistantConsentCard(request: request) { chat.answer($0) }
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let failure = chat.failure {
                    failureBar(failure)
                }
                #if os(iOS)
                if speaker.isSpeaking {
                    AssistantSpeechBar()
                }
                #endif
                composer
            }
            .animation(.snappy, value: chat.pendingConsent)
            .animation(.snappy, value: chat.pendingAsk?.requestId)
            // Upstream's Always On: the screen stays on while this chat works.
            .onAppear { alwaysOn.chatChanged(chat, visible: true) }
            .onDisappear { alwaysOn.chatChanged(nil, visible: false) }
            .onChange(of: chat.isRunning) { _, _ in alwaysOn.refresh() }
            #if os(iOS)
            // Upstream's share extension: what was shared waits in the composer.
            .onChange(of: AssistantHub.shared.sharedDraft?.id, initial: true) { _, _ in
                guard let shared = AssistantHub.shared.sharedDraft else { return }
                AssistantHub.shared.sharedDraft = nil
                if ShareItemRules.shouldInject(shared.text, into: draft) {
                    draft = draft.isEmpty ? shared.text : draft + "\n" + shared.text
                }
                attachments += shared.images
            }
            // Upstream's read-aloud and dictation.
            .onAppear { speaker.started(chat) }
            .onDisappear {
                speaker.stop()
                AssistantDictation.shared.stop()
            }
            .onChange(of: chat.conversation.messages.last?.text) { _, _ in speaker.follow(chat) }
            .onChange(of: chat.isRunning) { _, _ in speaker.follow(chat) }
            #endif
            .onChange(of: scenePhase) { _, phase in alwaysOn.scenePhaseChanged(active: phase == .active) }
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in alwaysOn.userActivity() })
            #if os(iOS)
            .fullScreenCover(isPresented: Binding(
                get: { alwaysOn.isShowing },
                set: { if !$0 { alwaysOn.userActivity() } }
            )) {
                AssistantAlwaysOnView(chat: chat)
            }
            #endif
            .alert("Model for This Chat", isPresented: $choosingModel) {
                TextField("Model id", text: $customModel)
                    .autocorrectionDisabled()
                Button("Use") { chat.bind(model: customModel) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A model id your provider offers. This chat keeps it; other chats keep theirs.")
            }
            .confirmationDialog("Clear all messages in this chat?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear Messages", role: .destructive) { chat.clear() }
                    .accessibilityIdentifier("assistant-clear-confirm")
            }
            .alert("Rename Chat", isPresented: $renaming) {
                TextField("Title", text: $newTitle)
                    .accessibilityIdentifier("assistant-rename-field")
                Button("Rename") { chat.rename(newTitle) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showingMCP) {
                AssistantChatMCPView(chat: chat) { showingMCP = false }
            }
            .sheet(isPresented: $showingChats) {
                NavigationStack {
                    AssistantChatsView(model: model) { showingChats = false }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Done") { showingChats = false } }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 560)
                #endif
            }
            .sheet(item: Binding(get: { AssistantHub.shared.media.presented }, set: { if $0 == nil { AssistantHub.shared.media.close() } })) { session in
                AssistantMediaPlayerSheet(session: session) { AssistantHub.shared.media.close() }
            }
            .sheet(isPresented: $showingBrowser) {
                AssistantBrowserView { showingBrowser = false }
            }
            .sheet(isPresented: $showingSkills) {
                AssistantChatSkillsView(conversation: chat.conversation.id) { showingSkills = false }
            }
            .sheet(isPresented: $showingSubAgents) {
                if let runner = AssistantHub.shared.runner {
                    AssistantSubAgentJobsView(runner: runner) { showingSubAgents = false }
                }
            }
            .navigationTitle(chat.conversation.title.isEmpty ? "Assistant" : chat.conversation.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(chat.conversation.title.isEmpty ? "Assistant" : chat.conversation.title)
                            .font(.headline).lineLimit(1)
                        if let model = chat.currentModel {
                            Text(model).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                .accessibilityIdentifier("assistant-current-model")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Menu {
                            if let headline = AssistantHub.shared.quota.headline {
                                Text(headline)
                            }
                            Picker("Model", selection: Binding(
                                get: { chat.conversation.model ?? "" },
                                set: { chat.bind(model: $0) }
                            )) {
                                Text("Default (\(DiaryAISettings.shared.model))").tag("")
                                ForEach(modelChoices, id: \.self) { Text($0).tag($0) }
                            }
                            Button("Other Model…") {
                                customModel = chat.conversation.model ?? ""
                                choosingModel = true
                            }
                        } label: {
                            Label("Model for This Chat", systemImage: "cpu")
                        }
                        .accessibilityIdentifier("assistant-model-menu")
                        Menu {
                            Picker("Thinking", selection: Binding(
                                get: { chat.conversation.thinkingLevel ?? "" },
                                set: { chat.setThinking($0.isEmpty ? nil : AssistantThinkingLevel(rawValue: $0)) }
                            )) {
                                Text("Default (\(AssistantThinkingCopy.name(chat.defaultThinking)))").tag("")
                                ForEach(AssistantThinkingLevel.allCases, id: \.self) { Text(AssistantThinkingCopy.name($0)).tag($0.rawValue) }
                            }
                        } label: {
                            Label("Thinking: \(AssistantThinkingCopy.name(chat.thinkingLevel))", systemImage: "brain")
                        }
                        .accessibilityIdentifier("assistant-thinking-menu")
                        #if os(iOS)
                        Menu {
                            Toggle("Keep Screen On", isOn: Binding(
                                get: { alwaysOn.keepsScreenOn(chat.conversation.id) },
                                set: { alwaysOn.setKeepsScreenOn($0, for: chat.conversation.id) }
                            ))
                            Toggle("Use Screen Saver", isOn: Binding(
                                get: { alwaysOn.screenSaverNowChat == chat.conversation.id },
                                set: { alwaysOn.setScreenSaverNow($0, for: chat.conversation.id) }
                            ))
                        } label: {
                            Label("Keep Screen On", systemImage: "sun.max")
                        }
                        .accessibilityIdentifier("assistant-keep-awake-menu")
                        Toggle(isOn: Binding(get: { speaker.readsReplies }, set: { speaker.readsReplies = $0 })) {
                            Label("Read Replies Aloud", systemImage: "speaker.wave.2")
                        }
                        .accessibilityIdentifier("assistant-read-replies-menu")
                        #endif
                        Button {
                            chat.compactNow()
                        } label: {
                            Label("Summarize Earlier Messages", systemImage: "rectangle.compress.vertical")
                        }
                        .disabled(!chat.canCompact || chat.isRunning)
                        .accessibilityIdentifier("assistant-compact")
                        Button {
                            newTitle = chat.conversation.title
                            renaming = true
                        } label: {
                            Label("Rename Chat…", systemImage: "pencil")
                        }
                        .disabled(chat.conversation.messages.isEmpty)
                        .accessibilityIdentifier("assistant-rename")
                        Button {
                            chat.organize { $0.pinnedAt = $0.pinnedAt == nil ? Date() : nil }
                        } label: {
                            Label(chat.conversation.pinnedAt == nil ? "Pin Chat" : "Unpin Chat", systemImage: "pin")
                        }
                        .disabled(chat.conversation.messages.isEmpty)
                        .accessibilityIdentifier("assistant-pin")
                        ShareLink(
                            item: AssistantChatExport.markdown(chat.conversation),
                            subject: Text(chat.conversation.title),
                            preview: SharePreview(AssistantChatExport.fileName(chat.conversation))
                        ) {
                            Label("Share Chat…", systemImage: "square.and.arrow.up")
                        }
                        .disabled(chat.conversation.messages.isEmpty)
                        .accessibilityIdentifier("assistant-share")
                        Button {
                            if let copy = AssistantHub.shared.duplicate(chat.conversation.id) {
                                AssistantHub.shared.resume(copy, model: model)
                            }
                        } label: {
                            Label("Duplicate Chat", systemImage: "plus.square.on.square")
                        }
                        .disabled(chat.conversation.messages.isEmpty || chat.isRunning)
                        .accessibilityIdentifier("assistant-duplicate")
                        Button {
                            showingChats = true
                        } label: {
                            Label("All Chats", systemImage: "list.bullet")
                        }
                        .accessibilityIdentifier("assistant-all-chats")
                        Button {
                            showingSkills = true
                        } label: {
                            Label("Skills for This Chat", systemImage: "book.pages")
                        }
                        .accessibilityIdentifier("assistant-chat-skills")
                        if !AssistantHub.shared.mcp.servers.isEmpty {
                            Button {
                                showingMCP = true
                            } label: {
                                Label("MCP Servers for This Chat", systemImage: "server.rack")
                            }
                            .accessibilityIdentifier("assistant-chat-mcp")
                        }
                        if !AssistantHub.shared.browser.tabs.isEmpty {
                            Button {
                                showingBrowser = true
                            } label: {
                                Label("Browser (\(AssistantHub.shared.browser.tabs.count))", systemImage: "globe")
                            }
                            .accessibilityIdentifier("assistant-browser")
                        }
                        if let runner = AssistantHub.shared.runner, !runner.jobs.isEmpty {
                            Button {
                                showingSubAgents = true
                            } label: {
                                Label("Sub Agents (\(runner.activeCount) running)", systemImage: "person.2")
                            }
                            .accessibilityIdentifier("assistant-subagents")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("assistant-more")
                }
            }
        }
        .onChange(of: picked) { _, items in
            Task { await load(items) }
        }
    }

    // MARK: - Messages

    private var visibleMessages: [AssistantMessage] {
        chat.conversation.messages.filter { $0.role != .tool }
    }

    @State private var openedLocked: UUID?

    /// A locked chat reopened from elsewhere shows nothing until unlocked.
    @ViewBuilder private var lockedCover: some View {
        if openedLocked != chat.conversation.id, DaypostLock.shared.isLocked(chat.conversation.id) {
            ZStack {
                Rectangle().fill(.background)
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("This chat is locked").font(.headline)
                    Button("Unlock") {
                        Task {
                            if await DaypostLock.shared.unlock(chat.conversation.id) { openedLocked = chat.conversation.id }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .accessibilityIdentifier("assistant-chat-locked")
        }
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if visibleMessages.isEmpty {
                        AssistantEmptyState()
                    }
                    ForEach(visibleMessages) { message in
                        if let compaction = chat.conversation.compaction, compaction.firstKeptMessageID == message.id {
                            AssistantCompactionDivider(compaction: compaction) { chat.undoCompaction() }
                        }
                        AssistantMessageRow(message: message)
                            .id(message.id)
                            .contextMenu { menu(for: message) }
                    }
                    if chat.phase == .compacting {
                        Label("Summarizing earlier messages…", systemImage: "rectangle.compress.vertical")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("assistant-compacting")
                    } else if case .runningTool(let title) = chat.phase {
                        Label(title, systemImage: "gearshape.2")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if chat.phase == .waiting {
                        ProgressView().controlSize(.small)
                    }
                    if let error = chat.compactionError, !chat.isRunning {
                        Label("Couldn't summarize earlier messages: \(error)", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.conversation.messages.last?.text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: chat.conversation.messages.count) { _, _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private func failureBar(_ failure: AssistantFailure) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(AssistantCopy.failure(failure)).font(.footnote)
            Spacer()
            Button("Retry") { chat.retry() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("assistant.retry")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.thinMaterial)
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editing != nil {
                HStack {
                    Label("Editing — sending asks again from this message", systemImage: "pencil")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") {
                        editing = nil
                        draft = ""
                    }
                    .font(.caption)
                    .accessibilityIdentifier("assistant-edit-cancel")
                }
            }
            ForEach(chat.queue) { queued in
                HStack(spacing: 6) {
                    Image(systemName: "clock").foregroundStyle(.secondary)
                    Text(queued.text.isEmpty ? "\(queued.images.count) photo(s)" : queued.text)
                        .lineLimit(2).font(.callout)
                    Spacer()
                    Button {
                        chat.unqueue(queued.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove queued message")
                }
                .padding(8)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("assistant-queued")
            }
            if !attachedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(attachedFiles, id: \.path) { file in
                            AssistantFileChip(file: file) {
                                try? AssistantHub.shared.workspace.delete(file.path)
                                attachedFiles.removeAll { $0 == file }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("assistant-attached-files")
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(Array(attachments.enumerated()), id: \.offset) { index, image in
                            AssistantThumbnail(image: image)
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        attachments.remove(at: index)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove photo")
                                }
                        }
                    }
                }
            }
            #if os(iOS)
            if let problem = AssistantDictation.shared.problem {
                Label(problem, systemImage: "mic.slash")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("assistant-dictation-problem")
            }
            AssistantDictationFixBar(draft: $draft)
            #endif
            if editing == nil, let filter = AssistantSlashCommands.filter(for: draft) {
                slashMenu(filter)
            } else if let query = AssistantFileMentions.query(in: draft) {
                mentionMenu(query)
            }
            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $picked, maxSelectionCount: 4, matching: .images) {
                    Image(systemName: "photo.on.rectangle").font(.title3)
                }
                .accessibilityLabel("Attach photos")
                .disabled(editing != nil && chat.isRunning)
                Button { pickingFiles = true } label: {
                    Image(systemName: "paperclip").font(.title3)
                }
                .accessibilityLabel("Attach files")
                .accessibilityIdentifier("assistant.attach-files")
                .disabled(editing != nil)
                .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                    guard case let .success(urls) = result else { return }
                    attachFiles(urls)
                }
                TextField("Ask about your days, photos, calendar…", text: $draft, prompt: composerPrompt, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                    .focused($composerFocused)
                    .accessibilityIdentifier("assistant.composer")
                    .onChange(of: draft) { _, _ in
                        scanMentionsIfNeeded()
                        alwaysOn.userActivity()
                    }
                #if os(iOS)
                AssistantDictationButton(draft: $draft, messages: chat.conversation.messages)
                #endif
                if chat.isRunning {
                    if editing == nil, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !attachedFiles.isEmpty {
                        Button(action: send) {
                            Image(systemName: "text.line.last.and.arrowtriangle.forward").font(.title2)
                        }
                        .accessibilityLabel("Queue message")
                        .accessibilityIdentifier("assistant.queue")
                    }
                    Button { chat.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .accessibilityLabel("Stop")
                    .accessibilityIdentifier("assistant.stop")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && attachedFiles.isEmpty)
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier("assistant.send")
                }
            }
        }
        .padding()
        .background(.bar)
    }

    @ViewBuilder
    private func menu(for message: AssistantMessage) -> some View {
        if !message.text.isEmpty, !AgentCallback.isCallbackText(message.text) {
            Button {
                PlatformOpen.copyText(message.text)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
        if chat.canEdit(message.id) {
            Button {
                editing = message.id
                draft = AssistantAttachments.stripped(message.text)
                attachments = []
                composerFocused = true
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .accessibilityIdentifier("assistant-edit")
        }
        #if os(iOS)
        if message.role == .assistant, !message.text.isEmpty {
            if speaker.speakingMessage == message.id {
                Button {
                    speaker.stop()
                } label: {
                    Label("Stop Reading", systemImage: "speaker.slash")
                }
            } else {
                Button {
                    speaker.read(message)
                } label: {
                    Label("Read Aloud", systemImage: "speaker.wave.2")
                }
                .accessibilityIdentifier("assistant-read-aloud")
            }
        }
        #endif
        if message.role == .assistant, !chat.isRunning {
            Button {
                chat.rerun(message.id)
            } label: {
                Label("Rerun", systemImage: "arrow.clockwise")
            }
            .accessibilityIdentifier("assistant-rerun")
        }
    }

    private var slashUsage: [String: Double] {
        (try? JSONDecoder().decode([String: Double].self, from: slashUsageData)) ?? [:]
    }

    @ViewBuilder
    private func slashMenu(_ filter: String) -> some View {
        let hub = AssistantHub.shared
        let rows = AssistantSlashCommands.rows(
            filter: filter, memoryWritesOn: chat.memoryWritesOn, thinkingOn: chat.thinkingLevel != .off,
            skills: hub.skills.skills.filter { hub.skills.isEnabled($0.id, conversation: chat.conversation.id) }
                .map { ($0.name, $0.description) },
            servers: hub.mcp.servers.filter { MCPStore.isEnabled($0, overrides: chat.conversation.mcpOverrides) }
                .map { ($0.id, $0.note ?? "") },
            usage: slashUsage
        )
        if !rows.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Button { pick(row) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: row.icon).frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("/" + row.title).font(.callout.weight(.medium))
                                    Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("slash-\(row.id)")
                    }
                }
            }
            .frame(maxHeight: 220)
            .accessibilityIdentifier("assistant-slash-menu")
        }
    }

    @ViewBuilder
    private func mentionMenu(_ query: String) -> some View {
        let rows = AssistantFileMentions.matches(mentionFiles, query: query, now: Date())
        if !rows.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { file in
                        Button {
                            draft = AssistantFileMentions.inserting(file, into: draft)
                            composerFocused = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: file.isDirectory ? "folder" : "doc").frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.basename).font(.callout.weight(.medium))
                                    Text(file.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
            .accessibilityIdentifier("assistant-mention-menu")
        }
    }

    /// Upstream's index keeps a scan for 10 minutes.
    private func scanMentionsIfNeeded() {
        guard AssistantFileMentions.query(in: draft) != nil else { return }
        if let at = mentionScannedAt, Date().timeIntervalSince(at) < 600 { return }
        mentionScannedAt = Date()
        let workspace = AssistantHub.shared.workspace
        Task {
            let found = await Task.detached(priority: .userInitiated) { AssistantFileMentions.scan(workspace) }.value
            mentionFiles = found
        }
    }

    private func pick(_ command: AssistantSlashCommand) {
        if let data = try? JSONEncoder().encode(AssistantSlashCommands.recordingUse(of: command.id, in: slashUsage, at: Date())) {
            slashUsageData = data
        }
        guard command.kind == .builtIn else {
            draft = AssistantSlashCommands.filled(command)
            composerFocused = true
            return
        }
        draft = ""
        if command.id == "clear" { clearing = true } else { chat.run(command) }
    }

    /// Upstream's context usage line in the composer: the share of the
    /// model's window the chat now fills, amber from 70%, red from 80%.
    private var composerPrompt: Text {
        guard let usage = chat.contextUsage, usage.percent >= 1 else { return Text("Ask about your days, photos, calendar…") }
        let tint: Color = switch usage.tier {
        case .normal: .secondary
        case .warning: .orange
        case .critical: .red
        }
        return Text("Context \(usage.percentText) used · \(usage.sizeText)").foregroundColor(tint)
    }

    private func send() {
        #if os(iOS)
        AssistantDictation.shared.stop()
        AssistantDictation.shared.lastFix = nil
        #endif
        if editing == nil, attachments.isEmpty, attachedFiles.isEmpty, let command = AssistantSlashCommands.builtIn(typed: draft) {
            pick(command)
            return
        }
        if let id = editing {
            editing = nil
            chat.edit(id, text: draft)
            draft = ""
            return
        }
        chat.send(draft + AssistantAttachments.block(attachedFiles, now: Date()), images: attachments)
        draft = ""
        attachments = []
        attachedFiles = []
        picked = []
    }

    /// Upstream's file attachments: photos picked in Files go inline like
    /// photos; anything else is copied into /attachments/uploads and listed
    /// for the model.
    private func attachFiles(_ urls: [URL]) {
        for url in urls {
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            if type?.conforms(to: .image) == true, attachments.count < 4,
               let data = try? Data(contentsOf: url), let small = PhotoTools.downscale(data) {
                attachments.append(AssistantImage(data: small))
            } else if let file = AssistantAttachments.save(url, into: AssistantHub.shared.workspace) {
                attachedFiles.append(file)
            }
        }
    }

    private func load(_ items: [PhotosPickerItem]) async {
        var images: [AssistantImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let small = PhotoTools.downscale(data) {
                images.append(AssistantImage(data: small))
            }
        }
        attachments = images
    }
}

/// Shows the Assistant wherever it was opened from.
struct AssistantPresentation: ViewModifier {
    let model: JournalAppModel
    @State private var hub = AssistantHub.shared

    func body(content: Content) -> some View {
        content
        .task { hub.startScheduler(model: model) }
        #if os(iOS)
        // Upstream's ShareCoordinator: the extension opens daypost://assistant/share;
        // a share that could not open the app waits for the next time it comes forward.
        // Links, quick actions and the share extension's daypost://assistant/share.
        .modifier(AssistantLinkHandling(model: model))
        // Upstream's Live Activity for chats at work.
        .task {
            while !Task.isCancelled {
                await AssistantLiveActivity.shared.tick(hub)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            AssistantShareInbox.deliver(model: model)
        }
        #endif
        // Upstream asks only while the provider is on screen.
        .task(id: hub.isPresented) { if hub.isPresented { await hub.refreshQuota(forced: false) } }
        #if os(iOS)
        .fullScreenCover(item: $hub.openWebApp) { app in
            AssistantWebAppScreen(app: app) { hub.openWebApp = nil }
        }
        #else
        .sheet(item: $hub.openWebApp) { app in
            AssistantWebAppScreen(app: app) { hub.openWebApp = nil }
        }
        #endif
        .sheet(isPresented: $hub.isPresented) {
            if let chat = hub.chat {
                AssistantView(chat: chat, model: model) { hub.isPresented = false }
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 640)
                    #endif
            }
        }
    }
}

// MARK: - Rows

/// Where a compaction's summary takes over: messages above it are kept on the
/// device but sent to the model as the summary.
struct AssistantCompactionDivider: View {
    let compaction: AssistantCompaction
    var onUndo: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack { Divider() }
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    Label("Earlier messages summarized", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("assistant-compaction")
                VStack { Divider() }
            }
            if expanded {
                AssistantMarkdownView(compaction.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("assistant-compaction-summary")
                Button("Send the full history again", action: onUndo)
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
        }
        .foregroundStyle(.secondary)
    }
}

struct AssistantMessageRow: View {
    let message: AssistantMessage

    var body: some View {
        if message.role == .user, let callback = AgentCallback.parse(message.text) {
            AssistantCallbackCard(callback: callback)
        } else if message.role == .user {
            VStack(alignment: .trailing, spacing: 6) {
                if !message.images.isEmpty {
                    HStack { ForEach(Array(message.images.enumerated()), id: \.offset) { AssistantThumbnail(image: $0.element) } }
                }
                let files = AssistantAttachments.files(in: message.text)
                if !files.isEmpty {
                    HStack { ForEach(files, id: \.path) { AssistantFileChip(file: $0) } }
                }
                if !AssistantAttachments.stripped(message.text).isEmpty {
                    Text(AssistantAttachments.stripped(message.text))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case .text(let text):
                        AssistantMarkdownView(text).textSelection(.enabled)
                    case .toolCall(let call):
                        AssistantToolRow(call: call)
                    default:
                        EmptyView()
                    }
                }
                if message.isInterrupted {
                    Text("Stopped").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AssistantToolRow: View {
    let call: AssistantToolCall

    var body: some View {
        HStack(spacing: 6) {
            switch call.status {
            case .running: ProgressView().controlSize(.mini)
            case .done: Image(systemName: "checkmark.circle").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            case .declined: Image(systemName: "hand.raised").foregroundStyle(.secondary)
            case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            }
            Text(call.title.isEmpty ? AssistantCopy.toolName(call.name) : call.title)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct AssistantThumbnail: View {
    let image: AssistantImage

    var body: some View {
        Group {
            if let picture = AssistantCopy.image(image.data) {
                picture.resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct AssistantEmptyState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ask about your journal, places, trips, photos, calendar or email.")
                .font(.headline)
            Text("The Assistant uses your own AI key. Each kind of data is off until you turn it on in Me › AI › Assistant, and it asks before reading it in a chat. Anything it would save, add or send waits for your OK.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 24)
    }
}

// MARK: - Consent

struct AssistantConsentCard: View {
    let request: AssistantConsentRequest
    let answer: (AssistantConsentAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch request {
            case .read(let scope, let title):
                Label(AssistantCopy.readQuestion(scope), systemImage: AssistantCopy.symbol(scope))
                    .font(.headline)
                Text("For: \(title). What it reads goes to your AI provider for this reply.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Don't allow", role: .cancel) { answer(.deny) }
                        .accessibilityIdentifier("assistant.consent.deny")
                    Spacer()
                    Button("Allow once") { answer(.allow) }
                        .accessibilityIdentifier("assistant.consent.once")
                    Button("Allow in this chat") { answer(.allowForConversation) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("assistant.consent.chat")
                }
            case .action(let preview, let effect):
                Label(preview.verb, systemImage: effect == .outside ? "arrow.up.forward.app" : "square.and.pencil")
                    .font(.headline)
                ForEach(Array(preview.fields.enumerated()), id: \.offset) { _, field in
                    LabeledContent(field.label, value: field.value).font(.subheadline)
                }
                if let body = preview.body, !body.isEmpty {
                    ScrollView {
                        Text(body).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .frame(maxHeight: 160)
                }
                HStack {
                    Button("Cancel", role: .cancel) { answer(.deny) }
                        .accessibilityIdentifier("assistant.consent.deny")
                    Spacer()
                    Button(preview.verb) { answer(.allow) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("assistant.consent.confirm")
                }
            }
        }
        .buttonStyle(.bordered)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityIdentifier("assistant.consent")
    }
}

// MARK: - Copy

enum AssistantCopy {
    static func readQuestion(_ scope: AssistantScope) -> String {
        switch scope {
        case .none: "Allow?"
        case .journal: "Let the Assistant read your journal?"
        case .footprint: "Let the Assistant read your footprint days?"
        case .trips: "Let the Assistant read your trips?"
        case .photos: "Let the Assistant look at your photos?"
        case .calendar: "Let the Assistant read your calendar and reminders?"
        case .web: "Let the Assistant fetch a web page?"
        case .email: "Let the Assistant read your email?"
        case .mcp: "Let the Assistant use your MCP servers?"
        case .memory: "Let the Assistant read its memory?"
        case .weather: "Let the Assistant check the weather? The place goes to Apple Weather, and the forecast to your AI provider."
        case .home: "Let the Assistant see your Home accessories and scenes? Their names, rooms and states go to your AI provider."
        case .nfc: "Let the Assistant read NFC tags you hold to your iPhone? What a tag holds goes to your AI provider."
        case .alarms: "Let the Assistant see the alarms and timers it has set?"
        case .location: "Let the Assistant find where you are? Your location goes to your AI provider."
        case .maps: "Let the Assistant search Apple Maps and get directions? Searches go to Apple Maps, and the results to your AI provider."
        case .clipboard: "Let the Assistant read your clipboard? What you copied goes to your AI provider."
        case .media: "Let the Assistant see what's playing and search your music library? Titles and artists go to your AI provider."
        case .notifications: "Let the Assistant see the notifications it has scheduled?"
        case .speech: "Let the Assistant speak out loud?"
        case .language: "Let the Assistant analyse text on this iPhone?"
        case .health: "Let the Assistant read your Health data? What it reads, such as steps, heart rate, sleep or workouts, is sent to the AI provider you set up."
        case .folders: "Let the Assistant read the folders you added in Files? What it reads from them is sent to the AI provider you set up."
        }
    }

    static func symbol(_ scope: AssistantScope) -> String {
        switch scope {
        case .none: "sparkles"
        case .journal: "book"
        case .footprint: "figure.walk"
        case .trips: "suitcase"
        case .photos: "photo.on.rectangle"
        case .calendar: "calendar"
        case .web: "globe"
        case .email: "envelope"
        case .mcp: "server.rack"
        case .memory: "brain"
        case .weather: "cloud.sun"
        case .home: "house"
        case .nfc: "wave.3.right"
        case .alarms: "alarm"
        case .location: "location"
        case .maps: "map"
        case .clipboard: "doc.on.clipboard"
        case .media: "music.note"
        case .notifications: "bell.badge"
        case .speech: "speaker.wave.2"
        case .language: "character.book.closed"
        case .health: "heart.text.square"
        case .folders: "folder"
        }
    }

    static func title(_ scope: AssistantScope) -> String {
        switch scope {
        case .none: "Basics"
        case .journal: "Journal"
        case .footprint: "Footprint"
        case .trips: "Trips"
        case .photos: "Photos"
        case .calendar: "Calendar & Reminders"
        case .web: "Web pages"
        case .email: "Email"
        case .mcp: "MCP servers"
        case .memory: "Memory"
        case .weather: "Weather"
        case .home: "Home"
        case .nfc: "NFC Tags"
        case .alarms: "Alarms & Timers"
        case .location: "Location"
        case .maps: "Maps"
        case .clipboard: "Clipboard"
        case .media: "Music"
        case .notifications: "Notifications"
        case .speech: "Speak Aloud"
        case .language: "Text Analysis"
        case .health: "Health"
        case .folders: "Your Folders"
        }
    }

    static func toolName(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    static func failure(_ failure: AssistantFailure) -> String {
        switch failure {
        case .noConnection: "Set up AI and agree to its data notice in Me › AI first."
        case .invalidKey: "Your AI provider refused the key."
        case .rateLimited: "Your AI provider is rate limiting. Try again shortly."
        case .unavailable: "Your AI provider is unavailable right now."
        case .network: "No connection to your AI provider."
        case .refused: "The model declined to answer."
        case .emptyReply: "The model sent an empty reply."
        case .tooManySteps: "Stopped after too many steps."
        case .provider: "Your AI provider returned an error."
        }
    }

    static func image(_ data: Data) -> Image? {
        #if os(iOS)
        UIImage(data: data).map { Image(uiImage: $0) }
        #else
        NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}

/// A file attached to a message (upstream's file tile): name and size, and
/// a remove button while it is still in the composer.
struct AssistantFileChip: View {
    let file: AssistantAttachedFile
    var remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: Self.symbol(file.name))
            VStack(alignment: .leading, spacing: 0) {
                Text(file.name).font(.caption).lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove file")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 220)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("file-chip-\(file.name)")
    }

    static func symbol(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "pdf" { return "doc.richtext" }
        if AssistantDocumentText.audioExtensions.contains(ext) { return ["mp4", "mov", "m4v"].contains(ext) ? "film" : "waveform" }
        return "doc"
    }
}
