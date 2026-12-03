import CloudKit
import Foundation
import LocalJournalCore

/// Reduces CloudKit failures to the transport-neutral retry contract without
/// retaining localized descriptions, records, account details, or userInfo.
public enum CloudKitTransportFailureClassifier {
    public static func classify(_ error: any Error) -> SyncTransportFailure {
        let nsError = error as NSError
        guard nsError.domain == CKErrorDomain else {
            return .unknown(code: "nsError.\(nsError.code)")
        }

        guard let code = CKError.Code(rawValue: nsError.code) else {
            return .unknown(code: "ckError.\(nsError.code)")
        }

        switch code {
        case .networkUnavailable:
            return .networkUnavailable
        case .networkFailure:
            return .networkFailure
        case .serviceUnavailable:
            return .serviceUnavailable
        case .requestRateLimited:
            return .requestRateLimited(
                retryAfterTicks: retryAfterTicks(in: nsError)
            )
        case .zoneBusy:
            return .zoneBusy
        case .partialFailure:
            return .partialFailure
        case .changeTokenExpired:
            return .changeTokenExpired
        case .serverRecordChanged:
            return .serverRecordChanged
        case .quotaExceeded:
            return .quotaExceeded
        case .notAuthenticated:
            return .notAuthenticated
        case .accountTemporarilyUnavailable:
            return .accountTemporarilyUnavailable
        case .permissionFailure:
            return .restricted
        case .zoneNotFound:
            return .zoneNotFound
        case .limitExceeded:
            return .limitExceeded
        case .assetNotAvailable:
            return .assetNotAvailable
        default:
            return .unknown(code: "ckError.\(nsError.code)")
        }
    }

    private static func retryAfterTicks(in error: NSError) -> UInt64 {
        guard let number = error.userInfo[CKErrorRetryAfterKey] as? NSNumber else {
            return 0
        }
        let seconds = number.doubleValue
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let roundedUp = ceil(seconds)
        guard roundedUp < Double(UInt64.max) else { return UInt64.max }
        return UInt64(roundedUp)
    }
}
