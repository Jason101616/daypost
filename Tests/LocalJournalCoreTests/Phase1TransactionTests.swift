import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

private enum TransactionTestFault: Error {
    case injected(Int)
}

private final class TransactionFaultController: @unchecked Sendable {
    private let lock = NSLock()
    private let failureIndex: Int?
    private var nextIndex = 0
    private var storage: [JournalTransactionFaultPoint] = []

    init(failureIndex: Int? = nil) {
        self.failureIndex = failureIndex
    }

    func inject(_ point: JournalTransactionFaultPoint) throws {
        let index = lock.withLock { () -> Int in
            let index = nextIndex
            nextIndex += 1
            storage.append(point)
            return index
        }
        if index == failureIndex {
            throw TransactionTestFault.injected(index)
        }
    }

    var points: [JournalTransactionFaultPoint] {
        lock.withLock { storage }
    }
}

private final class TransactionMatchingFaultController: @unchecked Sendable {
    private let lock = NSLock()
    private let predicate: @Sendable (JournalTransactionFaultPoint) -> Bool
    private var didFail = false

    init(predicate: @escaping @Sendable (JournalTransactionFaultPoint) -> Bool) {
        self.predicate = predicate
    }

    func inject(_ point: JournalTransactionFaultPoint) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail, predicate(point) else { return false }
            didFail = true
            return true
        }
        if shouldFail {
            throw TransactionTestFault.injected(0)
        }
    }
}

private final class FailOnceCommittedMutationPublisher:
    JournalCommittedMutationPublishing,
    @unchecked Sendable
{
    struct Call: Equatable {
        var operationID: UUID
        var paths: [String]
        var payloads: [String: Data]
        var deletions: [String]
    }

    private let lock = NSLock()
    private var shouldFail = true
    private var storage: [Call] = []

    func publishCommittedMutations(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        let call = Call(
            operationID: operationID,
            paths: mutations.map(\.relativePath).sorted(),
            payloads: Dictionary(uniqueKeysWithValues: mutations.compactMap {
                mutation in mutation.newData.map {
                    (mutation.relativePath, $0)
                }
            }),
            deletions: mutations.compactMap {
                $0.newData == nil ? $0.relativePath : nil
            }.sorted()
        )
        let fail = lock.withLock { () -> Bool in
            storage.append(call)
            defer { shouldFail = false }
            return shouldFail
        }
        if fail { throw TransactionTestFault.injected(0) }
    }

    var calls: [Call] { lock.withLock { storage } }
}

private final class FailWithRecoverableDeletionPulsePublisher:
    JournalCommittedMutationPublishing,
    @unchecked Sendable
{
    private let rootURL: URL
    private let lock = NSLock()
    private var shouldFail = true
    private var reconciliationStorage = 0

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    func publishCommittedMutations(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        let fail = lock.withLock { () -> Bool in
            guard shouldFail else { return false }
            shouldFail = false
            return true
        }
        guard fail else { return }
        let deletion = try XCTUnwrap(
            mutations.first { $0.newData == nil }
        )
        let url = rootURL.appendingPathComponent(deletion.relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try pulseData(
            operationID: operationID,
            relativePath: deletion.relativePath
        ).write(to: url, options: [.atomic])
        throw TransactionTestFault.injected(1)
    }

    func reconcileInterruptedPublication(
        operationID: UUID,
        mutations: [JournalCommittedMutation]
    ) throws {
        let deletion = try XCTUnwrap(mutations.first { $0.newData == nil })
        let url = rootURL.appendingPathComponent(deletion.relativePath)
        guard try Data(contentsOf: url) == pulseData(
            operationID: operationID,
            relativePath: deletion.relativePath
        ) else {
            throw TransactionTestFault.injected(2)
        }
        try FileManager.default.removeItem(at: url)
        lock.withLock { reconciliationStorage += 1 }
    }

    var reconciliationCount: Int {
        lock.withLock { reconciliationStorage }
    }

    private func pulseData(operationID: UUID, relativePath: String) -> Data {
        Data(
            (
                "LocalJournal.FileProvider.Delete.v2\n"
                    + operationID.uuidString.lowercased() + "\n"
                    + relativePath + "\n"
            ).utf8
        )
    }
}

private enum TransactionFileSystemCrash: Error {
    case injected
}

private enum TransactionFileSystemCrashMode: Equatable, Sendable {
    case shortCanonicalTemporaryWrite
    case canonicalTemporaryWriteBeforeSync
    case canonicalRenameBeforeDirectorySync
    case shortReceiptPendingWrite
    case receiptRenameBeforeDirectorySync
}

private final class TransactionCrashFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let mode: TransactionFileSystemCrashMode
    private let lock = NSLock()
    private var didFail = false
    private var directorySyncToFail: String?

    init(rootURL: URL, mode: TransactionFileSystemCrashMode) throws {
        self.base = try POSIXJournalFileSystem(rootURL: rootURL)
        self.mode = mode
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }

    func createDirectory(at url: URL) throws {
        try base.createDirectory(at: url)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try base.contentsOfDirectory(at: url)
    }

    func readRegularFile(at url: URL) throws -> Data {
        try base.readRegularFile(at: url)
    }

    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        if shouldShortWrite(url) {
            let shortCount = max(1, data.count / 2)
            try writeWithoutSync(Data(data.prefix(shortCount)), to: url)
            throw TransactionFileSystemCrash.injected
        }
        if mode == .canonicalTemporaryWriteBeforeSync,
           Self.isCanonicalTemporary(url) {
            try writeWithoutSync(data, to: url)
            return
        }
        try base.writeNewRegularFile(data, to: url)
    }

    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
        let shouldArmDirectoryFailure: Bool
        switch mode {
        case .canonicalRenameBeforeDirectorySync:
            shouldArmDirectoryFailure = Self.isCanonicalTemporary(sourceURL)
        case .receiptRenameBeforeDirectorySync:
            shouldArmDirectoryFailure = Self.isReceiptPending(sourceURL)
        default:
            shouldArmDirectoryFailure = false
        }
        if shouldArmDirectoryFailure {
            lock.withLock {
                if !didFail {
                    directorySyncToFail = destinationURL.deletingLastPathComponent().path
                }
            }
        }
    }

    func removeRegularFile(at url: URL) throws {
        try base.removeRegularFile(at: url)
    }

    func removeEmptyDirectory(at url: URL) throws {
        try base.removeEmptyDirectory(at: url)
    }

    func synchronizeRegularFile(at url: URL) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail,
                  mode == .canonicalTemporaryWriteBeforeSync,
                  Self.isCanonicalTemporary(url)
            else { return false }
            didFail = true
            return true
        }
        if shouldFail {
            throw TransactionFileSystemCrash.injected
        }
        try base.synchronizeRegularFile(at: url)
    }

    func synchronizeDirectory(at url: URL) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail, directorySyncToFail == url.path else { return false }
            didFail = true
            directorySyncToFail = nil
            return true
        }
        if shouldFail {
            throw TransactionFileSystemCrash.injected
        }
        try base.synchronizeDirectory(at: url)
    }

    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }

    private func shouldShortWrite(_ url: URL) -> Bool {
        let matchesMode: Bool
        switch mode {
        case .shortCanonicalTemporaryWrite:
            matchesMode = Self.isCanonicalTemporary(url)
        case .shortReceiptPendingWrite:
            matchesMode = Self.isReceiptPending(url)
        default:
            matchesMode = false
        }
        guard matchesMode else { return false }
        return lock.withLock {
            guard !didFail else { return false }
            didFail = true
            return true
        }
    }

    private static func isCanonicalTemporary(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(".ljtmp-")
            && url.lastPathComponent.hasSuffix(".tmp")
    }

    private static func isReceiptPending(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent == "receipts"
            && url.pathExtension == "pending"
    }

    private func writeWithoutSync(_ data: Data, to url: URL) throws {
        var capturedErrno: Int32 = 0
        let descriptor: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let descriptor = Darwin.open(
                path,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                S_IRUSR | S_IWUSR
            )
            if descriptor < 0 { capturedErrno = errno }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw JournalFileSystemError.posix(
                operation: "fault fake open",
                path: url.path,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        defer { _ = Darwin.close(descriptor) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    descriptor,
                    buffer.baseAddress?.advanced(by: offset),
                    buffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    throw JournalFileSystemError.posix(
                        operation: "fault fake write",
                        path: url.path,
                        code: errno
                    )
                }
                guard written > 0 else {
                    throw JournalFileSystemError.posix(
                        operation: "fault fake write",
                        path: url.path,
                        code: EIO
                    )
                }
                offset += written
            }
        }
    }
}

