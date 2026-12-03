import Foundation
import XCTest
@testable import LocalJournalCore

private enum InjectedFault: Error {
    case requested
}

private final class TestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false

    func signal() {
        lock.withLock {
            signaled = true
        }
    }

    func waitSynchronously(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if isSignaled {
                return true
            }

            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                return isSignaled
            }
            Thread.sleep(forTimeInterval: min(0.001, remaining))
        }
    }

    func wait(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if isSignaled {
                return true
            }

            guard deadline.timeIntervalSinceNow > 0 else {
                return isSignaled
            }
            do {
                try await Task.sleep(for: .milliseconds(1))
            } catch {
                return isSignaled
            }
        }
    }

    private var isSignaled: Bool {
        lock.withLock { signaled }
    }
}

private final class JournalStoreFaultPlan: @unchecked Sendable {
    enum Mode {
        case none
        case failWrite(path: String)
        case failRemove(path: String)
        case pauseRead(path: String, arrived: TestSignal, release: TestSignal)
        case pauseWrite(path: String, arrived: TestSignal, release: TestSignal)
    }

    private let lock = NSLock()
    private var mode: Mode = .none

    func set(_ mode: Mode) {
        lock.withLock {
            self.mode = mode
        }
    }

    func inject(at point: JournalStoreFaultPoint) throws {
        let action: Mode = lock.withLock {
            switch (mode, point) {
            case let (.failWrite(expectedPath), .beforeAtomicWrite(url))
                where url.path == expectedPath:
                mode = .none
                return .failWrite(path: expectedPath)
            case let (.failRemove(expectedPath), .beforeRemove(url))
                where url.path == expectedPath:
                mode = .none
                return .failRemove(path: expectedPath)
            case let (.pauseRead(expectedPath, arrived, release), .beforeRead(url))
                where url.path == expectedPath:
                mode = .none
                return .pauseRead(path: expectedPath, arrived: arrived, release: release)
            case let (.pauseWrite(expectedPath, arrived, release), .beforeAtomicWrite(url))
                where url.path == expectedPath:
                mode = .none
                return .pauseWrite(path: expectedPath, arrived: arrived, release: release)
            default:
                return .none
            }
        }

        switch action {
        case .none:
            return
        case .failWrite, .failRemove:
            throw InjectedFault.requested
        case let .pauseRead(_, arrived, release),
             let .pauseWrite(_, arrived, release):
            arrived.signal()
            XCTAssertTrue(release.waitSynchronously(timeout: 2))
        }
    }
}

private final class MutationStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedStates: [JournalMutationState] = []

    func append(_ state: JournalMutationState) {
        lock.withLock {
            recordedStates.append(state)
        }
    }

    var states: [JournalMutationState] {
        lock.withLock { recordedStates }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock {
            storage += 1
        }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

private final class DownloadRecordingFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private var requested: [String] = []

    var requestedPaths: [String] { lock.withLock { requested } }

    override func startDownloadingUbiquitousItem(at url: URL) throws {
        lock.withLock { requested.append(url.standardizedFileURL.path) }
    }
}

final class Phase0SafetyTests: XCTestCase {
    func testBackupSourceDownloadRequestsArchiveFoldersTheControlPlaneSkips() throws {
        // A recovery backup copies every file in the root, including archive
        // folders an iPhone never reads; only asking for `.localjournal` left
        // those as placeholders and writing setup retried forever.
        let fileManager = DownloadRecordingFileManager()
        let (store, root) = try makeICloudLikeStore(fileManager: fileManager)
        defer { try? FileManager.default.removeItem(at: root) }
        let archived = root.appendingPathComponent("conflict-diagnostic-archive/v1/a1/item.json")
        let entry = root.appendingPathComponent("entries/2026/07/entry.json")
        let control = root.appendingPathComponent(".localjournal/entry-branches/v1/head.json")
        for url in [archived, entry, control] {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("{}".utf8).write(to: url)
        }

        store.requestUbiquitousProductionControlPlaneDownload()
        XCTAssertFalse(fileManager.requestedPaths.contains(archived.standardizedFileURL.path))

        store.requestUbiquitousBackupSourceDownload()
        for url in [archived, entry, control] {
            XCTAssertTrue(
                fileManager.requestedPaths.contains(url.standardizedFileURL.path),
                url.lastPathComponent
            )
        }
    }

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalPhase0-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeStore(root: URL, plan: JournalStoreFaultPlan) -> JournalStore {
        JournalStore(
            testingRootURL: root,
            deviceName: "Phase0Tests",
            faultInjector: plan.inject
        )
    }

    private func day(_ value: String) throws -> Date {
        try XCTUnwrap(DateFormatting.day(from: value))
    }

    private func mediaRef(_ id: String) -> MediaRef {
        MediaRef(
            globalKey: "phase0:\(id)",
            localIdentifier: id,
            creationDate: Date(timeIntervalSince1970: 1_780_000_000),
            mediaType: .photo,
            filename: "\(id).heic"
        )
    }

    func testConcurrentDeviceIdentityGetterKeepsProcessID() async throws {
        let expected = DeviceIdentity.currentID
        let values = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for _ in 0..<64 {
                group.addTask {
                    DeviceIdentity.currentID
                }
            }

            var values: [String] = []
            values.reserveCapacity(64)
            for await value in group {
                values.append(value)
            }
            return values
        }

        XCTAssertEqual(values.count, 64)
        XCTAssertEqual(Set(values), [expected])
        XCTAssertFalse(expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(DeviceIdentity.currentID, expected)
    }

    func testTextPatchPreservesLatestMediaStarAndAvailability() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(on: day("2026-07-01"), title: "Old", body: "Old body")
        let ref = mediaRef("asset-a")

        _ = try store.addMediaToEntry(ref, forEntryID: entry.id)
        _ = try store.setStarred(true, forEntryID: entry.id)
        _ = try store.updateMediaAvailability(
            ref,
            result: MediaAvailabilityResult(status: .localOriginal, progress: 1),
            forEntryID: entry.id
        )

        let saved = try store.saveText(
            entryID: entry.id,
            title: "New title",
            body: "New body"
        )

