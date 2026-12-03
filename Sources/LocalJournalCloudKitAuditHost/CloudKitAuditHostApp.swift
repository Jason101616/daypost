#if LOCALJOURNAL_CLOUDKIT_AUDIT
import Foundation

#if os(macOS)
import Dispatch

@main
enum LocalJournalCloudKitAuditHost {
    static func main() {
        guard CloudKitAuditDiagnostic.isRequested else {
            fputs("LOCALJOURNAL_CLOUDKIT_AUDIT_ARGUMENT_REQUIRED_V1\n", stderr)
            exit(64)
        }
        CloudKitAuditDiagnostic.emitStartupMarkers()
        Task.detached(priority: .userInitiated) {
            let exitCode = await CloudKitAuditDiagnostic.runIfRequested() ?? 2
            exit(exitCode)
        }
        dispatchMain()
    }
}
#else
import SwiftUI

@main
struct LocalJournalCloudKitAuditHost: App {
    var body: some Scene {
        WindowGroup {
            Color(red: 0.18, green: 0.22, blue: 0.26)
                .ignoresSafeArea()
                .task {
                    guard CloudKitAuditDiagnostic.isRequested else {
                        exit(64)
                    }
                    CloudKitAuditDiagnostic.emitStartupMarkers()
                    let audit = Task.detached(priority: .userInitiated) {
                        await CloudKitAuditDiagnostic.runIfRequested() ?? 2
                    }
                    exit(await audit.value)
                }
        }
    }
}
#endif
#endif
