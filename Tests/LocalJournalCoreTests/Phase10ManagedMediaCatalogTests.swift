import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class Phase10ManagedMediaCatalogTests: XCTestCase {
    func testContentAddressedBlobDeduplicatesAcrossUniqueBindings() throws {
        var catalog = try makeCatalog()
        let blob = try identity("1", byteCount: 4_096)

        XCTAssertEqual(
            try catalog.bind(
                entryID: entryID(1),
                portableMediaID: portableID("a"),
                to: blob
            ),
            .inserted
        )
        XCTAssertEqual(
            try catalog.bind(
                entryID: entryID(2),
                portableMediaID: portableID("b"),
                to: blob
            ),
            .inserted
        )
        XCTAssertEqual(
            try catalog.bind(
                entryID: entryID(1),
                portableMediaID: portableID("a"),
                to: blob
            ),
            .alreadyBound
        )

        XCTAssertEqual(catalog.blobCount, 1)
        XCTAssertEqual(try catalog.referenceCount(for: blob), 2)
    }

    func testPortableReferenceCannotBeRemappedToDifferentContent() throws {
        var catalog = try makeCatalog()
        let portable = portableID("a")
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portable,
            to: try identity("1", byteCount: 10)
        )

        XCTAssertThrowsError(
            try catalog.bind(
                entryID: entryID(2),
                portableMediaID: portable,
                to: try identity("2", byteCount: 10)
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .portableReferenceConflict
            )
        }
        XCTAssertEqual(catalog.blobCount, 1)
    }

    func testUnbindDecrementsExactlyAndNeverDeletesCatalogBlob() throws {
        var catalog = try makeCatalog()
        let blob = try identity("1", byteCount: 20)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.bind(
            entryID: entryID(2),
            portableMediaID: portableID("b"),
            to: blob
        )

        XCTAssertEqual(
            catalog.unbind(
                entryID: entryID(1),
                portableMediaID: portableID("a")
            ),
            .removed
        )
        XCTAssertEqual(try catalog.referenceCount(for: blob), 1)
        XCTAssertEqual(
            catalog.unbind(
                entryID: entryID(1),
                portableMediaID: portableID("a")
            ),
            .notFound
        )
        XCTAssertEqual(
            catalog.unbind(
                entryID: entryID(2),
                portableMediaID: portableID("b")
            ),
            .removed
        )

        XCTAssertEqual(try catalog.referenceCount(for: blob), 0)
        XCTAssertEqual(catalog.blobCount, 1)
    }

    func testTextRecoverabilityRemainsIndependentFromMediaQuotaAndBackpressure() throws {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 30)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        try catalog.setTextRecoverability(.acknowledged, fence: fence)
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )

        try catalog.setTransferBlock(
            .quotaExceeded,
            for: blob,
            fence: fence
        )
        XCTAssertEqual(
            try catalog.recoverability(for: blob),
            JournalManagedMediaRecoverabilityStatus(
                text: .acknowledged,
                media: .blocked(
                    reason: .quotaExceeded,
                    acknowledgedComponentCount: 0,
                    requiredComponentCount: 3
                )
            )
        )
        XCTAssertEqual(
            try catalog.beginTransfer(
                of: blob,
                requiredComponents: componentSet,
                attemptDigest: digest("7"),
                fence: fence
            ),
            .resumed
        )
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .blocked(
                reason: .quotaExceeded,
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            ),
            "An idempotent retry cannot silently bypass the quota fuse."
        )

        try catalog.setTransferBlock(.backpressure, for: blob, fence: fence)
        XCTAssertEqual(
            try catalog.recoverability(for: blob).text,
            .acknowledged
        )
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .blocked(
                reason: .backpressure,
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            )
        )
    }

    func testMediaBecomesRecoverableOnlyAfterExactCompleteComponentACK() throws {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 40)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )

        XCTAssertEqual(
            try catalog.acknowledge(
                componentSet[0],
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            ),
            .recorded
        )
        XCTAssertEqual(
            try catalog.acknowledge(
                componentSet[0],
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            ),
            .alreadyRecorded
        )
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .pending(
                acknowledgedComponentCount: 1,
                requiredComponentCount: 3
            )
        )
        XCTAssertEqual(
            try catalog.acknowledge(
                componentSet[1],
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            ),
            .recorded
        )
        XCTAssertEqual(
            try catalog.acknowledge(
                componentSet[2],
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            ),
            .complete
        )
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .acknowledged(componentCount: 3)
        )
    }

    func testUnknownComponentCannotProduceFalseCompleteACK() throws {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 50)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )

        XCTAssertThrowsError(
            try catalog.acknowledge(
                component(.asset, "f"),
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .componentMismatch
            )
        }
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .pending(
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            )
        )
    }

    func testNewAttemptCannotShrinkPersistedRequiredComponentClosureOrReachACKAndGC()
        throws
    {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 51)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )
        _ = try catalog.acknowledge(
            componentSet[0],
            of: blob,
            attemptDigest: digest("7"),
            fence: fence
        )

        XCTAssertThrowsError(
            try catalog.beginTransfer(
                of: blob,
                requiredComponents: [componentSet[0]],
                attemptDigest: digest("6"),
                fence: fence
            ),
            "A retry attempt cannot redefine the immutable component closure for the same content identity."
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .requiredComponentClosureMismatch
            )
        }
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .pending(
                acknowledgedComponentCount: 1,
                requiredComponentCount: 3
            )
        )
        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: gcEvidence(blob: blob, fence: fence)
            ),
            .ineligible([
                .referenced,
                .componentAcknowledgementIncomplete,
            ])
        )
    }

    func testAccountAndGenerationFenceRejectStaleACKAndClearRemoteClaims() throws {
        var catalog = try makeCatalog()
        let oldFence = catalog.currentFence
        let blob = try identity("1", byteCount: 60)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: oldFence
        )
        _ = try catalog.acknowledge(
            componentSet[0],
            of: blob,
            attemptDigest: digest("7"),
            fence: oldFence
        )

        let newFence = try JournalManagedMediaAccountFence(
            accountScopeDigest: digest("9"),
            generation: 2
        )
        try catalog.advanceFence(to: newFence)

        XCTAssertThrowsError(
            try catalog.acknowledge(
                componentSet[1],
                of: blob,
                attemptDigest: digest("7"),
                fence: oldFence
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .accountFenceMismatch
            )
        }
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .blocked(
                reason: .accountFenceChanged,
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            )
        )
        XCTAssertEqual(try catalog.referenceCount(for: blob), 1)
    }

    func testAccountSwitchCannotRestartOldBlobWithoutExplicitScopedAdoptionCapability()
        throws
    {
        var catalog = try makeCatalog()
        let oldFence = catalog.currentFence
        let blob = try identity("1", byteCount: 61)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: oldFence
        )
        _ = try catalog.acknowledge(
            componentSet[0],
            of: blob,
            attemptDigest: digest("7"),
            fence: oldFence
        )

        let newFence = try JournalManagedMediaAccountFence(
            accountScopeDigest: digest("9"),
            generation: 2
        )
        try catalog.advanceFence(to: newFence)

        XCTAssertThrowsError(
            try catalog.beginTransfer(
                of: blob,
                requiredComponents: componentSet,
                attemptDigest: digest("6"),
                fence: newFence
            ),
            "An account change must remain detached until an exact verifier-issued adoption capability is consumed."
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .accountAdoptionRequired
            )
        }
        XCTAssertEqual(
            try catalog.recoverability(for: blob).media,
            .blocked(
                reason: .accountFenceChanged,
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            )
        )

        var reopened = try JournalManagedMediaCatalog(
            canonicalStateData: catalog.canonicalStateData()
        )
        XCTAssertEqual(
            try reopened.recoverability(for: blob).media,
            .blocked(
                reason: .accountFenceChanged,
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            ),
            "The cross-account barrier must survive canonical persistence."
        )

        let challenge = try reopened.accountAdoptionChallenge(for: blob)
        let exactEvidence = try adoptionEvidence(
            oldFence: oldFence,
            newFence: newFence,
            blob: blob,
            manifest: componentSet[0]
        )
        let mismatchedEvidence = [
            try adoptionEvidence(
                namespaceDigest: digest("f"),
                oldFence: oldFence,
                newFence: newFence,
                blob: blob,
                manifest: componentSet[0]
            ),
            try adoptionEvidence(
                oldFence: JournalManagedMediaAccountFence(
                    accountScopeDigest: oldFence.accountScopeDigest,
                    generation: oldFence.generation + 1
                ),
                newFence: newFence,
                blob: blob,
                manifest: componentSet[0]
            ),
            try adoptionEvidence(
                oldFence: oldFence,
                newFence: JournalManagedMediaAccountFence(
                    accountScopeDigest: digest("e"),
                    generation: newFence.generation
                ),
                blob: blob,
                manifest: componentSet[0]
            ),
            try adoptionEvidence(
                oldFence: oldFence,
                newFence: newFence,
                blob: identity("d", byteCount: blob.byteCount),
                manifest: componentSet[0]
            ),
            try adoptionEvidence(
                oldFence: oldFence,
                newFence: newFence,
                blob: blob,
                manifest: component(.manifest, "c")
            ),
        ]
        for evidence in mismatchedEvidence {
            XCTAssertThrowsError(
                try JournalManagedMediaAccountAdoptionVerifier
                    .issueFixtureCapability(
                        challenge: challenge,
                        evidence: evidence
                    )
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaCatalogError,
                    .accountAdoptionEvidenceMismatch
                )
            }
        }

        let capability = try JournalManagedMediaAccountAdoptionVerifier
            .issueFixtureCapability(
                challenge: challenge,
                evidence: exactEvidence
            )
        assertNotEncodable(capability)
        try reopened.adoptAccountScope(for: blob, using: capability)
        XCTAssertThrowsError(
            try reopened.adoptAccountScope(for: blob, using: capability)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .accountAdoptionCapabilityConsumed
            )
        }
        XCTAssertEqual(
            try reopened.beginTransfer(
                of: blob,
                requiredComponents: componentSet,
                attemptDigest: digest("6"),
                fence: newFence
            ),
            .started
        )
        XCTAssertEqual(
            try reopened.recoverability(for: blob).media,
            .pending(
                acknowledgedComponentCount: 0,
                requiredComponentCount: 3
            )
        )
    }

    func testFenceMustAdvanceMonotonicallyWithinOneAccount() throws {
        var catalog = try makeCatalog()
        let sameFence = catalog.currentFence

        XCTAssertThrowsError(try catalog.advanceFence(to: sameFence)) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .nonAdvancingFence
            )
        }
        XCTAssertThrowsError(
            try catalog.advanceFence(
                to: try JournalManagedMediaAccountFence(
                    accountScopeDigest: sameFence.accountScopeDigest,
                    generation: 0
                )
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .invalidFence
            )
        }
    }

    func testCanonicalStateRoundTripPreservesPartialACKBlockAndRefcounts() throws {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 70)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.bind(
            entryID: entryID(2),
            portableMediaID: portableID("b"),
            to: blob
        )
        try catalog.setTextRecoverability(.acknowledged, fence: fence)
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )
        _ = try catalog.acknowledge(
            componentSet[0],
            of: blob,
            attemptDigest: digest("7"),
            fence: fence
        )
        try catalog.setTransferBlock(.backpressure, for: blob, fence: fence)

        let bytes = try catalog.canonicalStateData()
        let reopened = try JournalManagedMediaCatalog(
            canonicalStateData: bytes
        )

        XCTAssertEqual(try reopened.canonicalStateData(), bytes)
        XCTAssertEqual(try reopened.referenceCount(for: blob), 2)
        XCTAssertEqual(
            try reopened.recoverability(for: blob),
            JournalManagedMediaRecoverabilityStatus(
                text: .acknowledged,
                media: .blocked(
                    reason: .backpressure,
                    acknowledgedComponentCount: 1,
                    requiredComponentCount: 3
                )
            )
        )
    }

    func testHundredThousandDurableReferencesRemainPagedBoundedAndRestartConsistent()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-Phase10-100k-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("media-references.sqlite")
        let referenceTotal = 100_000
        let entryTotal = 10_000
        let blobTotal = 1_000
        let insertBatchSize = 512
        let pageLimit = 256
        let startedAt = Date()

        var catalog: JournalManagedMediaReferenceCatalog? =
            try JournalManagedMediaReferenceCatalog(
                databaseURL: databaseURL,
                namespaceDigest: digest("7")
            )
        var batch: [JournalManagedMediaReference] = []
        batch.reserveCapacity(insertBatchSize)
        for ordinal in 0..<referenceTotal {
            batch.append(
                try JournalManagedMediaReference(
                    entryID: entryID((ordinal % entryTotal) + 1),
                    portableMediaID: JournalPortableMediaID(
                        rawValue: fixedDigest(ordinal + 1)
                    ),
                    blobIdentity: JournalManagedMediaBlobIdentity(
                        sha256: fixedDigest((ordinal % blobTotal) + 1),
                        byteCount: Int64(((ordinal % blobTotal) + 1) * 1_024)
                    )
                )
            )
            if batch.count == insertBatchSize {
                try catalog?.insert(batch)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty {
            try catalog?.insert(batch)
            batch.removeAll(keepingCapacity: true)
        }
        XCTAssertTrue(batch.isEmpty)
        XCTAssertEqual(try catalog?.totalReferenceCount(), referenceTotal)

        var cursor: JournalManagedMediaReferenceCursor?
        var pagedCount = 0
        repeat {
            let page = try XCTUnwrap(
                try catalog?.page(after: cursor, limit: pageLimit)
            )
            XCTAssertLessThanOrEqual(page.references.count, pageLimit)
            pagedCount += page.references.count
            cursor = page.nextCursor
        } while cursor != nil
        XCTAssertEqual(pagedCount, referenceTotal)

        for ordinal in [0, 999, 49_999, 99_999] {
            let found = try catalog?.reference(
                entryID: entryID((ordinal % entryTotal) + 1),
                portableMediaID: JournalPortableMediaID(
                    rawValue: fixedDigest(ordinal + 1)
                )
            )
            XCTAssertEqual(
                found?.blobIdentity,
                try JournalManagedMediaBlobIdentity(
                    sha256: fixedDigest((ordinal % blobTotal) + 1),
                    byteCount: Int64(((ordinal % blobTotal) + 1) * 1_024)
                )
            )
        }
        for blobOrdinal in [1, 500, 1_000] {
            XCTAssertEqual(
                try catalog?.referenceCount(
                    for: JournalManagedMediaBlobIdentity(
                        sha256: fixedDigest(blobOrdinal),
                        byteCount: Int64(blobOrdinal * 1_024)
                    )
                ),
                referenceTotal / blobTotal
            )
        }

        let firstRunMetrics = try XCTUnwrap(catalog?.metrics)
        XCTAssertEqual(firstRunMetrics.maximumPageSize, pageLimit)
        XCTAssertLessThanOrEqual(
            firstRunMetrics.peakMaterializedReferenceCount,
            pageLimit
        )
        XCTAssertEqual(firstRunMetrics.cachedReferenceCount, 0)
        XCTAssertEqual(firstRunMetrics.maximumCachedReferenceCount, 0)
        catalog = nil

        let reopened = try JournalManagedMediaReferenceCatalog(
            databaseURL: databaseURL,
            namespaceDigest: digest("7")
        )
        XCTAssertEqual(try reopened.totalReferenceCount(), referenceTotal)
        XCTAssertEqual(
            try reopened.referenceCount(
                for: JournalManagedMediaBlobIdentity(
                    sha256: fixedDigest(500),
                    byteCount: 500 * 1_024
                )
            ),
            referenceTotal / blobTotal
        )
        let firstPageAfterRestart = try reopened.page(
            after: nil,
            limit: pageLimit
        )
        XCTAssertEqual(firstPageAfterRestart.references.count, pageLimit)
        XCTAssertEqual(reopened.metrics.cachedReferenceCount, 0)

        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(
            elapsed,
            60,
            "100k durable reference gate elapsed \(elapsed) seconds"
        )
    }

    func testPreexistingSchemaEmptyFileCannotBeClaimedAsNewCatalog() throws {
        try withTaskOwnedReferenceDatabase { databaseURL in
            try Data().write(to: databaseURL)
            let before = try Data(contentsOf: databaseURL)

            XCTAssertThrowsError(
                try JournalManagedMediaReferenceCatalog(
                    databaseURL: databaseURL,
                    namespaceDigest: digest("7")
                )
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaReferenceCatalogError,
                    .invalidSchema
                )
            }
            XCTAssertEqual(try Data(contentsOf: databaseURL), before)
        }
    }

    func testExistingReferencesWithoutScopeCannotBeClaimedByAnyNamespace()
        throws
    {
        try withTaskOwnedReferenceDatabase { databaseURL in
            try executeReferenceSQL(
                databaseURL,
                sql: """
                CREATE TABLE managed_media_references (
                    entry_id TEXT NOT NULL,
                    portable_media_id TEXT NOT NULL,
                    blob_digest TEXT NOT NULL,
                    blob_byte_count INTEGER NOT NULL CHECK(blob_byte_count >= 0),
                    PRIMARY KEY(entry_id, portable_media_id)
                ) WITHOUT ROWID, STRICT;
                INSERT INTO managed_media_references VALUES(
                    '\(entryID(1).description)',
                    '\(fixedDigest(1))',
                    '\(fixedDigest(2))',
                    1024
                );
                """
            )
            let before = try referenceDatabaseSnapshot(databaseURL)

            XCTAssertThrowsError(
                try JournalManagedMediaReferenceCatalog(
                    databaseURL: databaseURL,
                    namespaceDigest: digest("7")
                )
            )
            XCTAssertEqual(
                try referenceDatabaseSnapshot(databaseURL),
                before,
                "a pre-existing unscoped database must remain byte/schema neutral"
            )
        }
    }

    func testWrongNamespaceOrVersionRejectsBeforeAnySchemaMutation()
        throws
    {
        for scenario in [(version: Int64(1), namespace: digest("8")),
                         (version: Int64(99), namespace: digest("7"))] {
            try withTaskOwnedReferenceDatabase { databaseURL in
                try createReferenceDatabaseSkeleton(
                    databaseURL,
                    schemaVersion: scenario.version,
                    namespaceDigest: scenario.namespace,
                    referencesDefinition: canonicalReferenceTableSQL,
                    includeBlobIndex: false
                )
                let before = try referenceDatabaseSnapshot(databaseURL)

                XCTAssertThrowsError(
                    try JournalManagedMediaReferenceCatalog(
                        databaseURL: databaseURL,
                        namespaceDigest: digest("7")
                    )
                )
                XCTAssertEqual(
                    try referenceDatabaseSnapshot(databaseURL),
                    before,
                    "rejection must happen before tables, indexes, or rows change"
                )
            }
        }
    }

    func testDriftedPrimaryKeyIndexChecksOrTriggerFailsClosedBeforeMutation()
        throws
    {
        try withTaskOwnedReferenceDatabase { databaseURL in
            try createReferenceDatabaseSkeleton(
                databaseURL,
                schemaVersion: 1,
                namespaceDigest: digest("7"),
                referencesDefinition: """
                CREATE TABLE managed_media_references (
                    entry_id TEXT NOT NULL,
                    portable_media_id TEXT NOT NULL,
                    blob_digest TEXT NOT NULL,
                    blob_byte_count INTEGER NOT NULL
                ) STRICT
                """,
                includeBlobIndex: true
            )
            try executeReferenceSQL(
                databaseURL,
                sql: """
                CREATE TABLE trigger_sink(value TEXT NOT NULL) STRICT;
                CREATE TRIGGER managed_media_reference_side_effect
                AFTER INSERT ON managed_media_references
                BEGIN
                    INSERT INTO trigger_sink(value) VALUES(new.entry_id);
                END;
                """
            )
            let before = try referenceDatabaseSnapshot(databaseURL)

            XCTAssertThrowsError(
                try JournalManagedMediaReferenceCatalog(
                    databaseURL: databaseURL,
                    namespaceDigest: digest("7")
                )
            )
            XCTAssertEqual(try referenceDatabaseSnapshot(databaseURL), before)
        }
    }

    func testForeignCatalogCursorIsRejectedBeforeQuery() throws {
        try withTaskOwnedReferenceDatabase { firstURL in
            try withTaskOwnedReferenceDatabase { secondURL in
                let first = try JournalManagedMediaReferenceCatalog(
                    databaseURL: firstURL,
                    namespaceDigest: digest("7")
                )
                let second = try JournalManagedMediaReferenceCatalog(
                    databaseURL: secondURL,
                    namespaceDigest: digest("8")
                )
                try first.insert([
                    try reference(ordinal: 1),
                    try reference(ordinal: 2),
                ])
                try second.insert([try reference(ordinal: 3)])
                let foreignCursor = try XCTUnwrap(
                    first.page(after: nil, limit: 1).nextCursor
                )

                XCTAssertThrowsError(
                    try second.page(after: foreignCursor, limit: 1)
                )
                XCTAssertEqual(try second.totalReferenceCount(), 1)
            }
        }
    }

    func testExactly512CommitsAnd513RejectsWithoutMutation() throws {
        try withTaskOwnedReferenceDatabase { databaseURL in
            let catalog = try JournalManagedMediaReferenceCatalog(
                databaseURL: databaseURL,
                namespaceDigest: digest("7")
            )
            try catalog.insert(try references(in: 1 ... 512))
            XCTAssertEqual(try catalog.totalReferenceCount(), 512)

            XCTAssertThrowsError(
                try catalog.insert(try references(in: 513 ... 1_025))
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaReferenceCatalogError,
                    .oversizedMutationBatch
                )
            }
            XCTAssertEqual(try catalog.totalReferenceCount(), 512)
        }
    }

    func testLateConflictingBindingRollsBackWholeBatchAcrossRestart()
        throws
    {
        try withTaskOwnedReferenceDatabase { databaseURL in
            var catalog: JournalManagedMediaReferenceCatalog? =
                try JournalManagedMediaReferenceCatalog(
                    databaseURL: databaseURL,
                    namespaceDigest: digest("7")
                )
            let original = try reference(ordinal: 1)
            try catalog?.insert([original])
            var mutation = try references(in: 2 ... 511)
            mutation.append(
                try JournalManagedMediaReference(
                    entryID: original.entryID,
                    portableMediaID: original.portableMediaID,
                    blobIdentity: JournalManagedMediaBlobIdentity(
                        sha256: fixedDigest(999),
                        byteCount: 999 * 1_024
                    )
                )
            )

            XCTAssertThrowsError(try catalog?.insert(mutation)) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaCatalogError,
                    .portableReferenceConflict
                )
            }
            catalog = nil

            let reopened = try JournalManagedMediaReferenceCatalog(
                databaseURL: databaseURL,
                namespaceDigest: digest("7")
            )
            XCTAssertEqual(try reopened.totalReferenceCount(), 1)
            XCTAssertEqual(
                try reopened.reference(
                    entryID: original.entryID,
                    portableMediaID: original.portableMediaID
                ),
                original
            )
            XCTAssertNil(
                try reopened.reference(
                    entryID: entryID(2),
                    portableMediaID: JournalPortableMediaID(
                        rawValue: fixedDigest(2)
                    )
                )
            )
        }
    }

    func testRollbackFailurePoisonsCatalogAndEveryLaterOperationFailsClosed()
        throws
    {
        try withTaskOwnedReferenceDatabase { databaseURL in
            var bootstrap: JournalManagedMediaReferenceCatalog? =
                try JournalManagedMediaReferenceCatalog(
                    databaseURL: databaseURL,
                    namespaceDigest: digest("7")
                )
            let original = try reference(ordinal: 1)
            try bootstrap?.insert([original])
            bootstrap = nil

            let catalog = try JournalManagedMediaReferenceCatalog(
                databaseURL: databaseURL,
                namespaceDigest: digest("7"),
                failureInjection: .rollbackFailure
            )
            let newReference = try reference(ordinal: 2)
            let conflict = try JournalManagedMediaReference(
                entryID: original.entryID,
                portableMediaID: original.portableMediaID,
                blobIdentity: JournalManagedMediaBlobIdentity(
                    sha256: fixedDigest(999),
                    byteCount: 999 * 1_024
                )
            )

            XCTAssertThrowsError(
                try catalog.insert([newReference, conflict])
            ) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaReferenceCatalogError,
                    .poisoned
                )
            }
            XCTAssertThrowsError(try catalog.totalReferenceCount()) { error in
                XCTAssertEqual(
                    error as? JournalManagedMediaReferenceCatalogError,
                    .poisoned
                )
            }

            let reopened = try JournalManagedMediaReferenceCatalog(
                databaseURL: databaseURL,
                namespaceDigest: digest("7")
            )
            XCTAssertEqual(try reopened.totalReferenceCount(), 1)
            XCTAssertNil(
                try reopened.reference(
                    entryID: newReference.entryID,
                    portableMediaID: newReference.portableMediaID
                )
            )
        }
    }

    func testStateRestoreRejectsNonCanonicalRepresentation() throws {
        let catalog = try makeCatalog()
        var bytes = try catalog.canonicalStateData()
        bytes.append(0x0A)

        XCTAssertThrowsError(
            try JournalManagedMediaCatalog(canonicalStateData: bytes)
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .nonCanonicalState
            )
        }
    }

    func testGarbageCollectionRequiresEveryExactPrerequisiteAndDoesNotDelete() throws {
        let catalog = try fullyAcknowledgedUnreferencedCatalog()
        let blob = try identity("1", byteCount: 80)
        let fence = catalog.currentFence
        let complete = try gcEvidence(blob: blob, fence: fence)

        var missingRemote = complete
        missingRemote.remoteDisposition = nil
        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: missingRemote
            ),
            .ineligible([.remoteDispositionUnproven])
        )

        var missingLocal = complete
        missingLocal.localDisposition = nil
        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: missingLocal
            ),
            .ineligible([.localDispositionUnproven])
        )

        var tooEarly = complete
        tooEarly.retentionEvidence = try JournalManagedMediaRetentionEvidence(
            policyDigest: digest("4"),
            notBeforeMilliseconds: 200,
            observedAtMilliseconds: 199
        )
        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: tooEarly
            ),
            .ineligible([.retentionNotElapsed])
        )

        var missingRollback = complete
        missingRollback.rollbackEvidence = nil
        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: missingRollback
            ),
            .ineligible([.rollbackUnproven])
        )

        XCTAssertEqual(
            try catalog.evaluateGarbageCollection(
                of: blob,
                evidence: complete
            ),
            .eligible
        )
        XCTAssertEqual(catalog.blobCount, 1)
        XCTAssertEqual(try catalog.referenceCount(for: blob), 0)
    }

    func testGarbageCollectionRejectsReferencedIncompleteOrMismatchedEvidence() throws {
        var referenced = try makeCatalog()
        let blob = try identity("1", byteCount: 80)
        let fence = referenced.currentFence
        _ = try referenced.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try referenced.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )
        let evidence = try gcEvidence(blob: blob, fence: fence)

        XCTAssertEqual(
            try referenced.evaluateGarbageCollection(
                of: blob,
                evidence: evidence
            ),
            .ineligible([
                .referenced,
                .componentAcknowledgementIncomplete,
            ])
        )

        let wrongBlobEvidence = try gcEvidence(
            blob: identity("2", byteCount: 80),
            fence: fence
        )
        XCTAssertThrowsError(
            try referenced.evaluateGarbageCollection(
                of: blob,
                evidence: wrongBlobEvidence
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaCatalogError,
                .garbageCollectionEvidenceMismatch
            )
        }
    }

    func testDiagnosticsAreContentFree() throws {
        let account = digest("9")
        let portable = portableID("a").rawValue
        let entry = entryID(1).description
        let componentDigest = digest("7")
        let evidenceDigest = digest("8")
        let fence = try JournalManagedMediaAccountFence(
            accountScopeDigest: account,
            generation: 1
        )
        let catalog = try JournalManagedMediaCatalog(
            namespaceDigest: digest("7"),
            fence: fence
        )
        let blob = try identity("6", byteCount: 90)
        let evidence = try JournalManagedMediaGarbageCollectionEvidence(
            blobIdentity: blob,
            fence: fence,
            remoteDisposition: .completeReplicaVerified(
                receiptDigest: evidenceDigest
            ),
            localDisposition: .verifiedOwnedBlob(
                receiptDigest: evidenceDigest,
                stagingCopiesAbsent: true
            ),
            retentionEvidence: JournalManagedMediaRetentionEvidence(
                policyDigest: evidenceDigest,
                notBeforeMilliseconds: 1,
                observedAtMilliseconds: 1
            ),
            rollbackEvidence: .replacementReplicaVerified(
                receiptDigest: evidenceDigest
            )
        )
        let values: [String] = [
            JournalManagedMediaCatalogError.accountFenceMismatch.description,
            JournalManagedMediaCatalogError.componentMismatch.description,
            JournalManagedMediaCatalogError
                .garbageCollectionEvidenceMismatch.description,
            JournalManagedMediaTransferBlock.quotaExceeded.description,
            JournalManagedMediaTransferBlock.backpressure.description,
            String(reflecting: fence),
            String(reflecting: component(.asset, "7")),
            String(reflecting: evidence),
            String(reflecting: evidence.remoteDisposition),
            String(reflecting: evidence.localDisposition),
            String(reflecting: evidence.retentionEvidence),
            String(reflecting: evidence.rollbackEvidence),
            String(reflecting: catalog),
        ]
        let secrets = [
            account,
            portable,
            entry,
            componentDigest,
            evidenceDigest,
            blob.sha256,
        ]

        for value in values {
            for secret in secrets {
                XCTAssertFalse(value.contains(secret))
            }
        }
    }

    func testCatalogSourceHasNoDeletionTransportPhotosOrAppModelSurface() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(
                "Sources/LocalJournalCore/JournalManagedMediaCatalog.swift"
            )
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let forbidden = [
            "CloudKit",
            "PhotoKit",
            "PHAsset",
            "AppModel",
            "FileManager",
            "removeItem",
            "unlink(",
            "CKAsset",
        ]

        for token in forbidden {
            XCTAssertFalse(source.contains(token), "Forbidden token: \(token)")
        }
    }
}