        XCTAssertEqual(saved.body, "New body")
        XCTAssertEqual(saved.sidecar.title, "New title")
        XCTAssertTrue(saved.sidecar.isStarred)
        XCTAssertEqual(saved.sidecar.mediaRefs.count, 1)
        XCTAssertEqual(saved.sidecar.pinnedMedia.count, 1)
        XCTAssertEqual(saved.sidecar.mediaRefs.first?.resolvedAvailabilityStatus, .localOriginal)
    }

    func testConcurrentSameDayCreatesKeepEveryEntry() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "CreateConcurrency")
        let date = try day("2026-07-01")

        let created = try await withThrowingTaskGroup(of: JournalEntry.self) { group in
            for index in 0..<20 {
                group.addTask {
                    try store.createEntry(
                        on: date,
                        title: "Entry \(index)",
                        body: "Body \(index)"
                    )
                }
            }
            var entries: [JournalEntry] = []
            for try await entry in group {
                entries.append(entry)
            }
            return entries
        }

        XCTAssertEqual(created.count, 20)
        XCTAssertEqual(Set(created.map(\.id)).count, 20)
        let persisted = try store.loadEntries().filter { $0.dateString == "2026-07-01" }
        XCTAssertEqual(persisted.count, 20)
        XCTAssertEqual(Set(persisted.map(\.title)).count, 20)
    }

    func testSaveFailureExposesOnlyPreviousCompleteEntry() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(on: day("2026-07-02"), title: "version-old", body: "version-old")
        var updated = try store.loadEntry(id: entry.id)
        updated.body = "version-new"
        updated.sidecar.title = "version-new"
        plan.set(.failWrite(path: store.sidecarURL(forEntryID: entry.id).path))

        XCTAssertThrowsError(try store.save(updated))

        let reloaded = try store.loadEntry(id: entry.id)
        XCTAssertEqual(reloaded.body, "version-old")
        XCTAssertEqual(reloaded.sidecar.title, "version-old")
    }

    func testSaveRollsBackAtEveryCommitWritePoint() throws {
        enum FailureTarget: CaseIterable {
            case sidecar
            case activeIndex
            case trashIndex
        }

        for target in FailureTarget.allCases {
            let root = makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let plan = JournalStoreFaultPlan()
            let store = makeStore(root: root, plan: plan)
            let entry = try store.createEntry(
                on: day("2026-07-02"),
                title: "version-old",
                body: "version-old"
            )
            let failurePath: String
            switch target {
            case .sidecar:
                failurePath = store.sidecarURL(forEntryID: entry.id).path
            case .activeIndex:
                failurePath = store.entriesIndexURL().path
            case .trashIndex:
                failurePath = store.trashedEntriesIndexURL().path
            }
            plan.set(.failWrite(path: failurePath))

            XCTAssertThrowsError(
                try store.saveText(
                    entryID: entry.id,
                    title: "version-new",
                    body: "version-new"
                ),
                "Expected injected failure at \(target)"
            )

            let reloaded = try store.loadEntry(id: entry.id)
            XCTAssertEqual(reloaded.body, "version-old", "Body changed after \(target)")
            XCTAssertEqual(reloaded.sidecar.title, "version-old", "Sidecar changed after \(target)")
            XCTAssertEqual(try store.loadEntries().map(\.id), [entry.id])
            XCTAssertTrue(try store.loadTrashEntries().isEmpty)
        }
    }

    func testRollbackPreflightRejectsExistingDirectoryWithoutDeletingIt() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(
            on: day("2026-07-02"),
            title: "Original",
            body: "Original body"
        )
        let markdownURL = store.markdownURL(forEntryID: entry.id)
        let sidecarURL = store.sidecarURL(forEntryID: entry.id)
        let sidecarBefore = try Data(contentsOf: sidecarURL)
        let activeIndexBefore = try Data(contentsOf: store.entriesIndexURL())
        let trashIndexBefore = try Data(contentsOf: store.trashedEntriesIndexURL())

        try FileManager.default.removeItem(at: markdownURL)
        try FileManager.default.createDirectory(at: markdownURL, withIntermediateDirectories: false)
        let sentinelURL = markdownURL.appendingPathComponent("do-not-delete.txt")
        let sentinel = Data("directory sentinel".utf8)
        try sentinel.write(to: sentinelURL)

        var updated = entry
        updated.body = "Replacement body"
        XCTAssertThrowsError(try store.save(updated)) { error in
            guard let storeError = error as? JournalStoreError else {
                return XCTFail("Expected JournalStoreError, got \(error)")
            }
            guard case let .unsafeRollbackItem(path, itemType) = storeError else {
                return XCTFail("Expected unsafeRollbackItem, got \(storeError)")
            }
            XCTAssertEqual(path, markdownURL.path)
            XCTAssertEqual(itemType, "directory")
        }

        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: markdownURL.path, isDirectory: &isDirectory)
        )
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinel)
        XCTAssertEqual(try Data(contentsOf: sidecarURL), sidecarBefore)
        XCTAssertEqual(try Data(contentsOf: store.entriesIndexURL()), activeIndexBefore)
        XCTAssertEqual(try Data(contentsOf: store.trashedEntriesIndexURL()), trashIndexBefore)
    }

    func testRollbackPreflightRejectsExistingSymlinkWithoutFollowingOrDeletingIt() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(
            on: day("2026-07-02"),
            title: "Original",
            body: "Original body"
        )
        let markdownURL = store.markdownURL(forEntryID: entry.id)
        let sidecarURL = store.sidecarURL(forEntryID: entry.id)
        let markdownBefore = try Data(contentsOf: markdownURL)
        let activeIndexBefore = try Data(contentsOf: store.entriesIndexURL())
        let trashIndexBefore = try Data(contentsOf: store.trashedEntriesIndexURL())
        let targetURL = root.appendingPathComponent("symlink-target.json")
        let targetBefore = Data("external target sentinel".utf8)
        try targetBefore.write(to: targetURL)
        try FileManager.default.removeItem(at: sidecarURL)
        try FileManager.default.createSymbolicLink(at: sidecarURL, withDestinationURL: targetURL)

        var updated = entry
        updated.sidecar.title = "Replacement title"
        XCTAssertThrowsError(try store.save(updated)) { error in
            guard let storeError = error as? JournalStoreError else {
                return XCTFail("Expected JournalStoreError, got \(error)")
            }
            guard case let .unsafeRollbackItem(path, itemType) = storeError else {
                return XCTFail("Expected unsafeRollbackItem, got \(storeError)")
            }
            XCTAssertEqual(path, sidecarURL.path)
            XCTAssertEqual(itemType, "symbolic link")
        }

        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: sidecarURL.path)
        XCTAssertEqual(URL(fileURLWithPath: destination).standardizedFileURL, targetURL.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: targetURL), targetBefore)
        XCTAssertEqual(try Data(contentsOf: markdownURL), markdownBefore)
        XCTAssertEqual(try Data(contentsOf: store.entriesIndexURL()), activeIndexBefore)
        XCTAssertEqual(try Data(contentsOf: store.trashedEntriesIndexURL()), trashIndexBefore)
    }

    func testSidecarMutationRollsBackWhenIndexCommitFails() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(on: day("2026-07-02"), title: "Active", body: "Body")
        plan.set(.failWrite(path: store.trashedEntriesIndexURL().path))

        XCTAssertThrowsError(try store.moveToTrash(id: entry.id))

        let reloaded = try store.loadEntry(id: entry.id)
        XCTAssertFalse(reloaded.sidecar.isTrashed)
        XCTAssertEqual(try store.loadEntries().map(\.id), [entry.id])
        XCTAssertTrue(try store.loadTrashEntries().isEmpty)
    }

    func testPausedLateReadDoesNotBlockAWriterOrReturnMixedGeneration() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let readerStore = makeStore(root: root, plan: plan)
        let writerStore = JournalStore(rootURL: root, deviceName: "WriterStore")
        let entry = try writerStore.createEntry(
            on: day("2026-07-03"),
            title: "version-old",
            body: "version-old"
        )
        let readArrived = TestSignal()
        let releaseRead = TestSignal()
        let writerFinished = TestSignal()
        plan.set(
            .pauseRead(
                path: readerStore.sidecarURL(forEntryID: entry.id).path,
                arrived: readArrived,
                release: releaseRead
            )
        )

        let reader = Task.detached(priority: .high) {
            try readerStore.loadEntry(id: entry.id)
        }
        let readDidArrive = await readArrived.wait(timeout: 2)
        XCTAssertTrue(readDidArrive)

        let writer = Task.detached(priority: .high) {
            defer { writerFinished.signal() }
            return try writerStore.saveText(
                entryID: entry.id,
                title: "version-new",
                body: "version-new"
            )
        }

        let writerDidFinish = await writerFinished.wait(timeout: 1)
        XCTAssertTrue(
            writerDidFinish,
            "A paused or timed-out reader must not retain the root mutation lock"
        )
        releaseRead.signal()

        let saved = try await writer.value
        let observed = try await reader.value
        XCTAssertEqual(saved.body, "version-new")
        XCTAssertEqual(observed.body, "version-new")
        XCTAssertEqual(observed.sidecar.title, "version-new")
    }

    func testConcurrentReaderNeverObservesMixedEntryGeneration() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let secondStore = JournalStore(rootURL: root, deviceName: "SecondStore")
        let entry = try store.createEntry(on: day("2026-07-03"), title: "version-old", body: "version-old")
        let arrived = TestSignal()
        let release = TestSignal()
        plan.set(
            .pauseWrite(
                path: store.sidecarURL(forEntryID: entry.id).path,
                arrived: arrived,
                release: release
            )
        )

        let writer = Task.detached(priority: .high) {
            try store.saveText(entryID: entry.id, title: "version-new", body: "version-new")
        }
        let writeDidArrive = await arrived.wait(timeout: 2)
        XCTAssertTrue(writeDidArrive)
        let reader = Task.detached(priority: .high) {
            try secondStore.loadEntry(id: entry.id)
        }
        try await Task.sleep(for: .milliseconds(30))
        release.signal()

        _ = try await writer.value
        let observed = try await reader.value
        XCTAssertEqual(observed.body, observed.sidecar.title)
        XCTAssertEqual(observed.body, "version-new")
    }

    func testCrossStoreTextAndStarMutationsDoNotOverwriteEachOther() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let textStore = makeStore(root: root, plan: plan)
        let metadataStore = JournalStore(rootURL: root, deviceName: "MetadataStore")
        let entry = try textStore.createEntry(
            on: day("2026-07-03"),
            title: "version-old",
            body: "version-old"
        )
        let arrived = TestSignal()
        let release = TestSignal()
        plan.set(
            .pauseWrite(
                path: textStore.sidecarURL(forEntryID: entry.id).path,
                arrived: arrived,
                release: release
            )
        )

        let textMutation = Task.detached(priority: .high) {
            try textStore.saveText(
                entryID: entry.id,
                title: "version-new",
                body: "version-new"
            )
        }
        let writeDidArrive = await arrived.wait(timeout: 2)
        XCTAssertTrue(writeDidArrive)
        let starMutation = Task.detached(priority: .high) {
            try metadataStore.setStarred(true, forEntryID: entry.id)
        }
        try await Task.sleep(for: .milliseconds(30))
        release.signal()

        _ = try await textMutation.value
        _ = try await starMutation.value
        let final = try metadataStore.loadEntry(id: entry.id)
        XCTAssertEqual(final.body, "version-new")
        XCTAssertEqual(final.sidecar.title, "version-new")
        XCTAssertTrue(final.sidecar.isStarred)
    }

    func testMoveFailureRollsBackAndRetryCreatesOneTargetEntry() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let sourceDate = try day("2026-07-04")
        let targetDate = try day("2026-07-05")
        let source = try store.createEntry(on: sourceDate, title: "Source", body: "Body")
        plan.set(.failRemove(path: store.sidecarURL(forEntryID: source.id).path))

        XCTAssertThrowsError(try store.moveEntry(id: source.id, to: targetDate))

        let sourceAfterFailure = try store.loadEntry(id: source.id)
        XCTAssertEqual(sourceAfterFailure.body, "Body")
        XCTAssertEqual(sourceAfterFailure.sidecar.title, "Source")
        XCTAssertTrue(try store.loadEntries().filter { $0.dateString == "2026-07-05" }.isEmpty)

        let moved = try store.moveEntry(id: source.id, to: targetDate)
        XCTAssertEqual(moved.dateString, "2026-07-05")
        let targets = try store.loadEntries().filter { $0.dateString == "2026-07-05" }
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(targets.first?.body, "Body")
    }

    func testDeleteFailureRollsBackPairAndIndexes() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(on: day("2026-07-06"), title: "Delete", body: "Keep until commit")
        _ = try store.moveToTrash(id: entry.id)
        plan.set(.failRemove(path: store.sidecarURL(forEntryID: entry.id).path))

        XCTAssertThrowsError(try store.permanentlyDelete(id: entry.id))

        XCTAssertTrue(FileManager.default.fileExists(atPath: store.markdownURL(forEntryID: entry.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.sidecarURL(forEntryID: entry.id).path))
        XCTAssertEqual(try store.loadTrashEntries().map(\.id), [entry.id])

        try store.permanentlyDelete(id: entry.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.markdownURL(forEntryID: entry.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.sidecarURL(forEntryID: entry.id).path))
        XCTAssertTrue(try store.loadTrashEntries().isEmpty)
    }

    func testDeleteIndexFailureRollsBackPairAndIndexes() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let entry = try store.createEntry(on: day("2026-07-06"), title: "Delete", body: "Keep until commit")
        _ = try store.moveToTrash(id: entry.id)
        plan.set(.failWrite(path: store.entriesIndexURL().path))

        XCTAssertThrowsError(try store.permanentlyDelete(id: entry.id))

        let reloaded = try store.loadEntry(id: entry.id)
        XCTAssertEqual(reloaded.body, "Keep until commit")
        XCTAssertTrue(reloaded.sidecar.isTrashed)
        XCTAssertEqual(try store.loadTrashEntries().map(\.id), [entry.id])
    }

    func testBatchLifecycleRollsBackAsOneUnit() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = JournalStoreFaultPlan()
        let store = makeStore(root: root, plan: plan)
        let date = try day("2026-07-07")
        let missingID = "2026-07-07-missing"
        XCTAssertThrowsError(try store.restoreFromTrash(id: missingID))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: store.sidecarURL(forEntryID: missingID).path
            )
        )
        let first = try store.createEntry(on: date, title: "First", body: "First")
        let second = try store.createEntry(on: date, title: "Second", body: "Second")
        let ids = [first.id, second.id]

        plan.set(.failWrite(path: store.sidecarURL(forEntryID: second.id).path))
        XCTAssertThrowsError(try store.moveToTrash(ids: ids))
        XCTAssertEqual(Set(try store.loadEntries().map(\.id)), Set(ids))
        XCTAssertTrue(try store.loadTrashEntries().isEmpty)

        _ = try store.moveToTrash(ids: ids)
        plan.set(.failWrite(path: store.sidecarURL(forEntryID: second.id).path))
        XCTAssertThrowsError(try store.restoreFromTrash(ids: ids))
        XCTAssertTrue(try store.loadEntries().isEmpty)
        XCTAssertEqual(Set(try store.loadTrashEntries().map(\.id)), Set(ids))

        plan.set(.failRemove(path: store.sidecarURL(forEntryID: second.id).path))
        XCTAssertThrowsError(try store.permanentlyDelete(ids: ids))
        XCTAssertEqual(Set(try store.loadTrashEntries().map(\.id)), Set(ids))
        for entryID in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.markdownURL(forEntryID: entryID).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.sidecarURL(forEntryID: entryID).path))
        }
    }

    func testMediaRefSchemaV3KeepsLegacyAndForeignDeviceDataIsolated() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let legacyJSON = #"""
        {
          "schemaVersion" : 1,
          "cloudIdentifier" : "legacy-cloud",
          "localIdentifier" : "legacy-local",
          "creationDate" : "2026-06-18T12:00:00Z",
          "mediaType" : "photo",
          "filename" : "IMG_LEGACY.HEIC",
          "availabilityStatus" : "localOriginal",
          "availabilityUpdatedAt" : "2026-06-18T12:01:00Z"
        }
        """#.data(using: .utf8)!
        let legacy = try decoder.decode(MediaRef.self, from: legacyJSON)

        XCTAssertEqual(legacy.schemaVersion, 3)
        XCTAssertNil(legacy.originDeviceID)
        XCTAssertNil(legacy.localIdentifier)
        XCTAssertNil(legacy.availabilityStatus)
        XCTAssertNil(legacy.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertNil(legacy.deviceIdentifiers[DeviceIdentity.currentID])
        XCTAssertNil(legacy.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(legacy.resolvedAvailabilityStatus, .iCloud)

        let encodedLegacy = try encoder.encode(legacy)
        let encodedLegacyPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedLegacy) as? [String: Any]
        )
        XCTAssertNil(encodedLegacyPayload["originDeviceID"])
        XCTAssertEqual(encodedLegacyPayload["localIdentifier"] as? String, "legacy-local")
        XCTAssertEqual(encodedLegacyPayload["availabilityStatus"] as? String, "localOriginal")
        XCTAssertEqual(
            encodedLegacyPayload["availabilityUpdatedAt"] as? String,
            "2026-06-18T12:01:00Z"
        )
        let legacyRoundTrip = try decoder.decode(MediaRef.self, from: encodedLegacy)
        XCTAssertNil(legacyRoundTrip.originDeviceID)
        XCTAssertNil(legacyRoundTrip.localIdentifier)
        XCTAssertNil(legacyRoundTrip.availabilityStatus)
        XCTAssertNil(legacyRoundTrip.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertNil(legacyRoundTrip.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(legacyRoundTrip.resolvedAvailabilityStatus, .iCloud)

        let currentWithCollidingLegacyID = MediaRef(
            localIdentifier: "legacy-local",
            creationDate: Date(timeIntervalSince1970: 1_780_000_050),
            mediaType: .photo,
            filename: "CURRENT_COLLISION.HEIC"
        )
        XCTAssertFalse(legacy.representsSameMedia(as: currentWithCollidingLegacyID))
        XCTAssertEqual(
            MediaPreviewSelector.previewRefs(from: [legacy, currentWithCollidingLegacyID]).count,
            2
        )

        let legacyMergedWithoutDeviceEvidence = MediaRef(
            globalKey: "cloud:legacy-cloud",
            cloudIdentifier: "legacy-cloud",
            mediaType: .photo
        ).mergedPreferringCurrentDeviceData(with: legacy)
        XCTAssertNil(legacyMergedWithoutDeviceEvidence.originDeviceID)
        XCTAssertNil(legacyMergedWithoutDeviceEvidence.localIdentifier)
        XCTAssertNil(legacyMergedWithoutDeviceEvidence.availabilityStatus)
        XCTAssertNil(
            legacyMergedWithoutDeviceEvidence.localIdentifier(
                forDeviceID: DeviceIdentity.currentID
            )
        )
        XCTAssertNil(
            legacyMergedWithoutDeviceEvidence.availabilityByDevice[DeviceIdentity.currentID]
        )
        XCTAssertEqual(legacyMergedWithoutDeviceEvidence.resolvedAvailabilityStatus, .iCloud)
        let encodedLegacyMerge = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: encoder.encode(legacyMergedWithoutDeviceEvidence)
            ) as? [String: Any]
        )
        XCTAssertEqual(encodedLegacyMerge["localIdentifier"] as? String, "legacy-local")
        XCTAssertEqual(encodedLegacyMerge["availabilityStatus"] as? String, "localOriginal")

        let currentCheckedAt = Date(timeIntervalSince1970: 1_780_000_100)
        let current = MediaRef(
            localIdentifier: "current-local",
            creationDate: Date(timeIntervalSince1970: 1_780_000_000),
            mediaType: .photo,
            filename: "CURRENT.HEIC",
            availabilityStatus: .localOriginal,
            availabilityProgress: 1,
            availabilityUpdatedAt: currentCheckedAt
        )
        XCTAssertEqual(current.originDeviceID, DeviceIdentity.currentID)
        XCTAssertEqual(
            current.deviceIdentifiers[DeviceIdentity.currentID]?.localIdentifier,
            "current-local"
        )
        XCTAssertEqual(current.availabilityByDevice[DeviceIdentity.currentID]?.status, .localOriginal)
        XCTAssertEqual(current.resolvedAvailabilityStatus, .localOriginal)

        let encodedCurrent = try encoder.encode(current)
        let encodedCurrentPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedCurrent) as? [String: Any]
        )
        XCTAssertEqual(
            encodedCurrentPayload["originDeviceID"] as? String,
            DeviceIdentity.currentID
        )
        let currentRoundTrip = try decoder.decode(MediaRef.self, from: encodedCurrent)
        XCTAssertEqual(currentRoundTrip.schemaVersion, 3)
        XCTAssertEqual(currentRoundTrip.originDeviceID, DeviceIdentity.currentID)
        XCTAssertEqual(
            currentRoundTrip.localIdentifier(forDeviceID: DeviceIdentity.currentID),
            "current-local"
        )
        XCTAssertEqual(currentRoundTrip.resolvedAvailabilityStatus, .localOriginal)

        let foreignA = MediaRef(
            localIdentifier: "same-local-id",
            originDeviceID: "foreign-device-a",
            creationDate: Date(timeIntervalSince1970: 1_780_000_200),
            mediaType: .photo,
            filename: "FOREIGN_A.HEIC",
            availabilityStatus: .localOriginal
        )
        let foreignB = MediaRef(
            localIdentifier: "same-local-id",
            originDeviceID: "foreign-device-b",
            creationDate: Date(timeIntervalSince1970: 1_780_000_300),
            mediaType: .photo,
            filename: "FOREIGN_B.HEIC",
            availabilityStatus: .localOriginal
        )

        XCTAssertFalse(foreignA.representsSameMedia(as: foreignB))
        XCTAssertEqual(MediaPreviewSelector.previewRefs(from: [foreignA, foreignB]).count, 2)

        let sparseForeignA = MediaRef(
            localIdentifier: "same-sparse-local-id",
            originDeviceID: "foreign-device-a"
        )
        let sparseForeignB = MediaRef(
            localIdentifier: "same-sparse-local-id",
            originDeviceID: "foreign-device-b"
        )
        XCTAssertNotEqual(sparseForeignA.stableKey, sparseForeignB.stableKey)
        XCTAssertFalse(sparseForeignA.representsSameMedia(as: sparseForeignB))
        XCTAssertEqual(
            MediaPreviewSelector.previewRefs(from: [sparseForeignA, sparseForeignB]).count,
            2
        )
        XCTAssertNil(foreignA.localIdentifier)
        XCTAssertNil(foreignA.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertEqual(
            foreignA.deviceIdentifiers["foreign-device-a"]?.localIdentifier,
            "same-local-id"
        )
        XCTAssertEqual(foreignA.availabilityByDevice["foreign-device-a"]?.status, .localOriginal)
        XCTAssertNil(foreignA.availabilityStatus)
        XCTAssertEqual(foreignA.resolvedAvailabilityStatus, .iCloud)

        let encodedForeign = try encoder.encode(foreignA)
        let encodedForeignPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedForeign) as? [String: Any]
        )
        XCTAssertEqual(encodedForeignPayload["originDeviceID"] as? String, "foreign-device-a")
        let foreignRoundTrip = try decoder.decode(MediaRef.self, from: encodedForeign)
        XCTAssertEqual(foreignRoundTrip.originDeviceID, "foreign-device-a")
        XCTAssertNil(foreignRoundTrip.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertEqual(foreignRoundTrip.resolvedAvailabilityStatus, .iCloud)

        let reboundToCurrentDevice = foreignA.withLocalIdentifier("current-local")
        XCTAssertEqual(reboundToCurrentDevice.originDeviceID, DeviceIdentity.currentID)
        XCTAssertEqual(
            reboundToCurrentDevice.localIdentifier(forDeviceID: DeviceIdentity.currentID),
            "current-local"
        )
        XCTAssertEqual(
            reboundToCurrentDevice.availabilityByDevice["foreign-device-a"]?.status,
            .localOriginal
        )
        XCTAssertNil(reboundToCurrentDevice.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(reboundToCurrentDevice.resolvedAvailabilityStatus, .iCloud)

        let reboundRoundTrip = try decoder.decode(
            MediaRef.self,
            from: encoder.encode(reboundToCurrentDevice)
        )
        XCTAssertNil(reboundRoundTrip.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(
            reboundRoundTrip.availabilityByDevice["foreign-device-a"]?.status,
            .localOriginal
        )
        XCTAssertEqual(reboundRoundTrip.resolvedAvailabilityStatus, .iCloud)

        let locallyChecked = reboundRoundTrip.withAvailability(
            MediaAvailabilityResult(status: .lowRes, progress: 1)
        )
        XCTAssertEqual(locallyChecked.originDeviceID, DeviceIdentity.currentID)
        XCTAssertEqual(locallyChecked.availabilityByDevice[DeviceIdentity.currentID]?.status, .lowRes)
        XCTAssertEqual(locallyChecked.resolvedAvailabilityStatus, .lowRes)
    }

    func testBodyOnlySavePreservesOriginlessLegacyMediaCandidateWithoutCurrentDeviceBinding() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LegacyRoundTrip")
        let entry = try store.createEntry(
            on: day("2026-07-08"),
            title: "Before",
            body: "Before body"
        )
        let legacyMedia: [String: Any] = [
            "schemaVersion": 2,
            "cloudIdentifier": "legacy-cloud-roundtrip",
            "localIdentifier": "legacy-local-roundtrip",
            "creationDate": "2026-06-18T12:00:00Z",
            "mediaType": "photo",
            "filename": "IMG_LEGACY_ROUNDTRIP.HEIC",
            "availabilityStatus": "localOriginal",
            "availabilityProgress": 0.75,
            "availabilityUpdatedAt": "2026-06-18T12:01:00Z",
            "availabilityDetail": "legacy-device-only"
        ]
        let legacySidecar: [String: Any] = [
            "schemaVersion": 2,
            "entryID": entry.id,
            "date": entry.dateString,
            "title": "Before",
            "isStarred": true,
            "pinnedMedia": [legacyMedia],
            "hiddenMedia": [],
            "mediaRefs": [legacyMedia],
            "isTrashed": false,
            "lastEditedDevice": "Legacy Device",
            "updatedAt": "2026-06-18T12:02:00Z"
        ]
        try JSONSerialization.data(
            withJSONObject: legacySidecar,
            options: [.sortedKeys]
        ).write(to: store.sidecarURL(forEntryID: entry.id), options: .atomic)

        let loadedLegacy = try store.loadEntry(id: entry.id)
        let loadedRef = try XCTUnwrap(loadedLegacy.sidecar.mediaRefs.first)
        XCTAssertNil(loadedRef.originDeviceID)
        XCTAssertNil(loadedRef.localIdentifier)
        XCTAssertNil(loadedRef.availabilityStatus)
        XCTAssertNil(loadedRef.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertNil(loadedRef.deviceIdentifiers[DeviceIdentity.currentID])
        XCTAssertNil(loadedRef.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(loadedRef.resolvedAvailabilityStatus, .iCloud)
        let loadedPinnedRef = try XCTUnwrap(loadedLegacy.sidecar.pinnedMedia.first)
        XCTAssertNil(loadedPinnedRef.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertEqual(loadedPinnedRef.resolvedAvailabilityStatus, .iCloud)

        let saved = try store.saveText(
            entryID: entry.id,
            title: "After",
            body: "After body"
        )
        XCTAssertEqual(saved.body, "After body")
        XCTAssertEqual(saved.sidecar.title, "After")
        XCTAssertTrue(saved.sidecar.isStarred)

        let persistedData = try Data(contentsOf: store.sidecarURL(forEntryID: entry.id))
        let persistedSidecar = try XCTUnwrap(
            JSONSerialization.jsonObject(with: persistedData) as? [String: Any]
        )
        let persistedMediaRefs = try XCTUnwrap(
            persistedSidecar["mediaRefs"] as? [[String: Any]]
        )
        let persistedRef = try XCTUnwrap(persistedMediaRefs.first)
        XCTAssertEqual(persistedRef["localIdentifier"] as? String, "legacy-local-roundtrip")
        XCTAssertEqual(persistedRef["availabilityStatus"] as? String, "localOriginal")
        XCTAssertEqual(persistedRef["availabilityProgress"] as? Double, 0.75)
        XCTAssertEqual(
            persistedRef["availabilityUpdatedAt"] as? String,
            "2026-06-18T12:01:00Z"
        )
        XCTAssertEqual(persistedRef["availabilityDetail"] as? String, "legacy-device-only")
        XCTAssertNil(persistedRef["originDeviceID"])
        XCTAssertEqual((persistedRef["deviceIdentifiers"] as? [String: Any])?.count, 0)
        XCTAssertEqual((persistedRef["availabilityByDevice"] as? [String: Any])?.count, 0)
        let persistedPinnedRefs = try XCTUnwrap(
            persistedSidecar["pinnedMedia"] as? [[String: Any]]
        )
        let persistedPinnedRef = try XCTUnwrap(persistedPinnedRefs.first)
        XCTAssertEqual(
            persistedPinnedRef["localIdentifier"] as? String,
            "legacy-local-roundtrip"
        )
        XCTAssertNil(persistedPinnedRef["originDeviceID"])

        let roundTrip = try store.loadEntry(id: entry.id)
        let roundTripRef = try XCTUnwrap(roundTrip.sidecar.mediaRefs.first)
        XCTAssertNil(roundTripRef.originDeviceID)
        XCTAssertNil(roundTripRef.localIdentifier)
        XCTAssertNil(roundTripRef.availabilityStatus)
        XCTAssertNil(roundTripRef.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertNil(roundTripRef.deviceIdentifiers[DeviceIdentity.currentID])
        XCTAssertNil(roundTripRef.availabilityByDevice[DeviceIdentity.currentID])
        XCTAssertEqual(roundTripRef.resolvedAvailabilityStatus, .iCloud)
    }

    func testLegacyMediaCandidateSurvivesTrustedAvailabilityAndIdentifierMutations() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let legacyJSON = #"""
        {
          "schemaVersion" : 2,
          "localIdentifier" : "legacy-opaque-local",
          "creationDate" : "2026-06-18T12:00:00Z",
          "mediaType" : "photo",
          "filename" : "IMG_LEGACY_MUTATION.HEIC",
          "availabilityStatus" : "localOriginal",
          "availabilityProgress" : 0.5,
          "availabilityUpdatedAt" : "2026-06-18T12:01:00Z",
          "availabilityDetail" : "legacy-opaque-detail"
        }
        """#.data(using: .utf8)!
        let legacy = try decoder.decode(MediaRef.self, from: legacyJSON)

        let availabilityMutated = legacy.withAvailability(
            MediaAvailabilityResult(status: .lowRes, progress: 1)
        )
        XCTAssertEqual(availabilityMutated.originDeviceID, DeviceIdentity.currentID)
        XCTAssertNil(availabilityMutated.localIdentifier(forDeviceID: DeviceIdentity.currentID))
        XCTAssertEqual(availabilityMutated.resolvedAvailabilityStatus, .lowRes)

        let availabilityPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(availabilityMutated))
                as? [String: Any]
        )
        XCTAssertEqual(
            availabilityPayload["legacyLocalIdentifierCandidate"] as? String,
            "legacy-opaque-local"
        )
        XCTAssertEqual(
            availabilityPayload["legacyAvailabilityStatusCandidate"] as? String,
            "localOriginal"
        )
        XCTAssertEqual(
            availabilityPayload["legacyAvailabilityProgressCandidate"] as? Double,
            0.5
        )
        XCTAssertNil(availabilityPayload["localIdentifier"])
        XCTAssertEqual(availabilityPayload["availabilityStatus"] as? String, "lowRes")

        let availabilityRoundTrip = try decoder.decode(
            MediaRef.self,
            from: encoder.encode(availabilityMutated)
        )
        let identifierMutated = availabilityRoundTrip.withLocalIdentifier("current-local")
        XCTAssertEqual(
            identifierMutated.localIdentifier(forDeviceID: DeviceIdentity.currentID),
            "current-local"
        )
        XCTAssertEqual(identifierMutated.resolvedAvailabilityStatus, .lowRes)

        let identifierPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(identifierMutated))
                as? [String: Any]
        )
        XCTAssertEqual(identifierPayload["localIdentifier"] as? String, "current-local")
        XCTAssertEqual(
            identifierPayload["legacyLocalIdentifierCandidate"] as? String,
            "legacy-opaque-local"
        )
        XCTAssertEqual(
            identifierPayload["legacyAvailabilityDetailCandidate"] as? String,
            "legacy-opaque-detail"
        )

        let finalRoundTrip = try decoder.decode(
            MediaRef.self,
            from: encoder.encode(identifierMutated)
        )
        let finalPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(finalRoundTrip))
                as? [String: Any]
        )
        XCTAssertEqual(
            finalPayload["legacyLocalIdentifierCandidate"] as? String,
            "legacy-opaque-local"
        )
        XCTAssertFalse(
            finalRoundTrip.representsSameMedia(
                as: MediaRef(localIdentifier: "legacy-opaque-local")
            )
        )
    }

    func testLocalDevelopmentRootCannotAliasOfficialJournalRoots() {
        let localRoot = JournalStore.localDevelopmentRootURL()
        XCTAssertFalse(JournalStore.isAppOwnedICloudContainerLikeRoot(localRoot))
        XCTAssertFalse(JournalStore.isAppICloudContainerRoot(localRoot))
        #if os(macOS)
        XCTAssertFalse(JournalStore.isLegacyVisibleICloudDriveRoot(localRoot))
        XCTAssertNotEqual(
            localRoot.standardizedFileURL.path,
            JournalStore.macAppICloudRootFallbackURL().standardizedFileURL.path
        )
        #endif
    }

    func testCanonicalOfficialRootPredicatesRejectSymlinkAndDotAliasesForLocalGuard() throws {
        #if os(macOS)
        let fileManager = FileManager.default
        let sandbox = makeRoot()
        defer { try? fileManager.removeItem(at: sandbox) }

        let mobileDocuments = sandbox
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Mobile Documents", isDirectory: true)
        let officialRoot = mobileDocuments
            .appendingPathComponent(
                JournalStore.iCloudMobileDocumentsDirectoryName(
                    for: JournalStore.iCloudContainerIdentifier
                ),
                isDirectory: true
            )
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LocalJournal", isDirectory: true)
        let legacyRoot = mobileDocuments
            .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
            .appendingPathComponent("LocalJournal", isDirectory: true)
        try fileManager.createDirectory(at: officialRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: legacyRoot, withIntermediateDirectories: true)

        let aliases = sandbox.appendingPathComponent("aliases", isDirectory: true)
        try fileManager.createDirectory(at: aliases, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: aliases.appendingPathComponent("unused", isDirectory: true),
            withIntermediateDirectories: true
        )
        let officialLink = aliases.appendingPathComponent("official-link", isDirectory: true)
        let legacyLink = aliases.appendingPathComponent("legacy-link", isDirectory: true)
        try fileManager.createSymbolicLink(at: officialLink, withDestinationURL: officialRoot)
        try fileManager.createSymbolicLink(at: legacyLink, withDestinationURL: legacyRoot)
        let officialAlias = URL(
            fileURLWithPath: "\(aliases.path)/unused/../official-link/.",
            isDirectory: true
        )
        let legacyAlias = URL(
            fileURLWithPath: "\(aliases.path)/unused/../legacy-link/.",
            isDirectory: true
        )

        XCTAssertEqual(
            JournalStore.canonicalRootIdentity(for: officialAlias),
            JournalStore.canonicalRootIdentity(for: officialRoot)
        )
        XCTAssertTrue(JournalStore.isAppICloudContainerRoot(officialAlias))
        XCTAssertTrue(JournalStore.isAppOwnedICloudContainerLikeRoot(officialAlias))
        XCTAssertFalse(JournalStore.isLegacyVisibleICloudDriveRoot(officialAlias))

        XCTAssertEqual(
            JournalStore.canonicalRootIdentity(for: legacyAlias),
            JournalStore.canonicalRootIdentity(for: legacyRoot)
        )
        XCTAssertFalse(JournalStore.isAppICloudContainerRoot(legacyAlias))
        XCTAssertFalse(JournalStore.isAppOwnedICloudContainerLikeRoot(legacyAlias))
        XCTAssertTrue(JournalStore.isLegacyVisibleICloudDriveRoot(legacyAlias))

        // This is the exact predicate used by the Local build root guard. Both
        // aliases must be rejected without consulting or touching a real journal.
        for alias in [officialAlias, legacyAlias] {
            XCTAssertTrue(
                JournalStore.isAppOwnedICloudContainerLikeRoot(alias)
                    || JournalStore.isLegacyVisibleICloudDriveRoot(alias)
            )
        }

        let volumeValues = try sandbox.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]
        )
        let differentlyCasedOfficial = URL(
            fileURLWithPath: officialRoot.path.lowercased(with: Locale(identifier: "en_US_POSIX")),
            isDirectory: true
        )
        if volumeValues.volumeSupportsCaseSensitiveNames == false {
            XCTAssertEqual(
                JournalStore.canonicalRootIdentity(for: differentlyCasedOfficial),
                JournalStore.canonicalRootIdentity(for: officialRoot)
            )
            XCTAssertTrue(JournalStore.isAppICloudContainerRoot(differentlyCasedOfficial))
            XCTAssertTrue(JournalStore.isAppOwnedICloudContainerLikeRoot(differentlyCasedOfficial))
        } else {
            XCTAssertNotEqual(
                JournalStore.canonicalRootIdentity(for: differentlyCasedOfficial),
                JournalStore.canonicalRootIdentity(for: officialRoot)
            )
        }
        #endif
    }

    func testSymlinkedRootAliasesShareMutationCoordinator() async throws {
        let fileManager = FileManager.default
        let sandbox = makeRoot()
        defer { try? fileManager.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("journal", isDirectory: true)
        let aliases = sandbox.appendingPathComponent("aliases", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: aliases, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: aliases.appendingPathComponent("unused", isDirectory: true),
            withIntermediateDirectories: true
        )
        let rootLink = aliases.appendingPathComponent("journal-link", isDirectory: true)
        try fileManager.createSymbolicLink(at: rootLink, withDestinationURL: root)
        let aliasRoot = URL(
            fileURLWithPath: "\(aliases.path)/unused/../journal-link/.",
            isDirectory: true
        )

        let plan = JournalStoreFaultPlan()
        let directStore = makeStore(root: root, plan: plan)
        let aliasStore = JournalStore(rootURL: aliasRoot, deviceName: "AliasStore")
        let entry = try directStore.createEntry(
            on: day("2026-07-09"),
            title: "old",
            body: "old"
        )
        let writeArrived = TestSignal()
        let releaseWrite = TestSignal()
        let aliasFinished = TestSignal()
        plan.set(
            .pauseWrite(
                path: directStore.sidecarURL(forEntryID: entry.id).path,
                arrived: writeArrived,
                release: releaseWrite
            )
        )

        let textMutation = Task.detached(priority: .high) {
            try directStore.saveText(
                entryID: entry.id,
                title: "new",
                body: "new"
            )
        }
        let writeDidArrive = await writeArrived.wait(timeout: 2)
        XCTAssertTrue(writeDidArrive)
        let aliasMutation = Task.detached(priority: .high) {
            defer { aliasFinished.signal() }
            return try aliasStore.setStarred(true, forEntryID: entry.id)
        }

        let aliasFinishedEarly = await aliasFinished.wait(timeout: 0.1)
        XCTAssertFalse(
            aliasFinishedEarly,
            "A symlink alias must not bypass the direct root's mutation coordinator"
        )
        releaseWrite.signal()

        _ = try await textMutation.value
        _ = try await aliasMutation.value
        let persisted = try directStore.loadEntry(id: entry.id)
        XCTAssertEqual(persisted.sidecar.title, "new")
        XCTAssertEqual(persisted.body, "new")
        XCTAssertTrue(persisted.sidecar.isStarred)
    }

    func testMalformedEntryThrowsWithoutMutatingHealthyNeighbors() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "MalformedSafety")
        let healthy = try store.createEntry(
            on: day("2026-07-09"),
            title: "Healthy",
            body: "Healthy body"
        )
        let healthyMarkdownURL = store.markdownURL(forEntryID: healthy.id)
        let healthySidecarURL = store.sidecarURL(forEntryID: healthy.id)
        let healthyMarkdown = try Data(contentsOf: healthyMarkdownURL)
        let healthySidecar = try Data(contentsOf: healthySidecarURL)

        let malformedSidecarEntry = try store.createEntry(
            on: day("2026-07-10"),
            title: "Malformed sidecar",
            body: "Keep this body"
        )
        let malformedSidecarURL = store.sidecarURL(forEntryID: malformedSidecarEntry.id)
        let validSidecar = try Data(contentsOf: malformedSidecarURL)
        let malformedSidecar = Data("{ definitely-not-json".utf8)
        try malformedSidecar.write(to: malformedSidecarURL)

        XCTAssertThrowsError(try store.loadEntries())
        XCTAssertEqual(try Data(contentsOf: malformedSidecarURL), malformedSidecar)
        XCTAssertEqual(try Data(contentsOf: healthyMarkdownURL), healthyMarkdown)
        XCTAssertEqual(try Data(contentsOf: healthySidecarURL), healthySidecar)
        XCTAssertEqual(try store.loadEntry(id: healthy.id).body, "Healthy body")

        try validSidecar.write(to: malformedSidecarURL)
        let malformedMarkdownEntry = try store.createEntry(
            on: day("2026-07-11"),
            title: "Malformed markdown",
            body: "Valid before corruption"
        )
        let malformedMarkdownURL = store.markdownURL(forEntryID: malformedMarkdownEntry.id)
        let malformedMarkdown = Data([0xFF, 0xFE, 0xFA])
        try malformedMarkdown.write(to: malformedMarkdownURL)

        XCTAssertThrowsError(try store.loadEntries())
        XCTAssertEqual(try Data(contentsOf: malformedMarkdownURL), malformedMarkdown)
        XCTAssertEqual(try Data(contentsOf: healthyMarkdownURL), healthyMarkdown)
        XCTAssertEqual(try Data(contentsOf: healthySidecarURL), healthySidecar)
        XCTAssertEqual(try store.loadEntry(id: healthy.id).sidecar.title, "Healthy")
    }

    func testBlockedSearchAndBackupLanesDoNotDelayCanonicalJournalMutation() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "LaneIsolation")
        let entry = try store.createEntry(
            on: day("2026-07-12"),
            title: "initial",
            body: "initial"
        )
        let cacheStarted = TestSignal()
        let releaseCache = TestSignal()
        let backupStarted = TestSignal()
        let releaseBackup = TestSignal()
        let journalFinished = TestSignal()
        defer {
            releaseCache.signal()
            releaseBackup.signal()
        }

        let blockedCache = Task.detached(priority: .high) {
            try await JournalMutationRunner.run(
                lane: .searchCache,
                label: "Blocked search cache",
                pendingAfter: 10
            ) {
                cacheStarted.signal()
                _ = releaseCache.waitSynchronously(timeout: 5)
                return "cache-finished"
            }
        }
        let blockedBackup = Task.detached(priority: .high) {
            try await JournalMutationRunner.run(
                lane: .backup,
                label: "Blocked backup",
                pendingAfter: 10
            ) {
                backupStarted.signal()
                _ = releaseBackup.waitSynchronously(timeout: 5)
                return "backup-finished"
            }
        }

        let cacheDidStart = await cacheStarted.wait(timeout: 2)
        let backupDidStart = await backupStarted.wait(timeout: 2)
        XCTAssertTrue(cacheDidStart)
        XCTAssertTrue(backupDidStart)

        let journalMutation = Task.detached(priority: .high) {
            defer { journalFinished.signal() }
            return try await JournalMutationRunner.run(
                lane: .canonicalJournal(rootURL: root),
                label: "Independent journal save",
                pendingAfter: 10
            ) {
                try store.saveText(
                    entryID: entry.id,
                    title: "journal-new",
                    body: "journal-new"
                )
            }
        }

        let journalDidFinish = await journalFinished.wait(timeout: 2)
        XCTAssertTrue(
            journalDidFinish,
            "Search-cache or backup work blocked the canonical journal lane"
        )
        let saved = try await journalMutation.value
        XCTAssertEqual(saved.body, "journal-new")

        releaseCache.signal()
        releaseBackup.signal()
        let cacheResult = try await blockedCache.value
        let backupResult = try await blockedBackup.value
        XCTAssertEqual(cacheResult, "cache-finished")
        XCTAssertEqual(backupResult, "backup-finished")
    }

    func testCanonicalJournalLaneSerializesWritesAndPreservesNewerResult() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "JournalLaneOrdering")
        let entry = try store.createEntry(
            on: day("2026-07-13"),
            title: "initial",
            body: "initial"
        )
        let lane = JournalOperationLane.canonicalJournal(rootURL: root)
        let olderStarted = TestSignal()
        let releaseOlder = TestSignal()
        let newerSubmitted = TestSignal()
        let newerEnteredOperation = TestSignal()
        defer { releaseOlder.signal() }

        let older = Task.detached(priority: .high) {
            try await JournalMutationRunner.run(
                lane: lane,
                label: "Older journal write",
                pendingAfter: 10
            ) {
                olderStarted.signal()
                _ = releaseOlder.waitSynchronously(timeout: 5)
                return try store.saveText(
                    entryID: entry.id,
                    title: "older",
                    body: "older"
                )
            }
        }
        let olderDidStart = await olderStarted.wait(timeout: 2)
        XCTAssertTrue(olderDidStart)

        let newer = Task.detached(priority: .high) {
            try await JournalMutationRunner.run(
                lane: lane,
                label: "Newer journal write",
                pendingAfter: 10,
                onState: { state in
                    if case .running = state {
                        newerSubmitted.signal()
                    }
                }
            ) {
                newerEnteredOperation.signal()
                return try store.saveText(
                    entryID: entry.id,
                    title: "newer",
                    body: "newer"
                )
            }
        }

        let newerWasSubmitted = await newerSubmitted.wait(timeout: 2)
        XCTAssertTrue(newerWasSubmitted)
        let newerEnteredEarly = await newerEnteredOperation.wait(timeout: 0.15)
        XCTAssertFalse(
            newerEnteredEarly,
            "A second operation entered the same canonical journal lane concurrently"
        )

        releaseOlder.signal()
        _ = try await older.value
        _ = try await newer.value
        let newerDidEnter = await newerEnteredOperation.wait(timeout: 1)
        XCTAssertTrue(newerDidEnter)

        let final = try store.loadEntry(id: entry.id)
        XCTAssertEqual(final.body, "newer")
        XCTAssertEqual(final.sidecar.title, "newer")
    }

    func testSlowMutationBecomesPendingButDoesNotReturnBeforeCompletion() async throws {
        let recorder = MutationStateRecorder()
        let counter = AtomicCounter()
        let started = ContinuousClock.now

        let result = try await JournalMutationRunner.run(
            lane: .canonicalJournal(rootKey: "phase0-slow-\(UUID().uuidString)"),
            label: "Saving entry",
            pendingAfter: 0.02,
            onState: { state in recorder.append(state) }
        ) {
            Thread.sleep(forTimeInterval: 0.12)
            counter.increment()
            return "saved"
        }

        XCTAssertEqual(result, "saved")
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .milliseconds(100))
        XCTAssertEqual(counter.value, 1)

        let phases = recorder.states.map { state -> String in
            switch state {
            case .running:
                return "running"
            case .pending:
                return "pending"
            case .succeeded:
                return "succeeded"
            case .recoveryRequired:
                return "recoveryRequired"
            case .failed:
                return "failed"
            }
        }
        XCTAssertEqual(phases, ["running", "pending", "succeeded"])

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(counter.value, 1)
    }

    func testCancellingCallerDoesNotCreateLateMutationAfterReturn() async throws {
        let recorder = MutationStateRecorder()
        let counter = AtomicCounter()
        let operationID = UUID()
        let task = Task {
            try await JournalMutationRunner.run(
                operationID: operationID,
                lane: .canonicalJournal(rootKey: "phase0-cancel-\(UUID().uuidString)"),
                label: "Moving entry",
                pendingAfter: 0.01,
                onState: { state in recorder.append(state) }
            ) {
                Thread.sleep(forTimeInterval: 0.08)
                counter.increment()
                return "committed"
            }
        }

        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let value = try await task.value

        XCTAssertEqual(value, "committed")
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(
            recorder.states.map(\.operationID),
            Array(repeating: operationID, count: recorder.states.count)
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(counter.value, 1)
    }

    func testCancelledOlderMutationCannotOverwriteNewerIntent() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "MutationOrdering")
        let entry = try store.createEntry(
            on: day("2026-07-08"),
            title: "initial",
            body: "initial"
        )
        let oldStarted = TestSignal()
        let releaseOld = TestSignal()
        let lane = JournalOperationLane.canonicalJournal(rootURL: root)

        let oldMutation = Task {
            try await JournalMutationRunner.run(
                operationID: UUID(),
                lane: lane,
                label: "Old autosave",
                pendingAfter: 0.01
            ) {
                oldStarted.signal()
                _ = releaseOld.waitSynchronously(timeout: 2)
                return try store.saveText(
                    entryID: entry.id,
                    title: "old",
                    body: "old"
                )
            }
        }
        let oldDidStart = await oldStarted.wait(timeout: 2)
        XCTAssertTrue(oldDidStart)
        oldMutation.cancel()

        let newerMutation = Task {
            try await JournalMutationRunner.run(
                operationID: UUID(),
                lane: lane,
                label: "New autosave",
                pendingAfter: 0.01
            ) {
                try store.saveText(
                    entryID: entry.id,
                    title: "new",
                    body: "new"
                )
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        releaseOld.signal()

        _ = try await oldMutation.value
        _ = try await newerMutation.value
        let final = try store.loadEntry(id: entry.id)
        XCTAssertEqual(final.body, "new")
        XCTAssertEqual(final.sidecar.title, "new")
    }
}

private extension JournalMutationState {
    var operationID: UUID {
        switch self {
        case let .running(operationID, _),
             let .pending(operationID, _),
             let .succeeded(operationID, _),
             let .recoveryRequired(operationID, _, _),
             let .failed(operationID, _, _):
            return operationID
        }
    }
}
