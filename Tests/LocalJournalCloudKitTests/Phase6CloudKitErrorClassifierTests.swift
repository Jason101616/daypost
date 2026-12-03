import CloudKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase6CloudKitErrorClassifierTests: XCTestCase {
    func testKnownCKErrorAndNSErrorCodesMapToExactTransportFailures() throws {
        let cases: [(CKError.Code, SyncTransportFailure)] = [
            (.networkUnavailable, .networkUnavailable),
            (.networkFailure, .networkFailure),
            (.serviceUnavailable, .serviceUnavailable),
            (.zoneBusy, .zoneBusy),
            (.partialFailure, .partialFailure),
            (.changeTokenExpired, .changeTokenExpired),
            (.serverRecordChanged, .serverRecordChanged),
            (.quotaExceeded, .quotaExceeded),
            (.notAuthenticated, .notAuthenticated),
            (.accountTemporarilyUnavailable, .accountTemporarilyUnavailable),
            (.permissionFailure, .restricted),
            (.zoneNotFound, .zoneNotFound),
            (.limitExceeded, .limitExceeded),
            (.assetNotAvailable, .assetNotAvailable),
        ]

        for (index, testCase) in cases.enumerated() {
            let secret = "PRIVATE-RECORD-PAYLOAD-\(index)"
            let nsError = makeNSError(
                code: testCase.0,
                secret: secret
            )

            for error: any Error in [nsError, CKError(_nsError: nsError)] {
                let failure = CloudKitTransportFailureClassifier.classify(error)

                XCTAssertEqual(
                    failure,
                    testCase.1,
                    "Unexpected mapping for CKError code \(testCase.0.rawValue)."
                )
                try assertPrivacySafe(failure, excluding: secret)
            }
        }
    }

    func testRequestRateLimitedUsesServerRetryAfterWithoutLeakingUserInfo() throws {
        let secret = "PRIVATE-RATE-LIMITED-RECORD-PAYLOAD"
        let nsError = makeNSError(
            code: .requestRateLimited,
            secret: secret,
            additionalUserInfo: [CKErrorRetryAfterKey: 17.0]
        )

        for error: any Error in [nsError, CKError(_nsError: nsError)] {
            let failure = CloudKitTransportFailureClassifier.classify(error)
            let expected: SyncTransportFailure =
                .requestRateLimited(retryAfterTicks: 17)

            XCTAssertEqual(
                failure,
                expected
            )
            try assertPrivacySafe(failure, excluding: secret)
        }
    }

    func testUnknownErrorsRetainOnlyBoundedNumericDiagnosticCodes() throws {
        let secret = "PRIVATE-UNKNOWN-LOCALIZED-DESCRIPTION-AND-RECORD-PAYLOAD"
        let unknownCKError = NSError(
            domain: CKErrorDomain,
            code: 424_242,
            userInfo: secretUserInfo(secret)
        )
        let unknownNSError = NSError(
            domain: "com.localjournal.\(secret)",
            code: 9_917,
            userInfo: secretUserInfo(secret)
        )

        let ckFailure = CloudKitTransportFailureClassifier.classify(unknownCKError)
        let nsFailure = CloudKitTransportFailureClassifier.classify(unknownNSError)
        let expectedCKFailure: SyncTransportFailure =
            .unknown(code: "ckError.424242")
        let expectedNSErrorFailure: SyncTransportFailure =
            .unknown(code: "nsError.9917")

        XCTAssertEqual(ckFailure, expectedCKFailure)
        XCTAssertEqual(nsFailure, expectedNSErrorFailure)
        try assertPrivacySafe(ckFailure, excluding: secret)
        try assertPrivacySafe(nsFailure, excluding: secret)
    }

    private func makeNSError(
        code: CKError.Code,
        secret: String,
        additionalUserInfo: [String: Any] = [:]
    ) -> NSError {
        var userInfo = secretUserInfo(secret)
        userInfo.merge(additionalUserInfo) { _, new in new }
        return NSError(
            domain: CKErrorDomain,
            code: code.rawValue,
            userInfo: userInfo
        )
    }

    private func secretUserInfo(_ secret: String) -> [String: Any] {
        let record = CKRecord(
            recordType: "LJEventEnvelopeV1",
            recordID: CKRecord.ID(recordName: "opaque-test-record")
        )
        record["encryptedPayload"] = secret as NSString
        return [
            NSLocalizedDescriptionKey: secret,
            NSDebugDescriptionErrorKey: secret,
            "recordPayload": record,
        ]
    }

    private func assertPrivacySafe(
        _ failure: SyncTransportFailure,
        excluding secret: String
    ) throws {
        let reflected = String(reflecting: failure)
        let encoded = try XCTUnwrap(
            String(
                data: JSONEncoder().encode(failure),
                encoding: .utf8
            )
        )

        XCTAssertFalse(reflected.contains(secret))
        XCTAssertFalse(encoded.contains(secret))
        XCTAssertLessThanOrEqual(reflected.utf8.count, 128)
        XCTAssertLessThanOrEqual(encoded.utf8.count, 256)
    }
}
