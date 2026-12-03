import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1CanonicalAccessTests: XCTestCase {
    func testDescriptorRootIDIsStableAcrossEquivalentURLsAndChangesOnReplacement() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalID-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let direct = try XCTUnwrap(
            try? JournalRootID.descriptorAnchored(at: root),
            "Direct descriptor identity must succeed"
        )
        let equivalentURL: URL
        if root.path.hasPrefix("/var/") {
            equivalentURL = URL(
                fileURLWithPath: "/private" + root.path,
                isDirectory: true
            )
        } else if root.path.hasPrefix("/private/var/") {
            equivalentURL = URL(
                fileURLWithPath: String(root.path.dropFirst("/private".count)),
                isDirectory: true
            )
        } else {
            equivalentURL = root.standardizedFileURL
        }
        let equivalent = try XCTUnwrap(
            try? JournalRootID.descriptorAnchored(at: equivalentURL),
            "Standardized equivalent URL must converge"
        )
        XCTAssertEqual(direct, equivalent)
        XCTAssertEqual(direct.opaqueValue.count, 64)
        XCTAssertFalse(direct.opaqueValue.contains(root.lastPathComponent))

        let substitute = container.appendingPathComponent("substitute", isDirectory: true)
        try FileManager.default.createDirectory(at: substitute, withIntermediateDirectories: true)
        let substituteIdentity = try XCTUnwrap(
            try? JournalRootID.descriptorAnchored(at: substitute),
            "Pre-created substitute descriptor identity must succeed"
        )
        XCTAssertNotEqual(direct, substituteIdentity)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: substitute, to: root)
        let replacement = try XCTUnwrap(
            try? JournalRootID.descriptorAnchored(at: root),
            "Renamed substitute descriptor identity must succeed"
        )
        XCTAssertEqual(replacement, substituteIdentity)
    }

    func testDescriptorRootIDRejectsMissingFileAndSymlinkWithRedactedError() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalUnsafe-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        let alias = container.appendingPathComponent("alias", isDirectory: true)
        let regularFile = container.appendingPathComponent("not-a-directory")
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        try Data("not a root".utf8).write(to: regularFile)

        for unsafeURL in [
            container.appendingPathComponent("missing", isDirectory: true),
            regularFile,
            alias,
        ] {
            XCTAssertThrowsError(try JournalRootID.descriptorAnchored(at: unsafeURL)) { error in
                XCTAssertEqual(
                    error as? JournalDescriptorRootIdentityError,
                    .unavailableOrUnsafeRoot
                )
                XCTAssertFalse(String(describing: error).contains(container.path))
            }
        }
    }

    func testProductionCoordinatorGrantsCanonicalReadAndRejectsOutsideIntent() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalRead-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: root,
            fileSystem: fileSystem
        )

        let didRun = try await coordinator.coordinate(
            intents: [JournalCanonicalAccessIntent(url: root, access: .read)]
        ) { updated in
            XCTAssertEqual(updated.map(\.url), [root.standardizedFileURL])
            return true
        }
        XCTAssertTrue(didRun)

        let outside = container.appendingPathComponent("outside")
        do {
            _ = try await coordinator.coordinate(
                intents: [JournalCanonicalAccessIntent(url: outside, access: .read)]
            ) { _ in true }
            XCTFail("Outside-root intent must fail closed")
        } catch {
            XCTAssertEqual(
                error as? JournalCanonicalAccessFailure,
                JournalCanonicalAccessFailure(reason: .staleRoot)
            )
        }
    }

    func testEmptyRootCreatePlanCoordinatesNamespaceAndExactPairBeforeCreation() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalCreate-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let entryID = EntryID(rawValue: UUID())
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-11"
        )
        let plan = JournalCanonicalAccessPlan.mutation(
            rootURL: root,
            operation: .create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: locator,
                    title: "redacted",
                    body: "redacted"
                )
            )
        )

        XCTAssertEqual(plan.intents.count, 5)
        XCTAssertEqual(plan.intents[0].url, root.standardizedFileURL)
        XCTAssertEqual(plan.intents[0].access, .write(.namespace))
        XCTAssertEqual(
            Set(plan.intents.dropFirst().map(\.url.pathExtension)),
            Set(["md", "json"])
        )
        XCTAssertTrue(plan.intents[1...2].allSatisfy { $0.access == .write(.create) })
        XCTAssertEqual(
            Set(plan.intents[3...4].map(\.url.lastPathComponent)),
            Set(["entries-index.json", "trashed-entries-index.json"])
        )
        XCTAssertTrue(
            plan.intents[3...4].allSatisfy { $0.access == .write(.createOrReplace) }
        )

        // JournalStore creates the top-level entries namespace before the
        // revision-aware repository is mounted. Exercise that production
        // shape: the entry pair's nearest existing parent is nested below the
        // root namespace already present in the same coordination bundle.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("entries", isDirectory: true),
            withIntermediateDirectories: false
        )
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: root,
            fileSystem: fileSystem
        )
        _ = try await coordinator.coordinate(intents: plan.intents) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: plan.intents,
                updated: updated,
                rootURL: root,
                fileSystem: fileSystem
            )
            let markdownURL = updated[1].url.pathExtension == "md"
                ? updated[1].url
                : updated[2].url
            let sidecarURL = updated[1].url.pathExtension == "json"
                ? updated[1].url
                : updated[2].url
            try FileManager.default.createDirectory(
                at: markdownURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("body".utf8).write(to: markdownURL)
            try Data("{}".utf8).write(to: sidecarURL)
            return true
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.intents[1].url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.intents[2].url.path))
    }

    func testMoveAndDeletePlansCoverExactSourcesAndDestinations() throws {
        let root = URL(fileURLWithPath: "/tmp/LocalJournalCanonicalPlan", isDirectory: true)
        let entryID = EntryID(rawValue: UUID())
        let source = try StorageLocator.current(entryID: entryID, dateString: "2026-07-10")
        let destination = try StorageLocator.current(entryID: entryID, dateString: "2026-07-11")
        let revision = try Revision.legacy(
            entryID: entryID,
            locator: source,
            observedDigest: String(repeating: "a", count: 64)
        )
        let move = LifecycleCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: revision,
            action: .move(to: destination)
        )
        let movePlan = JournalCanonicalAccessPlan.mutation(
            rootURL: root,
            operation: .lifecycle(move)
        )

        XCTAssertEqual(movePlan.intents.count, 7)
        XCTAssertEqual(movePlan.intents[0].access, .write(.namespace))
        XCTAssertEqual(
            movePlan.intents.filter { $0.access == .write(.moveSource) }.count,
            2
        )
        XCTAssertEqual(
            movePlan.intents.filter { $0.access == .write(.create) }.count,
            2
        )
        XCTAssertTrue(
            movePlan.intents.filter { $0.access == .write(.moveSource) }
                .allSatisfy { $0.url.lastPathComponent.hasPrefix(source.storageBasename) }
        )
        XCTAssertTrue(
            movePlan.intents.filter { $0.access == .write(.create) }
                .allSatisfy { $0.url.lastPathComponent.hasPrefix(destination.storageBasename) }
        )

        var deletion = move
        deletion.action = .deletePermanently
        let deletePlan = JournalCanonicalAccessPlan.mutation(
            rootURL: root,
            operation: .lifecycle(deletion)
        )
        XCTAssertEqual(deletePlan.intents.count, 5)
        XCTAssertEqual(deletePlan.intents[0].access, .write(.namespace))
        XCTAssertEqual(
            deletePlan.intents.filter { $0.access == .write(.delete) }.count,
            2
        )
        XCTAssertEqual(
            deletePlan.intents.filter { $0.access == .write(.createOrReplace) }.count,
            2
        )
    }

    func testRepositoryBoundaryRejectsUpdatedPathAndRootSubstitution() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalRedirect-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("journal", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let requested = [
            JournalCanonicalAccessIntent(
                url: root.appendingPathComponent("entry.md"),
                access: .write(.replace)
            ),
        ]

        let changedInside = [
            JournalCanonicalAccessIntent(
                url: root.appendingPathComponent("redirected.md"),
                access: .write(.replace)
            ),
        ]
        XCTAssertThrowsError(
            try validateCoordinatedCanonicalAccess(
                requested: requested,
                updated: changedInside,
                rootURL: root,
                fileSystem: fileSystem
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalCanonicalAccessFailure,
                JournalCanonicalAccessFailure(reason: .staleRoot)
            )
        }

        let outside = [
            JournalCanonicalAccessIntent(
                url: container.appendingPathComponent("outside.md"),
                access: .write(.replace)
            ),
        ]
        XCTAssertThrowsError(
            try validateCoordinatedCanonicalAccess(
                requested: requested,
                updated: outside,
                rootURL: root,
                fileSystem: fileSystem
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalCanonicalAccessFailure,
                JournalCanonicalAccessFailure(reason: .staleRoot)
            )
        }
    }

    func testInjectedCoordinatorCoversCreateAndOrdersCoordinationBeforeLockAndCAS() async throws {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let events = CanonicalEventRecorder()
        let coordinator = RecordingCanonicalCoordinator(
            behavior: .passThrough,
            events: events
        )
        let lock = CanonicalRecordingLock(events: events)
        let transaction = CanonicalRecordingTransaction(events: events)
        let repository = fixture.repository(
            coordinator: coordinator,
            lock: lock,
            transaction: transaction
        )
        let entryID = EntryID(rawValue: UUID())
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-11"
        )

        let result = await repository.create(
            CreateEntryCommand(
                operationID: UUID(),
                entryID: entryID,
                locator: locator,
                title: "private title",
                body: "private body"
            )
        )

        guard case .applied = result else {
            return XCTFail("Coordinated create should apply: \(result)")
        }
        let intents = coordinator.lastIntents
        XCTAssertEqual(intents.count, 5)
        XCTAssertEqual(intents[0].access, .write(.namespace))
        XCTAssertEqual(
            Set(intents[1...2].map(\.url.pathExtension)),
            Set(["md", "json"])
        )
        XCTAssertTrue(intents[1...2].allSatisfy { $0.access == .write(.create) })
        XCTAssertEqual(
            Set(intents[3...4].map(\.url.lastPathComponent)),
            Set(["entries-index.json", "trashed-entries-index.json"])
        )
        XCTAssertTrue(intents.allSatisfy { fixture.containsCanonical($0.url) })
        XCTAssertFalse(intents.contains { fixture.containsRecovery($0.url) })
        XCTAssertEqual(
            events.values,
            [
                "coordination.begin",
                "lock.begin",
                "transaction.reconcile",
                "transaction.execute",
                "lock.end",
                "coordination.end",
            ]
        )
    }

    func testInjectedCoordinatorRejectsRedirectBeforeLockAndPreservesTypedFailures() async throws {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let entryID = EntryID(rawValue: UUID())
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(entryID: entryID, dateString: "2026-07-11"),
            title: "private title",
            body: "private body"
        )

        let redirect = RecordingCanonicalCoordinator(
            behavior: .redirectFirst(
                fixture.container.appendingPathComponent("substituted-root")
            )
        )
        let redirectLock = CanonicalRecordingLock()
        let redirectTransaction = CanonicalRecordingTransaction()
        let redirectedRepository = fixture.repository(
            coordinator: redirect,
            lock: redirectLock,
            transaction: redirectTransaction
        )
        assertRejected(
            await redirectedRepository.create(command),
            code: .rootIdentityChanged
        )
        XCTAssertEqual(redirectLock.callCount, 0)
        XCTAssertEqual(redirectTransaction.callCount, 0)

        let originalRoot = fixture.container.appendingPathComponent("original-root")
        let substituteRoot = fixture.container.appendingPathComponent(
            "replacement-root",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: substituteRoot,
            withIntermediateDirectories: true
        )
        let replacement = RecordingCanonicalCoordinator(
            behavior: .beforeAccess {
                try FileManager.default.moveItem(at: fixture.root, to: originalRoot)
                try FileManager.default.moveItem(at: substituteRoot, to: fixture.root)
            }
        )
        let replacementLock = CanonicalRecordingLock()
        let replacementTransaction = CanonicalRecordingTransaction()
        let replacementRepository = fixture.repository(
            coordinator: replacement,
            lock: replacementLock,
            transaction: replacementTransaction
        )
        assertRejected(
            await replacementRepository.create(command),
            code: .rootIdentityChanged
        )
        XCTAssertEqual(replacementLock.callCount, 0)
        XCTAssertEqual(replacementTransaction.callCount, 0)

        let denied = RecordingCanonicalCoordinator(
            behavior: .fail(JournalCanonicalAccessFailure(reason: .permissionDenied))
        )
        let deniedLock = CanonicalRecordingLock()
        let deniedRepository = fixture.repository(
            coordinator: denied,
            lock: deniedLock,
            transaction: CanonicalRecordingTransaction()
        )
        assertRejected(await deniedRepository.create(command), code: .permissionDenied)
        XCTAssertEqual(deniedLock.callCount, 0)

        let unavailable = RecordingCanonicalCoordinator(
            behavior: .fail(
                JournalCanonicalAccessFailure(reason: .temporarilyUnavailable)
            )
        )
        let unavailableRepository = fixture.repository(
            coordinator: unavailable,
            lock: CanonicalRecordingLock(),
            transaction: CanonicalRecordingTransaction()
        )
        do {
            _ = try await unavailableRepository.snapshot()
            XCTFail("Unavailable coordinated read must throw")
        } catch {
            XCTAssertEqual(
                error as? JournalCanonicalAccessFailure,
                JournalCanonicalAccessFailure(reason: .temporarilyUnavailable)
            )
            XCTAssertTrue(
                (error as? JournalCanonicalAccessFailure)?.diagnosticIssue.isRetryable == true
            )
        }
    }

    func testCancellationBeforeAccessorNeverAcquiresLockOrCreatesGhostWrite() async throws {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let coordinator = RecordingCanonicalCoordinator(behavior: .suspendUntilCancelled)
        let lock = CanonicalRecordingLock()
        let transaction = CanonicalRecordingTransaction()
        let repository = fixture.repository(
            coordinator: coordinator,
            lock: lock,
            transaction: transaction
        )
        let entryID = EntryID(rawValue: UUID())
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(entryID: entryID, dateString: "2026-07-11"),
            title: "private title",
            body: "private body"
        )
        let task = Task { await repository.create(command) }
        for _ in 0..<200 where coordinator.callCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(coordinator.callCount, 1)

        task.cancel()
        let result = await task.value

        assertRejected(result, code: .cancelled)
        XCTAssertEqual(coordinator.accessorCallCount, 0)
        XCTAssertEqual(lock.callCount, 0)
        XCTAssertEqual(transaction.callCount, 0)
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty
        )
    }

    func testCancellationAfterAccessorBeginsCompletesAtomicWriteExactlyOnce() async throws {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let coordinator = RecordingCanonicalCoordinator(behavior: .passThrough)
        let lock = CanonicalRecordingLock()
        let transaction = BlockingCanonicalTransaction()
        let repository = fixture.repository(
            coordinator: coordinator,
            lock: lock,
            transaction: transaction
        )
        let entryID = EntryID(rawValue: UUID())
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(entryID: entryID, dateString: "2026-07-11"),
            title: "private title",
            body: "private body"
        )
        let task = Task { await repository.create(command) }
        for _ in 0..<200 where !transaction.didBeginExecute {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(transaction.didBeginExecute)

        task.cancel()
        transaction.release()
        let result = await task.value

        guard case .applied(let operationID, _) = result else {
            return XCTFail("An in-flight atomic write must finish once: \(result)")
        }
        XCTAssertEqual(operationID, command.operationID)
        XCTAssertEqual(coordinator.callCount, 1)
        XCTAssertEqual(coordinator.accessorCallCount, 1)
        XCTAssertEqual(lock.callCount, 1)
        XCTAssertEqual(transaction.reconcileCallCount, 1)
        XCTAssertEqual(transaction.executeCallCount, 1)
    }

    func testPostAccessorRootValidationFailureReturnsPendingWithoutLateMutation()
        async throws
    {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let fileSystem = try POSIXJournalFileSystem(rootURL: fixture.root)
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: fixture.root,
            fileSystem: fileSystem,
            postAccessorValidation: {
                throw JournalCanonicalAccessFailure(reason: .staleRoot)
            }
        )
        let transaction = CanonicalRecordingTransaction()
        let repository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: fileSystem,
            writerPolicy: .legacyCompatibleWrites,
            writerContext: JournalRepositoryWriterContext(
                writerID: "writer-opaque",
                currentBuild: 24,
                deviceIdentityDigest: String(repeating: "d", count: 64),
                rootIdentityDigest: String(repeating: "r", count: 64)
            ),
            transactionCoordinator: transaction,
            exclusiveLock: CanonicalRecordingLock(),
            canonicalAccessCoordinator: coordinator
        )
        let entryID = EntryID()
        let command = CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: "2026-07-12"
            ),
            title: "private post-access title",
            body: "private post-access body"
        )

        assertPending(
            await repository.create(command),
            operationID: command.operationID,
            entryIDs: [entryID]
        )
        XCTAssertEqual(transaction.callCount, 2)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty,
            "Returning pending must not leave an asynchronous writer running"
        )
    }

    func testCompositionRecoveryCoordinatesOnlyCanonicalRootBeforeRecoveryArtifacts() async throws {
        let fixture = try CanonicalRepositoryFixture()
        defer { fixture.remove() }
        let coordinator = RecordingCanonicalCoordinator(behavior: .passThrough)
        let composition = try JournalRepositoryComposition(
            journalRootURL: fixture.root,
            supportLocation: fixture.supportLocation,
            canonicalAccessCoordinator: coordinator
        )

        let records = try await composition.recoverPendingTransactions()

        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(
            coordinator.lastIntents,
            [
                JournalCanonicalAccessIntent(
                    url: fixture.root,
                    access: .write(.namespace)
                ),
            ]
        )
        XCTAssertFalse(coordinator.lastIntents.contains { fixture.containsRecovery($0.url) })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.supportLocation.recoveryRootURL
                    .appendingPathComponent("transactions", isDirectory: true).path
            )
        )
    }

    func testCanonicalFailuresMapToRetryableContentFreeDiagnostics() {
        let expectations: [(JournalCanonicalAccessFailure.Reason, JournalIssue.Kind)] = [
            (.temporarilyUnavailable, .temporarilyUnavailable),
            (.permissionDenied, .permissionDenied),
            (.cancelled, .temporarilyUnavailable),
            (.staleRoot, .rootIdentityChanged),
        ]

        for (reason, expectedKind) in expectations {
            let failure = JournalCanonicalAccessFailure(reason: reason)
            XCTAssertEqual(failure.diagnosticIssue.kind, expectedKind)
            XCTAssertEqual(failure.diagnosticIssue.component, .root)
            XCTAssertTrue(failure.diagnosticIssue.isRetryable)
            XCTAssertNil(failure.diagnosticIssue.entryID)
            let description = failure.errorDescription ?? ""
            XCTAssertFalse(description.contains("/"))
            XCTAssertFalse(description.contains("private title"))
            XCTAssertFalse(description.contains("private body"))
        }
    }

    private func assertRejected<Value: Sendable>(
        _ result: RepositoryResult<Value>,
        code: RepositoryRejection.Code,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .rejected(_, let rejection) = result else {
            return XCTFail("Expected rejection, received \(result)", file: file, line: line)
        }
        XCTAssertEqual(rejection.code, code, file: file, line: line)
    }

    private func assertPending<Value: Sendable>(
        _ result: RepositoryResult<Value>,
        operationID: UUID,
        entryIDs: [EntryID],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .pending(let pending) = result else {
            return XCTFail("Expected pending, received \(result)", file: file, line: line)
        }
        XCTAssertEqual(pending.operationID, operationID, file: file, line: line)
        XCTAssertEqual(pending.entryIDs, entryIDs, file: file, line: line)
    }
}

