// Starts the Assistant's iCloud chat sync in the official app targets. The
// CloudKit transport (`CloudKitAssistantChatRemote`) lives in the isolated
// CloudKit module and is reached through `localJournalOfficialAssistantChatRemote`
// in `Sources/LocalJournalOfficial`, which only the official targets compile,
// so common app code never imports or constructs CloudKit.
import Foundation
import LocalJournalCore

@MainActor
enum AssistantChatSyncBootstrap {
    private static var sync: AssistantChatSync?

    static var isAvailable: Bool {
        #if LOCALJOURNAL_CLOUDKIT_SUPPORT && !UI_TEST_SUPPORT
        true
        #else
        false
        #endif
    }

    static var folder: URL {
        AssistantHub.storeDirectory.deletingLastPathComponent().appendingPathComponent("Assistant-cloud", isDirectory: true)
    }

    static func startIfAvailable() {
        #if LOCALJOURNAL_CLOUDKIT_SUPPORT && !UI_TEST_SUPPORT
        guard sync == nil, AssistantHub.shared.preferences.syncsChats else { return }
        let started = AssistantChatSync(
            store: AssistantHub.shared.store, remote: localJournalOfficialAssistantChatRemote(folder: folder)
        )
        // The MCP server list rides along (no secrets; those are in iCloud Keychain).
        let mcp = MCPConfigSync(store: AssistantHub.shared.mcp)
        mcp.onLocalChange = { [weak started] in
            Task { await started?.settingsChanged() }
        }
        started.settings = mcp
        sync = started
        Task { await started.start() }
        #endif
    }

    static func restart() {
        let running = sync
        sync = nil
        Task {
            await running?.stop()
            startIfAvailable()
        }
    }

    static func syncNow() async {
        guard let sync else { return }
        await sync.syncNow()
    }
}
