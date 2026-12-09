import XCTest
@testable import OpenMinisProviders

private final class FakeLocation: LocationProvider, @unchecked Sendable {
    func current(accuracy: String) async throws -> LocationFix {
        LocationFix(latitude: 35.01, longitude: 135.76, accuracy: 12, speed: -1, timestamp: Date(timeIntervalSince1970: 0))
    }
    func reverse(latitude: Double, longitude: Double) async throws -> [PlaceAddress] { [PlaceAddress(fields: ["locality": "Kyoto"])] }
    func forward(_ address: String) async throws -> [PlaceAddress] { [PlaceAddress(fields: ["name": address], latitude: 1, longitude: 2)] }
}

private final class FakeClipboard: ClipboardAccess, @unchecked Sendable {
    var written: String?
    var read = 0
    func read() async -> ClipboardContents {
        read += 1
        return ClipboardContents(text: "hello", image: Data([1, 2]), types: ["public.utf8-plain-text"], itemCount: 1, changeCount: 7)
    }
    func status() async -> ClipboardContents { ClipboardContents(text: "", types: ["public.utf8-plain-text"], itemCount: 1, changeCount: 7) }
    func write(_ text: String) async { written = text }
    func clear() async { written = "" }
}

private final class FakeNotifier: LocalNotifier, @unchecked Sendable {
    var scheduled: [(String, Date?, Double?, Bool)] = []
    var cancelled: [String] = []
    func requestAccess() async -> Bool { true }
    func settings() async -> [String: String] { ["authorization_status": "authorized"] }
    func pending() async -> [LocalNote] { [LocalNote(id: LocalNoteTools.prefix + "a", title: "Stretch", body: "")] }
    func delivered() async -> [LocalNote] { [] }
    func schedule(id: String, title: String, body: String, at: Date?, after: Double?, repeats: Bool) async throws {
        scheduled.append((id, at, after, repeats))
    }
    func cancel(_ ids: [String]) async { cancelled = ids }
}

private final class FakePlayer: MediaPlayer, @unchecked Sendable {
    var commands: [String] = []
    func nowPlaying() async -> (item: MediaItem?, state: String, time: Double) { (nil, "stopped", 0) }
    func volume() async -> Double { 0.5 }
    func control(_ command: String) async { commands.append(command) }
    func requestLibraryAccess() async -> Bool { false }
    func search(_ query: String, type: String, limit: Int) async -> (items: [MediaItem], total: Int) { ([], 0) }
    func playSearch(_ query: String, type: String) async -> MediaItem? { nil }
}

private func named(_ tools: [any AssistantTool], _ name: String) -> any AssistantTool { tools.first { $0.spec.name == name }! }

final class PersonalToolsTests: XCTestCase {
    func testLocationReportsUpstreamFieldsWithTheAddress() async throws {
        let output = try await named(LocationTools.all(FakeLocation()), "location").run(AssistantArguments([:]))
        XCTAssert(output.text.contains("\"coordinate_system\" : \"WGS-84\""))
        XCTAssert(output.text.contains("\"accuracy_m\" : 12"))
        XCTAssert(output.text.contains("Kyoto"))
        XCTAssertFalse(output.text.contains("speed_mps"), "negative speed means unknown")
        let forward = try await named(LocationTools.all(FakeLocation()), "location").run(AssistantArguments(["action": "forward"]))
        XCTAssert(forward.isError)
    }

    func testClipboardReadsOnceAskedAndWritesOnlyWhatWasConfirmed() async throws {
        let board = FakeClipboard()
        let tools = ClipboardTools.all(board)
        XCTAssertEqual(named(tools, "clipboard_read").spec.effect, .read)
        XCTAssertEqual(named(tools, "clipboard_write").spec.effect, .outside)
        let status = try await named(tools, "clipboard_read").run(AssistantArguments(["action": "status"]))
        XCTAssertEqual(board.read, 0, "status never reads the contents")
        XCTAssertFalse(status.text.contains("hello"))
        let got = try await named(tools, "clipboard_read").run(AssistantArguments([:]))
        XCTAssert(got.text.contains("hello"))
        XCTAssertEqual(got.images.count, 1)
        let preview = await named(tools, "clipboard_write").preview(AssistantArguments(["text": "copied"]))
        XCTAssertEqual(preview?.body, "copied")
        _ = try await named(tools, "clipboard_write").run(AssistantArguments(["text": "copied"]))
        XCTAssertEqual(board.written, "copied")
    }

    func testNotificationsStayWithinTheAssistantsOwn() async throws {
        let notifier = FakeNotifier()
        let tools = LocalNoteTools.all(notifier)
        _ = try await named(tools, "notification_schedule").run(AssistantArguments(["title": "Tea", "after_seconds": 300]))
        XCTAssert(notifier.scheduled.first?.0.hasPrefix(LocalNoteTools.prefix) == true)
        XCTAssertEqual(notifier.scheduled.first?.2, 300)
        let tooOften = try await named(tools, "notification_schedule").run(AssistantArguments(["title": "x", "after_seconds": 30, "repeat": true]))
        XCTAssert(tooOften.isError)
        let foreign = try await named(tools, "notification_cancel").run(AssistantArguments(["id": "footprint.reminder"]))
        XCTAssert(foreign.isError)
        XCTAssert(notifier.cancelled.isEmpty)
        _ = try await named(tools, "notification_cancel").run(AssistantArguments(["all": true]))
        XCTAssertEqual(notifier.cancelled, [LocalNoteTools.prefix + "a"])
    }

    func testMediaControlsAreConfirmedAndLibraryNeedsAccess() async throws {
        let player = FakePlayer()
        let tools = MediaTools.all(player)
        let preview = await named(tools, "media_control").preview(AssistantArguments(["command": "next"]))
        XCTAssertEqual(preview?.verb, "Music: Next track")
        let playing = try await named(tools, "media_now_playing").run(AssistantArguments([:]))
        XCTAssert(playing.text.contains("\"now_playing\" : null"))
        let search = try await named(tools, "media_search").run(AssistantArguments(["query": "Beatles"]))
        XCTAssert(search.isError)
    }

    func testMapsParsesUpstreamCoordinates() {
        XCTAssertEqual(MapsTools.coordinate("37.7749, -122.4194")?.0, 37.7749)
        XCTAssertNil(MapsTools.coordinate("San Francisco"))
        XCTAssertNil(MapsTools.coordinate("95,0"))
    }

    func testTextAnalysisRunsOnTheDevice() async throws {
        let tool = named(LanguageTools.all(), "text_analyze")
        let language = try await tool.run(AssistantArguments(["task": "language", "text": "Bonjour tout le monde, comment allez-vous ?"]))
        XCTAssert(language.text.contains("\"language\" : \"fr\""))
        let words = try await tool.run(AssistantArguments(["task": "tokenize", "text": "one two three"]))
        XCTAssert(words.text.contains("\"token_count\" : 3"))
        XCTAssertEqual(LanguageAnalysis.label(0.5), "positive")
        XCTAssertEqual(LanguageAnalysis.label(-0.05), "neutral")
    }
}
