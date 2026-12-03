import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacySupplementalManifestTests: XCTestCase {
    func testCompletedLedgerRejectsRetryThatOmitsPreviouslyCommittedSupplementalSet() async throws {
        let fixture = try SupplementalManifestFixture(label: "omitted-set")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 1)
        let store = try await fixture.createStore()

        let committed = try await store.applyLegacyImportBatch(
            fixture.batch(
                prepared,
                deviceMediaBindings: [prepared.deviceMediaBinding],
                draftGenerations: [prepared.draftGeneration]
            )
        )
        XCTAssertEqual(committed, .committed(searchIndexed: true))

        do {
            _ = try await store.applyLegacyImportBatch(fixture.batch(prepared))
            XCTFail(
                "A complete migration ledger must bind the full supplemental manifest; "
                    + "an empty retry cannot silently shrink it"
            )
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        await store.close()
    }

    func testFixedPointRejectsDeletedDeviceMediaBindingWhenRetryTruncatesManifest() async throws {
        let fixture = try SupplementalManifestFixture(label: "deleted-binding")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 2)
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(
            fixture.batch(
                prepared,
                deviceMediaBindings: [prepared.deviceMediaBinding],
                draftGenerations: [prepared.draftGeneration]
            )
        )
        try fixture.executeFault(
            "DELETE FROM device_media_bindings"
        )

        do {
            _ = try await store.applyLegacyImportBatch(
                fixture.batch(
                    prepared,
                    draftGenerations: [prepared.draftGeneration]
                )
            )
            XCTFail(
                "Deleting a committed device-media row must change the bound count/digest "
                    + "even when the retry omits that row"
            )
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        await store.close()
    }

    func testFixedPointRejectsTamperedDeviceMediaDigestWhenRetryOmitsBinding() async throws {
        let fixture = try SupplementalManifestFixture(label: "tampered-binding")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 3)
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(
            fixture.batch(
                prepared,
                deviceMediaBindings: [prepared.deviceMediaBinding],
                draftGenerations: [prepared.draftGeneration]
            )
        )
        try fixture.executeFault(
            "UPDATE device_media_bindings "
                + "SET protected_local_payload = X'74616d70657265642d6279746573'"
        )

        do {
            _ = try await store.applyLegacyImportBatch(
                fixture.batch(
                    prepared,
                    draftGenerations: [prepared.draftGeneration]
                )
            )
            XCTFail(
                "Changing protected device-media bytes must change the bound manifest digest "
                    + "even when the retry omits that row"
            )
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        await store.close()
    }

    func testFixedPointRejectsTamperedDraftBaseBindingWhenRetryOmitsDraft() async throws {
        let fixture = try SupplementalManifestFixture(label: "tampered-draft")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 4)
        let store = try await fixture.createStore()

        _ = try await store.applyLegacyImportBatch(
            fixture.batch(
                prepared,
                deviceMediaBindings: [prepared.deviceMediaBinding],
                draftGenerations: [prepared.draftGeneration]
            )
        )
        try fixture.executeFault(
            "UPDATE protected_draft_generations "
                + "SET base_head_set_digest = '"
                + String(repeating: "f", count: 64)
                + "'"
        )

        do {
            _ = try await store.applyLegacyImportBatch(
                fixture.batch(
                    prepared,
                    deviceMediaBindings: [prepared.deviceMediaBinding]
                )
            )
            XCTFail(
                "Changing a committed draft base binding must change the bound draft digest "
                    + "even when the retry omits that draft"
            )
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        await store.close()
    }
}

private struct SupplementalManifestPreparedImport {
    let result: JournalLegacyShadowImportBatchResult
    let deviceMediaBinding: JournalManagedLegacyDeviceMediaBinding
    let draftGeneration: JournalManagedLegacyDraftGeneration
}