/// Fails only the catch-path inspection of the final commit artifact: the
/// first lookup is performed before the injected pre-decision fault and the
/// second lookup is the engine's attempt to prove terminal non-application.
private final class CommitInspectionFailureFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let lock = NSLock()
    private var finalCommitInspections = 0

    init(rootURL: URL) throws {
        base = try POSIXJournalFileSystem(rootURL: rootURL)
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        if url.lastPathComponent == "commit" {
            let shouldFail = lock.withLock { () -> Bool in
                finalCommitInspections += 1
                return finalCommitInspections == 2
            }
            if shouldFail { throw TransactionFileSystemCrash.injected }
        }
        return try base.itemType(at: url)
    }

    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try base.contentsOfDirectory(at: url)
    }
    func readRegularFile(at url: URL) throws -> Data { try base.readRegularFile(at: url) }
    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try base.writeNewRegularFile(data, to: url)
    }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
    }
    func removeRegularFile(at url: URL) throws { try base.removeRegularFile(at: url) }
    func removeEmptyDirectory(at url: URL) throws { try base.removeEmptyDirectory(at: url) }
    func synchronizeRegularFile(at url: URL) throws {
        try base.synchronizeRegularFile(at: url)
    }
    func synchronizeDirectory(at url: URL) throws { try base.synchronizeDirectory(at: url) }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }
}

private final class CleanupRemovalFailureFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let lock = NSLock()
    private var didFail = false

    init(rootURL: URL) throws {
        base = try POSIXJournalFileSystem(rootURL: rootURL)
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try base.contentsOfDirectory(at: url)
    }
    func readRegularFile(at url: URL) throws -> Data { try base.readRegularFile(at: url) }
    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try base.writeNewRegularFile(data, to: url)
    }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
    }
    func removeRegularFile(at url: URL) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard !didFail, url.path.contains("/transactions/") else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw TransactionFileSystemCrash.injected }
        try base.removeRegularFile(at: url)
    }
    func removeEmptyDirectory(at url: URL) throws { try base.removeEmptyDirectory(at: url) }
    func synchronizeRegularFile(at url: URL) throws {
        try base.synchronizeRegularFile(at: url)
    }
    func synchronizeDirectory(at url: URL) throws { try base.synchronizeDirectory(at: url) }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }
}

private final class PostCleanupSyncFailureFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let lock = NSLock()
    private var cleanupRemovedTransaction = false
    private var didFail = false

    init(rootURL: URL) throws {
        base = try POSIXJournalFileSystem(rootURL: rootURL)
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try base.contentsOfDirectory(at: url)
    }
    func readRegularFile(at url: URL) throws -> Data { try base.readRegularFile(at: url) }
    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try base.writeNewRegularFile(data, to: url)
    }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
    }
    func removeRegularFile(at url: URL) throws { try base.removeRegularFile(at: url) }
    func removeEmptyDirectory(at url: URL) throws {
        try base.removeEmptyDirectory(at: url)
        if url.deletingLastPathComponent().lastPathComponent == "transactions" {
            lock.withLock { cleanupRemovedTransaction = true }
        }
    }
    func synchronizeRegularFile(at url: URL) throws {
        try base.synchronizeRegularFile(at: url)
    }
    func synchronizeDirectory(at url: URL) throws {
        let shouldFail = lock.withLock { () -> Bool in
            guard cleanupRemovedTransaction,
                  !didFail,
                  url.lastPathComponent == "transactions" else { return false }
            didFail = true
            return true
        }
        if shouldFail { throw TransactionFileSystemCrash.injected }
        try base.synchronizeDirectory(at: url)
    }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }
}

final class Phase1TransactionTests: XCTestCase {
    private struct FixtureState: Equatable {
        var markdown: String?
        var sidecar: String?
        var deletedFile: String?
        var createdFile: String?
    }

    private let oldState = FixtureState(
        markdown: "old markdown",
        sidecar: "old sidecar",
        deletedFile: "delete me",
        createdFile: nil
    )
    private let newState = FixtureState(
        markdown: "new markdown",
        sidecar: "new sidecar",
        deletedFile: nil,
        createdFile: "created"
    )
    private var supportRootsToRemove: Set<URL> = []

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("LocalJournalPhase1Transaction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func recoveryRoot(for journalRoot: URL) -> URL {
        recoveryRoot(for: journalRoot, label: "primary")
    }

    private func recoveryRoot(for journalRoot: URL, label: String) -> URL {
        let repositoriesRoot = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent(
                "LocalJournalPhase1TransactionSupport-\(label)-\(journalRoot.lastPathComponent)",
                isDirectory: true
            )
        do {
            if !FileManager.default.fileExists(atPath: repositoriesRoot.path) {
                try FileManager.default.createDirectory(
                    at: repositoriesRoot,
                    withIntermediateDirectories: false
                )
            }
            supportRootsToRemove.insert(repositoriesRoot)
            let location = try JournalRepositorySupportLocation(
                rootID: JournalRootID(identityMaterial: journalRoot.lastPathComponent),
                repositoriesRootURL: repositoriesRoot
            )
            return try location.prepare()
        } catch {
            preconditionFailure("Could not prepare transaction test support: \(error)")
        }
    }

    private func makeEngine(
        rootURL: URL,
        canonicalFileSystem: (any JournalFileSystem)? = nil,
        recoveryFileSystem: (any JournalFileSystem)? = nil,
        committedMutationPublisher:
            (any JournalCommittedMutationPublishing)? = nil,
        faultInjector: JournalTransactionFaultInjector? = nil
    ) -> JournalTransactionEngine {
        JournalTransactionEngine(
            rootURL: rootURL,
            recoveryRootURL: recoveryRoot(for: rootURL),
            canonicalFileSystem: canonicalFileSystem ?? POSIXJournalFileSystem(),
            recoveryFileSystem: recoveryFileSystem ?? POSIXJournalFileSystem(),
            committedMutationPublisher: committedMutationPublisher
                ?? NoOpJournalCommittedMutationPublisher(),
            faultInjector: faultInjector
        )
    }

    private func makeEngine(
        rootURL: URL,
        recoveryRootURL: URL,
        faultInjector: JournalTransactionFaultInjector? = nil
    ) -> JournalTransactionEngine {
        JournalTransactionEngine(
            rootURL: rootURL,
            recoveryRootURL: recoveryRootURL,
            canonicalFileSystem: POSIXJournalFileSystem(),
            recoveryFileSystem: POSIXJournalFileSystem(),
            faultInjector: faultInjector
        )
    }

    private func transactionURL(operationID: UUID, root: URL) -> URL {
        recoveryRoot(for: root)
            .appendingPathComponent("transactions", isDirectory: true)
            .appendingPathComponent(operationID.uuidString, isDirectory: true)
    }

    private func receiptURL(operationID: UUID, root: URL) -> URL {
        recoveryRoot(for: root)
            .appendingPathComponent("receipts", isDirectory: true)
            .appendingPathComponent("\(operationID.uuidString).json")
    }

    override func tearDownWithError() throws {
        for url in supportRootsToRemove {
            try? FileManager.default.removeItem(at: url)
        }
        supportRootsToRemove.removeAll()
        try super.tearDownWithError()
    }

    private func write(_ value: String, relativePath: String, root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(value.utf8).write(to: url)
    }

