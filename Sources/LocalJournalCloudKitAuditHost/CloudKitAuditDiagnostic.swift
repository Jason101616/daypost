#if LOCALJOURNAL_CLOUDKIT_AUDIT
import Foundation

/// Dedicated non-product audit entry marker. The service-driving implementation is
/// supplied only by Sources/LocalJournalOfficial in the audited build.
enum CloudKitAuditDiagnostic {
    static let marker = "LOCALJOURNAL_CLOUDKIT_AUDIT_BEGIN"
    static let startupBypassMarker =
        "LOCALJOURNAL_CLOUDKIT_AUDIT_STARTUP_BYPASS_V1"

    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(
            "--localjournal-cloudkit-development-audit"
        )
    }

    static func contentFreeStartupMarker() -> String? {
        guard isRequested else { return nil }
        return marker
    }

    static func emitStartupMarkers() {
        print(marker)
        print(startupBypassMarker)
    }

    static func runIfRequested() async -> Int32? {
        guard isRequested else { return nil }
        return await LocalJournalCloudKitAuditDriver.runIfRequested()
    }
}
#endif
