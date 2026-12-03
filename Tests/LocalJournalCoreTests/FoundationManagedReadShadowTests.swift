import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedReadShadowTests: XCTestCase {
    func testExactFileAndManagedTimelineEntryTrashAndSearchComparisonIsContentFree() async throws {
        let fixture = try ManagedReadShadowFixture(label: "exact")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = fixture.repository(store: store)
        let active = try fixture.pair(
            index: 1,
            title: "Private active title",
            body: "Private active body shadow-search-token",
            isTrashed: false,
            updatedAtMilliseconds: 2_000
        )
        let trashed = try fixture.pair(
            index: 2,
            title: "Private trashed title",
            body: "Private trashed body",
            isTrashed: true,
            updatedAtMilliseconds: 1_000
        )
        try await fixture.commit(active.managed, index: 1, to: repository)
        try await fixture.commit(trashed.managed, index: 2, to: repository)

        let shadow = JournalManagedReadShadow(store: store)
        let report = try await shadow.evaluate(
            authoritativeFileSnapshot: JournalSnapshot(
                active: [active.file],
                trash: [trashed.file]
            ),
            searchProbes: [
                JournalManagedReadShadowSearchProbe(
                    query: "shadow-search-token",
                    authoritativeMatches: [active.file.id]
                ),
            ],
            operationalState: fixture.operationalState
        )

        XCTAssertTrue(report.isExact)
        XCTAssertTrue(report.isComparisonOnly)
        XCTAssertEqual(report.authority, .fileJournalRepository)
        assertMeasurement(
            report,
            dimension: .timeline,
            sourceCount: 1,
            managedCount: 1,
            mismatchCount: 0
        )
        assertMeasurement(
            report,
            dimension: .entry,
            sourceCount: 2,
            managedCount: 2,
            mismatchCount: 0
        )
        assertMeasurement(
            report,
            dimension: .trash,
            sourceCount: 1,
            managedCount: 1,
            mismatchCount: 0
        )
        assertMeasurement(
            report,
            dimension: .conflict,
            sourceCount: 0,
            managedCount: 0,
            mismatchCount: 0
        )
        assertMeasurement(
            report,
            dimension: .search,
            sourceCount: 1,
            managedCount: 1,
            mismatchCount: 0
        )
        assertContentFree(
            report,
            forbidden: [
                active.file.id.description,
                trashed.file.id.description,
                active.file.entry.title,
                active.file.entry.body,
                trashed.file.entry.title,
                trashed.file.entry.body,
                "shadow-search-token",
            ]
        )
        await repository.close()
    }

    func testMismatchAndConflictReportCountsWithoutLeakingSourceContentOrStableIdentifiers() async throws {
        let fixture = try ManagedReadShadowFixture(label: "mismatch")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = fixture.repository(store: store)
        let managed = try fixture.pair(
            index: 3,
            title: "Managed title",
            body: "Managed body",
            isTrashed: false,
            updatedAtMilliseconds: 3_000
        )
        try await fixture.commit(managed.managed, index: 3, to: repository)
        let source = try fixture.fileEntry(
            index: 3,
            title: "ULTRA-PRIVATE-TITLE",
            body: "ULTRA-PRIVATE-BODY /Users/private/journal.md",
            isTrashed: false,
            updatedAtMilliseconds: 3_000
        )
        let sourceConflict = JournalIssue(
            entryID: source.id,
            kind: .conflictCopyDetected,
            component: .identity
        )

        let report = try await JournalManagedReadShadow(store: store).evaluate(
            authoritativeFileSnapshot: JournalSnapshot(
                active: [source],
                trash: [],
                issues: [sourceConflict]
            ),
            searchProbes: [
                JournalManagedReadShadowSearchProbe(
                    query: "ULTRA-PRIVATE-QUERY",
                    authoritativeMatches: [source.id]
                ),
            ],
            operationalState: fixture.operationalState
        )

        XCTAssertFalse(report.isExact)
        XCTAssertGreaterThan(
            try XCTUnwrap(report.measurement(for: .entry)).mismatchCount,
            0
        )
        assertMeasurement(
            report,
            dimension: .conflict,
            sourceCount: 1,
            managedCount: 0,
            mismatchCount: 1
        )
        assertMeasurement(
            report,
            dimension: .search,
            sourceCount: 1,
            managedCount: 0,
            mismatchCount: 1
        )
        assertContentFree(
            report,
            forbidden: [
                source.id.description,
                "ULTRA-PRIVATE-TITLE",
                "ULTRA-PRIVATE-BODY",
                "ULTRA-PRIVATE-QUERY",
                "/Users/private/journal.md",
            ]
        )
        await repository.close()
    }

    func testDiagnosticShowsModeMigrationLocalSaveAndRemoteProtectionWithoutOptimisticAuthority() async throws {
        let fixture = try ManagedReadShadowFixture(label: "diagnostic")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let report = try await JournalManagedReadShadow(store: store).evaluate(
            authoritativeFileSnapshot: JournalSnapshot(active: [], trash: []),
            searchProbes: [],
            operationalState: JournalManagedReadShadowOperationalState(
                migration: .shadowImportComplete,
                localSave: .fileRepositoryDurable,
                remoteProtection: .notEnabled
            )
        )

        XCTAssertEqual(report.authority, .fileJournalRepository)
        XCTAssertEqual(report.diagnostic.mode, .legacyFilePrimaryManagedReadShadow)
        XCTAssertEqual(report.diagnostic.migration, .shadowImportComplete)
        XCTAssertEqual(report.diagnostic.localSave, .fileRepositoryDurable)
        XCTAssertEqual(report.diagnostic.remoteProtection, .notEnabled)
        XCTAssertTrue(report.isComparisonOnly)
        XCTAssertFalse(JournalManagedReadShadow.allowsManagedWrites)
        XCTAssertEqual(
            JournalManagedReadShadow.productionAuthority,
            .fileJournalRepository
        )
        assertContentFree(report, forbidden: [])
        await store.close()
    }

    func testReadShadowLeavesCanonicalCountsLegacyAuthorityMarkerAndProtectedDraftBytesUnchanged() async throws {
        let fixture = try ManagedReadShadowFixture(label: "read-only")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let repository = fixture.repository(store: store)
        let pair = try fixture.pair(
            index: 4,
            title: "Authority remains files",
            body: "Comparison cannot save this body",
            isTrashed: false,
            updatedAtMilliseconds: 4_000
        )
        try await fixture.commit(pair.managed, index: 4, to: repository)

        let legacyMarkerURL = fixture.rootURL.appendingPathComponent(
            "legacy-file-authority.marker"
        )
        let legacyMarker = Data("FILE-JOURNAL-REPOSITORY-IS-AUTHORITY".utf8)
        try legacyMarker.write(to: legacyMarkerURL, options: .atomic)
        let draftURL = fixture.rootURL.appendingPathComponent("first-install-drafts.json")
        let draftStore = JournalFirstInstallDraftStore(url: draftURL)
        let draft = JournalFirstInstallDraftRecord(
            entryID: pair.file.id,
            generation: 9,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "Protected draft title",
            body: "Protected draft body must survive comparison"
        )
        XCTAssertEqual(try draftStore.save(draft), .saved)

        let countsBefore = try await store.counts()
        let markerBefore = try Data(contentsOf: legacyMarkerURL)
        let draftBytesBefore = try Data(contentsOf: draftURL)
        let draftRecordsBefore = try draftStore.loadAll()

        let report = try await JournalManagedReadShadow(store: store).evaluate(
            authoritativeFileSnapshot: JournalSnapshot(
                active: [pair.file],
                trash: []
            ),
            searchProbes: [],
            operationalState: fixture.operationalState
        )

        XCTAssertTrue(report.isComparisonOnly)
        XCTAssertEqual(report.authority, .fileJournalRepository)
        let countsAfter = try await store.counts()
        XCTAssertEqual(countsAfter, countsBefore)
        XCTAssertEqual(try Data(contentsOf: legacyMarkerURL), markerBefore)
        XCTAssertEqual(try Data(contentsOf: draftURL), draftBytesBefore)
        XCTAssertEqual(try draftStore.loadAll(), draftRecordsBefore)
        XCTAssertEqual(try draftStore.loadAll(), [draft])
        await repository.close()
    }

    private func assertMeasurement(
        _ report: JournalManagedReadShadowReport,
        dimension: JournalManagedReadShadowDimension,
        sourceCount: Int,
        managedCount: Int,
        mismatchCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let measurement = report.measurement(for: dimension) else {
            XCTFail("Missing \(dimension) measurement", file: file, line: line)
            return
        }
        XCTAssertEqual(measurement.sourceCount, sourceCount, file: file, line: line)
        XCTAssertEqual(measurement.managedCount, managedCount, file: file, line: line)
        XCTAssertEqual(measurement.mismatchCount, mismatchCount, file: file, line: line)
    }

    private func assertContentFree(
        _ report: JournalManagedReadShadowReport,
        forbidden: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let encoded = try? JSONEncoder().encode(report),
              let text = String(data: encoded, encoding: .utf8) else {
            XCTFail("Read-shadow report must be canonically encodable", file: file, line: line)
            return
        }
        for value in forbidden where !value.isEmpty {
            XCTAssertFalse(text.contains(value), "Leaked: \(value)", file: file, line: line)
        }
        for forbiddenKey in [
            "entryID", "operationID", "eventHash", "recordName", "query",
            "title", "body", "path", "filename", "bookmark", "accountIdentifier",
        ] {
            XCTAssertFalse(
                text.contains("\"\(forbiddenKey)\""),
                "Diagnostic report exposes forbidden key \(forbiddenKey)",
                file: file,
                line: line
            )
        }
    }
}

