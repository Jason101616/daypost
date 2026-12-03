import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationManagedPortableExportTests: XCTestCase {
    func testManagedProjectionProducesVerifiablePortableExportReceipt() async throws {
        let fixture = try ManagedPortableExportFixture(label: "receipt")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let committed = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(1),
            title: "Receipt title",
            body: "Receipt body",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )

        let outcome = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported(let receipt) = outcome else {
            return XCTFail("Expected an exported portable receipt, got \(outcome)")
        }

        XCTAssertEqual(receipt.namespaceID, fixture.scope.namespaceID)
        XCTAssertEqual(receipt.entryCount, 1)
        XCTAssertEqual(receipt.visibleHeadCount, 1)
        XCTAssertEqual(receipt.manifestDigest.count, 64)
        XCTAssertEqual(receipt.exportDigest.count, 64)
        XCTAssertEqual(receipt.completeHeadSetDigests, [committed.headSetDigest])
        let verified = try await exporter.verify(receipt: receipt)
        XCTAssertTrue(verified)
        await store.close()
    }

    func testPortableExportRoundTripPreservesEntryTimelineTrashAndConflictSemantics() async throws {
        let fixture = try ManagedPortableExportFixture(label: "round-trip")
        defer { fixture.remove() }
        let store = try await fixture.createStore()

        let active = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(1),
            title: "Active entry",
            body: "Active body",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let trash = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(2),
            title: "Trashed entry",
            body: "Trashed body",
            isTrashed: true,
            updatedAtMilliseconds: 20,
            operationOrdinal: 2
        )
        let conflictRoot = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(3),
            title: "Conflict base",
            body: "Base",
            updatedAtMilliseconds: 30,
            operationOrdinal: 3
        )
        let branchA = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(3),
            title: "Conflict branch A",
            body: "Branch A",
            parentEventHashes: [conflictRoot.event.selfHash],
            updatedAtMilliseconds: 40,
            operationOrdinal: 4
        )
        let branchB = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(3),
            title: "Conflict branch B",
            body: "Branch B",
            parentEventHashes: [conflictRoot.event.selfHash],
            completeHeadEventHashes: [
                branchA.event.selfHash,
                fixture.pendingEventHash,
            ],
            conflictState: 1,
            updatedAtMilliseconds: 50,
            operationOrdinal: 5
        )
        let sourceTimeline = try await store.projectionWindow(
            limit: 100
        ).summaries.map(\.entryID)
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )

        let outcome = try await exporter.exportPending(
            observedAtMilliseconds: 60
        )
        guard case .exported(let receipt) = outcome else {
            return XCTFail("Expected an exported portable receipt, got \(outcome)")
        }
        let roundTrip = try await exporter.roundTrip(receipt: receipt)

        XCTAssertEqual(
            roundTrip.activeEntryIDs.sorted(),
            [active.event.entryID.description, branchB.event.entryID.description]
                .sorted()
        )
        XCTAssertEqual(
            roundTrip.trashEntryIDs,
            [trash.event.entryID.description]
        )
        XCTAssertEqual(roundTrip.timelineEntryIDs, sourceTimeline)
        XCTAssertEqual(
            roundTrip.headSnapshotsByEntryID[active.event.entryID.description],
            [active.snapshot]
        )
        XCTAssertEqual(
            roundTrip.headSnapshotsByEntryID[trash.event.entryID.description],
            [trash.snapshot]
        )
        let roundTripConflictSnapshots = roundTrip.headSnapshotsByEntryID[
            branchB.event.entryID.description
        ] ?? []
        XCTAssertEqual(
            Set(roundTripConflictSnapshots.map { $0.title }),
            Set(["Conflict branch A", "Conflict branch B"])
        )
        XCTAssertEqual(
            roundTrip.conflictHeadEventHashesByEntryID[
                branchB.event.entryID.description
            ],
            [branchA.event.selfHash, branchB.event.selfHash].sorted()
        )
        let verified = try await exporter.verify(receipt: receipt)
        XCTAssertTrue(verified)
        await store.close()
    }

    func testExternalExportModificationIsDetectedPreservedAndNeverImportedOverDatabase() async throws {
        let fixture = try ManagedPortableExportFixture(label: "external-edit")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let first = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            title: "Database v1",
            body: "Database body v1",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )
        let initial = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported(let firstReceipt) = initial else {
            return XCTFail("Expected initial export, got \(initial)")
        }
        let markdownURL = try await exporter.markdownURL(
            entryID: entryID.description,
            receipt: firstReceipt
        )
        let externalBytes = Data("Externally edited; preserve exactly".utf8)
        try externalBytes.write(to: markdownURL, options: .atomic)

        let second = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            title: "Database v2",
            body: "Database body v2",
            parentEventHashes: [first.event.selfHash],
            updatedAtMilliseconds: 30,
            operationOrdinal: 2
        )
        let secondOutcome = try await exporter.exportPending(
            observedAtMilliseconds: 40
        )

        guard case .externalChangeDetected = secondOutcome else {
            return XCTFail(
                "Expected external-change rejection, got \(secondOutcome)"
            )
        }
        XCTAssertEqual(try Data(contentsOf: markdownURL), externalBytes)
        let managedBody = try await store.projectionBody(
            entryID: entryID.description
        )
        let managedEvent = try await store.canonicalManagedEvent(
            eventHash: second.event.selfHash
        )
        XCTAssertEqual(managedBody, "Database body v2")
        XCTAssertEqual(managedEvent, second.event)
        await store.close()
    }

    func testExportFailureDoesNotChangeCanonicalSaveOrItsPendingExportEvidence() async throws {
        let fixture = try ManagedPortableExportFixture(label: "failure")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let blockerURL = fixture.rootURL.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockerURL, options: .atomic)
        let invalidDestination = blockerURL.appendingPathComponent(
            "managed-export",
            isDirectory: true
        )
        let committed = try await fixture.commitSnapshot(
            store: store,
            entryID: fixture.entryID(1),
            title: "Canonical save",
            body: "Must survive export failure",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let before = try await store.counts()
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: invalidDestination
        )

        do {
            _ = try await exporter.exportPending(observedAtMilliseconds: 20)
            XCTFail("Expected the invalid export destination to fail")
        } catch {
            // The failure class is export-only; canonical evidence is asserted below.
        }

        let after = try await store.counts()
        let canonicalEvent = try await store.canonicalManagedEvent(
            eventHash: committed.event.selfHash
        )
        let canonicalBody = try await store.projectionBody(
            entryID: committed.event.entryID.description
        )
        XCTAssertEqual(after, before)
        XCTAssertEqual(before.events, 1)
        XCTAssertEqual(before.exportOutboxItems, 1)
        XCTAssertEqual(canonicalEvent, committed.event)
        XCTAssertEqual(canonicalBody, "Must survive export failure")
        await store.close()
    }

    func testPortableExportTimelineOrdinalsRemainContiguousAcrossPagination() async throws {
        let fixture = try ManagedPortableExportFixture(label: "pagination")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        try await fixture.commitBulkSnapshots(store: store, count: 1_001)
        let firstPage = try await store.projectionWindow(limit: 1_000)
            .summaries.map(\.entryID)
        let secondPage = try await store.projectionWindow(limit: 1, offset: 1_000)
            .summaries.map(\.entryID)
        let sourceTimeline = firstPage + secondPage
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )

        let outcome = try await exporter.exportPending(
            observedAtMilliseconds: 2_000
        )
        guard case .exported(let receipt) = outcome,
              let secondPageEnvelope = receipt.files.first(where: {
                  $0.entryIdentity == sourceTimeline[1_000]
                      && $0.kind == .entryEnvelope
              }) else {
            return XCTFail("Expected the first envelope on export page two")
        }
        let data = try Data(
            contentsOf: fixture.exportURL.appendingPathComponent(
                secondPageEnvelope.relativeLocation
            )
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["timelineOrdinal"] as? Int, 1_000)
        await store.close()
    }
}