private extension Phase10ManagedMediaCatalogTests {
    var componentSet: [JournalManagedMediaComponentID] {
        [
            component(.manifest, "1"),
            component(.asset, "2"),
            component(.asset, "3"),
        ]
    }

    func makeCatalog() throws -> JournalManagedMediaCatalog {
        try JournalManagedMediaCatalog(
            namespaceDigest: digest("7"),
            fence: JournalManagedMediaAccountFence(
                accountScopeDigest: digest("8"),
                generation: 1
            )
        )
    }

    func adoptionEvidence(
        namespaceDigest: String? = nil,
        oldFence: JournalManagedMediaAccountFence,
        newFence: JournalManagedMediaAccountFence,
        blob: JournalManagedMediaBlobIdentity,
        manifest: JournalManagedMediaComponentID
    ) throws -> JournalManagedMediaAccountAdoptionEvidence {
        try JournalManagedMediaAccountAdoptionEvidence(
            namespaceDigest: namespaceDigest ?? digest("7"),
            oldFence: oldFence,
            newFence: newFence,
            blobIdentity: blob,
            manifestComponent: manifest
        )
    }

    func assertNotEncodable<T>(_ value: T) {
        XCTAssertFalse(value is any Encodable)
    }

    func fullyAcknowledgedUnreferencedCatalog()
        throws -> JournalManagedMediaCatalog
    {
        var catalog = try makeCatalog()
        let fence = catalog.currentFence
        let blob = try identity("1", byteCount: 80)
        _ = try catalog.bind(
            entryID: entryID(1),
            portableMediaID: portableID("a"),
            to: blob
        )
        _ = try catalog.beginTransfer(
            of: blob,
            requiredComponents: componentSet,
            attemptDigest: digest("7"),
            fence: fence
        )
        for component in componentSet {
            _ = try catalog.acknowledge(
                component,
                of: blob,
                attemptDigest: digest("7"),
                fence: fence
            )
        }
        XCTAssertEqual(
            catalog.unbind(
                entryID: entryID(1),
                portableMediaID: portableID("a")
            ),
            .removed
        )
        return catalog
    }

