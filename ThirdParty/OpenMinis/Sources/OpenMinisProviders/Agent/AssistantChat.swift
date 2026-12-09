// Written for Daypost. One Assistant conversation and its agent loop.
//
// The loop keeps upstream's rules (`AIChatViewModel+AgentLoop`,
// `+ConcurrentTools`, `+ToolPreflight`, `+Cancel`, `+Fallback`): stream a
// reply, run the tools it called, feed the results back, until the model ends
// its turn or a round cap is hit; the ported `ToolLoopDetector` blocks
// runaway calls and its `tool_title` reminder rides on results; a connection
// that fails before any output hands over to the next one in the group;
// stopping mid-tool answers every outstanding call so the history stays valid.
// Unlike upstream, tools run one after another: most of them ask the user.
import Foundation
import Observation

public enum AssistantFailure: Error, Equatable, Sendable {
    case noConnection
    case invalidKey
    case rateLimited
    case unavailable
    case network
    case refused
    case emptyReply
    case tooManySteps
    case provider(String)

    init(_ error: Error) {
        switch error {
        case let error as LLMError:
            switch error {
            case .invalidAPIKey: self = .invalidKey
            case .rateLimited: self = .rateLimited
            case .transientError: self = .unavailable
            case .networkError: self = .network
            default: self = .provider(error.errorDescription ?? "")
            }
        case let error as URLError where error.code != .cancelled:
            self = .network
        default:
            self = .provider(error.localizedDescription)
        }
    }
}

/// Content-free events for analytics: kinds and outcomes only.
public enum AssistantEvent: Equatable, Sendable {
    case turnStarted
    case turnFinished(rounds: Int)
    case turnFailed(AssistantFailure)
    case turnStopped
    case toolFinished(scope: AssistantScope, effect: AssistantEffect, outcome: AssistantToolStatus)
}

@MainActor
@Observable
public final class AssistantChat {
    public enum Phase: Equatable, Sendable {
        case idle
        case waiting
        case streaming
        case runningTool(title: String)
        case awaitingConsent
        /// Summarizing older messages to make room (upstream's compaction).
        case compacting
    }

    public private(set) var conversation: AssistantConversation
    public private(set) var phase: Phase = .idle
    public private(set) var pendingConsent: AssistantConsentRequest?
    /// The user_ask card waiting for the user (upstream's PendingAsk).
    public private(set) var pendingAsk: PendingAsk?
    /// How long a card waits, in minutes; 0 waits until answered.
    @ObservationIgnored public var askTimeoutMinutes = UserAskTool.defaultTimeoutMinutes
    /// The clock the card's countdown runs on.
    @ObservationIgnored public var askClock: @Sendable () -> Date = { Date() }
    public private(set) var failure: AssistantFailure?

    public var connections: [OpenMinisConnection]
    /// Asked before every request for the connections to use, for a sign-in
    /// whose token must be refreshed (the ChatGPT plan); nil keeps `connections`.
    @ObservationIgnored public var refreshConnections: (@MainActor () async -> [OpenMinisConnection])?
    public var policy: AssistantPolicy
    /// The model takes images (attachments, photo tools). When false, images
    /// are described in text instead.
    public var seesImages: Bool
    public var onEvent: ((AssistantEvent) -> Void)?

    public var isRunning: Bool { task != nil }

    /// Upstream's turn ceiling is far higher; a phone chat needs fewer.
    public static let maxRounds = 16
    public static let maxOutputTokens = 4096

    /// The connections this chat sends to: the provider's, with the model
    /// this conversation is bound to (if any) on the first.
    var routes: [OpenMinisConnection] {
        guard let model = conversation.model, !model.isEmpty, var first = connections.first else { return connections }
        first.model = model
        return [first] + connections.dropFirst()
    }

