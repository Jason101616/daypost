import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedCompositionTests: XCTestCase {
    func testSQLiteRepositoryAcceptsManagedTokenAndRejectsLegacyPairToken() async throws {
        let fixture = try ManagedCompositionRepositoryFixture(label: "token-seam")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Managed",
                    body: "Created"
                )
            )
        )
        guard case .managedHead = created.versionToken else {
            return XCTFail("SQLite create must return a managed head token.")
        }

        let saved = try appliedEntry(
            await repository.save(
                SaveEntryCommand(
                    operationID: fixture.operationID(2),
                    entryID: entryID,
                    expectedVersionToken: created.versionToken,
                    title: "Managed",
                    body: "Saved with managed CAS"
                )
            )
        )
        XCTAssertEqual(saved.entry.body, "Saved with managed CAS")
        guard case .managedHead = saved.versionToken else {
            return XCTFail("SQLite save must preserve managed token semantics.")
        }

        let legacy = try Revision.legacy(
            entryID: entryID,
            locator: saved.locator,
            observedDigest: fixture.digest("f")
        )
        assertRejected(
            await repository.save(
                SaveEntryCommand(
                    operationID: fixture.operationID(3),
                    entryID: entryID,
                    expectedVersionToken: .legacyPair(legacy),
                    title: "Rejected",
                    body: "A file-pair token cannot authorize SQLite."
                )
            ),
            code: .unsupportedSchema
        )
        await repository.close()
    }

    func testManagedCommandsMapAtomicallyThroughSQLiteWithBothOutboxes() async throws {
        let fixture = try ManagedCompositionRepositoryFixture(label: "command-map")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        var current = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Initial",
                    body: "Initial body"
                )
            )
        )
        current = try appliedEntry(
            await repository.save(
                SaveEntryCommand(
                    operationID: fixture.operationID(2),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    title: "Saved",
                    body: "Updated body"
                )
            )
        )
        current = try appliedEntry(
            await repository.setStarred(
                SetStarredCommand(
                    operationID: fixture.operationID(3),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    isStarred: true
                )
            )
        )
        current = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(4),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    action: .move(
                        to: try StorageLocator.current(
                            entryID: entryID,
                            dateString: "2026-07-23"
                        )
                    )
                )
            )
        )
        current = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(5),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    action: .moveToTrash
                )
            )
        )
        current = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(6),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    action: .restoreFromTrash
                )
            )
        )
        current = try lifecycleEntry(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(7),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    action: .moveToTrash
                )
            )
        )
        let deleted = try appliedLifecycle(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: fixture.operationID(8),
                    entryID: entryID,
                    expectedVersionToken: current.versionToken,
                    action: .deletePermanently
                )
            )
        )
        XCTAssertEqual(deleted, .deleted(entryID))
        await repository.close()

        let database = try ManagedCompositionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM operations"), 8)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM sync_outbox"), 8)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM export_outbox"), 8)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM purge_fences"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_projection WHERE lifecycle_state = 2"
            ),
            1
        )
    }

    func testManagedBatchIsOneCompleteSQLiteOperationWithPerEntryExportWork() async throws {
        let fixture = try ManagedCompositionRepositoryFixture(label: "batch-map")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let first = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: fixture.entryID(1),
                    day: "2026-07-22",
                    title: "First",
                    body: "First"
                )
            )
        )
        let second = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 2,
                    entryID: fixture.entryID(2),
                    day: "2026-07-23",
                    title: "Second",
                    body: "Second"
                )
            )
        )
        let operationID = fixture.operationID(3)
        let values = try appliedEntries(
            await repository.batch(
                BatchLifecycleCommand(
                    operationID: operationID,
                    targets: [first, second].map {
                        LifecycleTarget(
                            entryID: $0.id,
                            expectedVersionToken: $0.versionToken
                        )
                    },
                    action: .moveToTrash
                )
            )
        )
        XCTAssertEqual(values.count, 2)
        XCTAssertTrue(values.allSatisfy {
            guard case .entry(let entry) = $0 else { return false }
            return entry.entry.sidecar.isTrashed
        })
        await repository.close()

        let database = try ManagedCompositionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        let operation = operationID.uuidString.lowercased()
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operation_members WHERE operation_id = '\(operation)'"
            ),
            2
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM operations WHERE operation_id = '\(operation)' AND completeness_state = 1"
            ),
            1
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM sync_outbox"), 3)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM export_outbox"), 4)
    }

    func testManagedConflictResolutionConsumesEveryHeadInOneSQLiteTransaction() async throws {
        let fixture = try ManagedCompositionRepositoryFixture(label: "conflict-map")
        defer { fixture.remove() }
        var repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let initial = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Initial",
                    body: "Initial"
                )
            )
        )
        let initialRevision = try XCTUnwrap(initial.versionToken.managedRevision)
        await repository.close()

        let branchOperationID = fixture.operationID(2)
        let branchSnapshot = try fixture.snapshot(
            day: "2026-07-22",
            title: "Concurrent",
            body: "Concurrent",
            updatedAt: 2
        )
        let branchEvent = try JournalManagedEventV1.snapshot(
            journalNamespaceID: fixture.scope.namespaceID,
            entryID: entryID,
            operationID: branchOperationID,
            semanticCommandDigest: fixture.digest("2"),
            parentEventHashes: [],
            operationEntryIDs: nil,
            writerEvidence: fixture.writerEvidence,
            snapshot: branchSnapshot
        )
        let branchBytes = try branchEvent.canonicalJSONData()
        let heads = [initialRevision.selectedHeadHash, branchEvent.selfHash].sorted()
        let headSetDigest = fixture.headSetDigest(heads)
        let store = try await JournalManagedStore.open(at: fixture.databaseURL)
        _ = try await store.applyCanonicalManaged(
            JournalManagedStoreMutation(
                namespaceID: fixture.scope.namespaceID,
                operationID: branchOperationID.uuidString.lowercased(),
                semanticDigest: fixture.digest("2"),
                canonicalManifest: branchBytes,
                members: [
                    JournalManagedStoreMutation.Member(
                        entryID: entryID.description,
                        eventHash: branchEvent.selfHash,
                        canonicalEvent: branchBytes,
                        parentHashes: [],
                        completeHeadSetDigest: headSetDigest,
                        title: branchSnapshot.title,
                        body: branchSnapshot.body,
                        createdAtMilliseconds: branchSnapshot.createdAtMilliseconds,
                        createdAtProvenance: branchSnapshot.createdAtProvenance,
                        updatedAtMilliseconds: branchSnapshot.updatedAtMilliseconds,
                        isStarred: branchSnapshot.isStarred,
                        lifecycleState: 0,
                        conflictState: 1,
                        projectionGeneration: 2,
                        exportTargetDigest: fixture.digest("e")
                    ),
                ],
                syncChangeID: "fixture-conflict-branch",
                syncLogicalKind: 0,
                syncLogicalDigest: fixture.digest("d"),
                createdAtMilliseconds: 2
            )
        )
        await store.close()

        repository = try await fixture.openRepository()
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let resolveOperationID = fixture.operationID(3)
        let resolved = try lifecycleEntry(
            await repository.resolveBranchConflict(
                ResolveBranchConflictCommand(
                    operationID: resolveOperationID,
                    entryID: entryID,
                    expectedHeadHashes: heads,
                    expectedLocators: [locator],
                    resolution: .snapshot(
                        JournalBranchResolutionContent(
                            locator: locator,
                            title: "Resolved",
                            body: "Both heads joined",
                            isStarred: true,
                            pinnedMedia: [],
                            hiddenMedia: [],
                            mediaRefs: [],
                            isTrashed: false
                        )
                    )
                )
            )
        )
        XCTAssertEqual(resolved.entry.body, "Both heads joined")
        await repository.close()

        let database = try ManagedCompositionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        let operation = resolveOperationID.uuidString.lowercased()
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM event_parents WHERE event_hash = (SELECT event_hash FROM operation_members WHERE operation_id = '\(operation)')"
            ),
            2
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM entry_head_candidates WHERE entry_id = '\(entryID.description)'"
            ),
            1
        )
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM sync_outbox"), 3)
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM export_outbox"), 3)
    }

    func testManagedMediaMetadataKeepsDeviceIdentifiersOutOfCanonicalAndOutboxData() async throws {
        let fixture = try ManagedCompositionRepositoryFixture(label: "media-boundary")
        defer { fixture.remove() }
        let repository = try await fixture.createRepository()
        let entryID = fixture.entryID(1)
        let created = try appliedEntry(
            await repository.create(
                try fixture.createCommand(
                    operation: 1,
                    entryID: entryID,
                    day: "2026-07-22",
                    title: "Media",
                    body: "Portable metadata"
                )
            )
        )
        let localIdentifier = "PHOTOS-LOCAL-IDENTIFIER-MUST-STAY-PROTECTED"
        let deviceIdentifier = "DEVICE-IDENTITY-MUST-STAY-PROTECTED"
        let media = MediaRef(
            globalKey: "portable-media-global-key",
            localIdentifier: localIdentifier,
            originDeviceID: deviceIdentifier,
            creationDate: Date(timeIntervalSince1970: 1),
            mediaType: .photo,
            filename: "fixture.jpg",
            pixelWidth: 100,
            pixelHeight: 100,
            deviceIdentifiers: [
                deviceIdentifier: MediaDeviceIdentifier(
                    localIdentifier: localIdentifier,
                    displayName: "Fixture device",
                    lastSeenAt: Date(timeIntervalSince1970: 1)
                ),
            ]
        )
        let mediaOperationID = fixture.operationID(2)
        let updated = try appliedEntry(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: mediaOperationID,
                    entryID: entryID,
                    expectedVersionToken: created.versionToken,
                    mutation: .add(refs: [media])
                )
            )
        )
        XCTAssertEqual(updated.entry.sidecar.mediaRefs.count, 1)
        await repository.close()

        let database = try ManagedCompositionRawDatabase(url: fixture.databaseURL)
        defer { database.close() }
        let operation = mediaOperationID.uuidString.lowercased()
        let canonical = try database.blob(
            "SELECT canonical_event FROM event_nodes WHERE operation_id = '\(operation)'"
        )
        XCTAssertFalse(canonical.contains(Data(localIdentifier.utf8)))
        XCTAssertFalse(canonical.contains(Data(deviceIdentifier.utf8)))
        XCTAssertEqual(
            try database.integer("SELECT COUNT(*) FROM device_media_bindings"),
            1,
            "Device-local lookup data belongs only in the protected binding table."
        )
        let protectedPayload = try database.blob(
            "SELECT protected_local_payload FROM device_media_bindings"
        )
        XCTAssertTrue(protectedPayload.contains(Data(localIdentifier.utf8)))
        XCTAssertTrue(protectedPayload.contains(Data(deviceIdentifier.utf8)))
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM sync_outbox WHERE operation_id = '\(operation)'"
            ),
            1
        )
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM export_outbox WHERE entry_id = '\(entryID.description)'"
            ),
            2
        )
    }

    func testFixtureManagedSessionRequiresCommittedExactCutoverCapabilityAndCloudOffFuses() async throws {
        let fixture = try await ManagedCompositionCutoverFixture(
            label: "composition-gate"
        )
        defer { fixture.remove() }
        let capability = try await fixture.capability()

        await XCTAssertThrowsErrorAsync(
            try await JournalManagedComposition.fixtureOnly(
                databaseURL: fixture.databaseURL,
                writerEvidence: fixture.writerEvidence,
                consumedCutoverCapability: capability,
                sessionGeneration: 1
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedCompositionError,
                .cutoverCapabilityNotCommitted
            )
        }

        _ = try await fixture.coordinator().cutOver(capability: capability)
        let composition = try await JournalManagedComposition.fixtureOnly(
            databaseURL: fixture.databaseURL,
            writerEvidence: fixture.writerEvidence,
            consumedCutoverCapability: capability,
            sessionGeneration: 1
        )

        XCTAssertEqual(composition.session.mode, .managed)
        XCTAssertTrue(composition.session.capabilities.contains(.read))
        XCTAssertTrue(composition.session.capabilities.contains(.write))
        XCTAssertTrue(
            composition.session.capabilities.contains(.managedCanonicalWrites)
        )
        XCTAssertFalse(composition.session.capabilities.contains(.sync))
        XCTAssertFalse(composition.fuses.cloudEventPublishEnabled)
        XCTAssertFalse(composition.fuses.cloudEventFetchEnabled)
        XCTAssertFalse(composition.fuses.cloudDraftPublishEnabled)

        let mismatchedDatabaseURL = fixture.runRootURL.appendingPathComponent(
            "other.sqlite"
        )
        await XCTAssertThrowsErrorAsync(
            try await JournalManagedComposition.fixtureOnly(
                databaseURL: mismatchedDatabaseURL,
                writerEvidence: fixture.writerEvidence,
                consumedCutoverCapability: capability,
                sessionGeneration: 2
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedCompositionError,
                .cutoverBindingMismatch
            )
        }

        if let repository = composition.session.repository as? SQLiteJournalRepository {
            await repository.close()
        }
    }

    func testShippingAppSourcesDoNotReferenceManagedSQLiteComposition() throws {
        let appRoot = repositoryRoot()
            .appendingPathComponent("Sources/LocalJournalApp", isDirectory: true)
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: appRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )
        var inspected = 0
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(
                source.contains("SQLiteJournalRepository"),
                "Shipping AppModel composition must remain File-authoritative in Phase 5."
            )
            XCTAssertFalse(
                source.contains("JournalManagedComposition"),
                "Fixture-only managed composition must not leak into shipping app sources."
            )
            inspected += 1
        }
        XCTAssertGreaterThan(inspected, 0)
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

private struct ManagedCompositionRepositoryFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-composition-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "fixture-store-\(UUID().uuidString.lowercased())",
            migrationEpoch: String(repeating: "b", count: 64),
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "c", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "d", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func openRepository() async throws -> SQLiteJournalRepository {
        let store = try await JournalManagedStore.open(at: databaseURL)
        return SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func createCommand(
        operation: Int,
        entryID: EntryID,
        day: String,
        title: String,
        body: String
    ) throws -> CreateEntryCommand {
        CreateEntryCommand(
            operationID: operationID(operation),
            entryID: entryID,
            locator: try StorageLocator.current(
                entryID: entryID,
                dateString: day
            ),
            title: title,
            body: body,
            creationMetadata: JournalEntryCreationMetadata(
                createdAt: Date(timeIntervalSince1970: 0.001)
            )
        )
    }

    func snapshot(
        day: String,
        title: String,
        body: String,
        updatedAt: Int64
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: day,
            title: title,
            body: body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: updatedAt,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "93000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "94000000-0000-4000-8000-%012d",
                value
            )
        )!
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func headSetDigest(_ hashes: [String]) -> String {
        var data = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped).map {
            String(format: "%02x", $0)
        }.joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private struct ManagedCompositionCutoverFixture {
    let taskOwnedFactory: JournalTaskOwnedFixtureRunFactory
    let runID: UUID
    let ownerRootURL: URL
    let authorityBaseURL: URL
    let runRootURL: URL
    let legacyRootURL: URL
    let recoveryRootURL: URL
    let databaseURL: URL
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let writerLockURL: URL
    let repositoryLock: JournalRepositoryLock
    let rootID: JournalRootID
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence
    let protectedMirror = ManagedCompositionAuthorityMirror()
    let keychainMirror = ManagedCompositionAuthorityMirror()
    let witnessStore = ManagedCompositionWitnessStore()
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger

    init(label: String) async throws {
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        taskOwnedFactory = factory
        ownerRootURL = factory.taskOwnedIssuerContainerURL
        authorityBaseURL = factory.taskOwnedIssuerRootURL
        let token = try factory.allocateSyntheticRun()
        let layout = token.layout
        runID = layout.runID
        runRootURL = layout.runRootURL
        legacyRootURL = layout.legacyRootURL
        recoveryRootURL = layout.recoveryRootURL
        databaseURL = layout.databaseURL
        manifestURL = layout.manifestURL
        parityReportURL = layout.parityReportURL
        backupURL = layout.backupURL
        try Self.manifestBytes.write(to: manifestURL, options: .atomic)
        try Self.parityBytes.write(to: parityReportURL, options: .atomic)
        try Self.backupBytes.write(to: backupURL, options: .atomic)
        rootID = JournalRootID(
            identityMaterial: "task-owned-composition-\(label)-\(runID.uuidString)"
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "6", count: 64),
            localStoreID: "fixture-store-\(runID.uuidString.lowercased())",
            migrationEpoch: String(repeating: "7", count: 64),
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "8", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "9", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        highWaterLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        await store.close()
        _ = try highWaterLedger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: String(repeating: "a", count: 64),
                accountScopeDigest: String(repeating: "b", count: 64),
                rootFingerprint: String(repeating: "c", count: 64),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
        repositoryLock = try JournalRepositoryLock(
            rootURL: legacyRootURL,
            recoveryRootURL: recoveryRootURL,
            authorityHighWaterLedger: highWaterLedger
        )
        writerLockURL = repositoryLock.lockFileURL
    }

    func capability() async throws -> JournalManagedAuthorityCutoverCapability {
        try await JournalManagedAuthorityCutoverPreflight.issueFixtureCapability(
            for: JournalManagedAuthorityCutoverPreflightEvidence(
                ownership: .taskOwnedFixture,
                runID: runID,
                runRootURL: runRootURL,
                legacyRootURL: legacyRootURL,
                databaseURL: databaseURL,
                rootID: rootID,
                namespaceID: scope.namespaceID,
                localStoreID: scope.localStoreID,
                migrationEpochDigest: scope.migrationEpoch,
                manifestDigest: Self.sha256(Self.manifestBytes),
                lineageDigest: String(repeating: "8", count: 64),
                parityDigest: Self.sha256(Self.parityBytes),
                backupDigest: Self.sha256(Self.backupBytes),
                writerLockDigest: Self.sha256(Self.writerLockBytes),
                writerLockHeld: true,
                unresolvedWorkCount: 0,
                requiredFreeBytes: 16 * 1_024 * 1_024,
                availableFreeBytes: 128 * 1_024 * 1_024,
                cloudEventPublishEnabled: false,
                cloudEventFetchEnabled: false
            ),
            artifacts: JournalManagedAuthorityCutoverArtifactSet(
                manifestURL: manifestURL,
                parityReportURL: parityReportURL,
                backupURL: backupURL,
                writerLockURL: writerLockURL
            ),
            repositoryLock: repositoryLock,
            fixtureRunToken: try reopenedRunToken()
        )
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    func coordinator() -> JournalManagedAuthorityCutoverCoordinator {
        JournalManagedAuthorityCutoverCoordinator(
            rootID: rootID,
            databaseURL: databaseURL,
            highWaterLedger: highWaterLedger,
            witnessStore: witnessStore
        )
    }

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }

    private static let manifestBytes = Data(
        "task-owned-composition-manifest-v1".utf8
    )
    private static let parityBytes = Data(
        "task-owned-composition-parity-v1".utf8
    )
    private static let backupBytes = Data(
        "task-owned-composition-backup-v1".utf8
    )
    private static let writerLockBytes = Data()

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private final class ManagedCompositionAuthorityMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage: Data?

    func load() throws -> Data? {
        lock.withLock { storage }
    }

    func persist(_ data: Data) throws {
        lock.withLock { storage = data }
    }
}

