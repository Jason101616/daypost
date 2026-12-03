import XCTest
@testable import LocalJournalCloudKit

final class LocalJournalCloudKitFoundationTests: XCTestCase {
    func testShellIsCompileTimeOnlyAndExternalStateDisabled() {
        XCTAssertEqual(LocalJournalCloudKitFoundation.status, .shellOnly)
        XCTAssertFalse(LocalJournalCloudKitFoundation.isExternalStateAccessEnabled)
    }

    func testShellDeclaresNoContainerOrDatabaseConstruction() {
        XCTAssertEqual(
            LocalJournalCloudKitFoundation.architectureMarker,
            "LocalJournalCloudKitFoundationShell-v1"
        )
        XCTAssertNil(LocalJournalCloudKitFoundation.configuredContainerIdentifier)
    }
}
