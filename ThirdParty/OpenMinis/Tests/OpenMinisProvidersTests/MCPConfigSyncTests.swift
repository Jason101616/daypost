import XCTest
@testable import OpenMinisProviders

@MainActor
final class MCPConfigSyncTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func store(_ oauth: MCPOAuthStore) -> MCPStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return MCPStore(directory: dir, oauth: oauth, now: { [unowned self] in self.clock })
    }

    private func tick() { clock = clock.addingTimeInterval(10) }

    func testMergeNewerWinsAndDeletionsStick() {
        let old = MCPServerConfig(id: "notes", note: "old", createdAt: 1, updatedAt: 10, url: "https://a")
        let new = MCPServerConfig(id: "notes", note: "new", createdAt: 1, updatedAt: 20, url: "https://a")
        XCTAssertEqual(MCPSyncedServers.merge(.init(servers: [old]), .init(servers: [new])).servers.first?.note, "new")
        XCTAssertEqual(MCPSyncedServers.merge(.init(servers: [new]), .init(servers: [old])).servers.first?.note, "new")
        let deleted = MCPSyncedServers.merge(.init(servers: [new]), .init(deleted: ["notes": 30]))
        XCTAssertTrue(deleted.servers.isEmpty)
        XCTAssertEqual(deleted.deleted, ["notes": 30])
        let readded = MCPSyncedServers.merge(deleted, .init(servers: [MCPServerConfig(id: "notes", createdAt: 40, updatedAt: 40, url: "https://b")]))
        XCTAssertEqual(readded.servers.map(\.url), ["https://b"], "added again after the deletion")
        XCTAssertTrue(readded.deleted.isEmpty)
    }

    func testSecretsTravelByKeychainNotByTheRecord() throws {
        let keychain = MCPOAuthStore.inMemory()          // iCloud Keychain, shared
        let phone = store(keychain)
        phone.add(MCPServerConfig(id: "notes", url: "https://notes.example.com/mcp", headers: ["Authorization": "Bearer s3cret"]))
        let payload = try XCTUnwrap(MCPConfigSync(store: phone).syncedPayload())
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("s3cret"), "no secret in the CloudKit record")

        let synced = try JSONDecoder().decode(MCPSyncedServers.self, from: payload)
        let mac = store(keychain)
        mac.adoptSynced(synced)
        XCTAssertEqual(mac.server("notes")?.headers, ["Authorization": "Bearer s3cret"], "the value came from iCloud Keychain")
        XCTAssertFalse(mac.needsSignIn("notes"))

        let ipad = store(MCPOAuthStore.inMemory())       // its Keychain has not caught up
        ipad.adoptSynced(synced)
        XCTAssertEqual(ipad.server("notes")?.headers, ["Authorization": ""])
        XCTAssertTrue(ipad.needsSignIn("notes"))
    }

    func testLocalChangesAndDeletionsReachTheOtherDevice() throws {
        let keychain = MCPOAuthStore.inMemory()
        let phone = store(keychain), mac = store(keychain)
        let phoneSync = MCPConfigSync(store: phone)
        var sent = 0
        phoneSync.onLocalChange = { sent += 1 }
        phone.add(MCPServerConfig(id: "notes", url: "https://notes.example.com/mcp"))
        XCTAssertEqual(sent, 1, "a local change asks to be sent")

        var adopted: [MCPSyncedServers] = []
        let macSync = MCPConfigSync(snapshot: mac.syncedServers) { adopted.append($0) }
        XCTAssertTrue(macSync.applySynced(try XCTUnwrap(phoneSync.syncedPayload())) == false, "nothing to send back")
        mac.adoptSynced(try XCTUnwrap(adopted.last))
        XCTAssertNotNil(mac.server("notes"))
        XCTAssertEqual(sent, 1, "adopting is not echoed as a local change")

        tick()
        phone.delete(id: "notes")
        _ = macSync.applySynced(try XCTUnwrap(phoneSync.syncedPayload()))
        mac.adoptSynced(try XCTUnwrap(adopted.last))
        XCTAssertNil(mac.server("notes"), "deleted everywhere")
    }
}
