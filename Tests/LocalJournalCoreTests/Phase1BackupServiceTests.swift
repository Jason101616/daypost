import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1BackupServiceTests: XCTestCase {
    func testBackupCommitsVerifiedGenerationAndIncludesBranchCapabilityAndConflicts()
        async throws
    {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/2026/07/2026-07-11.md", "body")
        try fixture.writeSource("entries/2026/07/2026-07-11.json", "{}")
        try fixture.writeSource("entries/2026/07/2026-07-11 2.md", "conflict")
        try fixture.writeSource(
            ".localjournal/entry-branches/v1/events/entry/event.json",
            "branch-history"
        )
        try fixture.writeSource(
            ".localjournal/writer-capabilities/v2/events/capability.json",
            "capability-history"
        )
        let service = try fixture.service()

        let result = try await service.createBackup()
        let validated = try await service.validateCurrentBackup()
        let manifest = try XCTUnwrap(validated)

        XCTAssertEqual(result.fileCount, 5)
        XCTAssertEqual(manifest.backupID, result.backupID)
        XCTAssertEqual(manifest.files.count, 5)
        XCTAssertEqual(
            Set(manifest.files.map(\.relativePath)),
            Set([
                "entries/2026/07/2026-07-11.md",
                "entries/2026/07/2026-07-11.json",
                "entries/2026/07/2026-07-11 2.md",
                ".localjournal/entry-branches/v1/events/entry/event.json",
                ".localjournal/writer-capabilities/v2/events/capability.json",
            ])
        )
        XCTAssertEqual(try fixture.generationNames().count, 1)
        XCTAssertTrue(try fixture.currentPointerExists())
    }

    func testSecondBackupAtomicallyAdvancesPointerAndPreservesPreviousGeneration()
        async throws
    {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/2026/07/2026-07-11.md", "first")
        let firstService = try fixture.service(time: 10)
        let first = try await firstService.createBackup()

        try fixture.writeSource("entries/2026/07/2026-07-11.md", "second-version")
        let secondService = try fixture.service(time: 20)
        let second = try await secondService.createBackup()
        let validated = try await secondService.validateCurrentBackup()
        let current = try XCTUnwrap(validated)

        XCTAssertNotEqual(first.backupID, second.backupID)
        XCTAssertTrue(second.replacedPreviousPointer)
        XCTAssertEqual(current.backupID, second.backupID)
        let generations = try fixture.generationNames()
        XCTAssertEqual(generations.count, 2)
        XCTAssertTrue(generations.contains("generation-\(first.backupID.uuidString.lowercased())"))
        XCTAssertTrue(generations.contains("generation-\(second.backupID.uuidString.lowercased())"))
    }

    func testDiskFullBeforeCommitLeavesLastKnownGoodPointerAndGenerationUntouched()
        async throws
    {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "known-good")
        let baselineService = try fixture.service()
        let baseline = try await baselineService.createBackup()
        let pointerBefore = try fixture.currentPointerBytes()

        try fixture.writeSource("entries/b.md", "new-data")
        let failing = try fixture.service { point in
            if case .afterFileCopy(1) = point {
                throw JournalBackupError.destinationUnavailable
            }
        }
        await XCTAssertThrowsErrorAsync(try await failing.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .destinationUnavailable)
        }

        XCTAssertEqual(try fixture.currentPointerBytes(), pointerBefore)
        let validated = try await baselineService.validateCurrentBackup()
        XCTAssertEqual(validated?.backupID, baseline.backupID)
        XCTAssertTrue(
            try fixture.generationNames().contains(
                "generation-\(baseline.backupID.uuidString.lowercased())"
            )
        )
    }

    func testManifestCorruptionCannotReplaceLastKnownGood() async throws {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "known-good")
        let baselineService = try fixture.service()
        let baseline = try await baselineService.createBackup()
        let pointerBefore = try fixture.currentPointerBytes()

        try fixture.writeSource("entries/a.md", "candidate")
        let failing = try fixture.service { point in
            guard point == .afterManifest else { return }
            let generations = try fixture.generationURLs()
            let baselineName = "generation-\(baseline.backupID.uuidString.lowercased())"
            guard let candidate = generations.first(where: {
                $0.lastPathComponent != baselineName
            }) else { throw JournalBackupError.verificationFailed }
            let copied = candidate.appendingPathComponent("entries/a.md")
            try Data("corrupted-after-copy".utf8).write(to: copied)
        }
        await XCTAssertThrowsErrorAsync(try await failing.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .verificationFailed)
        }

        XCTAssertEqual(try fixture.currentPointerBytes(), pointerBefore)
        let validated = try await baselineService.validateCurrentBackup()
        XCTAssertEqual(validated?.backupID, baseline.backupID)
    }

    func testSourceMutationDuringCaptureIsDetectedBeforeManifestCommit() async throws {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "before")
        let service = try fixture.service { point in
            guard point == .afterFileCopy(1) else { return }
            try fixture.writeSource("entries/a.md", "after-with-different-bytes")
        }

        await XCTAssertThrowsErrorAsync(try await service.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .sourceChanged)
        }
        XCTAssertFalse(try fixture.currentPointerExists())
    }

    func testPostCommitFaultReturnsPendingButNewGenerationIsVerifiablyCurrent()
        async throws
    {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "durable")
        let service = try fixture.service { point in
            if point == .afterPointerCommit {
                throw JournalBackupError.destinationUnavailable
            }
        }

        await XCTAssertThrowsErrorAsync(try await service.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .operationOutcomePending)
        }
        let validated = try await service.validateCurrentBackup()
        XCTAssertNotNil(validated)
    }

    func testUnsafeSourceAndOversizedFileFailWithoutCurrentPointer() async throws {
        let symlinkFixture = try BackupFixture()
        defer { symlinkFixture.remove() }
        let outside = symlinkFixture.container.appendingPathComponent("outside")
        try Data("outside".utf8).write(to: outside)
        let link = symlinkFixture.source.appendingPathComponent("linked.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let symlinkService = try symlinkFixture.service()
        await XCTAssertThrowsErrorAsync(try await symlinkService.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .unsafeItem)
        }
        XCTAssertFalse(try symlinkFixture.currentPointerExists())

        let largeFixture = try BackupFixture()
        defer { largeFixture.remove() }
        try largeFixture.writeSource("large.bin", String(repeating: "x", count: 4_097))
        let largeService = try largeFixture.service(maximumFileBytes: 4_096)
        await XCTAssertThrowsErrorAsync(try await largeService.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .sizeLimitExceeded)
        }
        XCTAssertFalse(try largeFixture.currentPointerExists())
    }

    func testHardLinkedSourceAndDestinationDiskFailureAreRedactedAndFailClosed()
        async throws
    {
        let hardLinkFixture = try BackupFixture()
        defer { hardLinkFixture.remove() }
        let outside = hardLinkFixture.container.appendingPathComponent("outside.md")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.linkItem(
            at: outside,
            to: hardLinkFixture.source.appendingPathComponent("hard-link.md")
        )
        let hardLinkService = try hardLinkFixture.service()
        await XCTAssertThrowsErrorAsync(try await hardLinkService.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .unsafeItem)
        }

        let destinationFixture = try BackupFixture()
        defer { destinationFixture.remove() }
        try destinationFixture.writeSource("entries/a.md", "journal")
        let destinationRoot = destinationFixture.destination
        let failing = try destinationFixture.service { point in
            guard point == .afterFileCopy(1) else { return }
            throw JournalFileSystemError.posix(
                operation: "write",
                path: destinationRoot.appendingPathComponent("generation/file").path,
                code: ENOSPC
            )
        }
        await XCTAssertThrowsErrorAsync(try await failing.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .destinationUnavailable)
        }
        XCTAssertFalse(try destinationFixture.currentPointerExists())
    }

    func testCorruptCurrentPointerBlocksReplacementAndPreservesBytes() async throws {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "baseline")
        let baselineService = try fixture.service()
        _ = try await baselineService.createBackup()
        try fixture.replaceCurrentPointer(with: Data("corrupt-pointer".utf8))
        let corruptBytes = try fixture.currentPointerBytes()
        let next = try fixture.service()

        await XCTAssertThrowsErrorAsync(try await next.createBackup()) { error in
            XCTAssertEqual(error as? JournalBackupError, .lastKnownGoodInvalid)
        }
        XCTAssertEqual(try fixture.currentPointerBytes(), corruptBytes)
    }

    func testNestedOrSameBackupDestinationIsRejectedBeforeMutation() throws {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        XCTAssertThrowsError(
            try JournalBackupService(
                sourceRootURL: fixture.source,
                destinationRootURL: fixture.source,
                testingRecoveryRootURL: fixture.recovery
            )
        ) { error in
            XCTAssertEqual(error as? JournalBackupError, .invalidConfiguration)
        }
        let nested = fixture.source.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try JournalBackupService(
                sourceRootURL: fixture.source,
                destinationRootURL: nested,
                testingRecoveryRootURL: fixture.recovery
            )
        ) { error in
            XCTAssertEqual(error as? JournalBackupError, .invalidConfiguration)
        }
        XCTAssertFalse(try fixture.currentPointerExists())
    }

    func testProductionBackupProviderRequiresExactBoundGeneration() async throws {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "journal")
        let provider = try JournalVerifiedProductionBackupProvider.production(
            sourceRootURL: fixture.source,
            destinationRootURL: fixture.destination
        )
        let rootID = try JournalRootID.descriptorAnchored(at: fixture.source)
        let first = JournalProductionBackupRequirement(
            rootID: rootID,
            scanGeneration: JournalProductionScanGeneration(
                rawValue: String(repeating: "a", count: 64)
            )
        )

        let initialReadiness = await provider.readiness(for: first)
        XCTAssertEqual(initialReadiness, .blocked(.notReady))
        let result = try await provider.createBackup(for: first)
        guard case .ready(let evidence) = await provider.readiness(for: first) else {
            return XCTFail("Expected exact bound backup evidence")
        }
        XCTAssertEqual(evidence.backupID, result.backupID)
        XCTAssertEqual(evidence.rootID, rootID)
        XCTAssertEqual(evidence.scanGeneration, first.scanGeneration)

        let changed = JournalProductionBackupRequirement(
            rootID: rootID,
            scanGeneration: JournalProductionScanGeneration(
                rawValue: String(repeating: "b", count: 64)
            )
        )
        let changedReadiness = await provider.readiness(for: changed)
        XCTAssertEqual(changedReadiness, .blocked(.staleGeneration))
    }

    func testManualBackupCannotAuthorizeProductionAndUnconfigureFailsClosed()
        async throws
    {
        let fixture = try BackupFixture()
        defer { fixture.remove() }
        try fixture.writeSource("entries/a.md", "journal")
        let manualService = try JournalBackupService.production(
            sourceRootURL: fixture.source,
            destinationRootURL: fixture.destination
        )
        _ = try await manualService.createBackup()
        let provider = try JournalVerifiedProductionBackupProvider.production(
            sourceRootURL: fixture.source,
            destinationRootURL: fixture.destination
        )
        let requirement = JournalProductionBackupRequirement(
            rootID: try JournalRootID.descriptorAnchored(at: fixture.source),
            scanGeneration: JournalProductionScanGeneration(
                rawValue: String(repeating: "c", count: 64)
            )
        )
        let manualReadiness = await provider.readiness(for: requirement)
        XCTAssertEqual(manualReadiness, .blocked(.notReady))
        try await provider.configureDestination(nil)
        let unconfiguredReadiness = await provider.readiness(for: requirement)
        XCTAssertEqual(unconfiguredReadiness, .blocked(.notConfigured))
    }
}