private final class CanonicalRepositoryFixture: @unchecked Sendable {
    let container: URL
    let root: URL
    let supportLocation: JournalRepositorySupportLocation

    init() throws {
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalCanonicalRepository-\(UUID().uuidString)", isDirectory: true)
        root = container.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let supportRoot = container.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(
            at: supportRoot,
            withIntermediateDirectories: false
        )
        supportLocation = try JournalRepositorySupportLocation(
            rootID: JournalRootID(identityMaterial: UUID().uuidString),
            repositoriesRootURL: supportRoot
        )
    }

    func repository(
        coordinator: any JournalCanonicalAccessCoordinating,
        lock: any JournalRepositoryExclusiveLock,
        transaction: any JournalRepositoryTransactionCoordinating
    ) -> FileJournalRepository {
        FileJournalRepository(
            rootURL: root,
            fileSystem: (try? POSIXJournalFileSystem(rootURL: root)) ?? POSIXJournalFileSystem(),
            writerPolicy: .legacyCompatibleWrites,
            writerContext: JournalRepositoryWriterContext(
                writerID: "writer-opaque",
                currentBuild: 24,
                deviceIdentityDigest: String(repeating: "d", count: 64),
                rootIdentityDigest: String(repeating: "r", count: 64)
            ),
            transactionCoordinator: transaction,
            exclusiveLock: lock,
            canonicalAccessCoordinator: coordinator
        )
    }

