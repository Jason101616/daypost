import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationPendingReconciliationRootTransitionFenceTests:
    XCTestCase
{
    func testRecoversOnlyAfterExactSameRootAndRepositoryAdmissionReopens()
        throws
    {
        let expectedRootSession = JournalRootSessionIdentity(
            rootID: JournalRootID(identityMaterial: "pending-root-a"),
            rootGeneration: 7
        )
        let otherRootSession = JournalRootSessionIdentity(
            rootID: JournalRootID(identityMaterial: "pending-root-b"),
            rootGeneration: 8
        )
        let expectedRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: expectedRootSession.rootID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "10000000-0000-4000-8000-000000000063"
            )!,
            generation: 7
        )
        let otherRepositorySession = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: otherRootSession.rootID.opaqueValue,
            repositoryInstanceID: UUID(
                uuidString: "20000000-0000-4000-8000-000000000063"
            )!,
            generation: 8
        )

        func disposition(
            currentRootSession: JournalRootSessionIdentity?,
            currentRepositorySession: JournalRepositorySessionID?,
            admissionGateSession: JournalRepositorySessionID?,
            admissionIsOpen: Bool
        ) -> JournalPendingReconciliationTransitionDisposition {
            JournalPendingReconciliationRootTransitionFence.disposition(
                expectedRootSession: expectedRootSession,
                currentRootSession: currentRootSession,
                expectedRepositorySession: expectedRepositorySession,
                currentRepositorySession: currentRepositorySession,
                admissionGateSession: admissionGateSession,
                admissionIsOpen: admissionIsOpen
            )
        }

        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: true
            ),
            .recover
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: nil,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: otherRootSession,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: nil,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: otherRepositorySession,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: nil,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: otherRepositorySession,
                admissionIsOpen: true
            ),
            .suppress
        )
        XCTAssertEqual(
            disposition(
                currentRootSession: expectedRootSession,
                currentRepositorySession: expectedRepositorySession,
                admissionGateSession: expectedRepositorySession,
                admissionIsOpen: false
            ),
            .suppress
        )
    }
}