    func gcEvidence(
        blob: JournalManagedMediaBlobIdentity,
        fence: JournalManagedMediaAccountFence
    ) throws -> JournalManagedMediaGarbageCollectionEvidence {
        try JournalManagedMediaGarbageCollectionEvidence(
            blobIdentity: blob,
            fence: fence,
            remoteDisposition: .completeReplicaVerified(
                receiptDigest: digest("2")
            ),
            localDisposition: .verifiedOwnedBlob(
                receiptDigest: digest("3"),
                stagingCopiesAbsent: true
            ),
            retentionEvidence: JournalManagedMediaRetentionEvidence(
                policyDigest: digest("4"),
                notBeforeMilliseconds: 200,
                observedAtMilliseconds: 200
            ),
            rollbackEvidence: .replacementReplicaVerified(
                receiptDigest: digest("5")
            )
        )
    }

    func component(
        _ kind: JournalManagedMediaComponentID.Kind,
        _ value: Character
    ) -> JournalManagedMediaComponentID {
        try! JournalManagedMediaComponentID(
            kind: kind,
            digest: digest(value)
        )
    }

    func identity(
        _ value: Character,
        byteCount: Int64
    ) throws -> JournalManagedMediaBlobIdentity {
        try JournalManagedMediaBlobIdentity(
            sha256: digest(value),
            byteCount: byteCount
        )
    }

