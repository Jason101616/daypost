import XCTest
@testable import OpenMinisProviders

final class SkillFakeGitHub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var files: [String: String] = [:]
    nonisolated(unsafe) static var seen: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!.absoluteString
        Self.seen.append(url)
        let body = Self.files[url]
        let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((body ?? "Not Found").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class SkillTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func fakeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SkillFakeGitHub.self]
        return URLSession(configuration: configuration)
    }

    func testParserHandlesCRLFBOMBlockScalarsAndHeadlessFiles() {
        let crlf = "\u{FEFF}---\r\nname: Trip Packing\r\ndescription: >\r\n  Builds a packing list\r\n  from the trip plan.\r\nversion: 1.2.0\r\n---\r\n# Steps\r\nList things.\r\n"
        let parsed = SkillMD.parse(skillMD: crlf)
        XCTAssertEqual(parsed.name, "Trip Packing")
        XCTAssertEqual(parsed.description, "Builds a packing list from the trip plan.")
        XCTAssertEqual(parsed.version, "1.2.0")
        XCTAssertTrue(parsed.body.hasPrefix("# Steps"), parsed.body)

        let headless = SkillMD.parse(skillMD: "# Just notes\nNo front matter.")
        XCTAssertEqual(headless.name, SkillMD.defaultSkillName)
        XCTAssertTrue(headless.body.contains("No front matter."))
    }

    func testSlugNameAndGitHubRawAddresses() throws {
        XCTAssertEqual(SkillMD.slugify("Trip Packing: v2!"), "trip-packing-v2")
        XCTAssertEqual(
            try SkillMD.githubToRawURL("github.com/acme/skills/blob/main/packing").absoluteString,
            "https://raw.githubusercontent.com/acme/skills/main/packing/SKILL.md"
        )
        XCTAssertEqual(
            try SkillMD.githubToRawURL("https://github.com/acme/skills/tree/main/packing/SKILL.md").absoluteString,
            "https://raw.githubusercontent.com/acme/skills/main/packing/SKILL.md"
        )
        XCTAssertEqual(
            try SkillMD.githubToRawURL("https://raw.githubusercontent.com/acme/skills/main/packing").absoluteString,
            "https://raw.githubusercontent.com/acme/skills/main/packing/SKILL.md"
        )
        XCTAssertThrowsError(try SkillMD.githubToRawURL("https://example.com/a/b/c/d"))
        XCTAssertThrowsError(try SkillMD.githubToRawURL("https://github.com/acme"))
        XCTAssertEqual(SkillMD.nameFromURL("https://github.com/acme/skills/blob/main/packing/SKILL.md"), "acme/skills/packing")
    }

    func testBundledSkillCreatorIsInstalledOnce() {
        let store = AssistantSkillStore(directory: directory)
        XCTAssertEqual(store.skills.map(\.id), ["skill-creator"])
        XCTAssertEqual(store.skills.first?.importSource, .bundled)
        XCTAssertTrue(store.content("skill-creator")?.contains("skill_write") == true)
        store.setEnabled("skill-creator", enabled: false)
        let reopened = AssistantSkillStore(directory: directory)
        XCTAssertEqual(reopened.skills.count, 1)
        XCTAssertEqual(reopened.skills.first?.isEnabled, false, "a reinstall keeps the user's switch")
    }

    func testGitHubImportFetchesTheRawFileWithoutSaving() async throws {
        SkillFakeGitHub.files = ["https://raw.githubusercontent.com/acme/skills/main/packing/SKILL.md":
            "---\nname: Packing\ndescription: Packing lists\n---\nPack light."]
        SkillFakeGitHub.seen = []
        let store = AssistantSkillStore(directory: directory, session: fakeSession())
        let found = try await store.preflightGitHubImport(urlString: "https://github.com/acme/skills/blob/main/packing")
        XCTAssertEqual(found.id, "packing")
        XCTAssertNil(store.find("packing"), "preflight saves nothing")
        try store.importSkill(content: found.content, source: .url("https://github.com/acme/skills/blob/main/packing"))
        XCTAssertEqual(store.find("Packing")?.sourceURL, "https://github.com/acme/skills/blob/main/packing")

        do {
            _ = try await store.preflightGitHubImport(urlString: "https://github.com/acme/skills/blob/main/missing")
            XCTFail("expected a 404")
        } catch let error as SkillError {
            XCTAssertEqual(error.errorDescription, "Download failed (HTTP 404).")
        }
        XCTAssertEqual(SkillFakeGitHub.seen.count, 2)
    }

    func testPromptFragmentAndPerChatOverrides() throws {
        let store = AssistantSkillStore(directory: directory)
        try store.importSkill(content: "---\nname: Packing <list>\ndescription: Packing & checking\n---\nbody")
        let chat = UUID(), other = UUID()
        let fragment = try XCTUnwrap(store.promptFragment(conversation: chat))
        XCTAssertTrue(fragment.contains("<name>Packing &lt;list&gt;</name>"))
        XCTAssertTrue(fragment.contains("<description>Packing &amp; checking</description>"))
        XCTAssertTrue(fragment.contains("<id>skill-creator</id>"))

        store.setOverride("packing-list", conversation: chat, enabled: false)
        XCTAssertFalse(store.isEnabled("packing-list", conversation: chat))
        XCTAssertTrue(store.isEnabled("packing-list", conversation: other))
        XCTAssertFalse(store.promptFragment(conversation: chat)!.contains("packing-list"))
        store.setEnabled("skill-creator", enabled: false)
        XCTAssertNil(store.promptFragment(conversation: chat))
    }

    func testPromptFragmentCapsAtTwentyBundledFirst() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AssistantSkillStore(directory: directory, now: { clock })
        clock = clock.addingTimeInterval(-30 * 24 * 3600)
        for i in 0..<24 {
            clock = clock.addingTimeInterval(60)
            try store.importSkill(content: "---\nname: Skill \(i)\ndescription: d\n---\nb")
        }
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<5 { store.recordUse("skill-23") }
        let fragment = try XCTUnwrap(store.promptFragment(conversation: UUID()))
        XCTAssertEqual(fragment.components(separatedBy: "<skill>").count - 1, 20)
        XCTAssertTrue(fragment.contains("<id>skill-creator</id>"))
        XCTAssertTrue(fragment.contains("<id>skill-23</id>"), "most used")
        XCTAssertTrue(fragment.contains("5 more skills not shown above"))
    }

    func testReadAndWriteTools() async throws {
        let store = AssistantSkillStore(directory: directory)
        let chat = UUID()
        let write = SkillWriteTool(store: store)
        XCTAssertEqual(write.spec.effect, .writeDaypost)
        let needs = await write.needsConfirmation(AssistantArguments(["content": "x"]))
        XCTAssertTrue(needs)
        let bad = try await write.run(AssistantArguments(["content": "no front matter"]))
        XCTAssertTrue(bad.isError)
        let skill = "---\nname: Weekly Review\ndescription: Sunday recap of the week's entries\n---\nRead the week's journal."
        let preview = await write.preview(AssistantArguments(["content": skill]))
        XCTAssertEqual(preview?.verb, "Save skill")
        let saved = try await write.run(AssistantArguments(["content": skill]))
        XCTAssertEqual(saved.text, "Saved skill weekly-review.")
        XCTAssertEqual(store.find("weekly-review")?.importSource, .session)

        let read = SkillReadTool(store: store, conversation: chat)
        let list = try await read.run(AssistantArguments([:]))
        XCTAssertTrue(list.text.contains("- weekly-review: Sunday recap"))
        let loaded = try await read.run(AssistantArguments(["id": "Weekly Review"]))
        XCTAssertTrue(loaded.text.contains("Read the week's journal."))
        XCTAssertEqual(store.find("weekly-review")?.useCount, 1)
        store.setOverride("weekly-review", conversation: chat, enabled: false)
        let off = try await read.run(AssistantArguments(["id": "weekly-review"]))
        XCTAssertTrue(off.isError)
    }
}
