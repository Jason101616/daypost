import Foundation
@testable import OpenMinisProviders
import XCTest

private actor FakePlayer: AssistantMediaPlayer {
    var played: [(URL, String, Bool)] = []
    var seeks: [Double] = []

    func play(_ url: URL, file: String, isVideo: Bool) async throws -> AssistantMediaStatus {
        played.append((url, file, isVideo))
        return AssistantMediaStatus(sessionID: "s1", file: file, mediaType: isVideo ? "video" : "audio", status: "playing", duration: 12.5)
    }
    func pause(_ id: String) async throws -> AssistantMediaStatus { try status(id, "paused") }
    func resume(_ id: String) async throws -> AssistantMediaStatus { try status(id, "playing") }
    func seek(_ id: String, to seconds: Double) async throws -> AssistantMediaStatus {
        seeks.append(seconds)
        return try status(id, "playing")
    }
    func status(_ id: String) async throws -> AssistantMediaStatus { try status(id, "playing") }
    func stop(_ id: String) async throws -> AssistantMediaStatus { try status(id, "stopped") }

    private func status(_ id: String, _ state: String) throws -> AssistantMediaStatus {
        guard id == "s1" else { throw AssistantMediaError.sessionNotFound(id) }
        return AssistantMediaStatus(sessionID: id, file: "/a.mp3", mediaType: "audio", status: state)
    }
}

final class MediaPlayerToolTests: XCTestCase {
    private var root: URL!
    private var tool: MediaPlayerTool!
    private var player: FakePlayer!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MediaPlayerToolTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("song.m4a"))
        try Data("x".utf8).write(to: root.appendingPathComponent("clip.mov"))
        player = FakePlayer()
        tool = MediaPlayerTool(workspace: AssistantWorkspace(root: root), player: player)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func run(_ args: [String: Any]) async throws -> AssistantToolOutput {
        try await tool.run(AssistantArguments(args))
    }

    func testPlayReturnsUpstreamKeysAndPicksVideoByExtension() async throws {
        let audio = try await run(["action": "play", "path": "/song.m4a"])
        XCTAssertFalse(audio.isError)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(audio.text.utf8)) as? [String: Any])
        XCTAssertEqual(Set(dict.keys), ["session_id", "file", "media_type", "status", "duration", "current_time", "codec", "width", "height"])
        XCTAssertEqual(dict["media_type"] as? String, "audio")
        _ = try await run(["action": "play", "path": "/clip.mov"])
        let played = await player.played
        XCTAssertEqual(played.map(\.2), [false, true])
    }

    func testUsageErrorsAndUnknownSession() async throws {
        let noPath = try await run(["action": "play"])
        XCTAssertTrue(noPath.isError)
        XCTAssertTrue(noPath.text.hasPrefix("No file path provided"))
        let missing = try await run(["action": "play", "path": "/nope.mp3"])
        XCTAssertTrue(missing.text.contains("File not found"))
        let noID = try await run(["action": "pause"])
        XCTAssertTrue(noID.text.hasPrefix("No session_id provided"))
        let unknown = try await run(["action": "stop", "session_id": "zz"])
        XCTAssertEqual(unknown.text, "Error: Session 'zz' not found")
        let bad = try await run(["action": "rewind"])
        XCTAssertTrue(bad.isError)
    }

    func testSeekTakesFractionalSecondsAndClampsAtZero() async throws {
        _ = try await run(["action": "seek", "session_id": "s1", "seconds": "12.5"])
        _ = try await run(["action": "seek", "session_id": "s1", "seconds": -3])
        let noSeconds = try await run(["action": "seek", "session_id": "s1"])
        XCTAssertTrue(noSeconds.text.hasPrefix("Usage: media_player action=seek"))
        let seeks = await player.seeks
        XCTAssertEqual(seeks, [12.5, 0])
    }
}