    private func read(_ relativePath: String, root: URL) throws -> String? {
        let url = root.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func installOldFixture(at root: URL) throws {
        try write(oldState.markdown!, relativePath: "entries/entry.md", root: root)
        try write(oldState.sidecar!, relativePath: "entries/entry.json", root: root)
        try write(oldState.deletedFile!, relativePath: "entries/delete.txt", root: root)
    }

    private func fixtureState(at root: URL) throws -> FixtureState {
        try FixtureState(
            markdown: read("entries/entry.md", root: root),
            sidecar: read("entries/entry.json", root: root),
            deletedFile: read("entries/delete.txt", root: root),
            createdFile: read("entries/create.txt", root: root)
        )
    }

    private func mixedMutations() -> [JournalFileMutation] {
        [
            JournalFileMutation(
                relativePath: "entries/entry.md",
                newData: Data(newState.markdown!.utf8)
            ),
            JournalFileMutation(
                relativePath: "entries/entry.json",
                newData: Data(newState.sidecar!.utf8)
            ),
            JournalFileMutation(relativePath: "entries/delete.txt", newData: nil),
            JournalFileMutation(
                relativePath: "entries/create.txt",
                newData: Data(newState.createdFile!.utf8)
            ),
        ]
    }

    private func ownedCanonicalTemporaries(at root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil
        ) else { return [] }
        return enumerator.compactMap { value -> URL? in
            guard let url = value as? URL,
                  url.lastPathComponent.hasPrefix(".ljtmp-"),
                  url.lastPathComponent.hasSuffix(".tmp")
            else { return nil }
            return url
        }
    }

    func testCreateUpdateDeletePairAndDurableReceiptIdempotency() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let engine = makeEngine(rootURL: root)
        let operationID = UUID()

        XCTAssertEqual(
            try engine.execute(operationID: operationID, mutations: mixedMutations()),
            .applied
        )
        XCTAssertEqual(try fixtureState(at: root), newState)