    func portableID(_ value: Character) -> JournalPortableMediaID {
        try! JournalPortableMediaID(rawValue: digest(value))
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(
            String(format: "a1000000-0000-4000-8000-%012d", value)
        )
    }

    func digest(_ value: Character) -> String {
        String(repeating: value, count: 64)
    }

    func fixedDigest(_ value: Int) -> String {
        String(format: "%064llx", UInt64(value))
    }

    var canonicalReferenceTableSQL: String {
        """
        CREATE TABLE managed_media_references (
            entry_id TEXT NOT NULL,
            portable_media_id TEXT NOT NULL,
            blob_digest TEXT NOT NULL,
            blob_byte_count INTEGER NOT NULL CHECK(blob_byte_count >= 0),
            PRIMARY KEY(entry_id, portable_media_id)
        ) WITHOUT ROWID, STRICT
        """
    }

    func reference(ordinal: Int) throws -> JournalManagedMediaReference {
        try JournalManagedMediaReference(
            entryID: entryID(((ordinal - 1) % 10_000) + 1),
            portableMediaID: JournalPortableMediaID(
                rawValue: fixedDigest(ordinal)
            ),
            blobIdentity: JournalManagedMediaBlobIdentity(
                sha256: fixedDigest(((ordinal - 1) % 1_000) + 1),
                byteCount: Int64((((ordinal - 1) % 1_000) + 1) * 1_024)
            )
        )
    }

