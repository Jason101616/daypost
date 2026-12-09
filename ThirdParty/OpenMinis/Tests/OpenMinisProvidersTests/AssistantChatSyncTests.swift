import Foundation
@testable import OpenMinisProviders
import XCTest

/// Chat sync between two devices through a fake CloudKit: merges, deletions
/// that stay deleted, and no echo of what came from the other side.
final class AssistantChatSyncTests: XCTestCase {
    /// One shared "server" and a remote per device that talks to it.
    final class FakeCloud: @unchecked Sendable {
        let lock = NSLock()
        var records: [UUID: Data] = [:]
        var deleted: Set<UUID> = []
    }

    final class FakeRemote: AssistantChatRemote, @unchecked Sendable {
        let cloud: FakeCloud
        let lock = NSLock()
        weak var sync: AssistantChatSync?
        var saves: [UUID] = []
        var deletions: [UUID] = []
        var sent: [UUID] = []

        init(_ cloud: FakeCloud) { self.cloud = cloud }

        func start(_ sync: AssistantChatSync) async {
            self.sync = sync
            let all = sync.everything()
            lock.withLock {
                saves += all.saves
                deletions += all.deletions
            }
        }

        func enqueueSaves(_ ids: [UUID]) async { lock.withLock { saves += ids } }
        func enqueueDeletions(_ ids: [UUID]) async { lock.withLock { deletions += ids } }

        func syncNow() async {
            guard let sync else { return }
            let (saving, deleting) = lock.withLock { () -> ([UUID], [UUID]) in
                defer { saves = []; deletions = [] }
                return (saves, deletions)
            }
            for id in Set(saving) {
                if let payload = sync.payload(for: id) {
                    cloud.lock.withLock { cloud.records[id] = payload }
                    lock.withLock { sent.append(id) }
                }
            }
            for id in deleting {
                cloud.lock.withLock {
                    cloud.records[id] = nil
                    cloud.deleted.insert(id)
                }
            }
            let (records, gone) = cloud.lock.withLock { (cloud.records, cloud.deleted) }
            for id in gone { sync.applyRemoteDeletion(id) }
            for (id, payload) in records where !sync.applyRemote(payload) {
                cloud.lock.withLock { cloud.records[id] = nil }
            }
        }

        func stop() async {}
    }

    private func store() -> AssistantStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return AssistantStore(directory: root.appendingPathComponent("Assistant"))
    }

    private func message(_ text: String, at seconds: TimeInterval, role: AssistantMessage.Role = .user) -> AssistantMessage {
        AssistantMessage(role: role, parts: [.text(text)], createdAt: Date(timeIntervalSince1970: seconds))
    }

    override func tearDown() {
        AssistantStoreObserver.install(nil)
        super.tearDown()
    }

    func testAConversationStartedOnThePhoneArrivesOnTheMac() async throws {
        let cloud = FakeCloud()
        let phone = store(), mac = store()
        var conversation = AssistantConversation(title: "Lisbon", createdAt: Date(timeIntervalSince1970: 10))
        conversation.messages = [message("Where did I eat?", at: 10)]
        try phone.save(conversation)

        let phoneRemote = FakeRemote(cloud), macRemote = FakeRemote(cloud)
        let phoneSync = AssistantChatSync(store: phone, remote: phoneRemote)
        let macSync = AssistantChatSync(store: mac, remote: macRemote)
        await phoneRemote.start(phoneSync)
        await phoneRemote.syncNow()
        await macRemote.start(macSync)
        await macRemote.syncNow()

        XCTAssertEqual(try mac.load(conversation.id), conversation)
    }

    func testBothDevicesReplyingKeepsEveryMessageInOrder() throws {
        let base = AssistantConversation(id: UUID(), title: "Trip", createdAt: Date(timeIntervalSince1970: 0))
        var phone = base
        phone.messages = [message("a", at: 1), message("phone", at: 3)]
        phone.updatedAt = Date(timeIntervalSince1970: 3)
        var mac = base
        mac.messages = [phone.messages[0], message("mac", at: 2)]
        mac.title = "Trip to Porto"
        mac.updatedAt = Date(timeIntervalSince1970: 2)
        mac.grantedScopes = [.journal]

        let merged = AssistantChatSync.merge(phone, mac)
        XCTAssertEqual(merged.messages.map(\.text), ["a", "mac", "phone"])
        XCTAssertEqual(merged.title, "Trip", "the newer side's title")
        XCTAssertEqual(merged.updatedAt, Date(timeIntervalSince1970: 3))
        XCTAssertEqual(merged.grantedScopes, [.journal])
        XCTAssertEqual(AssistantChatSync.merge(mac, phone), merged, "the same from either side")
    }

    func testADeletedConversationStaysDeletedWhenAnOldCopyComesBack() async throws {
        let cloud = FakeCloud()
        let phone = store()
        var conversation = AssistantConversation(title: "Old")
        conversation.messages = [message("x", at: 1)]
        let stale = try JSONEncoder().encode(conversation)
        try phone.save(conversation)
        let remote = FakeRemote(cloud)
        let sync = AssistantChatSync(store: phone, remote: remote)
        await sync.start()
        try phone.delete(conversation.id)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        await remote.syncNow()

        XCTAssertTrue(sync.isTombstoned(conversation.id))
        XCTAssertFalse(sync.applyRemote(stale), "a copy from an offline device is refused")
        XCTAssertThrowsError(try phone.load(conversation.id))
        XCTAssertTrue(cloud.deleted.contains(conversation.id))

        // Remembered across launches.
        let again = AssistantChatSync(store: phone, remote: FakeRemote(cloud))
        XCTAssertTrue(again.isTombstoned(conversation.id))
        await sync.stop()
    }

    func testWhatCameFromTheCloudIsNotSentBack() async throws {
        let cloud = FakeCloud()
        let phone = store()
        let remote = FakeRemote(cloud)
        let sync = AssistantChatSync(store: phone, remote: remote)
        await sync.start()
        var conversation = AssistantConversation(title: "From the Mac")
        conversation.messages = [message("hi", at: 1)]
        XCTAssertTrue(sync.applyRemote(try JSONEncoder().encode(conversation)))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.lock.withLock { remote.saves.isEmpty }, "no echo")

        // A local change afterwards is sent.
        conversation.messages.append(message("more", at: 2))
        try phone.save(conversation)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(remote.lock.withLock { remote.saves }, [conversation.id])
        await sync.stop()
    }

    func testClearingAllChatsDeletesThemEverywhere() async throws {
        let cloud = FakeCloud()
        let phone = store(), mac = store()
        let ids = try (0..<3).map { index -> UUID in
            var conversation = AssistantConversation(title: "\(index)")
            conversation.messages = [message("m", at: Double(index))]
            try phone.save(conversation)
            return conversation.id
        }
        let phoneRemote = FakeRemote(cloud), macRemote = FakeRemote(cloud)
        let phoneSync = AssistantChatSync(store: phone, remote: phoneRemote)
        let macSync = AssistantChatSync(store: mac, remote: macRemote)
        await phoneRemote.start(phoneSync)
        await phoneRemote.syncNow()
        await macRemote.start(macSync)
        await macRemote.syncNow()
        XCTAssertEqual(Set(mac.list().map(\.id)), Set(ids))

        await phoneSync.localChange(.deletedAll(ids))
        try phone.deleteAll()
        await phoneRemote.syncNow()
        await macRemote.syncNow()
        XCTAssertTrue(mac.list().isEmpty)
    }
}