private struct ManagedPortableExportFixture {
    struct CommittedSnapshot {
        let event: JournalManagedEventV1
        let snapshot: JournalManagedSnapshotV1
        let headSetDigest: String
    }

    let rootURL: URL
    let databaseURL: URL
    let exportURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-portable-export-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        exportURL = rootURL.appendingPathComponent(
            "Managed Journal Export",
            isDirectory: true
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "a", count: 64),
            localStoreID: "portable-export-fixture-\(UUID().uuidString)",
            migrationEpoch: "fixture-epoch",
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "b", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "c", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    var pendingEventHash: String {
        // The fifth operation is the only caller that supplies this placeholder;
        // commitSnapshot replaces it with that operation's canonical event hash.
        String(repeating: "f", count: 64)
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "71000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "72000000-0000-4000-8000-%012d",
                value
            )
        )!
    }

    func commitSnapshot(
        store: JournalManagedStore,
        entryID: EntryID,
        title: String,
        body: String,
        isTrashed: Bool = false,
        parentEventHashes: [String] = [],
        completeHeadEventHashes: [String]? = nil,
        conflictState: Int = 0,
        updatedAtMilliseconds: Int64,
        operationOrdinal: Int
    ) async throws -> CommittedSnapshot {
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: title,
            body: body,
            isStarred: operationOrdinal.isMultiple(of: 2),
            isTrashed: isTrashed,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: updatedAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let operationID = operationID(operationOrdinal)
        let semanticDigest = digest("semantic-\(operationOrdinal)")
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: parentEventHashes.sorted(),
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let requestedHeads = completeHeadEventHashes?.map {
            $0 == pendingEventHash ? event.selfHash : $0
        } ?? [event.selfHash]
        let headSetDigest = managedHeadSetDigest(requestedHeads)
        let canonicalEvent = try event.canonicalJSONData()
        let mutation = JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: parentEventHashes.sorted(),
                    completeHeadSetDigest: headSetDigest,
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    lifecycleState: snapshot.isTrashed ? 1 : 0,
                    conflictState: conflictState,
                    projectionGeneration: Int64(operationOrdinal),
                    exportTargetDigest: digest("managed-export-target")
                ),
            ],
            syncChangeID: "portable-export-operation-\(operationOrdinal)",
            syncLogicalKind: 0,
            syncLogicalDigest: digest("sync-\(operationOrdinal)"),
            createdAtMilliseconds: updatedAtMilliseconds
        )
        let outcome = try await store.applyCanonicalManaged(mutation)
        XCTAssertEqual(outcome, .committed)
        return CommittedSnapshot(
            event: event,
            snapshot: snapshot,
            headSetDigest: headSetDigest
        )
    }

    func commitBulkSnapshots(
        store: JournalManagedStore,
        count: Int
    ) async throws {
        let entryIDs = (1 ... count).map(entryID)
        let operationID = operationID(9_000)
        let semanticDigest = digest("bulk-semantic-\(count)")
        var members: [JournalManagedStoreMutation.Member] = []
        members.reserveCapacity(count)
        for (index, entryID) in entryIDs.enumerated() {
            let snapshot = try JournalManagedSnapshotV1(
                journalDay: "2026-07-22",
                title: "Bulk \(index)",
                body: "Bulk export body \(index)",
                isStarred: false,
                isTrashed: false,
                createdAtMilliseconds: 1,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: Int64(index + 1),
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
            let event = try JournalManagedEventV1.snapshot(
                journalNamespaceID: scope.namespaceID,
                entryID: entryID,
                operationID: operationID,
                semanticCommandDigest: semanticDigest,
                parentEventHashes: [],
                operationEntryIDs: entryIDs,
                writerEvidence: writerEvidence,
                snapshot: snapshot
            )
            let canonical = try event.canonicalJSONData()
            members.append(
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonical,
                    parentHashes: [],
                    completeHeadSetDigest: managedHeadSetDigest([event.selfHash]),
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: Int64(index + 1),
                    exportTargetDigest: digest("bulk-export-target")
                )
            )
        }
        let outcome = try await store.applyCanonicalManaged(
            JournalManagedStoreMutation(
                namespaceID: scope.namespaceID,
                operationID: operationID.uuidString.lowercased(),
                semanticDigest: semanticDigest,
                canonicalManifest: Data("bulk-manifest-\(count)".utf8),
                members: members,
                syncChangeID: "portable-export-bulk-\(count)",
                syncLogicalKind: 0,
                syncLogicalDigest: digest("bulk-sync-\(count)"),
                createdAtMilliseconds: Int64(count + 1)
            )
        )
        XCTAssertEqual(outcome, .committed)
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func managedHeadSetDigest(_ hashes: [String]) -> String {
        var encoded = Data()
        for hash in hashes.sorted() {
            var byteCount = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &byteCount) {
                encoded.append(contentsOf: $0)
            }
            encoded.append(Data(hash.utf8))
        }
        var domainSeparated = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        domainSeparated.append(0)
        domainSeparated.append(encoded)
        return SHA256.hash(data: domainSeparated)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
