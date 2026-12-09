import XCTest
@testable import OpenMinisProviders

/// The Assistant's agent loop against a scripted model: no network.
@MainActor
final class AssistantChatTests: XCTestCase {
    private let connection = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")
    private let backup = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://b.example.com", model: "m")

    private func chat(
        _ client: ScriptedClient, tools: [any AssistantTool] = [],
        scopes: Set<AssistantScope> = [.journal, .calendar], connections: [OpenMinisConnection]? = nil,
        store: AssistantStore? = nil
    ) -> AssistantChat {
        AssistantChat(
            conversation: AssistantConversation(), connections: connections ?? [connection], tools: tools,
            policy: AssistantPolicy(enabledScopes: scopes), instructions: "", seesImages: true, store: store,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    /// Answers consent requests as they appear.
    private func answering(_ chat: AssistantChat, with answers: [AssistantConsentAnswer]) async -> [AssistantConsentRequest] {
        var asked: [AssistantConsentRequest] = []
        var remaining = answers
        while chat.isRunning {
            if let request = chat.pendingConsent {
                asked.append(request)
                chat.answer(remaining.isEmpty ? .deny : remaining.removeFirst())
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return asked
    }

    func testAReplyStreamsIntoTheConversation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AssistantStore(directory: folder)
        let client = ScriptedClient([[.textDelta("Hel"), .textDelta("lo."), .done(stopReason: .endTurn)]])
        let chat = chat(client, store: store)
        var events: [AssistantEvent] = []
        chat.onEvent = { events.append($0) }

        chat.send("How was my week?")
        await chat.waitUntilIdle()

        XCTAssertEqual(chat.conversation.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(chat.conversation.messages.last?.text, "Hello.")
        XCTAssertEqual(chat.conversation.title, "How was my week?")
        XCTAssertNil(chat.failure)
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertEqual(events, [.turnStarted, .turnFinished(rounds: 1)])
        XCTAssertEqual(try store.load(chat.conversation.id), chat.conversation)
        XCTAssertEqual(store.list().map(\.id), [chat.conversation.id])
        try store.deleteAll()
    }

    func testRefreshedConnectionsAreAskedBeforeEveryRequest() async {
        let fresh = OpenMinisConnection(api: .openAIResponses, apiKey: "token-1", baseURL: "https://api.openai.com/v1", appendsV1: false, model: "plan")
        let tool = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: "3 entries")
        let client = ScriptedClient([
            [.toolCallComplete(id: "c1", name: "journal_search", args: ["tool_title": "Search"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Done."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, tools: [tool], connections: [])
        var asked = 0
        chat.refreshConnections = {
            asked += 1
            var connection = fresh
            connection.apiKey = "token-\(asked)"
            return [connection, self.backup]
        }
        chat.send("Search")
        _ = await answering(chat, with: [.allowForConversation])
        await chat.waitUntilIdle()
        XCTAssertNil(chat.failure)
        XCTAssertEqual(client.connections.map(\.apiKey), ["token-1", "token-2"])
        XCTAssertEqual(asked, 2)
    }

    func testNoRefreshedConnectionFailsTheTurn() async {
        let chat = chat(ScriptedClient([]), connections: [])
        chat.refreshConnections = { [] }
        chat.send("Hi")
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.failure, .noConnection)
    }

    func testAReadToolAsksOnceThenFeedsItsResultBack() async {
        let tool = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: "3 entries")
        let client = ScriptedClient([
            [.toolCallComplete(id: "c1", name: "journal_search", args: ["tool_title": "Search", "q": "x"], metadata: nil), .done(stopReason: .toolUse)],
            [.toolCallComplete(id: "c2", name: "journal_search", args: ["tool_title": "Search", "q": "y"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Done."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, tools: [tool])
        chat.send("Find it")
        let asked = await answering(chat, with: [.allowForConversation])

        XCTAssertEqual(asked, [.read(.journal, title: "Search")])
        XCTAssertEqual(tool.runs, 2)
        XCTAssertEqual(chat.conversation.grantedScopes, [.journal])
        XCTAssertEqual(chat.conversation.messages.last?.text, "Done.")
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.done, .done])
        // The second request carried the first tool result back.
        let second = client.requests[1]
        guard case .toolResult(let id, _, let content, let isError, _, _, _, _, _)? = second.last?.parts.first else {
            return XCTFail("no tool result sent")
        }
        XCTAssertEqual(id, "c1")
        XCTAssertFalse(isError)
        XCTAssertTrue(content.hasPrefix("3 entries"))
        XCTAssertEqual(client.toolNames[0], ["journal_search"])
    }

    func testDeclinedReadDoesNotRun() async {
        let tool = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: "secret")
        let client = ScriptedClient([
            [.toolCallComplete(id: "c1", name: "journal_search", args: ["tool_title": "t"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("OK."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, tools: [tool])
        chat.send("Go")
        _ = await answering(chat, with: [.deny])
        XCTAssertEqual(tool.runs, 0)
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).first?.status, .declined)
        XCTAssertTrue(chat.conversation.grantedScopes.isEmpty)
    }

    func testAnOutsideActionIsConfirmedEveryTime() async {
        let tool = FakeTool(name: "calendar_create", scope: .calendar, effect: .outside, output: "Created")
        let call: AgentStreamEvent = .toolCallComplete(id: "c", name: "calendar_create", args: ["tool_title": "Add"], metadata: nil)
        let client = ScriptedClient([
            [call, .done(stopReason: .toolUse)],
            [.toolCallComplete(id: "d", name: "calendar_create", args: ["tool_title": "Add"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Added one."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, tools: [tool])
        chat.send("Add two")
        let asked = await answering(chat, with: [.allowForConversation, .deny])

        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.first, .action(AssistantActionPreview(verb: "Do calendar_create"), effect: .outside))
        XCTAssertEqual(tool.runs, 1)
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.done, .declined])
    }

    func testASwitchedOffScopeIsNotOffered() async {
        let tool = FakeTool(name: "mail_search", scope: .email, effect: .read, output: "mail")
        let client = ScriptedClient([
            [.toolCallComplete(id: "c", name: "mail_search", args: ["tool_title": "t"], metadata: nil), .done(stopReason: .toolUse)],
            [.textDelta("Email is off."), .done(stopReason: .endTurn)],
        ])
        let chat = chat(client, tools: [tool], scopes: [.journal])
        chat.send("Check mail")
        await chat.waitUntilIdle()

        XCTAssertEqual(client.toolNames[0], [])
        XCTAssertEqual(tool.runs, 0)
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).first?.status, .failed)
        XCTAssertTrue(client.systems[0].contains("email"))
    }

    func testStoppingWhileAskingAnswersEveryCall() async {
        let tool = FakeTool(name: "calendar_create", scope: .calendar, effect: .outside, output: "x")
        let client = ScriptedClient([[
            .toolCallComplete(id: "a", name: "calendar_create", args: ["tool_title": "1"], metadata: nil),
            .toolCallComplete(id: "b", name: "calendar_create", args: ["tool_title": "2"], metadata: nil),
            .done(stopReason: .toolUse),
        ]])
        let chat = chat(client, tools: [tool])
        var events: [AssistantEvent] = []
        chat.onEvent = { events.append($0) }
        chat.send("Add")
        while chat.pendingConsent == nil { await Task.yield() }
        chat.stop()
        await chat.waitUntilIdle()

        XCTAssertEqual(tool.runs, 0)
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertNil(chat.pendingConsent)
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.declined, .cancelled])
        // Every call has its result, so the next request is valid.
        let history = chat.conversation.agentMessages()
        let uses = history.flatMap(\.parts).filter { if case .toolUse = $0 { return true } else { return false } }
        let results = history.flatMap(\.parts).filter { if case .toolResult = $0 { return true } else { return false } }
        XCTAssertEqual(uses.count, 2)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(events.last, .turnStopped)
    }

    func testARefusedKeyHandsOverToTheNextConnection() async {
        let client = ScriptedClient([[.textDelta("From B."), .done(stopReason: .endTurn)]])
        client.failFirst = LLMError.invalidAPIKey(detail: "")
        let chat = chat(client, connections: [connection, backup])
        chat.send("Hi")
        await chat.waitUntilIdle()
        XCTAssertEqual(client.connections, [connection, backup])
        XCTAssertEqual(chat.conversation.messages.last?.text, "From B.")
        XCTAssertNil(chat.failure)
    }

    func testFailuresAreReported() async {
        let empty = ScriptedClient([[.done(stopReason: .endTurn)]])
        let a = chat(empty)
        a.send("Hi")
        await a.waitUntilIdle()
        XCTAssertEqual(a.failure, .emptyReply)
        XCTAssertEqual(a.conversation.messages.map(\.role), [.user])

        let refused = ScriptedClient([[.done(stopReason: .refusal)]])
        let b = chat(refused)
        b.send("Hi")
        await b.waitUntilIdle()
        XCTAssertEqual(b.failure, .refused)

        let none = chat(ScriptedClient([]), connections: [])
        none.send("Hi")
        await none.waitUntilIdle()
        XCTAssertEqual(none.failure, .noConnection)

        let network = ScriptedClient([])
        network.failFirst = LLMError.rateLimited
        let c = chat(network)
        c.send("Hi")
        await c.waitUntilIdle()
        XCTAssertEqual(c.failure, .rateLimited)
    }

    func testRetryDropsTheFailedReplyAndAsksAgain() async {
        let client = ScriptedClient([[.done(stopReason: .endTurn)], [.textDelta("Second try."), .done(stopReason: .endTurn)]])
        let chat = chat(client)
        chat.send("Hi")
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.failure, .emptyReply)
        chat.retry()
        await chat.waitUntilIdle()
        XCTAssertNil(chat.failure)
        XCTAssertEqual(chat.conversation.messages.map(\.text), ["Hi", "Second try."])
    }

    func testARunawayLoopStopsAtTheRoundCap() async {
        let tool = FakeTool(name: "now", scope: .none, effect: .read, output: "12:00")
        let rounds = Array(repeating: [AgentStreamEvent.toolCallComplete(id: "", name: "now", args: ["tool_title": "t"], metadata: nil), .done(stopReason: .toolUse)], count: AssistantChat.maxRounds + 2)
        let client = ScriptedClient(rounds)
        let chat = chat(client, tools: [tool])
        chat.send("Loop")
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.failure, .tooManySteps)
        XCTAssertEqual(client.requests.count, AssistantChat.maxRounds)
        // Calls with no id got one of their own.
        XCTAssertFalse(chat.conversation.messages.flatMap(\.toolCalls).contains { $0.id.isEmpty })
    }

    func testHistoryLeavesOutUnansweredCallsAndOldImages() {
        let image = AssistantImage(data: Data([1, 2, 3]))
        var conversation = AssistantConversation()
        for index in 0..<22 {
            conversation.messages.append(AssistantMessage(role: .user, parts: [.image(image), .text("photo \(index)")]))
            conversation.messages.append(AssistantMessage(role: .assistant, parts: [.text("ok")]))
        }
        conversation.messages.append(AssistantMessage(role: .assistant, parts: [
            .text("Let me look"),
            .toolCall(AssistantToolCall(id: "x", name: "t", title: "", argumentsJSON: "{}")),
        ], isInterrupted: true))
        let history = conversation.agentMessages()
        let images = history.flatMap(\.parts).filter { if case .imageData = $0 { return true } else { return false } }
        XCTAssertEqual(images.count, AssistantConversation.imageKeepCount)
        XCTAssertTrue(history.flatMap(\.parts).contains { if case .text(let text) = $0 { return text.contains("image budget") } else { return false } })
        XCTAssertFalse(history.flatMap(\.parts).contains { if case .toolUse = $0 { return true } else { return false } })

        let blind = conversation.agentMessages(seesImages: false)
        XCTAssertFalse(blind.flatMap(\.parts).contains { if case .imageData = $0 { return true } else { return false } })
    }

    func testArgumentsAreReadLeniently() {
        let args = AssistantArguments(["n": "12", "b": "true", "list": "[\"a\",\"b\"]", "one": "x", "blank": "  "])
        XCTAssertEqual(args.int("n"), 12)
        XCTAssertEqual(args.bool("b"), true)
        XCTAssertEqual(args.strings("list"), ["a", "b"])
        XCTAssertEqual(args.strings("one"), ["x"])
        XCTAssertNil(args.string("blank"))
        let spec = AssistantToolSpec(name: "t", description: "d", parameters: [.init("q", .string, "query", required: true)], scope: .none, effect: .read)
        XCTAssertEqual(spec.definition.required, ["tool_title", "q"])
    }
}

// MARK: - Fakes

final class ScriptedClient: AssistantModelClient, @unchecked Sendable {
    private var script: [[AgentStreamEvent]]
    var failFirst: Error?
    private(set) var requests: [[AgentMessage]] = []
    private(set) var toolNames: [[String]] = []
    private(set) var systems: [String] = []
    private(set) var connections: [OpenMinisConnection] = []

    init(_ script: [[AgentStreamEvent]]) { self.script = script }

    func stream(
        connection: OpenMinisConnection, seesImages: Bool, messages: [AgentMessage], system: String,
        tools: [AgentToolDefinition], maxTokens: Int
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        connections.append(connection)
        if let failure = failFirst {
            failFirst = nil
            throw failure
        }
        requests.append(messages)
        toolNames.append(tools.map(\.name))
        systems.append(system)
        let events = script.isEmpty ? [] : script.removeFirst()
        return AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
}

final class FakeTool: AssistantTool, @unchecked Sendable {
    let spec: AssistantToolSpec
    let output: String
    private(set) var runs = 0

    init(name: String, scope: AssistantScope, effect: AssistantEffect, output: String) {
        spec = AssistantToolSpec(name: name, description: "fake", parameters: [], scope: scope, effect: effect)
        self.output = output
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        AssistantActionPreview(verb: "Do \(spec.name)")
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        runs += 1
        return AssistantToolOutput(output)
    }
}

/// The real OpenAI agent provider, streaming a tool call and a reply from a stub.
@MainActor
final class AssistantLiveClientTests: XCTestCase {
    override class func setUp() {
        OpenMinisTransport.protocolClasses = [Stub.self]
    }

    func testAToolCallAndReplyStreamThroughThePortedProvider() async {
        let toolRound = [
            #"{"id":"1","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"now","arguments":""}}]}}]}"#,
            #"{"id":"1","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"tool_title\":\"Time\"}"}}]}}]}"#,
            #"{"id":"1","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#,
        ]
        let textRound = [
            #"{"id":"2","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"role":"assistant","content":"It is "}}]}"#,
            #"{"id":"2","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"content":"noon."},"finish_reason":"stop"}]}"#,
        ]
        Stub.answer = { request in
            let body = request.httpBodyStream.map { stream -> String in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return String(decoding: data, as: UTF8.self)
            } ?? String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let chunks = body.contains("call_1") ? textRound : toolRound
            return (200, chunks.map { "data: \($0)\n\n" }.joined() + "data: [DONE]\n\n")
        }
        let tool = FakeTool(name: "now", scope: .none, effect: .read, output: "12:00")
        let chat = AssistantChat(
            connections: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://relay.example.com", model: "m")],
            tools: [tool], policy: AssistantPolicy(enabledScopes: [])
        )
        chat.send("What time is it?")
        await chat.waitUntilIdle()

        XCTAssertNil(chat.failure)
        XCTAssertEqual(tool.runs, 1)
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.title), ["Time"])
        XCTAssertEqual(chat.conversation.messages.last?.text, "It is noon.")
    }
    /// Claude as a first-class provider: the ported Anthropic client streams
    /// a tool call, then text, with the user's photo sent as an image block.
    func testClaudeStreamsAToolCallAndReadsAnAttachedImage() async {
        func event(_ type: String, _ json: String) -> String { "event: \(type)\ndata: \(json)\n\n" }
        let start = event("message_start", #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-sonnet-5-5","content":[],"stop_reason":null,"usage":{"input_tokens":10,"output_tokens":1}}}"#)
        let toolRound = start
            + event("content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"now","input":{}}}"#)
            + event("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"tool_title\":\"Time\"}"}}"#)
            + event("content_block_stop", #"{"type":"content_block_stop","index":0}"#)
            + event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}"#)
            + event("message_stop", #"{"type":"message_stop"}"#)
        let textRound = start
            + event("content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
            + event("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"A sunny "}}"#)
            + event("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"noon."}}"#)
            + event("content_block_stop", #"{"type":"content_block_stop","index":0}"#)
            + event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}"#)
            + event("message_stop", #"{"type":"message_stop"}"#)
        nonisolated(unsafe) var requests: [(headers: [String: String], body: String)] = []
        Stub.answer = { request in
            let body = request.httpBodyStream.map { stream -> String in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return String(decoding: data, as: UTF8.self)
            } ?? String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            requests.append((request.allHTTPHeaderFields ?? [:], body))
            return (200, body.contains("toolu_1") ? textRound : toolRound)
        }
        let tool = FakeTool(name: "now", scope: .none, effect: .read, output: "12:00")
        let chat = AssistantChat(
            connections: [OpenMinisConnection(api: .anthropic, apiKey: "sk-ant-test", baseURL: "https://api.anthropic.example", model: "claude-sonnet-5-5")],
            tools: [tool], policy: AssistantPolicy(enabledScopes: []), seesImages: true
        )
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        chat.send("What time is it in this photo?", images: [AssistantImage(data: png, mimeType: "image/png")])
        await chat.waitUntilIdle()

        XCTAssertNil(chat.failure)
        XCTAssertEqual(tool.runs, 1)
        XCTAssertEqual(chat.conversation.messages.last?.text, "A sunny noon.")
        XCTAssertEqual(requests.count, 2)
        let first = requests[0]
        XCTAssertEqual(first.headers.first { $0.key.lowercased() == "x-api-key" }?.value, "sk-ant-test")
        XCTAssertTrue(first.body.contains(#""model":"claude-sonnet-5-5""#))
        XCTAssertTrue(first.body.contains(#""stream":true"#))
        XCTAssertTrue(first.body.contains(#""type":"image""#), "the photo goes as an image block")
        XCTAssertTrue(first.body.contains(#""name":"now""#), "the tool is offered")
        XCTAssertTrue(requests[1].body.contains("12:00"), "the tool result goes back")
    }
}
