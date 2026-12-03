import CloudKit
import Foundation
import LocalJournalCore

public enum LocalJournalCloudKitFoundationStatus: String, Equatable, Sendable {
    case shellOnly
}

/// Compile/link boundary only. Phase 1 deliberately exposes no container,
/// database, zone, record, account, or sync-engine factory and performs no
/// external operation.
public enum LocalJournalCloudKitFoundation {
    public static let status: LocalJournalCloudKitFoundationStatus = .shellOnly
    public static let isExternalStateAccessEnabled = false
    public static let architectureMarker =
        "LocalJournalCloudKitFoundationShell-v1"
    public static let configuredContainerIdentifier: String? = nil

    @inline(never)
    public static func linkAnchor() -> Int32 {
        isExternalStateAccessEnabled ? 0 : 1
    }
}