private struct ManagedReadShadowPair {
    let file: VersionedEntry
    let managed: JournalManagedSnapshotV1
}

private struct ManagedReadShadowFixture {
    let rootURL: URL
    let databaseURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    var operationalState: JournalManagedReadShadowOperationalState {
        JournalManagedReadShadowOperationalState(
            migration: .shadowImportComplete,
            localSave: .fileRepositoryDurable,
            remoteProtection: .notEnabled
        )
    }

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-read-shadow-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "4", count: 64),
            localStoreID: "read-shadow-\(UUID().uuidString)",
            migrationEpoch: String(repeating: "5", count: 64),
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "6", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "7", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func repository(store: JournalManagedStore) -> SQLiteJournalRepository {
        SQLiteJournalRepository(store: store, writerEvidence: writerEvidence)
    }

    func pair(
        index: Int,
        title: String,
        body: String,
        isTrashed: Bool,
        updatedAtMilliseconds: Int64
    ) throws -> ManagedReadShadowPair {
        ManagedReadShadowPair(
            file: try fileEntry(
                index: index,
                title: title,
                body: body,
                isTrashed: isTrashed,
                updatedAtMilliseconds: updatedAtMilliseconds
            ),
            managed: try JournalManagedSnapshotV1(
                journalDay: "2026-07-22",
                title: title,
                body: body,
                isStarred: false,
                isTrashed: isTrashed,
                createdAtMilliseconds: nil,
                createdAtProvenance: .unknown,
                updatedAtMilliseconds: updatedAtMilliseconds,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
        )
    }

    func fileEntry(
        index: Int,
        title: String,
        body: String,
        isTrashed: Bool,
        updatedAtMilliseconds: Int64
    ) throws -> VersionedEntry {
        let entryID = self.entryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let pairDigest = digest("file-pair-\(index)-\(title)-\(body)")
        let revision = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: pairDigest
        )
        let sidecar = JournalSidecar(
            entryID: entryID.description,
            date: "2026-07-22",
            title: title,
            isStarred: false,
            isTrashed: isTrashed,
            updatedAt: Date(
                timeIntervalSince1970: Double(updatedAtMilliseconds) / 1_000
            )
        )
        return VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
                body: body,
                sidecar: sidecar,
                entryID: entryID.description
            ),
            revision: revision,
            locator: locator
        )
    }

    func commit(
        _ snapshot: JournalManagedSnapshotV1,
        index: Int,
        to repository: SQLiteJournalRepository
    ) async throws {
        let outcome = try await repository.commit(
            SQLiteManagedRepositoryCommand(
                namespaceID: scope.namespaceID,
                operationID: operationID(index),
                semanticCommandDigest: digest("semantic-\(index)"),
                changes: [
                    .snapshot(
                        entryID: entryID(index),
                        expectedRevision: nil,
                        snapshot: snapshot
                    ),
                ],
                createdAtMilliseconds: Int64(index)
            )
        )
        XCTAssertEqual(outcome.outcome, .committed)
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "71000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "72000000-0000-4000-8000-%012d", value))!
    }

    func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}
