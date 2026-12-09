import XCTest
@testable import OpenMinisProviders

/// Upstream's share rules (the Share extension and the app compile the same file).
final class ShareTests: XCTestCase {
    private func c(_ source: ShareItemRules.Candidate.Source, _ value: String, _ group: Int = 0) -> ShareItemRules.Candidate {
        .init(source: source, value: value, group: group)
    }

    func testAPageLinkSharedWithItsURLTextIsKeptOnce() {
        let kept = ShareItemRules.reduce([c(.webURL, "https://www.example.com/a"), c(.text, "https://example.com/b"), c(.text, "Nice read")])
        XCTAssertEqual(kept.map(\.value), ["https://www.example.com/a", "Nice read"])
    }

    func testDuplicatesGoAndOtherGroupsStay() {
        let kept = ShareItemRules.reduce([c(.text, "hi"), c(.text, " hi "), c(.attachment, "hi"), c(.text, "https://example.com", 1), c(.webURL, "https://example.com", 0)])
        // The link as text (group 1) and as a URL (group 0) are one value to upstream.
        XCTAssertEqual(kept.map(\.value), ["hi", "hi", "https://example.com"])
        XCTAssertEqual(kept.map(\.source), [.text, .attachment, .text])
    }

    func testMergeAndFinish() {
        let a = PendingShare.Item(kind: .inlineText, value: "a")
        let b = PendingShare.Item(kind: .attachment, value: "b.jpg")
        XCTAssertEqual(ShareItemRules.merge(existing: [a], new: [a, b]), [a, b])
        XCTAssertEqual(ShareItemRules.finish(savedItemCount: 0), .cancel)
        XCTAssertEqual(ShareItemRules.finish(savedItemCount: 2), .openAppThenComplete)
        XCTAssertNil(ShareItemRules.soleWebURL(in: "see https://example.com"))
        XCTAssertEqual(ShareItemRules.soleWebURL(in: " https://example.com/x ")?.host, "example.com")
    }

    func testDaypostsAppGroup() {
        XCTAssertEqual(SharedContainerStore.appGroupID, "group.com.example.daypost")
    }
}