    func references(
        in range: ClosedRange<Int>
    ) throws -> [JournalManagedMediaReference] {
        try range.map(reference(ordinal:))
    }

    func withTaskOwnedReferenceDatabase(
        _ body: (URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-Phase10-ReferenceSafety-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("media-references.sqlite"))
    }

    func createReferenceDatabaseSkeleton(
        _ databaseURL: URL,
        schemaVersion: Int64,
        namespaceDigest: String,
        referencesDefinition: String,
        includeBlobIndex: Bool
    ) throws {
        let blobIndex = includeBlobIndex
            ? """
              CREATE INDEX managed_media_references_blob
              ON managed_media_references(blob_digest, blob_byte_count);
              """
            : ""
        try executeReferenceSQL(
            databaseURL,
            sql: """
            CREATE TABLE managed_media_reference_scope (
                singleton_key INTEGER PRIMARY KEY CHECK(singleton_key = 1),
                schema_version INTEGER NOT NULL,
                namespace_digest TEXT NOT NULL,
                catalog_id TEXT NOT NULL
            ) STRICT;
            INSERT INTO managed_media_reference_scope(
                singleton_key, schema_version, namespace_digest, catalog_id
            ) VALUES(
                1,
                \(schemaVersion),
                '\(namespaceDigest)',
                '00000000-0000-4000-8000-000000000001'
            );
            \(referencesDefinition);
            \(blobIndex)
            """
        )
    }