private struct SupplementalManifestFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "6", count: 64)
    let migrationEpochDigest = String(repeating: "7", count: 64)
    let migrationSeedDigest = String(repeating: "8", count: 64)
    let validatedInventorySourceFingerprint = String(repeating: "e", count: 64)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-supplemental-manifest-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "store-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_500_000
            )
        )
    }

    func preparedImport(index: Int) throws -> SupplementalManifestPreparedImport {
        let artifact = try self.artifact(index: index)
        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: [artifact],
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-supplemental-manifest"
        ).importBatch(
            handoff: handoff,
            artifacts: [artifact],
            ledger: nil,
            maximumArtifactCount: 1
        )
        let event = try XCTUnwrap(result.importedEvents.first)
        guard case .snapshot(let snapshot) = event.payload else {
            throw SupplementalManifestFixtureError.unexpectedPayload
        }
        let portableMediaID = try XCTUnwrap(
            snapshot.portableMediaReferences.first
        ).portableMediaID
        let draft = JournalFirstInstallDraftRecord(
            entryID: event.entryID,
            generation: 7,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "Task-owned protected draft",
            body: "Supplemental manifest fixture body \(index)",
            updatedAt: Date(timeIntervalSince1970: 1_750_500_100 + Double(index))
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        return SupplementalManifestPreparedImport(
            result: result,
            deviceMediaBinding: JournalManagedLegacyDeviceMediaBinding(
                portableMediaID: portableMediaID,
                bindingKind: 0,
                protectedLocalPayload: Data(
                    "task-owned-binding-\(index)".utf8
                ),
                bindingState: 1,
                updatedAtMilliseconds: 1_750_500_100 + Int64(index)
            ),
            draftGeneration: JournalManagedLegacyDraftGeneration(
                kind: .firstInstall,
                canonicalPayload: try encoder.encode(draft),
                baseDisposition: .visibleRoot,
                baseSourceDigest: event.legacySourceDigest,
                createdAtMilliseconds: 1_750_500_100 + Int64(index),
                updatedAtMilliseconds: 1_750_500_100 + Int64(index)
            )
        )
    }

    func batch(
        _ prepared: SupplementalManifestPreparedImport,
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        draftGenerations: [JournalManagedLegacyDraftGeneration] = []
    ) -> JournalManagedLegacyImportBatch {
        JournalManagedLegacyImportBatch(
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            validatedInventorySourceFingerprint:
                validatedInventorySourceFingerprint,
            importHandoff: prepared.result.importHandoff,
            result: prepared.result,
            observedAtMilliseconds: 1_750_500_200,
            deviceMediaBindings: deviceMediaBindings,
            draftGenerations: draftGenerations
        )
    }

    func executeFault(_ sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE,
            nil
        ) == SQLITE_OK, let database else {
            throw SupplementalManifestFixtureError.cannotOpenDatabase
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5_000)
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw SupplementalManifestFixtureError.cannotInjectFault
        }
    }

    private func artifact(index: Int) throws -> JournalLegacyShadowImportArtifact {
        let suffix = String(format: "%012d", index)
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: "76000000-0000-4000-8000-\(suffix)"
            )!
        )
        let day = "2026-07-22"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: day
        )
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: day,
            title: "Supplemental manifest \(index)",
            mediaRefs: [
                MediaRef(
                    schemaVersion: 3,
                    globalKey: "task-global-\(index)",
                    localIdentifier: "task-local-\(index)",
                    originDeviceID: "task-device",
                    mediaType: .photo,
                    filename: "task-\(index).jpg",
                    pixelWidth: 100,
                    pixelHeight: 100
                ),
            ],
            updatedAt: Date(
                timeIntervalSince1970: 1_750_500_000 + Double(index)
            )
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let versioned = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try XCTUnwrap(DateFormatting.day(from: day)),
                body: "Supplemental manifest entry body \(index)",
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(repeating: "9", count: 64)
            ),
            locator: locator
        )
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: versioned,
            canonicalSidecarJSON: sidecarBytes
        )
        return JournalLegacyShadowImportArtifact(
            sourceKind: .branchHead,
            event: event,
            canonicalLegacyEventBytes: try event.canonicalJSONData(),
            canonicalSidecarBytes: sidecarBytes,
            migrationRole: .visibleRoot,
            pairState: .complete,
            operationState: .complete,
            materializationState: .materialized
        )
    }
}

private enum SupplementalManifestFixtureError: Error {
    case unexpectedPayload
    case cannotOpenDatabase
    case cannotInjectFault
}
