import Foundation

/// Installs the synced-placeholder store when this binary is an official app
/// target. `localJournalOfficialInstallMediaPlaceholderStore` lives in
/// `Sources/LocalJournalOfficial`, which only the official targets compile,
/// so common app code never imports or constructs CloudKit.
enum MediaPlaceholderSyncBootstrap {
    @MainActor
    static func installIfAvailable() {
        #if LOCALJOURNAL_CLOUDKIT_SUPPORT && !UI_TEST_SUPPORT
        localJournalOfficialInstallMediaPlaceholderStore()
        #endif
    }
}