        let transactionURL = transactionURL(operationID: operationID, root: root)
        let receiptURL = receiptURL(operationID: operationID, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".localjournal").path)
        )
        let receiptBytes = try Data(contentsOf: receiptURL)
        let receiptText = try XCTUnwrap(String(data: receiptBytes, encoding: .utf8))
        for forbidden in [root.path, root.lastPathComponent, "new markdown", "old markdown"] {
            XCTAssertFalse(receiptText.contains(forbidden))
        }

        XCTAssertEqual(
            try makeEngine(rootURL: root).execute(
                operationID: operationID,
                mutations: mixedMutations()
            ),
            .alreadyApplied
        )
        XCTAssertEqual(try fixtureState(at: root), newState)

        var conflicting = mixedMutations()
        conflicting[0] = JournalFileMutation(
            relativePath: "entries/entry.md",
            newData: Data("different command".utf8)
        )
        XCTAssertThrowsError(
            try engine.execute(operationID: operationID, mutations: conflicting)
        ) { error in
            guard case JournalTransactionError.operationIDConflict = error else {
                return XCTFail("Expected operationIDConflict, got \(error)")
            }
        }
        XCTAssertEqual(try fixtureState(at: root), newState)
    }

    func testSemanticCommandMakesNondeterministicMutationBytesIdempotent() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let semanticPayload = Data("SaveEntry:logical-command-v1".utf8)
        let engine = makeEngine(rootURL: root)

        XCTAssertEqual(
            try engine.execute(
                operationID: operationID,
                mutations: mixedMutations(),
                semanticCommand: .payload(semanticPayload)
            ),
            .applied
        )
        var regeneratedMutations = mixedMutations()
        regeneratedMutations[0] = JournalFileMutation(
            relativePath: regeneratedMutations[0].relativePath,
            newData: Data("regenerated bytes with a new revision marker".utf8)
        )
        XCTAssertEqual(
            try makeEngine(rootURL: root).execute(
                operationID: operationID,
                mutations: regeneratedMutations,
                semanticCommand: .digest(
                    SHA256.hash(data: semanticPayload)
                        .map { String(format: "%02x", $0) }
                        .joined()
                        .uppercased()
                )
            ),
            .alreadyApplied
        )
        XCTAssertEqual(try fixtureState(at: root), newState)

        XCTAssertThrowsError(
            try engine.execute(
                operationID: operationID,
                mutations: mixedMutations(),
                semanticCommand: .payload(Data("different logical command".utf8))
            )
        ) { error in
            guard case JournalTransactionError.operationIDConflict = error else {
                return XCTFail("Expected semantic conflict, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try engine.execute(
                operationID: UUID(),
                mutations: mixedMutations(),
                semanticCommand: .digest("not-a-sha256-digest")
            )
        ) { error in
            guard case JournalTransactionError.invalidSemanticCommandDigest = error else {
                return XCTFail("Expected invalid semantic digest, got \(error)")
            }
        }

        let receiptURL = receiptURL(operationID: operationID, root: root)
        let receiptObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: receiptURL)
            ) as? [String: Any]
        )
        XCTAssertNotNil(receiptObject["semanticCommandDigest"])
        XCTAssertNotNil(receiptObject["mutationDigest"])
        XCTAssertNotEqual(
            receiptObject["semanticCommandDigest"] as? String,
            receiptObject["mutationDigest"] as? String
        )
    }

    func testCommittedSemanticReplayRecoversOriginalMutationBytes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let semanticPayload = Data("semantic-recovery-command".utf8)
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                semanticCommand: .payload(semanticPayload),
                failureMode: .simulatedCrash
            )
        )

        XCTAssertThrowsError(
            try makeEngine(rootURL: root).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                semanticCommand: .payload(Data("different semantic replay".utf8))
            )
        ) { error in
            guard case JournalTransactionError.operationIDConflict = error else {
                return XCTFail("Expected semantic conflict, got \(error)")
            }
        }
        XCTAssertEqual(try fixtureState(at: root), oldState)

        var regeneratedMutations = mixedMutations()
        regeneratedMutations[0] = JournalFileMutation(
            relativePath: regeneratedMutations[0].relativePath,
            newData: Data("different regenerated bytes".utf8)
        )
        XCTAssertEqual(
            try makeEngine(rootURL: root).execute(
                operationID: operationID,
                mutations: regeneratedMutations,
                semanticCommand: .payload(semanticPayload)
            ),
            .recoveredAndApplied
        )
        XCTAssertEqual(try fixtureState(at: root), newState)
    }

    func testDifferentDeviceSupportRootCannotInterpretAnotherRootsCommittedWAL() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let firstRecovery = recoveryRoot(for: root, label: "device-a")
        let secondRecovery = recoveryRoot(for: root, label: "device-b")
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }

        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                recoveryRootURL: firstRecovery,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )
        XCTAssertEqual(try fixtureState(at: root), oldState)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: firstRecovery
                    .appendingPathComponent("transactions", isDirectory: true)
                    .appendingPathComponent(operationID.uuidString, isDirectory: true)
                    .path
            )
        )
        let stagedTransaction = firstRecovery
            .appendingPathComponent("transactions", isDirectory: true)
            .appendingPathComponent(operationID.uuidString, isDirectory: true)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: stagedTransaction.path)[.posixPermissions]
                as? NSNumber)?.intValue,
            0o700
        )
        for metadataName in ["manifest.json", "commit"] {
            let metadataURL = stagedTransaction.appendingPathComponent(metadataName)
            XCTAssertEqual(
                (try FileManager.default.attributesOfItem(atPath: metadataURL.path)[.posixPermissions]
                    as? NSNumber)?.intValue,
                0o600
            )
            let metadata = try XCTUnwrap(
                String(
                    data: Data(
                        contentsOf: metadataURL
                    ),
                    encoding: .utf8
                )
            )
            for forbidden in [
                root.path,
                root.lastPathComponent,
                "old markdown",
                "new markdown",
                "old sidecar",
                "new sidecar",
            ] {
                XCTAssertFalse(
                    metadata.contains(forbidden),
                    "Recovery metadata leaked \(forbidden)."
                )
            }
        }

        let unrelatedRecords = try makeEngine(
            rootURL: root,
            recoveryRootURL: secondRecovery
        ).recoverPendingTransactions()
        XCTAssertTrue(unrelatedRecords.isEmpty)
        XCTAssertEqual(try fixtureState(at: root), oldState)

        let owningRecords = try makeEngine(
            rootURL: root,
            recoveryRootURL: firstRecovery
        ).recoverPendingTransactions()
        XCTAssertEqual(
            try XCTUnwrap(owningRecords.first { $0.operationID == operationID }).outcome,
            .rolledForward
        )
        XCTAssertEqual(try fixtureState(at: root), newState)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(
                atPath: firstRecovery
                    .appendingPathComponent("receipts", isDirectory: true)
                    .appendingPathComponent("\(operationID.uuidString).json")
                    .path
            )[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: firstRecovery.appendingPathComponent("transactions", isDirectory: true),
                includingPropertiesForKeys: nil
            ).isEmpty
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".localjournal").path)
        )
    }

    func testSaveLikeRetryReconcilesBeforeCASWithoutRebuildingMutations() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let semanticPayload = Data(
            "SaveEntry:entry-1:expected-revision-7:new-body".utf8
        )
        let saveMutations = [
            JournalFileMutation(
                relativePath: "entries/entry.md",
                newData: Data("saved markdown revision 8".utf8)
            ),
            JournalFileMutation(
                relativePath: "entries/entry.json",
                newData: Data("saved sidecar revision 8".utf8)
            ),
        ]
        let controller = TransactionMatchingFaultController { point in
            if case .beforeReceiptInstall = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: saveMutations,
                semanticCommand: .payload(semanticPayload),
                failureMode: .simulatedCrash
            )
        )
        XCTAssertEqual(try read("entries/entry.md", root: root), "saved markdown revision 8")
        XCTAssertEqual(
            try read("entries/entry.json", root: root),
            "saved sidecar revision 8"
        )

        // A normal save retry could now fail expected-revision CAS. Reconcile
        // first using only the stable IDs; no regenerated mutation bytes or
        // current entry lookup are required.
        let reconciler = makeEngine(rootURL: root)
        XCTAssertEqual(
            try reconciler.reconcileOperation(
                operationID: operationID,
                semanticCommand: .payload(semanticPayload)
            ),
            .recoveredAndApplied
        )
        XCTAssertEqual(
            try reconciler.reconcileOperation(
                operationID: operationID,
                semanticCommand: .payload(semanticPayload)
            ),
            .alreadyApplied
        )
        XCTAssertEqual(
            try reconciler.reconcileOperation(
                operationID: operationID,
                semanticCommand: .payload(Data("different save intent".utf8))
            ),
            .conflict
        )
        XCTAssertEqual(
            try reconciler.reconcileOperation(
                operationID: UUID(),
                semanticCommand: .payload(Data("unknown save".utf8))
            ),
            .unknown
        )

        let transactionURL = transactionURL(operationID: operationID, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: recoveryRoot(for: root)
                    .appendingPathComponent("receipts", isDirectory: true)
                    .appendingPathComponent("\(operationID.uuidString).pending")
                    .path
            )
        )
    }

    func testUncommittedEarlyDirectoryPartialManifestAndPendingDecisionAreDiscarded() throws {
        let scenarios: [(
            name: String,
            predicate: @Sendable (JournalTransactionFaultPoint) -> Bool,
            corruptManifest: Bool
        )] = [
            (
                "early-directory",
                { point in
                    guard case let .beforeDirectoryCreate(path) = point else { return false }
                    return path.hasSuffix("/old")
                },
                false
            ),
            (
                "partial-manifest",
                { point in
                    guard case let .beforeFileSync(path) = point else { return false }
                    return path.hasSuffix("/manifest.json")
                },
                true
            ),
            (
                "commit-pending-only",
                { point in
                    if case .beforeCommitDecision = point { return true }
                    return false
                },
                false
            ),
        ]

        for scenario in scenarios {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try installOldFixture(at: root)
            _ = try makeEngine(rootURL: root).recoverPendingTransactions()
            let operationID = UUID()
            let controller = TransactionMatchingFaultController(
                predicate: scenario.predicate
            )
            XCTAssertThrowsError(
                try makeEngine(
                    rootURL: root,
                    faultInjector: controller.inject
                ).execute(
                    operationID: operationID,
                    mutations: mixedMutations(),
                    failureMode: .simulatedCrash
                ),
                "Scenario \(scenario.name) did not inject its crash."
            )

            let transactionURL = transactionURL(operationID: operationID, root: root)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: transactionURL.path),
                "Scenario \(scenario.name) did not leave crash staging."
            )
            if scenario.corruptManifest {
                try Data("{\"schemaVersion\":".utf8).write(
                    to: transactionURL.appendingPathComponent("manifest.json")
                )
            }

            let records = try makeEngine(rootURL: root)
                .recoverPendingTransactions()
            let record = try XCTUnwrap(records.first { $0.operationID == operationID })
            XCTAssertEqual(
                record.outcome,
                .discardedUncommitted,
                "Wrong recovery result for \(scenario.name)."
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
            XCTAssertEqual(
                try fixtureState(at: root),
                oldState,
                "Uncommitted recovery changed canonical state for \(scenario.name)."
            )
        }
    }

    func testDefaultFailureModeCleansBeforeDecisionImmediately() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCommitDecision = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: mixedMutations()
            )
        )

        let transactionURL = transactionURL(operationID: operationID, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
        XCTAssertEqual(try fixtureState(at: root), oldState)
        let records = try makeEngine(rootURL: root)
            .recoverPendingTransactions()
        XCTAssertFalse(records.contains { $0.operationID == operationID })
    }

    func testAmbiguousCommitInspectionReturnsPendingAndSameIDReconciliationDiscards()
        throws
    {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let recoveryRoot = recoveryRoot(for: root)
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCommitDecision = point { return true }
            return false
        }
        let engine = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: try POSIXJournalFileSystem(rootURL: root),
            recoveryFileSystem: try CommitInspectionFailureFileSystem(rootURL: recoveryRoot),
            faultInjector: controller.inject
        )

        XCTAssertThrowsError(
            try engine.execute(
                operationID: operationID,
                mutations: mixedMutations()
            )
        ) { error in
            guard case JournalTransactionError.operationOutcomePending = error else {
                return XCTFail("Ambiguous decision inspection was terminal: \(error)")
            }
        }
        let staged = transactionURL(operationID: operationID, root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try fixtureState(at: root), oldState)

        let reconciler = makeEngine(rootURL: root)
        try reconciler.prepareForMutation(operationID: operationID)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: staged.path),
            "prepareForMutation must leave same-ID staging for semantic reconciliation"
        )
        XCTAssertEqual(
            try reconciler.reconcileOperation(
                operationID: operationID,
                semanticCommand: .payload(Data("same logical retry".utf8))
            ),
            .discardedUncommitted
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try fixtureState(at: root), oldState)
    }

    func testProvenMissingDecisionWithCleanupFailureNeverMutatesCanonicalLater() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let recoveryRoot = recoveryRoot(for: root)
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCommitDecision = point { return true }
            return false
        }
        let engine = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: try POSIXJournalFileSystem(rootURL: root),
            recoveryFileSystem: try CleanupRemovalFailureFileSystem(rootURL: recoveryRoot),
            faultInjector: controller.inject
        )

        XCTAssertThrowsError(
            try engine.execute(operationID: operationID, mutations: mixedMutations())
        ) { error in
            guard case JournalTransactionError.cleanupFailed(let observedID, _, _) = error else {
                return XCTFail("Expected explicit cleanup failure, got \(error)")
            }
            XCTAssertEqual(observedID, operationID)
        }
        XCTAssertEqual(try fixtureState(at: root), oldState)

        // A later read may finish safe cleanup, but a transaction with a
        // proven-missing commit decision can never install canonical bytes.
        let normalEngine = makeEngine(rootURL: root)
        try normalEngine.prepareForRead()
        XCTAssertEqual(try fixtureState(at: root), oldState)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: transactionURL(operationID: operationID, root: root).path
            )
        )
    }

    func testReceiptKeepsPostCleanupSyncFailurePendingAfterCommitFileIsGone() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let recoveryRoot = recoveryRoot(for: root)
        let operationID = UUID()
        let semanticCommand = JournalSemanticCommand.payload(
            Data("post-cleanup semantic command".utf8)
        )
        let engine = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: recoveryRoot,
            canonicalFileSystem: try POSIXJournalFileSystem(rootURL: root),
            recoveryFileSystem: try PostCleanupSyncFailureFileSystem(
                rootURL: recoveryRoot
            )
        )

        XCTAssertThrowsError(
            try engine.execute(
                operationID: operationID,
                mutations: mixedMutations(),
                semanticCommand: semanticCommand
            )
        ) { error in
            guard case JournalTransactionError.operationOutcomePending = error else {
                return XCTFail("Post-cleanup durable receipt became terminal: \(error)")
            }
        }
        XCTAssertEqual(try fixtureState(at: root), newState)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: transactionURL(operationID: operationID, root: root).path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: receiptURL(operationID: operationID, root: root).path
            )
        )
        XCTAssertEqual(
            try makeEngine(rootURL: root).reconcileOperation(
                operationID: operationID,
                semanticCommand: semanticCommand
            ),
            .alreadyApplied
        )
    }

    func testMissingOrSubstitutedRootFailsWithoutCreatingGhostInfrastructure() throws {
        let parent = try makeRoot()
        defer { try? FileManager.default.removeItem(at: parent) }
        let missingRoot = parent.appendingPathComponent("missing-root", isDirectory: true)
        let missingEngine = makeEngine(rootURL: missingRoot)
        XCTAssertThrowsError(
            try missingEngine.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(
                        relativePath: "entry.md",
                        newData: Data("ghost".utf8)
                    ),
                ]
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingRoot.path))

        let originalRoot = try makeRoot()
        let movedOriginal = originalRoot.deletingLastPathComponent().appendingPathComponent(
            "LocalJournalPhase1Transaction-moved-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? FileManager.default.removeItem(at: originalRoot)
            try? FileManager.default.removeItem(at: movedOriginal)
        }
        let engineBoundToOriginal = makeEngine(rootURL: originalRoot)
        try FileManager.default.moveItem(at: originalRoot, to: movedOriginal)
        try FileManager.default.createDirectory(
            at: originalRoot,
            withIntermediateDirectories: false
        )
        let substituteSentinel = originalRoot.appendingPathComponent("substitute-sentinel")
        try Data("untouched".utf8).write(to: substituteSentinel)

        XCTAssertThrowsError(
            try engineBoundToOriginal.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(
                        relativePath: "entry.md",
                        newData: Data("must not write".utf8)
                    ),
                ]
            )
        )
        XCTAssertEqual(
            try String(contentsOf: substituteSentinel, encoding: .utf8),
            "untouched"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: originalRoot.appendingPathComponent(".localjournal").path
            )
        )
    }

    func testMissingOrOverlappingRecoveryRootFailsWithoutJournalFallback() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let missingRecovery = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent(
                "LocalJournalPhase1MissingRecovery-\(UUID().uuidString)",
                isDirectory: true
            )
        let missingRecoveryEngine = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: missingRecovery,
            canonicalFileSystem: POSIXJournalFileSystem(),
            recoveryFileSystem: POSIXJournalFileSystem()
        )
        XCTAssertThrowsError(
            try missingRecoveryEngine.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(
                        relativePath: "entry.md",
                        newData: Data("must not stage".utf8)
                    ),
                ]
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingRecovery.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".localjournal").path)
        )

        let overlappingEngine = JournalTransactionEngine(
            rootURL: root,
            recoveryRootURL: root,
            canonicalFileSystem: POSIXJournalFileSystem(),
            recoveryFileSystem: POSIXJournalFileSystem()
        )
        XCTAssertThrowsError(
            try overlappingEngine.recoverPendingTransactions()
        ) { error in
            guard case JournalTransactionError.invalidRecoveryConfiguration = error else {
                return XCTFail("Unexpected overlap error: \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("transactions").path)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("receipts").path)
        )
    }

    func testCommittedRecoveryDoesNotDependOnOldStagedPayloadBytes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )

        let transactionURL = transactionURL(operationID: operationID, root: root)
        let oldPayloads = try FileManager.default.contentsOfDirectory(
            at: transactionURL.appendingPathComponent("old", isDirectory: true),
            includingPropertiesForKeys: nil
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(oldPayloads.count, 2)
        try FileManager.default.removeItem(at: oldPayloads[0])
        try Data("corrupt old payload".utf8).write(to: oldPayloads[1])

        let records = try makeEngine(rootURL: root)
            .recoverPendingTransactions()
        let record = try XCTUnwrap(records.first { $0.operationID == operationID })
        XCTAssertEqual(record.outcome, .rolledForward)
        XCTAssertEqual(try fixtureState(at: root), newState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
    }

    func testReceiptCleanupVerifiesCanonicalNewStateBeforeDeletingStaging() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCleanup = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )

        let transactionURL = transactionURL(operationID: operationID, root: root)
        XCTAssertEqual(try fixtureState(at: root), newState)
        try write("external replacement", relativePath: "entries/entry.md", root: root)

        let blockedRecords = try makeEngine(rootURL: root)
            .recoverPendingTransactions()
        let blocked = try XCTUnwrap(
            blockedRecords.first { $0.operationID == operationID }
        )
        guard case .blocked = blocked.outcome else {
            return XCTFail("Receipt cleanup did not block: \(blocked.outcome)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: transactionURL.path))

        try write(newState.markdown!, relativePath: "entries/entry.md", root: root)
        let recoveredRecords = try makeEngine(rootURL: root)
            .recoverPendingTransactions()
        let recovered = try XCTUnwrap(
            recoveredRecords.first { $0.operationID == operationID }
        )
        XCTAssertEqual(recovered.outcome, .alreadyAppliedAndCleaned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
        XCTAssertEqual(try fixtureState(at: root), newState)
    }

    func testCommittedPublicationFailureStaysPendingAndExactRecoveryRetries()
        throws
    {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let publisher = FailOnceCommittedMutationPublisher()
        let mutations = mixedMutations()

        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                committedMutationPublisher: publisher
            ).execute(
                operationID: operationID,
                mutations: mutations
            )
        ) { error in
            guard case JournalTransactionError.operationOutcomePending = error
            else { return XCTFail("Unexpected publication failure: \(error)") }
        }
        XCTAssertEqual(try fixtureState(at: root), newState)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: transactionURL(
                    operationID: operationID,
                    root: root
                ).path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: receiptURL(
                    operationID: operationID,
                    root: root
                ).path
            )
        )
        XCTAssertEqual(publisher.calls.count, 1)

        let recovery = makeEngine(
            rootURL: root,
            committedMutationPublisher: publisher
        )
        let records = try recovery.recoverPendingTransactions()
        XCTAssertEqual(
            records.first(where: { $0.operationID == operationID })?.outcome,
            .rolledForward
        )
        XCTAssertEqual(publisher.calls.count, 2)
        XCTAssertEqual(publisher.calls[0], publisher.calls[1])
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: transactionURL(
                    operationID: operationID,
                    root: root
                ).path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: receiptURL(
                    operationID: operationID,
                    root: root
                ).path
            )
        )
        XCTAssertEqual(
            try recovery.execute(
                operationID: operationID,
                mutations: mutations
            ),
            .alreadyApplied
        )
        XCTAssertEqual(
            publisher.calls.count,
            2,
            "A durable receipt proves the exact mutation was already published."
        )
    }

    func testCommittedDeletionPublicationPulseReconcilesBeforeRollForward()
        throws
    {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let publisher = FailWithRecoverableDeletionPulsePublisher(rootURL: root)
        let mutations = mixedMutations()

        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                committedMutationPublisher: publisher
            ).execute(
                operationID: operationID,
                mutations: mutations
            )
        ) { error in
            guard case JournalTransactionError.operationOutcomePending = error
            else { return XCTFail("Unexpected publication failure: \(error)") }
        }
        let interrupted = try fixtureState(at: root)
        XCTAssertEqual(interrupted.markdown, newState.markdown)
        XCTAssertEqual(interrupted.sidecar, newState.sidecar)
        XCTAssertNotEqual(interrupted.deletedFile, oldState.deletedFile)
        XCTAssertNotNil(interrupted.deletedFile)
        XCTAssertEqual(interrupted.createdFile, newState.createdFile)

        let recovery = makeEngine(
            rootURL: root,
            committedMutationPublisher: publisher
        )
        let records = try recovery.recoverPendingTransactions()
        XCTAssertEqual(
            records.first(where: { $0.operationID == operationID })?.outcome,
            .rolledForward
        )
        XCTAssertEqual(publisher.reconciliationCount, 1)
        XCTAssertEqual(try fixtureState(at: root), newState)
    }

    func testShortWritesAndRenameSyncCrashesRebuildTempsFromWAL() throws {
        let scenarios: [(
            mode: TransactionFileSystemCrashMode,
            expectedOutcome: JournalTransactionRecoveryOutcome
        )] = [
            (.shortCanonicalTemporaryWrite, .rolledForward),
            (.canonicalTemporaryWriteBeforeSync, .rolledForward),
            (.canonicalRenameBeforeDirectorySync, .rolledForward),
            (.shortReceiptPendingWrite, .rolledForward),
            (.receiptRenameBeforeDirectorySync, .alreadyAppliedAndCleaned),
        ]

        for scenario in scenarios {
            let root = try makeRoot()
            try installOldFixture(at: root)
            let operationID = UUID()
            let targetsRecovery: Bool
            switch scenario.mode {
            case .shortReceiptPendingWrite, .receiptRenameBeforeDirectorySync:
                targetsRecovery = true
            default:
                targetsRecovery = false
            }
            let fileSystem = try TransactionCrashFileSystem(
                rootURL: targetsRecovery ? recoveryRoot(for: root) : root,
                mode: scenario.mode
            )
            XCTAssertThrowsError(
                try makeEngine(
                    rootURL: root,
                    canonicalFileSystem: targetsRecovery ? nil : fileSystem,
                    recoveryFileSystem: targetsRecovery ? fileSystem : nil
                ).execute(
                    operationID: operationID,
                    mutations: mixedMutations(),
                    semanticCommand: .payload(Data("fault-\(scenario.mode)".utf8)),
                    failureMode: .simulatedCrash
                ),
                "Crash mode \(scenario.mode) did not fail."
            )

            let records = try makeEngine(rootURL: root)
                .recoverPendingTransactions()
            let record = try XCTUnwrap(records.first { $0.operationID == operationID })
            XCTAssertEqual(
                record.outcome,
                scenario.expectedOutcome,
                "Wrong recovery result for \(scenario.mode)."
            )
            XCTAssertEqual(
                try fixtureState(at: root),
                newState,
                "Wrong canonical state for \(scenario.mode)."
            )
            let transactionURL = transactionURL(operationID: operationID, root: root)
            XCTAssertFalse(FileManager.default.fileExists(atPath: transactionURL.path))
            XCTAssertTrue(
                ownedCanonicalTemporaries(at: root).isEmpty,
                "Owned canonical temp survived \(scenario.mode)."
            )
            let receiptPendingURL = recoveryRoot(for: root)
                .appendingPathComponent("receipts", isDirectory: true)
                .appendingPathComponent("\(operationID.uuidString).pending")
            XCTAssertFalse(FileManager.default.fileExists(atPath: receiptPendingURL.path))
        }
    }

    func testNonregularCanonicalAndReceiptTempsRemainBlocked() throws {
        let canonicalRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: canonicalRoot) }
        try installOldFixture(at: canonicalRoot)
        _ = try makeEngine(rootURL: canonicalRoot)
            .recoverPendingTransactions()
        let canonicalOperationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: canonicalRoot,
                faultInjector: controller.inject
            ).execute(
                operationID: canonicalOperationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )
        let canonicalTemp = try XCTUnwrap(
            ownedCanonicalTemporaries(at: canonicalRoot).first
        )
        try FileManager.default.removeItem(at: canonicalTemp)
        try FileManager.default.createDirectory(
            at: canonicalTemp,
            withIntermediateDirectories: false
        )
        let canonicalRecords = try makeEngine(rootURL: canonicalRoot)
            .recoverPendingTransactions()
        let canonicalRecord = try XCTUnwrap(
            canonicalRecords.first { $0.operationID == canonicalOperationID }
        )
        guard case .blocked = canonicalRecord.outcome else {
            return XCTFail("Nonregular canonical temp did not block recovery.")
        }
        XCTAssertEqual(try fixtureState(at: canonicalRoot), oldState)
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonicalTemp.path))

        let receiptRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: receiptRoot) }
        try installOldFixture(at: receiptRoot)
        let receiptOperationID = UUID()
        let receiptFileSystem = try TransactionCrashFileSystem(
            rootURL: recoveryRoot(for: receiptRoot),
            mode: .shortReceiptPendingWrite
        )
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: receiptRoot,
                recoveryFileSystem: receiptFileSystem
            ).execute(
                operationID: receiptOperationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )
        let pendingReceipt = recoveryRoot(for: receiptRoot)
            .appendingPathComponent("receipts", isDirectory: true)
            .appendingPathComponent("\(receiptOperationID.uuidString).pending")
        try FileManager.default.removeItem(at: pendingReceipt)
        let sentinel = receiptRoot.appendingPathComponent("receipt-sentinel")
        try Data("untouched".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: pendingReceipt,
            withDestinationURL: sentinel
        )
        let receiptRecords = try makeEngine(rootURL: receiptRoot)
            .recoverPendingTransactions()
        let receiptRecord = try XCTUnwrap(
            receiptRecords.first { $0.operationID == receiptOperationID }
        )
        guard case .blocked = receiptRecord.outcome else {
            return XCTFail("Nonregular receipt temp did not block recovery.")
        }
        XCTAssertEqual(try fixtureState(at: receiptRoot), newState)
        XCTAssertEqual(
            try String(contentsOf: sentinel, encoding: .utf8),
            "untouched"
        )
    }

    func testLongCanonicalBasenameUsesShortOwnedTemporaryName() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let basename = String(repeating: "x", count: 240) + ".md"
        let relativePath = "entries/\(basename)"
        try write("old long-name body", relativePath: relativePath, root: root)
        _ = try makeEngine(rootURL: root).recoverPendingTransactions()
        let operationID = UUID()
        let controller = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            ).execute(
                operationID: operationID,
                mutations: [
                    JournalFileMutation(
                        relativePath: relativePath,
                        newData: Data("new long-name body".utf8)
                    ),
                ],
                failureMode: .simulatedCrash
            )
        )

        let temporaries = ownedCanonicalTemporaries(at: root)
        let temporary = try XCTUnwrap(temporaries.first)
        XCTAssertEqual(temporaries.count, 1)
        XCTAssertLessThanOrEqual(temporary.lastPathComponent.utf8.count, 255)
        XCTAssertFalse(temporary.lastPathComponent.contains(basename))

        let records = try makeEngine(rootURL: root)
            .recoverPendingTransactions()
        let record = try XCTUnwrap(records.first { $0.operationID == operationID })
        XCTAssertEqual(record.outcome, .rolledForward)
        XCTAssertEqual(try read(relativePath, root: root), "new long-name body")
        XCTAssertTrue(ownedCanonicalTemporaries(at: root).isEmpty)
    }

    func testEveryDurabilityFaultRecoversToEntireOldOrEntireNewState() throws {
        let traceRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: traceRoot) }
        try installOldFixture(at: traceRoot)
        let traceController = TransactionFaultController()
        let traceEngine = makeEngine(
            rootURL: traceRoot,
            faultInjector: traceController.inject
        )
        XCTAssertEqual(
            try traceEngine.execute(operationID: UUID(), mutations: mixedMutations()),
            .applied
        )
        let points = traceController.points
        XCTAssertGreaterThan(points.count, 20)
        XCTAssertTrue(points.contains { if case .beforeCommitDecision = $0 { return true }; return false })
        XCTAssertTrue(points.contains { if case .beforeCanonicalReplace = $0 { return true }; return false })
        XCTAssertTrue(points.contains { if case .beforeCanonicalDelete = $0 { return true }; return false })
        XCTAssertTrue(points.contains { if case .beforeReceiptInstall = $0 { return true }; return false })
        XCTAssertTrue(points.contains { if case .beforeCleanup = $0 { return true }; return false })
        XCTAssertTrue(points.contains { point in
            guard case let .beforeWrite(role, _) = point else { return false }
            if case .manifest = role { return true }
            return false
        })
        XCTAssertTrue(points.contains { if case .beforeFileSync = $0 { return true }; return false })
        XCTAssertTrue(points.contains { if case .beforeDirectorySync = $0 { return true }; return false })

        for failureIndex in points.indices {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try installOldFixture(at: root)
            let operationID = UUID()
            let controller = TransactionFaultController(failureIndex: failureIndex)
            let engine = makeEngine(
                rootURL: root,
                faultInjector: controller.inject
            )

            XCTAssertThrowsError(
                try engine.execute(
                    operationID: operationID,
                    mutations: mixedMutations(),
                    failureMode: .simulatedCrash
                ),
                "Fault point \(failureIndex) did not fail: \(points[failureIndex])"
            )

            let transactionURL = transactionURL(operationID: operationID, root: root)
            let commitURL = transactionURL
                .appendingPathComponent("commit")
            let receiptURL = receiptURL(operationID: operationID, root: root)
            // A cleanup fault can occur after the durable receipt has replaced
            // the transaction directory, so the receipt also proves that the
            // commit decision existed and canonical install completed.
            let decisionExists = FileManager.default.fileExists(atPath: commitURL.path)
                || FileManager.default.fileExists(atPath: receiptURL.path)
            let transactionWasPresent = FileManager.default.fileExists(
                atPath: transactionURL.path
            )
            let stateAtCrash = try fixtureState(at: root)
            XCTAssertTrue(
                stateAtCrash == oldState || stateAtCrash == newState || decisionExists,
                "Pre-decision fault exposed mixed canonical state at \(failureIndex): \(stateAtCrash)"
            )

            let recoveryRecords = try makeEngine(rootURL: root)
                .recoverPendingTransactions()
            let recoveryRecord = recoveryRecords.first { $0.operationID == operationID }
            if decisionExists, transactionWasPresent {
                let outcome = try XCTUnwrap(
                    recoveryRecord,
                    "Committed fault had no recovery record at \(failureIndex)."
                ).outcome
                switch outcome {
                case .rolledForward, .alreadyAppliedAndCleaned:
                    break
                case .discardedUncommitted, .blocked:
                    XCTFail(
                        "Committed fault produced invalid outcome \(outcome) at \(failureIndex)."
                    )
                }
            } else if decisionExists {
                XCTAssertNil(recoveryRecord)
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: receiptURL.path),
                    "Receipt-only completion lost its durable receipt at \(failureIndex)."
                )
            } else if transactionWasPresent {
                XCTAssertEqual(
                    try XCTUnwrap(
                        recoveryRecord,
                        "Uncommitted fault had no recovery record at \(failureIndex)."
                    ).outcome,
                    .discardedUncommitted
                )
            } else {
                // The injected failure occurred while creating shared
                // infrastructure, before an operation directory existed.
                XCTAssertNil(recoveryRecord)
            }
            let recovered = try fixtureState(at: root)
            XCTAssertEqual(
                recovered,
                decisionExists ? newState : oldState,
                "Wrong recovery state after fault \(failureIndex): \(points[failureIndex])"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: transactionURL.path),
                "Transaction staging survived recovery at \(failureIndex)."
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: recoveryRoot(for: root)
                        .appendingPathComponent("receipts", isDirectory: true)
                        .appendingPathComponent("\(operationID.uuidString).pending")
                        .path
                ),
                "Pending receipt survived recovery at \(failureIndex)."
            )
            XCTAssertTrue(
                ownedCanonicalTemporaries(at: root).isEmpty,
                "Owned canonical temp survived recovery at \(failureIndex)."
            )
        }
    }

    func testCommittedTransactionWithCorruptPayloadBlocksWithoutGuessingOrDeleting() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let controller = TransactionFaultController()
        let tracingEngine = makeEngine(
            rootURL: root,
            faultInjector: controller.inject
        )

        // First collect the stable index of the first canonical replacement.
        XCTAssertEqual(
            try tracingEngine.execute(operationID: UUID(), mutations: mixedMutations()),
            .applied
        )
        let replacementIndex = try XCTUnwrap(
            controller.points.firstIndex {
                if case .beforeCanonicalReplace = $0 { return true }
                return false
            }
        )

        // Use a new isolated root for the actual crash fixture.
        let crashRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: crashRoot) }
        try installOldFixture(at: crashRoot)
        let crashController = TransactionFaultController(failureIndex: replacementIndex)
        let crashEngine = makeEngine(
            rootURL: crashRoot,
            faultInjector: crashController.inject
        )
        XCTAssertThrowsError(
            try crashEngine.execute(
                operationID: operationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )

        let transactionURL = transactionURL(operationID: operationID, root: crashRoot)
        let newPayloadRoot = transactionURL.appendingPathComponent("new", isDirectory: true)
        let payloadURL = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: newPayloadRoot,
                includingPropertiesForKeys: nil
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }.first
        )
        try Data("corrupt staged payload".utf8).write(to: payloadURL)

        let reports = try makeEngine(rootURL: crashRoot)
            .recoverPendingTransactions()
        let report = try XCTUnwrap(reports.first { $0.operationID == operationID })
        guard case .blocked = report.outcome else {
            return XCTFail("Corrupt payload recovery was not blocked: \(report.outcome)")
        }
        XCTAssertEqual(try fixtureState(at: crashRoot), oldState)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transactionURL.path))
    }

    func testCommittedRollForwardLeavesAnotherDevicesNewerIndexInPlace()
        throws
    {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        try write(#"{"dates":["old"]}"#, relativePath: "entries-index.json", root: root)
        let operationID = UUID()
        let crash = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(rootURL: root, faultInjector: crash.inject).execute(
                operationID: operationID,
                mutations: mixedMutations() + [
                    JournalFileMutation(
                        relativePath: "entries-index.json",
                        newData: Data(#"{"dates":["new"]}"#.utf8)
                    ),
                ],
                failureMode: .simulatedCrash
            )
        )
        // Before this device relaunches, another device rewrites the shared
        // index cache.
        let otherDeviceIndex = #"{"dates":["other device"]}"#
        try write(otherDeviceIndex, relativePath: "entries-index.json", root: root)

        let records = try makeEngine(rootURL: root).recoverPendingTransactions()
        XCTAssertEqual(
            try XCTUnwrap(records.first { $0.operationID == operationID }).outcome,
            .rolledForward
        )
        XCTAssertEqual(try fixtureState(at: root), newState)
        XCTAssertEqual(try read("entries-index.json", root: root), otherDeviceIndex)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: transactionURL(operationID: operationID, root: root).path
            )
        )
        // Writing continues; the barrier is gone.
        XCTAssertNoThrow(
            try makeEngine(rootURL: root).execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(
                        relativePath: "entries/after.md",
                        newData: Data("after".utf8)
                    ),
                ]
            )
        )
    }

    func testCommittedRollForwardStillBlocksWhenAnEntryFileChangedUnderneath()
        throws
    {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let crash = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(rootURL: root, faultInjector: crash.inject).execute(
                operationID: operationID,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )
        try write("third state", relativePath: "entries/entry.md", root: root)

        let records = try makeEngine(rootURL: root).recoverPendingTransactions()
        guard case .blocked = try XCTUnwrap(
            records.first { $0.operationID == operationID }
        ).outcome else {
            return XCTFail("An entry file that is neither old nor new must block")
        }
        XCTAssertEqual(try read("entries/entry.md", root: root), "third state")
    }

    func testBlockedCommittedTransactionRejectsDifferentExecuteAndPreservesBytes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationA = UUID()
        let crash = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(rootURL: root, faultInjector: crash.inject).execute(
                operationID: operationA,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )

        let transactionA = transactionURL(operationID: operationA, root: root)
        let newPayload = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: transactionA.appendingPathComponent("new", isDirectory: true),
                includingPropertiesForKeys: nil
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }.first
        )
        let corruptBytes = Data("blocked committed payload".utf8)
        try corruptBytes.write(to: newPayload)
        let blocked = try makeEngine(rootURL: root).recoverPendingTransactions()
        guard case .blocked = try XCTUnwrap(
            blocked.first { $0.operationID == operationA }
        ).outcome else {
            return XCTFail("Corrupt committed A must establish the root barrier")
        }

        let canonicalBeforeB = try fixtureState(at: root)
        let operationB = UUID()
        XCTAssertThrowsError(
            try makeEngine(rootURL: root).execute(
                operationID: operationB,
                mutations: [
                    JournalFileMutation(
                        relativePath: "entries/unrelated.md",
                        newData: Data("must not be written".utf8)
                    ),
                ]
            )
        ) { error in
            guard case JournalTransactionError.pendingRecoveryBarrier = error else {
                return XCTFail("Expected root recovery barrier, got \(error)")
            }
        }
        XCTAssertEqual(try fixtureState(at: root), canonicalBeforeB)
        XCTAssertEqual(try Data(contentsOf: newPayload), corruptBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transactionA.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: transactionURL(operationID: operationB, root: root).path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("entries/unrelated.md").path
            )
        )
    }

    func testMultipleCommittedTransactionsBlockWithoutUUIDOrderRollForward() throws {
        let firstRoot = try makeRoot()
        let secondRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: firstRoot) }
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        try installOldFixture(at: firstRoot)
        try installOldFixture(at: secondRoot)
        let operationA = UUID()
        let operationB = UUID()

        let crashA = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        let crashB = TransactionMatchingFaultController { point in
            if case .beforeCanonicalReplace = point { return true }
            return false
        }
        XCTAssertThrowsError(
            try makeEngine(rootURL: firstRoot, faultInjector: crashA.inject).execute(
                operationID: operationA,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )
        XCTAssertThrowsError(
            try makeEngine(rootURL: secondRoot, faultInjector: crashB.inject).execute(
                operationID: operationB,
                mutations: mixedMutations(),
                failureMode: .simulatedCrash
            )
        )

        // Simulate recovery state left by an older implementation which allowed
        // a second committed operation to start before the first was resolved.
        let transactionA = transactionURL(operationID: operationA, root: firstRoot)
        let copiedTransactionB = recoveryRoot(for: firstRoot)
            .appendingPathComponent("transactions", isDirectory: true)
            .appendingPathComponent(operationB.uuidString, isDirectory: true)
        try FileManager.default.copyItem(
            at: transactionURL(operationID: operationB, root: secondRoot),
            to: copiedTransactionB
        )

        let beforeRecovery = try fixtureState(at: firstRoot)
        let records = try makeEngine(rootURL: firstRoot).recoverPendingTransactions()
        let recordsByID = Dictionary(
            uniqueKeysWithValues: records.compactMap { record in
                record.operationID.map { ($0, record.outcome) }
            }
        )
        for operationID in [operationA, operationB] {
            guard case .blocked = try XCTUnwrap(recordsByID[operationID]) else {
                return XCTFail("Every unordered commit must remain blocked")
            }
        }
        XCTAssertEqual(try fixtureState(at: firstRoot), beforeRecovery)
        XCTAssertEqual(beforeRecovery, oldState)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transactionA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedTransactionB.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(operationID: operationA, root: firstRoot).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(operationID: operationB, root: firstRoot).path))
    }

    func testTraversalSymlinkAndNonregularPathsFailClosed() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = makeEngine(rootURL: root)
        for path in ["../outside", "/absolute", "entries//item", "entries/./item", ".localjournal/receipt"] {
            XCTAssertThrowsError(
                try engine.execute(
                    operationID: UUID(),
                    mutations: [JournalFileMutation(relativePath: path, newData: Data("x".utf8))]
                ),
                "Unsafe path unexpectedly passed: \(path)"
            )
        }

        let outside = try makeRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        let parentLink = root.appendingPathComponent("linked-parent", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: outside)
        XCTAssertThrowsError(
            try engine.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(
                        relativePath: "linked-parent/escape.txt",
                        newData: Data("escape".utf8)
                    ),
                ]
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: outside.appendingPathComponent("escape.txt").path
            )
        )

        let target = outside.appendingPathComponent("target.txt")
        try Data("outside sentinel".utf8).write(to: target)
        let finalLink = root.appendingPathComponent("final-link")
        try FileManager.default.createSymbolicLink(at: finalLink, withDestinationURL: target)
        XCTAssertThrowsError(
            try engine.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(relativePath: "final-link", newData: Data("replace".utf8)),
                ]
            )
        )
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "outside sentinel")

        let directoryAtFilePath = root.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryAtFilePath, withIntermediateDirectories: false)
        XCTAssertThrowsError(
            try engine.execute(
                operationID: UUID(),
                mutations: [
                    JournalFileMutation(relativePath: "not-a-file", newData: Data("replace".utf8)),
                ]
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: directoryAtFilePath.path))
    }

    func testSymlinkRootAndUnverifiableManifestArePreserved() throws {
        let realRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: realRoot) }
        let linkParent = try makeRoot()
        defer { try? FileManager.default.removeItem(at: linkParent) }
        let link = linkParent.appendingPathComponent("journal-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realRoot)
        XCTAssertThrowsError(
            try makeEngine(rootURL: link).execute(
                operationID: UUID(),
                mutations: [JournalFileMutation(relativePath: "entry.md", newData: Data("x".utf8))]
            )
        )

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try installOldFixture(at: root)
        let operationID = UUID()
        let transactionURL = transactionURL(operationID: operationID, root: root)
        try FileManager.default.createDirectory(at: transactionURL, withIntermediateDirectories: true)
        let sentinel = root.appendingPathComponent("manifest-sentinel")
        try Data("do not touch".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: transactionURL.appendingPathComponent("manifest.json"),
            withDestinationURL: sentinel
        )

        let reports = try makeEngine(rootURL: root).recoverPendingTransactions()
        let report = try XCTUnwrap(reports.first { $0.operationID == operationID })
        guard case .blocked = report.outcome else {
            return XCTFail("Symlink manifest recovery was not blocked: \(report.outcome)")
        }
        XCTAssertEqual(try fixtureState(at: root), oldState)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "do not touch")
        XCTAssertTrue(FileManager.default.fileExists(atPath: transactionURL.path))
    }

    func testPhase2DurableOneKilobyteAutosaveMeetsP95Budget() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = makeEngine(rootURL: root)

        func mutations(_ sequence: Int) -> [JournalFileMutation] {
            [
                JournalFileMutation(
                    relativePath: "entries/2026/07/2026-07-11.md",
                    newData: Data(
                        ("autosave-\(sequence)-" + String(repeating: "x", count: 1_024)).utf8
                    )
                ),
                JournalFileMutation(
                    relativePath: "entries/2026/07/2026-07-11.json",
                    newData: Data("{\"sequence\":\(sequence)}".utf8)
                ),
                JournalFileMutation(
                    relativePath: "entries-index.json",
                    newData: Data(#"{"dates":["2026-07-11"]}"#.utf8)
                ),
                JournalFileMutation(
                    relativePath: "trashed-entries-index.json",
                    newData: Data(#"{"dates":[]}"#.utf8)
                ),
            ]
        }

        _ = try engine.execute(
            operationID: UUID(),
            mutations: mutations(0),
            semanticCommand: .payload(Data("warmup".utf8))
        )
        var durations: [Duration] = []
        for sequence in 1...10 {
            let started = ContinuousClock.now
            _ = try engine.execute(
                operationID: UUID(),
                mutations: mutations(sequence),
                semanticCommand: .payload(Data("autosave-\(sequence)".utf8))
            )
            durations.append(started.duration(to: .now))
        }
        let p95 = try XCTUnwrap(durations.sorted().last)
        XCTAssertLessThan(
            p95,
            .milliseconds(500),
            "Durable 1KB autosave exceeded the Phase 2 p95 budget: \(p95)"
        )
    }
}