    func executeReferenceSQL(_ databaseURL: URL, sql: String) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw NSError(
                domain: "Phase10ManagedMediaCatalogTests.SQLite",
                code: Int(result)
            )
        }
        defer { sqlite3_close_v2(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "Phase10ManagedMediaCatalogTests.SQLite",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
    }

    func referenceDatabaseSnapshot(
        _ databaseURL: URL
    ) throws -> ReferenceDatabaseSnapshot {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw NSError(
                domain: "Phase10ManagedMediaCatalogTests.SQLite",
                code: Int(result)
            )
        }
        defer { sqlite3_close_v2(database) }

        var statement: OpaquePointer?
        let sql = """
        SELECT type, name, tbl_name, COALESCE(sql, '')
        FROM sqlite_master
        WHERE name NOT LIKE 'sqlite_%'
        ORDER BY type, name
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil)
            == SQLITE_OK,
            let statement else {
            throw NSError(
                domain: "Phase10ManagedMediaCatalogTests.SQLite",
                code: Int(sqlite3_extended_errcode(database))
            )
        }
        defer { sqlite3_finalize(statement) }
        var schema: [String] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw NSError(
                    domain: "Phase10ManagedMediaCatalogTests.SQLite",
                    code: Int(sqlite3_extended_errcode(database))
                )
            }
            schema.append(
                (0 ... 3).map { index in
                    sqlite3_column_text(statement, Int32(index)).map {
                        String(cString: $0)
                    } ?? ""
                }.joined(separator: "|")
            )
        }
        return try ReferenceDatabaseSnapshot(
            databaseBytes: Data(contentsOf: databaseURL),
            schema: schema
        )
    }
}

private struct ReferenceDatabaseSnapshot: Equatable {
    let databaseBytes: Data
    let schema: [String]
}
