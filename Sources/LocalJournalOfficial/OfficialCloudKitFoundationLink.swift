import Foundation
import LocalJournalCloudKit
import LocalJournalCore

/// Installs the CloudKit placeholder store for the two official app targets.
/// The app calls this through `@_silgen_name` only when compiled with
/// `LOCALJOURNAL_CLOUDKIT_SUPPORT`, so Free, Local and UI-test hosts never
/// construct CloudKit objects.
@_cdecl("LocalJournalOfficialInstallMediaPlaceholderStore")
public func localJournalOfficialInstallMediaPlaceholderStore() {
    MediaPlaceholderRemoteStoreRegistry.install(CloudKitMediaPlaceholderStore())
}

/// The Assistant's iCloud chat transport, for the official app targets only.
public func localJournalOfficialAssistantChatRemote(folder: URL) -> any AssistantChatRemote {
    CloudKitAssistantChatRemote(folder: folder)
}

private let localJournalOfficialCloudKitProductionRuntimeComposition =
    CloudKitProductionRuntimeComposition(
        capabilityPolicy: CloudKitProductionCapabilityPolicy()
    )

/// Public link anchor compiled only into the two official app targets. It
/// proves target isolation without constructing a CloudKit object or enabling
/// external state access.
@_cdecl("LocalJournalOfficialCloudKitFoundationLinkAnchor")
public func localJournalOfficialCloudKitFoundationLinkAnchor() -> Int32 {
    _ = localJournalOfficialCloudKitProductionRuntimeComposition
    return LocalJournalCloudKitFoundation.linkAnchor()
}