private struct BackupFixture: @unchecked Sendable {
    let container: URL
    let source: URL
    let destination: URL
    let recovery: URL

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalBackupFixture-\(UUID().uuidString)",
            isDirectory: true
        )
        source = container.appendingPathComponent("journal", isDirectory: true)
        destination = container.appendingPathComponent("external", isDirectory: true)
        recovery = container.appendingPathComponent("recovery", isDirectory: true)
        for directory in [source, destination, recovery] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    func remove() { try? FileManager.default.removeItem(at: container) }

    func service(
        time: TimeInterval = 100,
        maximumFileBytes: Int = JournalBackupService.defaultMaximumFileBytes,
        fault: (@Sendable (JournalBackupFaultPoint) throws -> Void)? = nil
    ) throws -> JournalBackupService {
        try JournalBackupService(
            sourceRootURL: source,
            destinationRootURL: destination,
            clock: BackupClock(time: time),
            maximumFileBytes: maximumFileBytes,
            maximumTotalBytes: 128 * 1024 * 1024,
            maximumFileCount: 1_000,
            testingRecoveryRootURL: recovery,
            faultInjector: fault
        )
    }

    func writeSource(_ relativePath: String, _ value: String) throws {
        let url = relativePath.split(separator: "/").reduce(source) {
            $0.appendingPathComponent(String($1))
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(value.utf8).write(to: url)
    }

    func generationURLs() throws -> [URL] {
        let root = destination.appendingPathComponent(
            ".localjournal-backups/generations",
            isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
    }

    func generationNames() throws -> [String] {
        try generationURLs().map(\.lastPathComponent).sorted()
    }

    func currentPointerURL() -> URL {
        destination.appendingPathComponent(".localjournal-backups/current.json")
    }

    func currentPointerExists() throws -> Bool {
        FileManager.default.fileExists(atPath: currentPointerURL().path)
    }

    func currentPointerBytes() throws -> Data {
        try Data(contentsOf: currentPointerURL())
    }

    func replaceCurrentPointer(with data: Data) throws {
        try data.write(to: currentPointerURL())
    }
}

private struct BackupClock: JournalRepositoryClock, Sendable {
    var time: TimeInterval
    func now() -> Date { Date(timeIntervalSince1970: time) }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ verify: (Error) -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {
        verify(error)
    }
}