    func containsCanonical(_ url: URL) -> Bool {
        contains(url, root: root)
    }

    func containsRecovery(_ url: URL) -> Bool {
        contains(url, root: supportLocation.recoveryRootURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }

    private func contains(_ url: URL, root: URL) -> Bool {
        let candidate = url.standardizedFileURL.path
        let base = root.standardizedFileURL.path
        return candidate == base || candidate.hasPrefix(base + "/")
    }
}

private final class CanonicalEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func record(_ value: String) {
        lock.withLock { storage.append(value) }
    }
}

private final class RecordingCanonicalCoordinator:
    JournalCanonicalAccessCoordinating,
    @unchecked Sendable
{
    enum Behavior: Sendable {
        case passThrough
        case fail(JournalCanonicalAccessFailure)
        case redirectFirst(URL)
        case beforeAccess(@Sendable () throws -> Void)
        case suspendUntilCancelled
    }

    private let behavior: Behavior
    private let events: CanonicalEventRecorder?
    private let lock = NSLock()
    private var recordedIntents: [JournalCanonicalAccessIntent] = []
    private var calls = 0
    private var accessorCalls = 0

    init(
        behavior: Behavior,
        events: CanonicalEventRecorder? = nil
    ) {
        self.behavior = behavior
        self.events = events
    }

    var lastIntents: [JournalCanonicalAccessIntent] {
        lock.withLock { recordedIntents }
    }

    var callCount: Int { lock.withLock { calls } }
    var accessorCallCount: Int { lock.withLock { accessorCalls } }

    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        lock.withLock {
            calls += 1
            recordedIntents = intents
        }
        events?.record("coordination.begin")
        switch behavior {
        case .passThrough:
            break
        case .fail(let failure):
            throw failure
        case .redirectFirst(let url):
            var redirected = intents
            if !redirected.isEmpty {
                redirected[0].url = url
            }
            lock.withLock { accessorCalls += 1 }
            return try accessor(redirected)
        case .beforeAccess(let action):
            try action()
        case .suspendUntilCancelled:
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                throw JournalCanonicalAccessFailure(reason: .cancelled)
            }
        }
        lock.withLock { accessorCalls += 1 }
        let value = try accessor(intents)
        events?.record("coordination.end")
        return value
    }
}

