import CoreText
import XCTest
@testable import OpenMinisProviders

/// Files attached to a message: copied into /attachments/uploads, listed in
/// upstream's block, and readable (PDF text, audio transcripts).
final class AttachmentTests: XCTestCase {
    private var base: URL!
    private var workspace: AssistantWorkspace!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("attach-\(UUID().uuidString)")
        let root = base.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = AssistantWorkspace(root: root)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    private func source(_ name: String, _ data: Data) throws -> URL {
        let url = base.appendingPathComponent("picked/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    func testSavingUsesUpstreamsUniqueNamesAndTheBlockRoundTrips() throws {
        let picked = try source("notes.txt", Data("hello".utf8))
        let first = try XCTUnwrap(AssistantAttachments.save(picked, into: workspace))
        let second = try XCTUnwrap(AssistantAttachments.save(picked, into: workspace))
        XCTAssertEqual(first, AssistantAttachedFile(path: "/attachments/uploads/notes.txt", size: 5))
        XCTAssertEqual(second.path, "/attachments/uploads/notes_1.txt")
        XCTAssertNotNil(workspace.resolve(second.path).flatMap { try? Data(contentsOf: $0) })

        let text = "Summarize these" + AssistantAttachments.block([first, second], now: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(text.contains("<user-attached-files>\n  <file path=\"/attachments/uploads/notes.txt\" size=\"5\" modified=\"1970-01-01T00:00:00Z\" />"), text)
        XCTAssertEqual(AssistantAttachments.files(in: text), [first, second])
        XCTAssertEqual(AssistantAttachments.stripped(text), "Summarize these")
        XCTAssertEqual(AssistantAttachments.block([], now: Date()), "")
        let odd = AssistantAttachedFile(path: "/attachments/uploads/a \"b\" <c>.txt", size: 1)
        XCTAssertEqual(AssistantAttachments.files(in: AssistantAttachments.block([odd], now: Date())), [odd])
    }

    func testAPDFReadsAsItsTextPageByPage() async throws {
        let pdf = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for line in ["Trip budget 1200", "Day two: Kyoto"] {
            context.beginPDFPage(nil)
            let attributed = NSAttributedString(string: line, attributes: [.font: CTFontCreateWithName("Helvetica" as CFString, 18, nil)])
            context.textPosition = CGPoint(x: 20, y: 100)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            context.endPDFPage()
        }
        context.closePDF()
        let picked = try source("plan.pdf", pdf as Data)
        let file = try XCTUnwrap(AssistantAttachments.save(picked, into: workspace))
        let output = try await FileReadTool(workspace: workspace).run(AssistantArguments(["path": file.path]))
        XCTAssertFalse(output.isError, output.text)
        XCTAssertTrue(output.text.contains("--- Page 1 ---\nTrip budget 1200"), output.text)
        XCTAssertTrue(output.text.contains("--- Page 2 ---\nDay two: Kyoto"), output.text)
    }

    func testAudioPointsToTranscriptionAndTheToolUsesTheTranscriber() async throws {
        struct Fake: AudioTranscriber {
            func transcribe(_ url: URL, language: String?) async throws -> String { "hello from \(url.lastPathComponent) in \(language ?? "default")" }
        }
        var bytes = Data("....ftypM4A ".utf8)
        bytes.append(contentsOf: [0, 0, 0, 0])
        let file = try XCTUnwrap(AssistantAttachments.save(try source("memo.m4a", bytes), into: workspace))
        let read = try await FileReadTool(workspace: workspace).run(AssistantArguments(["path": file.path]))
        XCTAssertTrue(read.text.contains("Use audio_transcribe"), read.text)
        let tool = AudioTranscribeTool(workspace: workspace, transcriber: Fake())
        let heard = try await tool.run(AssistantArguments(["path": file.path, "language": "en-US"]))
        XCTAssertEqual(heard.text, "[/attachments/uploads/memo.m4a | transcript]\nhello from memo.m4a in en-US")
        let notAudio = try await tool.run(AssistantArguments(["path": "/attachments/uploads/memo.txt"]))
        XCTAssertTrue(notAudio.isError)
    }

    @MainActor
    func testTheTitleAndAnEditKeepTheFiles() async {
        let client = ScriptedClient([[.textDelta("ok"), .done(stopReason: .endTurn)], [.textDelta("ok"), .done(stopReason: .endTurn)]])
        let chat = AssistantChat(
            conversation: AssistantConversation(), connections: [OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "m")],
            tools: [], policy: AssistantPolicy(enabledScopes: []), instructions: "", seesImages: true, store: nil,
            client: client, now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let file = AssistantAttachedFile(path: "/attachments/uploads/report.pdf", size: 10)
        chat.send(AssistantAttachments.block([file], now: Date()))
        XCTAssertEqual(chat.conversation.title, "report.pdf")
        let id = chat.conversation.messages[0].id
        await chat.waitUntilIdle()
        XCTAssertTrue(chat.edit(id, text: "Summarize it"))
        let text = chat.conversation.messages[0].text
        XCTAssertEqual(AssistantAttachments.stripped(text), "Summarize it")
        XCTAssertEqual(AssistantAttachments.files(in: text), [file])
    }
}
