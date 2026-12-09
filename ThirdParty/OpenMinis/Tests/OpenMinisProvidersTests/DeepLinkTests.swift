import XCTest
@testable import OpenMinisProviders

/// Upstream's deep link routes under daypost://assistant.
final class DeepLinkTests: XCTestCase {
    private func link(_ s: String) -> AssistantDeepLink? { AssistantDeepLink(url: URL(string: s)!) }

    func testChatsAndNewChats() {
        let id = UUID()
        XCTAssertEqual(link("daypost://assistant/sessions/\(id.uuidString)"), .chat(id))
        XCTAssertEqual(link("daypost://assistant/session/\(id.uuidString.lowercased())"), .chat(id), "upstream's legacy singular")
        XCTAssertNil(link("daypost://assistant/sessions/not-an-id"))
        XCTAssertEqual(link("daypost://assistant/new"), .newChat(dictating: false))
        XCTAssertEqual(link("daypost://assistant/new?voice=1"), .newChat(dictating: true))
        XCTAssertEqual(link("daypost://assistant"), .newChat(dictating: false))
        XCTAssertEqual(link("daypost://assistant/share"), .share)
    }

    func testSettingsKeepUpstreamsAliasesAndFallBackHome() {
        XCTAssertEqual(link("daypost://assistant/settings"), .settings(nil))
        XCTAssertEqual(link("daypost://assistant/settings/skills"), .settings(.skills))
        XCTAssertEqual(link("daypost://assistant/settings/usage-stats"), .settings(.usage))
        XCTAssertEqual(link("daypost://assistant/settings/mcp_servers"), .settings(.mcpServers))
        XCTAssertEqual(link("daypost://assistant/settings/storage"), .settings(.storage))
        XCTAssertEqual(link("daypost://assistant/settings/rootfs"), .settings(nil), "unknown pages open the settings home")
    }

    func testOtherLinksAreNotTheAssistants() {
        XCTAssertNil(link("minis://sessions/x"))
        XCTAssertNil(link("daypost://footprint/today"))
        XCTAssertNil(link("daypost://assistant/unknown"))
    }

    func testEveryRouteRoundTrips() {
        let routes: [AssistantDeepLink] = [.share, .newChat(dictating: false), .newChat(dictating: true), .chat(UUID()), .settings(nil)]
            + AssistantDeepLink.Page.allCases.map { .settings($0) }
        for route in routes { XCTAssertEqual(AssistantDeepLink(url: route.url), route) }
    }
}
