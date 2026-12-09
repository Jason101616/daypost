import XCTest
@testable import OpenMinisProviders

/// Sub agents against scripted models: the parent's and the children's
/// requests are told apart by the helper identity. No network.
@MainActor
final class SubAgentTests: XCTestCase {
    private let main = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "big")
    private let helper = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "small")

    final class RoutingClient: AssistantModelClient, @unchecked Sendable {
        var parentScript: [[AgentStreamEvent]]
        var childScript: [[AgentStreamEvent]]
        var childDelay: UInt64 = 0
        private(set) var parentRequests: [[AgentMessage]] = []
        private(set) var childRequests: [(system: String, model: String, tools: [String], messages: [AgentMessage])] = []

        init(parent: [[AgentStreamEvent]], child: [[AgentStreamEvent]]) {
            parentScript = parent
            childScript = child
        }

        func stream(connection: OpenMinisConnection, seesImages: Bool, messages: [AgentMessage], system: String,
                    tools: [AgentToolDefinition], maxTokens: Int) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
            let events: [AgentStreamEvent]
            if system.contains("running as a helper (sub-agent)") {
                childRequests.append((system, connection.model, tools.map(\.name), messages))
                if childDelay > 0 { try await Task.sleep(nanoseconds: childDelay) }
                events = childScript.isEmpty ? [.textDelta("…"), .done(stopReason: .endTurn)] : childScript.removeFirst()
            } else {
                parentRequests.append(messages)
                events = parentScript.isEmpty ? [.textDelta("ok"), .done(stopReason: .endTurn)] : parentScript.removeFirst()
            }
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    private func call(_ args: [String: Any], id: String = "c1") -> AgentStreamEvent {
        .toolCallComplete(id: id, name: SubAgentDefinition.toolName, args: args, metadata: nil)
    }

    private func setUp(_ client: RoutingClient, roster: [SubAgentDefinition] = [.makeBuiltIn()], granted: Set<AssistantScope> = []) -> (AssistantChat, SubAgentRunner) {
        let runner = SubAgentRunner(roster: { roster }, helpers: { [self] in [helper] })
        let journal = FakeTool(name: "journal_search", scope: .journal, effect: .read, output: "entries")
        let save = FakeTool(name: "entry_draft_save", scope: .journal, effect: .writeDaypost, output: "saved")
        let chat = AssistantChat(
            conversation: AssistantConversation(grantedScopes: granted), connections: [main],
            tools: [journal, save, SubAgentTool(runner: runner)], policy: AssistantPolicy(enabledScopes: [.journal]),
            instructions: "", seesImages: true, store: nil, client: client, now: { Date() }
        )
        runner.parent = chat
        return (chat, runner)
    }

    func testWaitReturnsTheChildsAnswerAndTheChildOnlyReads() async throws {
        let client = RoutingClient(
            parent: [
                [call(["task": "Count the runs in March", "wait": true, "tool_title": "Count March runs"]), .done(stopReason: .toolUse)],
                [.textDelta("You ran 9 times."), .done(stopReason: .endTurn)],
            ],
            child: [[.textDelta("9 runs."), .done(stopReason: .endTurn)]]
        )
        let (chat, runner) = setUp(client, granted: [.journal])
        chat.send("How often did I run in March?")
        await chat.waitUntilIdle()

        XCTAssertEqual(chat.conversation.messages.last?.text, "You ran 9 times.")
        let child = try XCTUnwrap(client.childRequests.first)
        XCTAssertEqual(child.model, "big")
        XCTAssertEqual(child.tools, ["journal_search"], "read tools of allowed data only; no writes, no nesting")
        XCTAssertTrue(child.system.contains("\"Count March runs\""))
        XCTAssertEqual(runner.jobs.first?.status, .done)
        let result = chat.conversation.messages.flatMap(\.parts).compactMap { part -> AssistantToolResult? in
            if case .toolResult(let r) = part { return r } else { return nil }
        }.first
        XCTAssertTrue(result?.content.contains("\"result\":\"9 runs.\"") ?? false, result?.content ?? "")
    }

    func testBackgroundResultArrivesAsACallbackAndStartsATurn() async throws {
        let client = RoutingClient(
            parent: [
                [call(["task": "Summarize trips", "model_choice": "sub_model"]), .done(stopReason: .toolUse)],
                [.textDelta("Started."), .done(stopReason: .endTurn)],
                [.textDelta("Here is the summary."), .done(stopReason: .endTurn)],
            ],
            child: [[.textDelta("Two trips."), .done(stopReason: .endTurn)]]
        )
        client.childDelay = 50_000_000
        let (chat, runner) = setUp(client)
        chat.send("Summarize my trips")
        await chat.waitUntilIdle()
        XCTAssertEqual(chat.conversation.messages.last?.text, "Started.")

        for _ in 0..<200 where chat.conversation.messages.last?.text != "Here is the summary." {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await chat.waitUntilIdle()
        XCTAssertEqual(client.childRequests.first?.model, "small", "sub_model runs on the helper")
        let callbackText = try XCTUnwrap(chat.conversation.messages.first { AgentCallback.isCallbackText($0.text) }?.text)
        let callback = try XCTUnwrap(AgentCallback.parse(callbackText))
        XCTAssertEqual(callback.status, "done")
        XCTAssertEqual(callback.body, "Two trips.")
        XCTAssertEqual(callback.jobId, runner.jobs.first?.id)
        XCTAssertEqual(chat.conversation.messages.last?.text, "Here is the summary.")
    }

    func testAPinnedAgentAndItsInstructions() async throws {
        let pinned = SubAgentDefinition(name: "Trip Planner", description: "Plans trips", instructions: "Always list dates.", model: "pinned-model")
        let client = RoutingClient(
            parent: [[call(["task": "Plan", "agent": "trip planner", "wait": true, "model_choice": "sub_model"]), .done(stopReason: .toolUse)]],
            child: [[.textDelta("Plan."), .done(stopReason: .endTurn)]]
        )
        let (chat, _) = setUp(client, roster: SubAgentRoster.normalize([pinned]))
        chat.send("Plan a trip")
        await chat.waitUntilIdle()
        let child = try XCTUnwrap(client.childRequests.first)
        XCTAssertEqual(child.model, "pinned-model", "a pinned model ignores model_choice")
        XCTAssertTrue(child.system.contains("Always list dates."))
    }

    func testQueueStatusAndCancel() async throws {
        let runner = SubAgentRunner(roster: { [.makeBuiltIn()] })
        let client = RoutingClient(parent: [], child: [])
        client.childDelay = 2_000_000_000
        let parent = AssistantChat(conversation: AssistantConversation(), connections: [main], tools: [SubAgentTool(runner: runner)],
                                   policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
                                   client: client, now: { Date() })
        runner.parent = parent
        for n in 1...4 { _ = await runner.handle(AssistantArguments(["task": "job \(n)"])) }
        XCTAssertEqual(runner.jobs.map(\.status), [.running, .running, .running, .queued])

        let status = await runner.handle(AssistantArguments(["action": "status"]))
        XCTAssertTrue(status.text.contains("\"status\":\"queued\""))
        let queued = runner.jobs[3]
        let cancelled = await runner.handle(AssistantArguments(["action": "cancel", "job_id": String(queued.id.prefix(4))]))
        XCTAssertFalse(cancelled.isError)
        XCTAssertEqual(queued.status, .cancelled)
        let steer = await runner.handle(AssistantArguments(["action": "steer", "job_id": runner.jobs[0].id, "message": "be brief"]))
        XCTAssertFalse(steer.isError)
        for job in runner.jobs where job.isActive { runner.cancel(job) }
    }

    func testRosterNormalizesAndRendersTheSection() {
        let long = String(repeating: "x", count: 500)
        let roster = SubAgentRoster.normalize([
            SubAgentDefinition(name: "Alpha", description: long),
            SubAgentDefinition(name: "alpha", description: "dupe"),
        ])
        XCTAssertEqual(roster.map(\.name), [SubAgentDefinition.builtInName, "Alpha"])
        XCTAssertEqual(roster[1].description.count, SubAgentLimits.descriptionMaxLength)
        XCTAssertEqual(SubAgentRoster.resolve(name: nil, in: roster)?.id, SubAgentDefinition.builtInId)
        XCTAssertEqual(SubAgentRoster.resolve(name: " ALPHA ", in: roster)?.name, "Alpha")
        XCTAssertTrue(SubAgentRoster.section(roster).contains("- Alpha — "))
    }

    func testCallbackRoundTrips() {
        let callback = AgentCallback(kind: .finished, jobId: "ab12cd34", title: "Say \"hi\" & <go>", status: "done",
                                     model: "m", elapsed: "3s", summary: "tools 1", body: "Line <1>\nLine 2")
        XCTAssertEqual(AgentCallback.parse(callback.xml), callback)
    }

    func testStoreKeepsTheBuiltInAndRefusesDuplicates() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SubAgentRosterStore(directory: folder)
        XCTAssertEqual(store.agents.map(\.id), [SubAgentDefinition.builtInId])
        XCTAssertTrue(store.save(SubAgentDefinition(name: "Reader", description: "Reads")))
        XCTAssertFalse(store.save(SubAgentDefinition(name: "reader", description: "Again")))
        store.delete(SubAgentDefinition.builtInId)
        XCTAssertEqual(SubAgentRosterStore(directory: folder).agents.map(\.name), [SubAgentDefinition.builtInName, "Reader"])
    }
}