private final class CanonicalRecordingLock:
    JournalRepositoryExclusiveLock,
    @unchecked Sendable
{
    private let recursiveLock = NSRecursiveLock()
    private let countLock = NSLock()
    private let events: CanonicalEventRecorder?
    private var calls = 0

    init(events: CanonicalEventRecorder? = nil) {
        self.events = events
    }

    var callCount: Int { countLock.withLock { calls } }

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        countLock.withLock { calls += 1 }
        events?.record("lock.begin")
        defer { events?.record("lock.end") }
        return try recursiveLock.withLock(operation)
    }
}

private final class CanonicalRecordingTransaction:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let events: CanonicalEventRecorder?
    private var calls = 0

    init(events: CanonicalEventRecorder? = nil) {
        self.events = events
    }

    var callCount: Int { lock.withLock { calls } }

    func prepareForRead() throws {}

    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        lock.withLock { calls += 1 }
        events?.record("transaction.execute")
        return .applied
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        lock.withLock { calls += 1 }
        events?.record("transaction.reconcile")
        return .unknown
    }
}

private final class BlockingCanonicalTransaction:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let condition = NSCondition()
    private var executeStarted = false
    private var released = false
    private var reconcileCalls = 0
    private var executeCalls = 0

    var didBeginExecute: Bool {
        condition.withLock { executeStarted }
    }

    var reconcileCallCount: Int {
        condition.withLock { reconcileCalls }
    }

    var executeCallCount: Int {
        condition.withLock { executeCalls }
    }

    func prepareForRead() throws {}

    func prepareForMutation(operationID: UUID) throws {}

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        condition.lock()
        executeCalls += 1
        executeStarted = true
        condition.broadcast()
        while !released {
            condition.wait()
        }
        condition.unlock()
        return .applied
    }

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        condition.withLock { reconcileCalls += 1 }
        return .unknown
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}