    /// Binds this conversation to a model of the active provider (nil: the
    /// provider's default), as upstream binds a session to a model.
    public func bind(model: String?) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        conversation.model = (trimmed?.isEmpty ?? true) ? nil : trimmed
        lastInputTokens = 0
        persist()
    }

    /// The model the next reply comes from.
    public var currentModel: String? { routes.first?.model }

    /// The thinking level for chats that set none (upstream's default level).
    public var defaultThinking: AssistantThinkingLevel = .off
    public var thinkingLevel: AssistantThinkingLevel {
        conversation.thinkingLevel.flatMap(AssistantThinkingLevel.init(rawValue:)) ?? defaultThinking
    }

    /// Upstream's per-session thinking level; nil goes back to the default.
    public func setThinking(_ level: AssistantThinkingLevel?) {
        organize { $0.thinkingLevel = level?.rawValue }
    }

    /// Tried first for summaries (Me › Assistant › Helper model); the chat's
    /// own connections follow.
    public var helperConnections: [OpenMinisConnection] = []
    /// Why the last compaction failed, for the chat to show; nil after one works.
    public private(set) var compactionError: String?

    @ObservationIgnored private var tools: [any AssistantTool]
    /// A sub agent's chat: nobody can answer a question, so every ask is
    /// declined, and its last round asks for the final answer without tools.
    @ObservationIgnored var isUnattended = false
    /// Messages for the model's next round of the current turn (upstream's steer).
    @ObservationIgnored private var pendingSteers: [String] = []
    /// Sub agent results that arrived during a turn, delivered when it ends.
    @ObservationIgnored private var pendingCallbacks: [String] = []
    /// Rounds for this chat's turns (a sub agent may get fewer).
    @ObservationIgnored var roundLimit = AssistantChat.maxRounds
    /// The provider's count of the last request's input, a floor for the estimate.
    @ObservationIgnored private var lastInputTokens = 0
    @ObservationIgnored private var windows: [String: Int] = [:]
    @ObservationIgnored var contextWindow: @Sendable (OpenMinisConnection) -> Int = AssistantCompactor.contextWindow(for:)
    @ObservationIgnored private let instructions: String
    /// Instructions read again for every request, such as the skills this
    /// chat may use (they can be switched on and off mid-chat).
    @ObservationIgnored public var liveInstructions: (@MainActor () -> String?)?
    /// SOUL.md's identity section; empty for the built-in one.
    @ObservationIgnored private let identity: String
    @ObservationIgnored private let store: AssistantStore?
    @ObservationIgnored private let client: any AssistantModelClient
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var consentContinuation: CheckedContinuation<AssistantConsentAnswer, Never>?
    /// Reasoning some providers need echoed back; in memory only, as upstream.
    @ObservationIgnored private var reasoning: [UUID: (content: String?, echo: ReasoningEcho?)] = [:]

    public convenience init(
        conversation: AssistantConversation = AssistantConversation(),
        connections: [OpenMinisConnection],
        tools: [any AssistantTool],
        policy: AssistantPolicy,
        instructions: String = "",
        identity: String = "",
        seesImages: Bool = true,
        store: AssistantStore? = nil
    ) {
        self.init(
            conversation: conversation, connections: connections, tools: tools, policy: policy,
            instructions: instructions, seesImages: seesImages, store: store,
            client: LiveAssistantModelClient(), now: { Date() }, identity: identity
        )
    }

    init(
        conversation: AssistantConversation, connections: [OpenMinisConnection], tools: [any AssistantTool],
        policy: AssistantPolicy, instructions: String, seesImages: Bool, store: AssistantStore?,
        client: any AssistantModelClient, now: @escaping @Sendable () -> Date, identity: String = ""
    ) {
        self.identity = identity
        self.conversation = conversation
        self.connections = connections
        self.tools = tools
        self.policy = policy
        self.instructions = instructions
        self.seesImages = seesImages
        self.store = store
        self.client = client
        self.now = now
    }

    // MARK: - Actions

    public func send(_ text: String, images: [AssistantImage] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        if isRunning {
            // Upstream's prompt queue: kept until the running turn can take it.
            queue.append(QueuedPrompt(text: trimmed, images: images))
            return
        }
        var parts: [AssistantPart] = images.map { .image($0) }
        if !trimmed.isEmpty { parts.append(.text(trimmed)) }
        conversation.messages.append(AssistantMessage(role: .user, parts: parts, createdAt: now()))
        if conversation.title.isEmpty {
            let typed = AssistantAttachments.stripped(trimmed)
            conversation.title = String((typed.isEmpty ? AssistantAttachments.files(in: trimmed).map(\.name).joined(separator: ", ") : typed).prefix(60))
        }
        start()
    }

    /// Runs the last request again, dropping whatever followed it.
    public func retry() {
        guard !isRunning, let last = conversation.messages.lastIndex(where: { $0.role == .user }) else { return }
        conversation.messages.removeSubrange((last + 1)...)
        start()
    }

    /// A message the user typed (not a sub agent's result), which can be edited.
    public func canEdit(_ id: UUID) -> Bool {
        guard !isRunning, let message = conversation.messages.first(where: { $0.id == id }) else { return false }
        return message.role == .user && !AgentCallback.isCallbackText(message.text)
    }

    /// Upstream's edit: the message gets the new text (its photos stay),
    /// everything after it is dropped, and the request is sent again.
    @discardableResult
    public func edit(_ id: UUID, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEdit(id), let index = conversation.messages.firstIndex(where: { $0.id == id }) else { return false }
        var parts = conversation.messages[index].parts.filter { if case .image = $0 { return true } else { return false } }
        // The files attached to the message stay, like its photos.
        let old = conversation.messages[index].text
        let attached = old.range(of: "<user-attached-files>").map { "\n\n" + old[$0.lowerBound...] } ?? ""
        let edited = AssistantAttachments.stripped(trimmed) + attached
        if !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(.text(edited.trimmingCharacters(in: .whitespacesAndNewlines))) }
        guard !parts.isEmpty else { return false }
        conversation.messages[index].parts = parts
        conversation.messages[index].isInterrupted = false
        truncate(after: index, changed: index)
        if index == conversation.messages.firstIndex(where: { $0.role == .user }), conversation.titleSource != "user" {
            conversation.title = String(trimmed.prefix(60))
            conversation.titleSource = nil
            conversation.category = nil
        }
        start()
        return true
    }

    /// Upstream's rerun: this reply, and everything after it, is dropped and
    /// the user turn before it is answered again.
    @discardableResult
    public func rerun(_ id: UUID) -> Bool {
        guard !isRunning, let reply = conversation.messages.firstIndex(where: { $0.id == id }),
              conversation.messages[reply].role == .assistant,
              let turn = conversation.messages[..<reply].lastIndex(where: { $0.role == .user }) else { return false }
        truncate(after: turn, changed: nil)
        start()
        return true
    }

    /// Drops what follows `index`; a summary that no longer matches the
    /// history (its first kept message is gone, or covers a changed one) goes.
    private func truncate(after index: Int, changed: Int?) {
        if index + 1 < conversation.messages.count {
            conversation.messages.removeSubrange((index + 1)...)
        }
        if let compaction = conversation.compaction {
            let anchor = conversation.messages.firstIndex { $0.id == compaction.firstKeptMessageID }
            if anchor == nil || (changed.map { $0 < anchor! } ?? false) { conversation.compaction = nil }
        }
        failure = nil
        lastInputTokens = 0
    }

    public func stop() {
        guard let task else { return }
        task.cancel()
        resolveConsent(.deny)
    }

    /// Summarizes all but the last three user turns now (upstream's /compact).
    public func compactNow() {
        guard !isRunning, canCompact else { return }
        phase = .compacting
        task = Task { [weak self] in
            _ = await self?.compact()
            self?.finish()
        }
    }

    /// Sends the full history again (upstream's revert).
    public func undoCompaction() {
        guard !isRunning, conversation.compaction != nil else { return }
        conversation.compaction = nil
        persist()
    }

    /// There is an older stretch to fold and the model allows it.
    public var canCompact: Bool {
        guard let connection = routes.first,
              AssistantContextPolicy(contextWindow: window(connection)).manualCompactAllowed else { return false }
        return AssistantCompactor.keepIndex(in: conversation.messages, from: compactionStart) != nil
    }

    public func answer(_ answer: AssistantConsentAnswer) {
        resolveConsent(answer)
    }

    /// Wait for the current turn; for tests and callers that chain work.
    public func waitUntilIdle() async {
        await task?.value
    }

    // MARK: - Turn

    private func start() {
        failure = nil
        phase = .waiting
        onEvent?(.turnStarted)
        task = Task { [weak self] in
            await self?.runTurn()
            self?.finish()
        }
    }

    private func finish() {
        task = nil
        phase = .idle
        pendingConsent = nil
        conversation.updatedAt = now()
        persist()
        generateTitleIfNeeded()
        deliverCallbacks()
    }

    // MARK: - Sub agents

    /// A sub agent's result: a new message that starts a turn now, or when
    /// the current one ends (upstream's [Background task finished …]).
    public func deliver(_ callback: String) {
        pendingCallbacks.append(callback)
        if !isRunning { deliverCallbacks() }
    }

    private func deliverCallbacks() {
        guard !isRunning, !pendingCallbacks.isEmpty || !queue.isEmpty else { return }
        for text in pendingCallbacks {
            conversation.messages.append(AssistantMessage(role: .user, parts: [.text(text)], createdAt: now()))
        }
        pendingCallbacks = []
        deliverQueue()
        start()
    }

    // MARK: - Prompt queue

    /// A message typed while the Assistant was still working.
    public struct QueuedPrompt: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var text: String
        public var images: [AssistantImage]
    }

    /// Waiting messages, delivered after the current tool round or when the
    /// turn ends (also after Stop), several at once as one message.
    public private(set) var queue: [QueuedPrompt] = []

    public func unqueue(_ id: UUID) { queue.removeAll { $0.id == id } }

    @discardableResult
    private func deliverQueue() -> Bool {
        guard !queue.isEmpty else { return false }
        var parts: [AssistantPart] = queue.flatMap { $0.images.map { AssistantPart.image($0) } }
        let text = queue.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        if !text.isEmpty { parts.append(.text(text)) }
        queue = []
        conversation.messages.append(AssistantMessage(role: .user, parts: parts, createdAt: now()))
        return true
    }

    /// Read at the start of the model's next round of the running turn.
    func steer(_ text: String) -> Bool {
        guard isRunning else { return false }
        pendingSteers.append(text)
        return true
    }

    /// A child chat for a sub agent: the read tools of data this conversation
    /// was already allowed to read, never a writing or outside tool, never the
    /// sub agent tool itself (depth 1, as upstream).
    func makeChild(connections: [OpenMinisConnection], identity: String, rounds: Int) -> AssistantChat {
        let allowed = conversation.grantedScopes.intersection(policy.enabledScopes).union([.none])
        let childTools = tools.filter {
            $0.spec.effect == .read && allowed.contains($0.spec.scope) && $0.spec.name != SubAgentDefinition.toolName
                && $0.spec.name != UserAskTool.name
        }
        var childConversation = AssistantConversation(grantedScopes: allowed)
        childConversation.title = ""
        let child = AssistantChat(
            conversation: childConversation, connections: connections, tools: childTools,
            policy: AssistantPolicy(enabledScopes: allowed), instructions: "", seesImages: seesImages, store: nil,
            client: client, now: now, identity: identity
        )
        child.isUnattended = true
        child.roundLimit = rounds
        return child
    }

    /// Upstream's `helperWrapUpPrompt`.
    static func wrapUpPrompt(timeUp: Bool) -> String {
        let why = timeUp ? "Your time budget is up." : "You have used all of your tool rounds."
        return """
        [\(why) Tools are no longer available for this turn.]
        Write your final answer NOW from what you already have. It must contain the complete deliverable itself — the full report, document, list or answer the task asked for — not a description of what you did, not a pointer to a file, not a request for more time. Mark anything you could not verify as unverified. This message is returned to the parent agent verbatim.
        """
    }

    private var offeredTools: [any AssistantTool] {
        tools.filter {
            policy.offers($0.spec)
                // Upstream: no cards where no one can answer (sub agents, scheduled tasks).
                && !(isUnattended && $0.spec.name == UserAskTool.name)
                && !(conversation.memoryWritesOff == true && $0.spec.scope == .memory && $0.spec.effect != .read)
        }
    }

    private func runTurn() async {
        let detector = ToolLoopDetector()
        var connectionIndex = 0
        for round in 1...roundLimit {
            guard !Task.isCancelled else { return stopped() }
            for text in pendingSteers {
                conversation.messages.append(AssistantMessage(role: .user, parts: [.text("[Steer from the parent agent] " + text)], createdAt: now()))
            }
            pendingSteers = []
            var offered = offeredTools
            if isUnattended, round == roundLimit {
                conversation.messages.append(AssistantMessage(role: .user, parts: [.text(Self.wrapUpPrompt(timeUp: false))], createdAt: now()))
                offered = []
            }
            offloadIfNeeded(tools: offered)
            if needsCompaction(tools: offered) {
                _ = await compact()
                guard !Task.isCancelled else { return stopped() }
            }
            guard let reply = await streamReply(tools: offered, connectionIndex: &connectionIndex) else { return }
            if Task.isCancelled { return stopped() }
            let calls = conversation.messages[reply].toolCalls
            guard !calls.isEmpty else {
                onEvent?(.turnFinished(rounds: round))
                return
            }
            await runTools(calls, offered: offered, detector: detector)
            if Task.isCancelled { persist(); return stopped() }
            deliverQueue()
            persist()
        }
        fail(.tooManySteps)
    }

    private func stopped() {
        if let index = conversation.messages.indices.last, conversation.messages[index].role == .assistant {
            conversation.messages[index].isInterrupted = true
        }
        onEvent?(.turnStopped)
    }

    private func fail(_ failure: AssistantFailure) {
        self.failure = failure
        onEvent?(.turnFailed(failure))
    }

    /// Streams one assistant message into the conversation; returns its index,
    /// or nil when the turn ends (failure, stop, empty reply).
    private func streamReply(tools: [any AssistantTool], connectionIndex: inout Int) async -> Int? {
        // A refreshed sign-in brings its connections with each request.
        guard refreshConnections != nil || !routes.isEmpty else {
            fail(.noConnection)
            return nil
        }
        let system = systemPrompt(tools: tools)
        let definitions = tools.map(\.spec.definition)
        var compactedAfterOverflow = false
        while true {
            if let refreshConnections {
                connections = await refreshConnections()
                guard !Task.isCancelled else { stopped(); return nil }
                guard !routes.isEmpty else { fail(.noConnection); return nil }
                connectionIndex = min(connectionIndex, routes.count - 1)
            }
            let history = conversation.agentMessages(reasoning: reasoning, seesImages: seesImages)
            conversation.messages.append(AssistantMessage(role: .assistant, parts: [], createdAt: now()))
            let index = conversation.messages.count - 1
            let id = conversation.messages[index].id
            var stopReason: AgentStopReason?
            phase = .waiting
            do {
                var connection = routes[connectionIndex]
                connection.thinkingLevel = thinkingLevel == .off ? nil : thinkingLevel.rawValue
                AssistantLog.shared.write("Chat", "request \(connection.model) · \(history.count) messages · \(definitions.count) tools")
                let stream = try await client.stream(
                    connection: connection, seesImages: seesImages,
                    messages: history, system: system, tools: definitions, maxTokens: Self.maxOutputTokens
                )
                for try await event in stream {
                    if Task.isCancelled { break }
                    switch event {
                    case .textDelta(let delta):
                        phase = .streaming
                        appendText(delta, at: index)
                    case .toolCallComplete(let callId, let name, let args, _):
                        let title = AssistantArguments(args).title
                        conversation.messages[index].parts.append(.toolCall(AssistantToolCall(
                            id: callId.isEmpty ? "call_\(UUID().uuidString.prefix(8))" : callId,
                            name: name, title: title, argumentsJSON: Self.json(args)
                        )))
                    case .reasoningContent(let content):
                        reasoning[id, default: (nil, nil)].content = content
                    case .reasoningEcho(let echo):
                        reasoning[id, default: (nil, nil)].echo = echo
                    case .usage(let usage):
                        AssistantLog.shared.write("Chat", "usage in \(usage.inputTokens) out \(usage.outputTokens) cache read \(usage.cacheReadInputTokens ?? 0) write \(usage.cacheCreationInputTokens ?? 0)")
                        lastInputTokens = usage.inputTokens + (usage.cacheReadInputTokens ?? 0) + (usage.cacheCreationInputTokens ?? 0)
                        conversation.messages[index].usage = AssistantUsage(
                            input: usage.inputTokens, output: usage.outputTokens,
                            cacheRead: usage.cacheReadInputTokens ?? 0, cacheWrite: usage.cacheCreationInputTokens ?? 0,
                            model: connection.model
                        )
                    case .done(let reason):
                        stopReason = reason
                        AssistantLog.shared.write("Chat", "reply done: \(reason)")
                    default:
                        break
                    }
                }
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    dropIfEmpty(index)
                    stopped()
                    return nil
                }
                let produced = !conversation.messages[index].parts.isEmpty
                AssistantLog.shared.write("Chat", "request failed: \(error.localizedDescription)", level: "ERROR")
                // Upstream compacts once when the provider refuses the request
                // as too long, then sends it again.
                if !produced, !compactedAfterOverflow, Self.isOverflow(error), canCompact {
                    conversation.messages.remove(at: index)
                    compactedAfterOverflow = true
                    if await compact() { continue }
                    conversation.messages.append(AssistantMessage(role: .assistant, parts: [], createdAt: now()))
                }
                if !produced, Self.canHandOver(error), connectionIndex + 1 < routes.count {
                    conversation.messages.remove(at: index)
                    connectionIndex += 1
                    continue
                }
                conversation.messages[index].isInterrupted = true
                dropIfEmpty(index)
                fail(AssistantFailure(error))
                return nil
            }
            if Task.isCancelled {
                dropIfEmpty(index)
                stopped()
                return nil
            }
            if conversation.messages[index].parts.isEmpty {
                conversation.messages.remove(at: index)
                fail(stopReason == .refusal ? .refused : .emptyReply)
                return nil
            }
            if stopReason == .maxTokens, conversation.messages[index].toolCalls.isEmpty {
                conversation.messages[index].isInterrupted = true
            }
            return index
        }
    }

    private func appendText(_ delta: String, at index: Int) {
        if case .text(let existing)? = conversation.messages[index].parts.last {
            conversation.messages[index].parts[conversation.messages[index].parts.count - 1] = .text(existing + delta)
        } else {
            conversation.messages[index].parts.append(.text(delta))
        }
    }

    private func dropIfEmpty(_ index: Int) {
        if index < conversation.messages.count, conversation.messages[index].parts.isEmpty {
            conversation.messages.remove(at: index)
        }
    }

    // MARK: - Tools

    /// Upstream's concurrent dispatch (`+ConcurrentTools`): consent is asked
    /// call by call in order (one question at a time), then the allowed
    /// calls run together, at most `maxConcurrentTools` at once, a read that
    /// follows a write in the same batch waiting for it (`BatchToolOrder`),
    /// and the results go back in the order the model asked.
    static let maxConcurrentTools = 10

    private enum PreparedTool {
        case finished(AssistantToolResult, AssistantToolStatus)
        case ready(any AssistantTool, AssistantArguments, label: String)
    }

    private func runTools(_ calls: [AssistantToolCall], offered: [any AssistantTool], detector: ToolLoopDetector) async {
        var outcomes: [Int: (AssistantToolResult, AssistantToolStatus)] = [:]
        var ready: [Int: (any AssistantTool, AssistantArguments, String)] = [:]
        for (index, call) in calls.enumerated() {
            if Task.isCancelled {
                outcomes[index] = (AssistantToolResult(callId: call.id, name: call.name, content: "Cancelled: the user stopped the reply.", isError: true), .cancelled)
                continue
            }
            switch await prepareTool(call, offered: offered, detector: detector) {
            case .finished(let result, let status): outcomes[index] = (result, status)
            case .ready(let tool, let arguments, let label): ready[index] = (tool, arguments, label)
            }
        }
        let names = calls.map(\.name)
        var running: [Int: String] = [:]
        func showRunning() {
            let labels = running.keys.sorted().compactMap { running[$0] }
            if let first = labels.first { phase = .runningTool(title: labels.count == 1 ? first : "\(first) +\(labels.count - 1)") }
        }
        await withTaskGroup(of: (Int, AssistantToolResult, AssistantToolStatus).self) { group in
            @MainActor func harvest() async -> Bool {
                guard let (index, result, status) = await group.next() else { return false }
                outcomes[index] = (result, status)
                setStatus(status, for: calls[index].id)
                running[index] = nil
                showRunning()
                return true
            }
            for index in calls.indices {
                guard let (tool, arguments, label) = ready[index] else { continue }
                while running.count >= Self.maxConcurrentTools, await harvest() {}
                let writers = BatchToolOrder.writersBefore(index: index, in: names)
                while writers.contains(where: { outcomes[$0] == nil && ready[$0] != nil }), await harvest() {}
                let call = calls[index]
                guard !Task.isCancelled else {
                    outcomes[index] = (AssistantToolResult(callId: call.id, name: call.name, content: "Cancelled: the user stopped the reply.", isError: true), .cancelled)
                    continue
                }
                running[index] = label
                showRunning()
                group.addTask { @MainActor in
                    let (result, status) = await self.performTool(call, tool: tool, arguments: arguments, detector: detector)
                    return (index, result, status)
                }
            }
            while await harvest() {}
        }
        var results: [AssistantPart] = []
        for (index, call) in calls.enumerated() {
            let (result, status) = outcomes[index] ?? (AssistantToolResult(callId: call.id, name: call.name, content: "Cancelled: the user stopped the reply.", isError: true), .cancelled)
            setStatus(status, for: call.id)
            results.append(.toolResult(result))
        }
        conversation.messages.append(AssistantMessage(role: .tool, parts: results, createdAt: now()))
    }

    private func prepareTool(
        _ call: AssistantToolCall, offered: [any AssistantTool], detector: ToolLoopDetector
    ) async -> PreparedTool {
        let args = call.arguments
        func result(_ text: String, error: Bool, images: [AssistantImage] = []) -> AssistantToolResult {
            AssistantToolResult(callId: call.id, name: call.name, content: text, isError: error, images: images)
        }

        let pre = detector.check(toolName: call.name, params: args)
        if pre.level == .critical, let message = pre.message {
            detector.record(toolName: call.name, params: args, result: nil, errorMessage: message, toolCallId: call.id)
            return .finished(result(message, error: true), .failed)
        }
        // Upstream: a tool that is not in the list does not exist.
        guard let tool = offered.first(where: { $0.spec.name == call.name }) else {
            let message = "Unknown tool: \(call.name). Use only the tools you were given."
            detector.record(toolName: call.name, params: args, result: nil, errorMessage: message, toolCallId: call.id)
            return .finished(result(message, error: true), .failed)
        }
        let spec = tool.spec
        let arguments = AssistantArguments(args)
        let label = call.title.isEmpty ? spec.name : call.title
        if spec.name == UserAskTool.name {
            let (text, error) = await runAsk(call)
            detector.record(toolName: call.name, params: args, result: error ? nil : text, errorMessage: error ? text : nil, toolCallId: call.id)
            report(spec, error ? .failed : .done)
            return .finished(result(text, error: error), error ? .failed : .done)
        }

        // Consent.
        switch spec.effect {
        case .read:
            let scope = tool.readScope(arguments)
            if scope != .none, !conversation.grantedScopes.contains(scope) {
                switch await ask(.read(scope, title: label)) {
                case .allowForConversation: conversation.grantedScopes.insert(scope)
                case .allow: break
                case .deny:
                    report(spec, .declined)
                    return .finished(result("The user did not allow reading their \(scope.rawValue) data. Do not ask again in this reply; carry on without it.", error: true), .declined)
                }
            }
        case .writeDaypost, .outside:
            guard let preview = await tool.preview(arguments) else {
                report(spec, .failed)
                return .finished(result("Invalid arguments for \(spec.name).", error: true), .failed)
            }
            if await tool.needsConfirmation(arguments), await ask(.action(preview, effect: spec.effect)) == .deny {
                report(spec, .declined)
                return .finished(result("The user declined: \(preview.verb). Nothing was changed.", error: true), .declined)
            }
        }
        guard !Task.isCancelled else {
            return .finished(result("Cancelled: the user stopped the reply.", error: true), .cancelled)
        }

        return .ready(tool, arguments, label: label)
    }

    private func performTool(
        _ call: AssistantToolCall, tool: any AssistantTool, arguments: AssistantArguments, detector: ToolLoopDetector
    ) async -> (AssistantToolResult, AssistantToolStatus) {
        let args = call.arguments
        let spec = tool.spec
        func result(_ text: String, error: Bool, images: [AssistantImage] = []) -> AssistantToolResult {
            AssistantToolResult(callId: call.id, name: call.name, content: text, isError: error, images: images)
        }
        var output: AssistantToolOutput
        let started = Date()
        do {
            output = try await tool.run(arguments)
        } catch {
            output = .failure("\(spec.name) failed: \(error.localizedDescription)")
        }
        AssistantLog.shared.write("Tool", "\(spec.name) \(output.isError ? "failed" : "ok") in \(Int(Date().timeIntervalSince(started) * 1000)) ms",
                                  level: output.isError ? "WARN" : "INFO")
        if !seesImages { output.images = [] }

        var text = output.text
        let post = detector.record(
            toolName: call.name, params: args,
            result: output.isError ? nil : text, errorMessage: output.isError ? text : nil, toolCallId: call.id
        )
        if post.level == .warning, let warning = post.message {
            text += "\n\n" + warning
        }
        if detector.recordToolTitle(params: args, titleDeclared: true) != nil {
            text = ToolTitleReminder.appending(to: text)
        }
        let status: AssistantToolStatus = output.isError ? .failed : .done
        report(spec, status)
        return (result(text, error: output.isError, images: output.images), status)
    }

    private func report(_ spec: AssistantToolSpec, _ outcome: AssistantToolStatus) {
        onEvent?(.toolFinished(scope: spec.scope, effect: spec.effect, outcome: outcome))
    }

    private func setStatus(_ status: AssistantToolStatus, for callId: String) {
        for m in conversation.messages.indices.reversed() {
            for p in conversation.messages[m].parts.indices {
                if case .toolCall(var call) = conversation.messages[m].parts[p], call.id == callId {
                    call.status = status
                    conversation.messages[m].parts[p] = .toolCall(call)
                    return
                }
            }
        }
    }

    // MARK: - user_ask

    /// Upstream's user_ask run: parse, show the card, wait for the answer,
    /// a timeout or Stop, and return `UserAskResolver`'s JSON.
    private func runAsk(_ call: AssistantToolCall) async -> (String, Bool) {
        let request: UserAskRequest
        switch UserAskParser.parse(call.arguments) {
        case .success(let parsed): request = parsed
        case .failure(let error): return (error.message, true)
        }
        guard !isUnattended else { return (UserAskResolver.encode(UserAskResolver.unavailable(request.questions)), false) }
        pendingAsk = PendingAsk(requestId: UUID().uuidString, sessionId: conversation.id.uuidString, toolCallId: call.id,
                                questions: request.questions, createdAt: askClock(), timeoutMinutes: askTimeoutMinutes)
        pendingAsk?.sessionTitle = conversation.title
        let previous = phase
        phase = .awaitingConsent
        defer { phase = previous }
        while var ask = pendingAsk, ask.state == .pending {
            if Task.isCancelled {
                ask.resolveDismissed(.stopped)
            } else if ask.isExpired(at: askClock()) {
                ask.resolveTimedOut()
            } else {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            pendingAsk = ask
        }
        var finished = pendingAsk
        pendingAsk = nil
        let json = finished?.consume() ?? UserAskResolver.encode(UserAskResolver.dismissed(request.questions))
        return (json, false)
    }

    /// The card changed a draft answer or moved between questions.
    public func updateAsk(_ change: (inout PendingAsk) -> Void) {
        guard var ask = pendingAsk, ask.state == .pending else { return }
        change(&ask)
        ask.noteInteraction(at: askClock())
        pendingAsk = ask
    }

    /// Next / Submit / a confirm button on question `index`; the answers go
    /// back once every question is submitted.
    @discardableResult
    public func submitAsk(_ index: Int) -> UserAskSubmitOutcome {
        guard var ask = pendingAsk else { return .rejected }
        let outcome = ask.submit(index, now: askClock())
        if outcome == .complete { ask.resolveAnswered(source: .app) }
        pendingAsk = ask
        return outcome
    }

    /// The user closed the card without answering.
    public func dismissAsk() {
        guard var ask = pendingAsk else { return }
        ask.resolveDismissed(.userClosedCard)
        pendingAsk = ask
    }

    // MARK: - Consent

    private func ask(_ request: AssistantConsentRequest) async -> AssistantConsentAnswer {
        guard !Task.isCancelled, !isUnattended else { return .deny }
        let previous = phase
        defer { phase = previous }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                consentContinuation = continuation
                pendingConsent = request
                phase = .awaitingConsent
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveConsent(.deny) }
        }
    }

    private func resolveConsent(_ answer: AssistantConsentAnswer) {
        guard let continuation = consentContinuation else { return }
        consentContinuation = nil
        pendingConsent = nil
        continuation.resume(returning: answer)
    }

    // MARK: - Helpers

    private func persist() {
        guard let store, !conversation.messages.isEmpty else { return }
        try? store.save(conversation)
    }

    private func systemPrompt(tools: [any AssistantTool]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var lines = [
            identity.isEmpty ? AssistantSoul.identitySection(nil) : identity,
            "Now: \(formatter.string(from: now())) (\(TimeZone.current.identifier)).",
            "Answer in the user's language. Be brief and concrete.",
            "Tools that save, create or hand off something show the user a confirmation themselves: call them directly, do not ask for permission in text first. If the user declines, accept it.",
            "Never claim you sent an email or changed something unless a tool result says it was done.",
        ]
        let disabled = AssistantScope.allCases.filter { $0 != .none && !policy.enabledScopes.contains($0) }
        if !disabled.isEmpty {
            lines.append("Switched off by the user in Assistant settings: \(disabled.map(\.rawValue).joined(separator: ", ")). If a request needs one, say it can be turned on in Me › AI › Assistant.")
        }
        if !instructions.isEmpty { lines.append(instructions) }
        if let live = liveInstructions?(), !live.isEmpty { lines.append(live) }
        if let context = conversation.context, !context.isEmpty { lines.append("Context the user opened this chat with:\n\(context)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Titles

    @ObservationIgnored private var titleTask: Task<Void, Never>?
    /// The app turns this on; tests and sub agents leave it off.
    @ObservationIgnored public var generatesTitles = false

    /// Upstream's title generation: once there is an answer, the helper model
    /// names the chat (never the chat's own model, so it costs a small call).
    func generateTitleIfNeeded() {
        guard generatesTitles, !isUnattended, conversation.titleSource == nil, titleTask == nil, !helperConnections.isEmpty,
              conversation.messages.contains(where: { $0.role == .assistant && !$0.text.isEmpty }) else { return }
        let messages = conversation.messages
        let connections = helperConnections
        let client = client
        let id = conversation.id
        titleTask = Task { [weak self] in
            let result = await AssistantTitler.generate(messages, connections: connections, client: client)
            guard let self else { return }
            self.titleTask = nil
            guard let result, self.conversation.id == id, self.conversation.titleSource == nil else { return }
            self.conversation.title = result.title
            self.conversation.titleSource = result.model
            self.conversation.category = result.category
            self.persist()
        }
    }

    func waitForTitle() async { await titleTask?.value }

    /// The user's own name for the chat; the helper leaves it alone after.
    /// Files, pins or renames this chat from the chat list while it is open,
    /// so its next save keeps the change; newer, so sync carries it.
    public func organize(_ change: (inout AssistantConversation) -> Void) {
        change(&conversation)
        conversation.updatedAt = max(conversation.updatedAt, Date())
        persist()
    }

    /// Swaps the tools with these names for new ones (a chat's MCP servers
    /// changed); the next request offers them.
    public func replaceTools(named names: Set<String>, with replacements: [any AssistantTool]) {
        tools = tools.filter { !names.contains($0.spec.name) } + replacements
    }

    public func rename(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        conversation.title = String(trimmed.prefix(80))
        conversation.titleSource = "user"
        persist()
    }

    // MARK: - Compaction

    private var compactionStart: Int {
        guard let compaction = conversation.compaction else { return 0 }
        return conversation.messages.firstIndex { $0.id == compaction.firstKeptMessageID } ?? 0
    }

    private func window(_ connection: OpenMinisConnection) -> Int {
        if let known = windows[connection.model] { return known }
        let value = contextWindow(connection)
        windows[connection.model] = value
        return value
    }

    /// Where offloaded tool output is saved; nil turns offloading off.
    public var offloadStore: AssistantOffloadStore?

    /// Upstream's offload tier: at the threshold, the largest older tool
    /// outputs and file_write contents go to files until the target is met.
    func offloadIfNeeded(tools: [any AssistantTool]) {
        guard let store = offloadStore, let connection = routes.first else { return }
        let policy = AssistantOffloadPolicy(contextWindow: window(connection))
        guard policy.threshold > 0 else { return }
        var current = measuredTokens(tools: tools)
        guard current >= policy.threshold else { return }
        var moved = conversation.offloads ?? [:]
        let before = moved.count
        for candidate in conversation.offloadCandidates(from: compactionStart) {
            guard current > policy.target else { break }
            guard let path = store.save(candidate.content, chat: conversation.id, toolName: candidate.toolName, callId: candidate.callId) else { continue }
            moved[candidate.key] = AssistantOffload(path: path, tokens: candidate.tokens, bytes: candidate.content.utf8.count)
            current -= candidate.tokens
        }
        guard moved.count > before else { return }
        conversation.offloads = moved
        // The provider's last count no longer describes what is sent.
        lastInputTokens = 0
        persist()
    }

    /// Upstream's `publishContextUsage`: the newest reported context against
    /// the model's window. A report from before the latest compaction no
    /// longer describes what is sent, so the history is measured instead.
    /// Nil when either side is unknown.
    public var contextUsage: AssistantContextUsage? {
        guard let connection = routes.first else { return nil }
        let windowTokens = window(connection)
        guard windowTokens > 0 else { return nil }
        var used = 0
        if let index = conversation.messages.lastIndex(where: { $0.role == .assistant && ($0.usage?.context ?? 0) > 0 }) {
            used = conversation.messages[index].usage?.context ?? 0
            if index < compactionStart {
                used = AssistantContextPolicy.estimateTokens(conversation.agentMessages(reasoning: reasoning, seesImages: seesImages))
            }
        }
        if isRunning, lastInputTokens > 0 { used = lastInputTokens }
        return used > 0 ? AssistantContextUsage(usedTokens: used, windowTokens: windowTokens) : nil
    }

    /// The request about to go out reaches upstream's compact threshold.
    func needsCompaction(tools: [any AssistantTool]) -> Bool {
        guard let connection = routes.first else { return false }
        let threshold = AssistantContextPolicy(contextWindow: window(connection)).compactThreshold
        guard threshold > 0 else { return false }
        return measuredTokens(tools: tools) >= threshold && canCompact
    }

    func measuredTokens(tools: [any AssistantTool]) -> Int {
        let history = conversation.agentMessages(reasoning: reasoning, seesImages: seesImages)
        let definitions = tools.map(\.spec.definition)
        let schema = (try? JSONSerialization.data(withJSONObject: definitions.map { ["name": $0.name, "description": $0.description, "parameters": $0.parameters.keys.sorted()] }))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        let estimate = AssistantContextPolicy.estimateTokens(history)
            + AssistantContextPolicy.estimateTokens(systemPrompt(tools: tools))
            + AssistantContextPolicy.estimateTokens(schema)
        return max(estimate, lastInputTokens)
    }

    /// Folds everything before the last three user turns into a summary.
    @discardableResult
    func compact() async -> Bool {
        let start = compactionStart
        guard let keep = AssistantCompactor.keepIndex(in: conversation.messages, from: start) else { return false }
        let previousPhase = phase
        phase = .compacting
        defer { if phase == .compacting { phase = previousPhase == .compacting ? .waiting : previousPhase } }
        var candidates = helperConnections
        for connection in routes where !candidates.contains(connection) { candidates.append(connection) }
        let folded = Array(conversation.messages[start..<keep])
        let anchor = conversation.messages[keep].id
        do {
            let result = try await AssistantCompactor.summarize(
                folded, previous: conversation.compaction?.summary, connections: candidates,
                client: client, window: { [unowned self] in self.window($0) }
            )
            guard !Task.isCancelled else { return false }
            conversation.compaction = AssistantCompaction(summary: result.summary, firstKeptMessageID: anchor, createdAt: now(), model: result.model)
            lastInputTokens = 0
            compactionError = nil
            persist()
            return true
        } catch {
            compactionError = error.localizedDescription
            return false
        }
    }

    static func isOverflow(_ error: Error) -> Bool {
        if let llm = error as? LLMError { return llm.isProviderSizeLike }
        let text = error.localizedDescription.lowercased()
        return text.contains("context") && (text.contains("too long") || text.contains("exceed"))
    }

    static func canHandOver(_ error: Error) -> Bool {
        if let error = error as? LLMError { return error.isFallbackable || error.isRetryable }
        return error is URLError
    }

    static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Ported from OpenMinis's `BatchToolOrder` (`AIChatViewModel+ConcurrentTools.swift`,
/// GPL-3.0): which calls of one tool batch must wait for which. A reader
/// waits for every writer before it in the batch, because models write a
/// file and read it in the same turn; nothing else is ordered. [Daypost]
/// There is no shell or read_image; file_delete writes and file_list reads.
enum BatchToolOrder {
    static let writers: Set<String> = ["file_write", "file_edit", "file_delete"]
    static let readers: Set<String> = ["file_read", "file_list"]

    /// Indices of the writers a call at `index` must wait for (empty when it
    /// is not a reader, or no writer precedes it).
    static func writersBefore(index: Int, in names: [String]) -> [Int] {
        guard names.indices.contains(index), readers.contains(names[index]) else { return [] }
        return names[..<index].indices.filter { writers.contains(names[$0]) }
    }
}
