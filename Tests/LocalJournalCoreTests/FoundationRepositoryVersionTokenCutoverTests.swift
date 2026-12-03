import Foundation
import XCTest
@testable import LocalJournalCore

/// Phase 5 red contracts for the repository token seam. The intended public
/// APIs do not exist yet, so these tests stay compile-ready while inspecting
/// the exact production declarations that must change. Replace each source
/// contract with direct behavioral construction once the corresponding API is
/// introduced; do not make the test target synthesize a second token model.
final class FoundationRepositoryVersionTokenCutoverTests: XCTestCase {
    func testVersionedEntryCarriesManagedTokenWithoutFabricatingLegacyRevision() throws {
        let entryID = try EntryID("81000000-0000-4000-8000-000000000001")
        let managed = try ManagedHeadRevision(
            entryID: entryID,
            selectedHeadHash: String(repeating: "a", count: 64),
            completeHeadSetDigest: String(repeating: "b", count: 64),
            operationID: UUID(
                uuidString: "81000000-0000-4000-8000-000000000002"
            )!
        )
        let token = JournalVersionToken.managedHead(managed)

        XCTAssertEqual(token.managedRevision, managed)
        XCTAssertNil(
            token.legacyRevision,
            "A managed head must never be fabricated into a file-pair Revision."
        )

        let identity = try productionSource("JournalIdentity.swift").compacted
        XCTAssertTrue(
            identity.contains("versionToken:JournalVersionToken"),
            "VersionedEntry must carry JournalVersionToken before SQLite can conform to JournalRepository."
        )
    }

    func testFileJournalRepositoryRejectsManagedHeadToken() throws {
        let commands = try productionSource("JournalCommands.swift").compacted
        let fileRepository = (
            try productionSource("JournalRepository.swift")
                + productionSource("JournalRepositoryWriter.swift")
        ).compacted

        XCTAssertTrue(
            commands.contains("JournalVersionToken"),
            "Repository commands need the staged JournalVersionToken initializer before rejection can be tested behaviorally."
        )
        XCTAssertTrue(
            fileRepository.contains(".legacyPair"),
            "FileJournalRepository must explicitly admit only legacyPair tokens."
        )
        XCTAssertTrue(
            fileRepository.contains(".managedHead"),
            "FileJournalRepository must explicitly reject managedHead tokens rather than reinterpret their digests."
        )
    }

    func testSQLiteJournalRepositoryRejectsLegacyPairToken() throws {
        let sqliteRepository = try internalSupportSource(
            "SQLiteJournalRepository.swift"
        ).compacted

        XCTAssertTrue(
            sqliteRepository.contains(
                "actorSQLiteJournalRepository:JournalRepository"
            ),
            "The managed actor is still tests-only and does not conform to JournalRepository."
        )
        XCTAssertTrue(
            sqliteRepository.contains("JournalVersionToken"),
            "SQLiteJournalRepository must consume tagged repository tokens."
        )
        XCTAssertTrue(
            sqliteRepository.contains(".legacyPair"),
            "SQLiteJournalRepository must explicitly reject a legacyPair token after cutover."
        )
        XCTAssertTrue(
            sqliteRepository.contains(".managedHead"),
            "SQLiteJournalRepository must explicitly admit managedHead tokens."
        )
    }

    func testManagedHeadCASRechecksSelectedAndCompleteHeadSetInsideWriteTransaction() throws {
        let store = try productionSource("JournalManagedStore.swift").compacted
        let transaction = try XCTUnwrap(
            store.slice(
                from: "funcapply(",
                through: "publicfuncapplyCanonicalManaged("
            ),
            "Could not isolate JournalManagedStore.apply for the transaction contract."
        )
        let begin = try XCTUnwrap(transaction.range(of: "BEGINIMMEDIATE"))
        let firstCanonicalWrite = try XCTUnwrap(
            transaction.range(of: "insertOperation(")
        )

        let guardedPrefix = transaction[begin.upperBound..<firstCanonicalWrite.lowerBound]
        XCTAssertTrue(
            guardedPrefix.contains("expectedHeadHashes"),
            "Selected managed heads must be rechecked after BEGIN IMMEDIATE and before the first canonical write."
        )
        XCTAssertTrue(
            guardedPrefix.contains("expectedHeadSetDigest"),
            "The complete managed head-set digest must be rechecked inside the same write transaction."
        )
    }

    private func productionSource(_ fileName: String) throws -> String {
        try source(fileName, target: "LocalJournalCore")
    }

    private func internalSupportSource(_ fileName: String) throws -> String {
        try source(fileName, target: "LocalJournalCoreInternalSupport")
    }

    private func source(_ fileName: String, target: String) throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repositoryRoot
            .appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent(target, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
        return try String(contentsOf: url, encoding: .utf8)
    }
}

private extension String {
    var compacted: String {
        components(separatedBy: .whitespacesAndNewlines).joined()
    }

    func slice(from start: String, through end: String) -> Substring? {
        guard let startRange = range(of: start),
              let endRange = range(of: end, range: startRange.upperBound..<endIndex)
        else { return nil }
        return self[startRange.lowerBound..<endRange.lowerBound]
    }
}
