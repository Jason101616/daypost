import XCTest
@testable import LocalJournalCore

final class FoundationDraftRecoveryPresentationPolicyTests: XCTestCase {
    func testIndeterminateReleasePublishesRecoveryRequiredWithoutResolutionTerminal() {
        XCTAssertEqual(
            JournalDraftRecoveryPresentationPolicy.disposition(for: nil),
            .publishResolution
        )
        XCTAssertEqual(
            JournalDraftRecoveryPresentationPolicy.disposition(for: .clean),
            .publishResolution
        )
        XCTAssertEqual(
            JournalDraftRecoveryPresentationPolicy.disposition(for: .indeterminate),
            .publishRecoveryRequiredOnly
        )
    }
}
