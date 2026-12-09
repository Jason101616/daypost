// Written for Daypost, after OpenMinis's MCP config sync
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `MCPServerItem` records
// in `CloudSyncEngine`): the user's MCP server list on every device signed in
// to the same iCloud account. As upstream, a server is merged by its own
// updatedAt and a deletion leaves a tombstone. Unlike upstream, what travels
// in the chat zone holds no secrets: header and environment values are
// blanked, and the values themselves (with OAuth tokens and client secrets)
// go through iCloud Keychain (`MCPOAuthStore`, synchronizable items). A
// device that has the config but not yet the secret shows "Needs sign-in".
import Foundation

/// Settings that ride the chat sync as one extra record (no new CloudKit
/// record type). Called from the sync transport's queue.
public protocol AssistantSyncedSettings: AnyObject, Sendable {
    /// What to send now.
    func syncedPayload() -> Data?
    /// Merges what another device sent; true when the merge holds changes
    /// that device lacks, so it must be sent back.
    func applySynced(_ payload: Data) -> Bool
}

/// The server list as it is synced: no secret values.
public struct MCPSyncedServers: Codable, Equatable, Sendable {
    public var servers: [MCPServerConfig]
    /// Deleted servers by name, when (seconds since 1970).
    public var deleted: [String: Double]

    public init(servers: [MCPServerConfig] = [], deleted: [String: Double] = [:]) {
        self.servers = servers.sorted { $0.id < $1.id }
        self.deleted = deleted
    }

    /// A config with its secret values blanked (names kept).
    public static func stripped(_ server: MCPServerConfig) -> MCPServerConfig {
        var copy = server
        copy.headers = server.headers?.mapValues { _ in "" }
        copy.env = server.env?.mapValues { _ in "" }
        return copy
    }

    /// Per server, the newer edit wins; a deletion newer than every edit
    /// removes it everywhere.
    public static func merge(_ a: MCPSyncedServers, _ b: MCPSyncedServers) -> MCPSyncedServers {
        var deleted = a.deleted
        for (id, at) in b.deleted { deleted[id] = max(deleted[id] ?? 0, at) }
        var byID: [String: MCPServerConfig] = [:]
        for server in a.servers + b.servers {
            if let have = byID[server.id], (have.updatedAt ?? 0) >= (server.updatedAt ?? 0) { continue }
            byID[server.id] = server
        }
        let servers = byID.values.filter { server in
            guard let gone = deleted[server.id] else { return true }
            return (server.updatedAt ?? 0) > gone
        }
        // A server added again after its deletion keeps its new life.
        for server in servers { deleted[server.id] = nil }
        return MCPSyncedServers(servers: servers, deleted: deleted)
    }
}

/// The bridge between `MCPStore` (main actor) and the sync transport: a
/// snapshot of the synced list under a lock, merged where records arrive,
/// then handed to the store.
public final class MCPConfigSync: AssistantSyncedSettings, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: MCPSyncedServers
    private let adopt: @Sendable (MCPSyncedServers) -> Void
    /// Called after a change made on this device, so it can be sent.
    public var onLocalChange: (@Sendable () -> Void)?

    @MainActor
    public init(store: MCPStore) {
        snapshot = store.syncedServers
        adopt = { [weak store] merged in
            Task { @MainActor in store?.adoptSynced(merged) }
        }
        store.onLocalChange = { [weak self, weak store] in
            guard let self, let store else { return }
            let now = store.syncedServers
            self.lock.withLock { self.snapshot = now }
            self.onLocalChange?()
        }
    }

    /// For tests: no store.
    init(snapshot: MCPSyncedServers, adopt: @escaping @Sendable (MCPSyncedServers) -> Void) {
        self.snapshot = snapshot
        self.adopt = adopt
    }

    public func syncedPayload() -> Data? {
        let current = lock.withLock { snapshot }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(current)
    }

    public func applySynced(_ payload: Data) -> Bool {
        guard let incoming = try? JSONDecoder().decode(MCPSyncedServers.self, from: payload) else { return false }
        let merged: MCPSyncedServers = lock.withLock {
            snapshot = MCPSyncedServers.merge(snapshot, incoming)
            return snapshot
        }
        adopt(merged)
        return merged != incoming
    }
}
