import XCTest
@testable import OpenMinisProviders

/// Upstream's concurrent tool batches: calls run together, a read waits for
/// a write before it, consent is asked in order first, results keep order.
@MainActor
final class ConcurrentToolTests: XCTestCase {
    /// A tool that takes a while and notes when it ran.
    final class SlowTool: AssistantTool, @unchecked Sendable {
        let spec: AssistantToolSpec
        let delay: UInt64
        let clock: Clock
        init(_ name: String, effect: AssistantEffect = .read, delay: UInt64 = 120_000_000, clock: Clock) {
            spec = AssistantToolSpec(name: name, description: "slow", parameters: [], scope: .none, effect: effect)
            self.delay = delay
            self.clock = clock
        }
        func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? { AssistantActionPreview(verb: "Do \(spec.name)") }
        func needsConfirmation(_ arguments: AssistantArguments) async -> Bool { true }
        func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
            clock.note("start \(spec.name)")
            try await Task.sleep(nanoseconds: delay)
            clock.note("end \(spec.name)")
            return AssistantToolOutput("\(spec.name) done")
        }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        func note(_ line: String) { lock.withLock { log.append(line) } }
        var lines: [String] { lock.withLock { log } }
    }

    private func run(_ tools: [any AssistantTool], calls: [String], answers: [AssistantConsentAnswer] = []) async -> (AssistantChat, [AssistantConsentRequest]) {
        let client = ScriptedClient([
            calls.enumerated().map { .toolCallComplete(id: "c\($0.offset)", name: $0.element, args: ["tool_title": $0.element], metadata: nil) } + [.done(stopReason: .toolUse)],
            [.textDelta("Done."), .done(stopReason: .endTurn)],
        ])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")],
            tools: tools, policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        chat.send("Go")
        var asked: [AssistantConsentRequest] = []
        var remaining = answers
        while chat.isRunning {
            if let request = chat.pendingConsent {
                asked.append(request)
                chat.answer(remaining.isEmpty ? .allow : remaining.removeFirst())
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return (chat, asked)
    }

    private func results(_ chat: AssistantChat) -> [String] {
        chat.conversation.messages.flatMap(\.parts).compactMap {
            if case .toolResult(let result) = $0 { return result.content }
            return nil
        }
    }

    func testCallsOfOneBatchRunTogetherAndAnswerInOrder() async {
        let clock = Clock()
        let tools = ["a", "b", "c"].map { SlowTool($0, clock: clock) }
        let started = Date()
        let (chat, _) = await run(tools, calls: ["a", "b", "c"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.33, "three 120 ms calls overlap")
        XCTAssertEqual(Array(clock.lines.prefix(3)), ["start a", "start b", "start c"])
        XCTAssertEqual(results(chat), ["a done", "b done", "c done"])
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.done, .done, .done])
    }

    func testAReadWaitsForAWriteBeforeIt() async {
        let clock = Clock()
        let tools: [any AssistantTool] = [
            SlowTool("file_write", effect: .writeDaypost, clock: clock),
            SlowTool("file_read", delay: 1_000_000, clock: clock),
            SlowTool("web_fetch", delay: 1_000_000, clock: clock),
        ]
        let (chat, _) = await run(tools, calls: ["file_write", "web_fetch", "file_read"])
        let lines = clock.lines
        XCTAssertLessThan(lines.firstIndex(of: "end file_write")!, lines.firstIndex(of: "start file_read")!)
        XCTAssertLessThan(lines.firstIndex(of: "start web_fetch")!, lines.firstIndex(of: "end file_write")!, "a call that is not a read does not wait")
        XCTAssertEqual(results(chat), ["file_write done", "web_fetch done", "file_read done"])
        XCTAssertEqual(BatchToolOrder.writersBefore(index: 2, in: ["file_edit", "web_fetch", "file_list"]), [0])
        XCTAssertEqual(BatchToolOrder.writersBefore(index: 0, in: ["file_read", "file_write"]), [])
    }

    func testConsentIsAskedInOrderBeforeAnythingRunsAndADenialSkipsOnlyThatCall() async {
        let clock = Clock()
        let tools = ["save", "send"].map { SlowTool($0, effect: .writeDaypost, delay: 1_000_000, clock: clock) }
        let (chat, asked) = await run(tools, calls: ["save", "send"], answers: [.deny, .allow])
        XCTAssertEqual(asked, [.action(AssistantActionPreview(verb: "Do save"), effect: .writeDaypost),
                               .action(AssistantActionPreview(verb: "Do send"), effect: .writeDaypost)])
        XCTAssertEqual(clock.lines, ["start send", "end send"])
        XCTAssertEqual(chat.conversation.messages.flatMap(\.toolCalls).map(\.status), [.declined, .done])
        XCTAssertEqual(results(chat).last, "send done")
    }

    func testAtMostTenRunAtOnce() async {
        let clock = Clock()
        let names = (0..<12).map { "t\($0)" }
        let tools = names.map { SlowTool($0, delay: 60_000_000, clock: clock) }
        let (chat, _) = await run(tools, calls: names)
        let lines = clock.lines
        XCTAssertLessThan(lines.firstIndex(where: { $0.hasPrefix("end") })!, lines.firstIndex(of: "start t10")!)
        XCTAssertEqual(results(chat).count, 12)
    }
}