private final class ManagedCompositionWitnessStore:
    JournalManagedAuthorityWitnessStore,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var witness: JournalManagedAuthorityWitness?

    func load() throws -> JournalManagedAuthorityWitness? {
        lock.withLock { witness }
    }

    func persist(_ witness: JournalManagedAuthorityWitness) throws {
        lock.withLock { self.witness = witness }
    }
}

private final class ManagedCompositionRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw ManagedCompositionDatabaseError.open
        }
    }

    deinit {
        close()
    }

    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedCompositionDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ManagedCompositionDatabaseError.query
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func blob(_ sql: String) throws -> Data {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedCompositionDatabaseError.query
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ManagedCompositionDatabaseError.query
        }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    func close() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }
}

private enum ManagedCompositionDatabaseError: Error {
    case open
    case query
}

private func appliedEntry(
    _ result: RepositoryResult<VersionedEntry>
) throws -> VersionedEntry {
    switch result {
    case .applied(_, let value), .alreadyApplied(_, let value):
        return value
    default:
        throw ManagedCompositionAssertionError.unexpectedResult
    }
}

private func appliedLifecycle(
    _ result: RepositoryResult<LifecycleValue>
) throws -> LifecycleValue {
    switch result {
    case .applied(_, let value), .alreadyApplied(_, let value):
        return value
    default:
        throw ManagedCompositionAssertionError.unexpectedResult
    }
}

private func lifecycleEntry(
    _ result: RepositoryResult<LifecycleValue>
) throws -> VersionedEntry {
    guard case .entry(let entry) = try appliedLifecycle(result) else {
        throw ManagedCompositionAssertionError.unexpectedResult
    }
    return entry
}

private func appliedEntries(
    _ result: RepositoryResult<[LifecycleValue]>
) throws -> [LifecycleValue] {
    switch result {
    case .applied(_, let value), .alreadyApplied(_, let value):
        return value
    default:
        throw ManagedCompositionAssertionError.unexpectedResult
    }
}

private func assertRejected<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    code: RepositoryRejection.Code,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let rejection) = result else {
        return XCTFail("Expected repository rejection", file: file, line: line)
    }
    XCTAssertEqual(rejection.code, code, file: file, line: line)
}

private enum ManagedCompositionAssertionError: Error {
    case unexpectedResult
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
