import Foundation

/// Controls only the observable presentation terminal for a repository
/// mutation. It does not alter, retry, or discard the authoritative repository
/// resolution.
public enum JournalDraftRecoveryPresentationDisposition: Equatable, Sendable {
    case publishResolution
    case publishRecoveryRequiredOnly
}

public enum JournalDraftRecoveryPresentationPolicy {
    public static func disposition(
        for release: JournalDraftRecoveryLeaseRelease?
    ) -> JournalDraftRecoveryPresentationDisposition {
        if release == .indeterminate {
            return .publishRecoveryRequiredOnly
        }
        return .publishResolution
    }
}
