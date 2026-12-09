import XCTest
@testable import OpenMinisProviders

/// The provider balance shown for the Assistant's connection, against a
/// scripted transport (no network).
@MainActor
final class QuotaTests: XCTestCase {
    final class FakeTransport: QuotaHTTPTransport, @unchecked Sendable {
        var replies: [(Int, String)]
        private(set) var urls: [URL] = []
        private(set) var bearers: [String] = []
        init(_ replies: [(Int, String)]) { self.replies = replies }
        func get(_ url: URL, bearer: String, headers: [String: String]) async throws -> QuotaHTTPResponse {
            urls.append(url)
            bearers.append(bearer)
            let (status, body) = replies.isEmpty ? (500, "{}") : replies.removeFirst()
            return QuotaHTTPResponse(status: status, body: Data(body.utf8), headers: [:])
        }
    }

    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let deepSeek = OpenMinisConnection(api: .openAIChat, apiKey: "sk-test-1", baseURL: "https://api.deepseek.com", model: "deepseek-chat")
    private let balance = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"}]}"#

    private func quota(_ transport: FakeTransport) -> AssistantQuota {
        AssistantQuota(transport: transport, now: { [unowned self] in clock })
    }

    func testDeepSeekBalanceIsShownWithItsBreakdown() async {
        let transport = FakeTransport([(200, balance)])
        let quota = quota(transport)
        await quota.refresh(for: deepSeek, forced: false)
        XCTAssertEqual(transport.urls.map(\.absoluteString), ["https://api.deepseek.com/user/balance"])
        XCTAssertEqual(transport.bearers, ["sk-test-1"], "only the user's key, only to the provider's host")
        guard case .shown(let headline, _, let lines, _, _) = quota.state else { return XCTFail("\(quota.state)") }
        XCTAssertNotNil(headline)
        XCTAssertTrue(headline?.contains("110") == true, headline ?? "")
        XCTAssertEqual(lines.count, 1)
        XCTAssertNotNil(lines[0].detail, "granted and topped up")
        XCTAssertEqual(quota.consoleURL?.host, "platform.deepseek.com")
    }

    func testAsksAgainOnlyAfterTenMinutesUnlessForced() async {
        let transport = FakeTransport([(200, balance), (200, balance), (200, balance)])
        let quota = quota(transport)
        await quota.refresh(for: deepSeek, forced: false)
        clock += 60
        await quota.refresh(for: deepSeek, forced: false)
        XCTAssertEqual(transport.urls.count, 1)
        await quota.refresh(for: deepSeek, forced: true)
        XCTAssertEqual(transport.urls.count, 2, "Refresh goes through")
        clock += 11 * 60
        await quota.refresh(for: deepSeek, forced: false)
        XCTAssertEqual(transport.urls.count, 3)
    }

    func testARefusedKeyStopsAutomaticAsks() async {
        let transport = FakeTransport([(401, "{}"), (200, balance)])
        let quota = quota(transport)
        await quota.refresh(for: deepSeek, forced: false)
        guard case .failed = quota.state else { return XCTFail("\(quota.state)") }
        clock += 3600
        await quota.refresh(for: deepSeek, forced: false)
        XCTAssertEqual(transport.urls.count, 1)
    }

    func testProvidersWithoutAQuotaAPIAreNeverAsked() async {
        let transport = FakeTransport([])
        let quota = quota(transport)
        await quota.refresh(for: OpenMinisConnection(api: .anthropic, apiKey: "k", model: "claude"), forced: true)
        guard case .unsupported = quota.state else { return XCTFail("\(quota.state)") }
        await quota.refresh(for: OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://api.x.ai/v1", model: "grok"), forced: true)
        guard case .unsupported = quota.state else { return XCTFail("\(quota.state)") }
        XCTAssertTrue(transport.urls.isEmpty)
        await quota.refresh(for: nil, forced: true)
        XCTAssertEqual(quota.state, .noConnection)
    }

    func testANewKeyForgetsTheOldBalance() async {
        let transport = FakeTransport([(200, balance), (500, "{}")])
        let quota = quota(transport)
        await quota.refresh(for: deepSeek, forced: false)
        var other = deepSeek
        other.apiKey = "sk-test-2"
        await quota.refresh(for: other, forced: false)
        XCTAssertEqual(transport.bearers, ["sk-test-1", "sk-test-2"])
        guard case .failed = quota.state else { return XCTFail("the old account's balance is not shown for the new key") }
    }

    func testSubscriptionVendorsAreNeverQueried() {
        XCTAssertFalse(QuotaAdapterRegistry.adapter(for: .claudeSubscription).capability(for: AssistantQuota.descriptor(deepSeek)).active)
        XCTAssertFalse(QuotaAdapterRegistry.adapter(for: .codexSubscription).capability(for: AssistantQuota.descriptor(deepSeek)).active)
        XCTAssertFalse(AssistantQuota.descriptor(deepSeek).isOAuth)
    }
}
