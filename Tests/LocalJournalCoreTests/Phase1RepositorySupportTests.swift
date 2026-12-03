import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1RepositorySupportTests: XCTestCase {
    private func makeDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(prefix)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false
        )
        return url
    }

    private func permissions(at url: URL) throws -> mode_t {
        var information = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.lstat(path, &information)
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return information.st_mode & mode_t(0o777)
    }

    private func directoryNames(at url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent).sorted()
    }

    private func isExcludedFromBackup(at url: URL) throws -> Bool? {
        try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }

    func testTypedLocationUsesOnlyOpaqueRootIDAndPreparesPrivateNonBackupDirectory() throws {
        let repositories = try makeDirectory(prefix: "LocalJournalSupportRepositories")
        defer { try? FileManager.default.removeItem(at: repositories) }
        let rawIdentity = "journal-path=/Volumes/Private Device/Personal Journal"
        let rootID = JournalRootID(identityMaterial: rawIdentity)
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )

        XCTAssertEqual(location.recoveryRootURL.lastPathComponent, rootID.opaqueValue)
        XCTAssertFalse(location.recoveryRootURL.path.contains("Private Device"))
        XCTAssertFalse(location.recoveryRootURL.path.contains("Personal Journal"))
        XCTAssertEqual(try location.prepare(), location.recoveryRootURL)
        XCTAssertEqual(try location.prepare(), location.recoveryRootURL)
        XCTAssertEqual(try permissions(at: repositories), mode_t(0o700))
        XCTAssertEqual(try permissions(at: location.recoveryRootURL), mode_t(0o700))
        XCTAssertEqual(
            try repositories.resourceValues(forKeys: [.isExcludedFromBackupKey])
                .isExcludedFromBackup,
            true
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: location.recoveryRootURL,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testProductionLocationHasRequiredApplicationSupportShapeWithoutPersistingRootMetadata() throws {
        let rootID = JournalRootID(identityMaterial: "opaque-production-fixture")
        let location = try JournalRepositorySupportLocation.applicationSupport(for: rootID)
        XCTAssertEqual(location.recoveryRootURL.lastPathComponent, rootID.opaqueValue)
        XCTAssertEqual(location.repositoriesRootURL.lastPathComponent, "Repositories")
        XCTAssertEqual(
            location.repositoriesRootURL.deletingLastPathComponent().lastPathComponent,
            "LocalJournal"
        )
    }

    func testCompositionCreatesLockAndRecoveryOnlyInSupportAndInjectsRepositoryBoundary() async throws {
        let journal = try makeDirectory(prefix: "LocalJournalCanonicalRoot")
        let repositories = try makeDirectory(prefix: "LocalJournalCompositionRepositories")
        defer { try? FileManager.default.removeItem(at: journal) }
        defer { try? FileManager.default.removeItem(at: repositories) }
        let rootID = JournalRootID(identityMaterial: "composition-root-identity")
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )

        let composition = try JournalRepositoryComposition(
            journalRootURL: journal,
            supportLocation: location
        )
        let lockFileURL = location.recoveryRootURL.appendingPathComponent("repository.lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockFileURL.path))
        XCTAssertEqual(
            try permissions(at: lockFileURL),
            mode_t(0o600)
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: journal,
                includingPropertiesForKeys: nil
            ).isEmpty
        )

        let recovered = try await composition.recoverPendingTransactions()
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(
            Set(
                try FileManager.default.contentsOfDirectory(
                    at: location.recoveryRootURL,
                    includingPropertiesForKeys: nil
                ).map(\.lastPathComponent)
            ),
            Set([
                "repository.lock",
                "transactions",
                "receipts",
                "writer-capability-witness-v2.lock",
            ])
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: journal,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
        let repository = composition.makeRepository()
        XCTAssertEqual(repository.rootURL, journal.standardizedFileURL)
    }

    func testDescriptorBoundCompositionAcceptsOnlyItsExactDerivedRootID() throws {
        let journal = try makeDirectory(prefix: "LocalJournalBoundCanonical")
        let repositories = try makeDirectory(prefix: "LocalJournalBoundRepositories")
        defer { try? FileManager.default.removeItem(at: journal) }
        defer { try? FileManager.default.removeItem(at: repositories) }
        let rootID = try JournalRootID.descriptorAnchored(at: journal)
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )

        let composition = try JournalRepositoryComposition(
            journalRootURL: journal,
            supportLocation: location,
            requiredRootID: rootID,
            canonicalAccessCoordinator: nil
        )

        XCTAssertEqual(composition.supportLocation.rootID, rootID)
        XCTAssertEqual(
            composition.makeReadOnlyRepository().rootURL,
            journal.standardizedFileURL
        )
    }

    func testDescriptorBoundCompositionRejectsWrongSupportIDBeforeCreatingRecoveryState() throws {
        let journal = try makeDirectory(prefix: "LocalJournalWrongBindingCanonical")
        let repositories = try makeDirectory(prefix: "LocalJournalWrongBindingRepositories")
        defer { try? FileManager.default.removeItem(at: journal) }
        defer { try? FileManager.default.removeItem(at: repositories) }
        let actualRootID = try JournalRootID.descriptorAnchored(at: journal)
        let wrongRootID = JournalRootID(identityMaterial: "different-root")
        let location = try JournalRepositorySupportLocation(
            rootID: wrongRootID,
            repositoriesRootURL: repositories
        )

        XCTAssertThrowsError(
            try JournalRepositoryComposition(
                journalRootURL: journal,
                supportLocation: location,
                requiredRootID: actualRootID,
                canonicalAccessCoordinator: nil
            )
        ) { error in
            guard case JournalRepositorySupportError.rootBindingMismatch = error else {
                return XCTFail("Unexpected binding error: \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: location.recoveryRootURL.path),
            "A rejected root binding must not create or inspect another root's WAL."
        )
    }

    func testDescriptorBoundCompositionRejectsRecreatedRootIncarnation() throws {
        let journal = try makeDirectory(prefix: "LocalJournalRecreatedBindingCanonical")
        let repositories = try makeDirectory(prefix: "LocalJournalRecreatedBindingRepositories")
        defer { try? FileManager.default.removeItem(at: journal) }
        defer { try? FileManager.default.removeItem(at: repositories) }
        let originalRootID = try JournalRootID.descriptorAnchored(at: journal)
        let location = try JournalRepositorySupportLocation(
            rootID: originalRootID,
            repositoriesRootURL: repositories
        )
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)

        XCTAssertThrowsError(
            try JournalRepositoryComposition(
                journalRootURL: journal,
                supportLocation: location,
                requiredRootID: originalRootID,
                canonicalAccessCoordinator: nil
            )
        ) { error in
            guard case JournalRepositorySupportError.rootBindingMismatch = error else {
                return XCTFail("Unexpected incarnation error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.recoveryRootURL.path))
    }

    func testIsolatedWriterGateAllowsOnlyExactTaskOwnedDocumentsRoots() throws {
        let documents = try makeDirectory(prefix: "LocalJournalDocuments")
        defer { try? FileManager.default.removeItem(at: documents) }
        let suffix = "safe-123"
        let ownershipToken = UUID().uuidString
        let baseEnvironment = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": suffix,
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": ownershipToken,
        ]
        let primary = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)",
            isDirectory: true
        )
        let timeline = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)-TimelineClone",
            isDirectory: true
        )

        XCTAssertTrue(
            JournalRepositoryComposition.isAllowedIsolatedUITestRoot(
                primary,
                environment: baseEnvironment,
                documentsURL: documents
            )
        )
        XCTAssertFalse(
            JournalRepositoryComposition.isAllowedIsolatedUITestRoot(
                timeline,
                environment: baseEnvironment,
                documentsURL: documents
            )
        )
        var timelineEnvironment = baseEnvironment
        timelineEnvironment["LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE"] = "1"
        XCTAssertTrue(
            JournalRepositoryComposition.isAllowedIsolatedUITestRoot(
                timeline,
                environment: timelineEnvironment,
                documentsURL: documents
            )
        )
        XCTAssertFalse(
            JournalRepositoryComposition.isAllowedIsolatedUITestRoot(
                documents.appendingPathComponent("RealJournal", isDirectory: true),
                environment: timelineEnvironment,
                documentsURL: documents
            )
        )
        XCTAssertFalse(
            JournalRepositoryComposition.isAllowedIsolatedUITestRoot(
                primary,
                environment: [
                    "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
                    "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": "../escape",
                    "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": ownershipToken,
                ],
                documentsURL: documents
            )
        )

        let dedicatedSharedBase = URL(
            fileURLWithPath: "/private/tmp/LocalJournalMacUITests",
            isDirectory: true
        ).standardizedFileURL
        try FileManager.default.createDirectory(
            at: dedicatedSharedBase,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let overrideDocuments = dedicatedSharedBase.appendingPathComponent(
            "LocalJournalMacUITestDocuments-\(ownershipToken.lowercased())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: overrideDocuments) }
        try FileManager.default.createDirectory(
            at: overrideDocuments,
            withIntermediateDirectories: false
        )
        var overrideEnvironment = baseEnvironment
        overrideEnvironment["LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT"] =
            overrideDocuments.path
        XCTAssertEqual(
            JournalStore.isolatedUITestDocumentsRootURL(
                environment: overrideEnvironment,
                defaultDocumentsURL: documents
            ),
            overrideDocuments.standardizedFileURL
        )

        var mismatchedOverrideEnvironment = overrideEnvironment
        mismatchedOverrideEnvironment[
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
        ] = UUID().uuidString
        XCTAssertNil(
            JournalStore.isolatedUITestDocumentsRootURL(
                environment: mismatchedOverrideEnvironment,
                defaultDocumentsURL: documents
            )
        )
    }

    func testIsolatedWriterOverrideDoesNotResolveFallbackDocumentsDirectory() throws {
        let documents = try makeDirectory(prefix: "LocalJournalDocumentsFallback")
        defer { try? FileManager.default.removeItem(at: documents) }
        let ownershipToken = UUID()
        let dedicatedSharedBase = URL(
            fileURLWithPath: "/private/tmp/LocalJournalMacUITests",
            isDirectory: true
        ).standardizedFileURL
        try FileManager.default.createDirectory(
            at: dedicatedSharedBase,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let overrideDocuments = dedicatedSharedBase.appendingPathComponent(
            "LocalJournalMacUITestDocuments-"
                + ownershipToken.uuidString.lowercased(),
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: overrideDocuments) }
        try FileManager.default.createDirectory(
            at: overrideDocuments,
            withIntermediateDirectories: false
        )
        let environment = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": "lazy-fallback",
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": ownershipToken.uuidString,
            "LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT": overrideDocuments.path,
        ]
        var fallbackResolutionCount = 0
        func fallbackDocumentsURL() -> URL? {
            fallbackResolutionCount += 1
            return documents
        }

        XCTAssertEqual(
            JournalStore.isolatedUITestDocumentsRootURL(
                environment: environment,
                defaultDocumentsURL: fallbackDocumentsURL()
            ),
            overrideDocuments.standardizedFileURL
        )
        XCTAssertEqual(
            fallbackResolutionCount,
            0,
            "A validated task-owned override must not request the real Documents URL."
        )
    }

    func testIsolatedWriterOverrideRejectsMatchingTokenOutsideDedicatedSharedBase() throws {
        let ownershipToken = UUID()
        let unownedBase = URL(
            fileURLWithPath: "/private/tmp",
            isDirectory: true
        ).appendingPathComponent(
            "LocalJournalMacUITests-Unowned-" + UUID().uuidString.lowercased(),
            isDirectory: true
        )
        let overrideDocuments = unownedBase.appendingPathComponent(
            "LocalJournalMacUITestDocuments-"
                + ownershipToken.uuidString.lowercased(),
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: overrideDocuments,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: unownedBase) }

        XCTAssertNil(
            JournalStore.isolatedUITestDocumentsRootURL(
                environment: [
                    "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
                    "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": "dedicated-base-fence",
                    "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN":
                        ownershipToken.uuidString,
                    "LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT":
                        overrideDocuments.path,
                ],
                defaultDocumentsURL: nil
            ),
            "A token-shaped path outside the dedicated shared fixture base must fail closed."
        )
    }

    func testIsolatedWriterOwnershipClaimsOnlyEmptyRootAndIsIdempotentForSameToken() throws {
        let documents = try makeDirectory(prefix: "LocalJournalOwnershipDocuments")
        defer { try? FileManager.default.removeItem(at: documents) }
        let suffix = "empty-claim"
        let token = UUID().uuidString
        let environment = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": suffix,
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": token,
        ]
        let root = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        XCTAssertTrue(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: root,
                environment: environment,
                documentsURL: documents
            )
        )
        let marker = root.appendingPathComponent(".localjournal-ui-test-owner-v1")
        let claimedData = try Data(contentsOf: marker)
        XCTAssertTrue(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: root,
                environment: environment,
                documentsURL: documents
            )
        )
        XCTAssertEqual(try Data(contentsOf: marker), claimedData)

        var wrongTokenEnvironment = environment
        wrongTokenEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        XCTAssertThrowsError(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: root,
                environment: wrongTokenEnvironment,
                documentsURL: documents
            )
        ) { error in
            guard case JournalRepositorySupportError.isolatedTestingWriterUnavailable = error else {
                return XCTFail("Unexpected ownership error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: marker), claimedData)
    }

    func testIsolatedWriterOwnershipRefusesNonemptyRootWithoutCreatingMarker() throws {
        let documents = try makeDirectory(prefix: "LocalJournalNonemptyDocuments")
        defer { try? FileManager.default.removeItem(at: documents) }
        let suffix = "nonempty-refusal"
        let environment = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": suffix,
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": UUID().uuidString,
        ]
        let root = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let existing = root.appendingPathComponent("existing.md")
        try Data("existing journal content".utf8).write(to: existing)

        XCTAssertThrowsError(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: root,
                environment: environment,
                documentsURL: documents
            )
        ) { error in
            guard case JournalRepositorySupportError.isolatedTestingWriterUnavailable = error else {
                return XCTFail("Unexpected nonempty-root error: \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(".localjournal-ui-test-owner-v1").path
            )
        )
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing journal content".utf8))
    }

    func testIsolatedWriterOwnershipRejectsSymlinkHardLinkAndDirectoryMarkers() throws {
        let documents = try makeDirectory(prefix: "LocalJournalUnsafeMarkerDocuments")
        defer { try? FileManager.default.removeItem(at: documents) }
        let token = UUID().uuidString
        let markerName = ".localjournal-ui-test-owner-v1"

        for markerKind in ["symlink", "hardlink", "directory"] {
            let suffix = "unsafe-\(markerKind)"
            let environment = [
                "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": suffix,
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": token,
            ]
            let root = documents.appendingPathComponent(
                "LocalJournalUITests-\(suffix)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let marker = root.appendingPathComponent(markerName)
            let expectedMarkerData = Data(
                "LocalJournalIsolatedUITestRootV1\n\(suffix)\n\(token.lowercased())\n".utf8
            )

            switch markerKind {
            case "symlink":
                let target = documents.appendingPathComponent("symlink-target-\(suffix)")
                try expectedMarkerData.write(to: target)
                try FileManager.default.createSymbolicLink(
                    at: marker,
                    withDestinationURL: target
                )
            case "hardlink":
                let target = documents.appendingPathComponent("hardlink-target-\(suffix)")
                try expectedMarkerData.write(to: target)
                try FileManager.default.linkItem(at: target, to: marker)
            case "directory":
                try FileManager.default.createDirectory(
                    at: marker,
                    withIntermediateDirectories: false
                )
            default:
                XCTFail("Unhandled marker fixture")
            }

            XCTAssertThrowsError(
                try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                    at: root,
                    environment: environment,
                    documentsURL: documents
                )
            )
        }
    }

    func testTimelineCloneCannotReuseCopiedMarkerWithNewOwnershipToken() throws {
        let documents = try makeDirectory(prefix: "LocalJournalTimelineOwnershipDocuments")
        defer { try? FileManager.default.removeItem(at: documents) }
        let suffix = "timeline-copy"
        let markerName = ".localjournal-ui-test-owner-v1"
        var environment = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX": suffix,
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN": UUID().uuidString,
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE": "1",
        ]
        let primary = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)",
            isDirectory: true
        )
        let timeline = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)-TimelineClone",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)
        XCTAssertTrue(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: primary,
                environment: environment,
                documentsURL: documents
            )
        )
        try FileManager.default.createDirectory(at: timeline, withIntermediateDirectories: false)
        let primaryMarker = primary.appendingPathComponent(markerName)
        let timelineMarker = timeline.appendingPathComponent(markerName)
        try FileManager.default.copyItem(at: primaryMarker, to: timelineMarker)
        let copiedData = try Data(contentsOf: timelineMarker)

        environment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        XCTAssertThrowsError(
            try JournalRepositoryComposition.prepareIsolatedUITestOwnershipIfAllowed(
                at: timeline,
                environment: environment,
                documentsURL: documents
            )
        ) { error in
            guard case JournalRepositorySupportError.isolatedTestingWriterUnavailable = error else {
                return XCTFail("Unexpected copied-marker error: \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: timelineMarker), copiedData)
    }

    func testCompositionThrowsRedactedErrorWhenRecoveryIsBlocked() async throws {
        let journal = try makeDirectory(prefix: "LocalJournalBlockedCanonical")
        let repositories = try makeDirectory(prefix: "LocalJournalBlockedRepositories")
        defer { try? FileManager.default.removeItem(at: journal) }
        defer { try? FileManager.default.removeItem(at: repositories) }
        let privateMarker = "private-journal-artifact-name"
        let location = try JournalRepositorySupportLocation(
            rootID: JournalRootID(identityMaterial: "blocked-composition"),
            repositoriesRootURL: repositories
        )
        let composition = try JournalRepositoryComposition(
            journalRootURL: journal,
            supportLocation: location
        )
        try FileManager.default.createDirectory(
            at: location.recoveryRootURL
                .appendingPathComponent("transactions", isDirectory: true)
                .appendingPathComponent(privateMarker, isDirectory: true),
            withIntermediateDirectories: true
        )

        do {
            _ = try await composition.recoverPendingTransactions()
            XCTFail("Blocked recovery must fail the composition candidate")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryRecoveryError, .blocked)
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            XCTAssertFalse(message.contains(privateMarker))
            XCTAssertFalse(message.contains(journal.path))
            XCTAssertFalse(message.contains(repositories.path))
        }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: journal,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testSupportSymlinkIsRejectedWithoutWritingThroughIt() throws {
        let repositories = try makeDirectory(prefix: "LocalJournalUnsafeSupportRepositories")
        let outside = try makeDirectory(prefix: "LocalJournalUnsafeSupportOutside")
        defer { try? FileManager.default.removeItem(at: repositories) }
        defer { try? FileManager.default.removeItem(at: outside) }
        let rootID = JournalRootID(identityMaterial: "unsafe-support")
        let location = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        try FileManager.default.createSymbolicLink(
            at: location.recoveryRootURL,
            withDestinationURL: outside
        )

        XCTAssertThrowsError(try location.prepare())
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: outside,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testApplicationSupportNamespaceRejectsEverySymlinkComponentWithoutChangingOutside() throws {
        for symlinkComponent in ["anchor", "LocalJournal", "Repositories", "recovery"] {
            let fixture = try makeDirectory(
                prefix: "LocalJournalSupportSymlink-\(symlinkComponent)"
            )
            let outside = try makeDirectory(
                prefix: "LocalJournalSupportOutside-\(symlinkComponent)"
            )
            defer { try? FileManager.default.removeItem(at: fixture) }
            defer { try? FileManager.default.removeItem(at: outside) }
            let sentinel = outside.appendingPathComponent("sentinel.txt")
            let sentinelData = Data("outside-must-not-change".utf8)
            try sentinelData.write(to: sentinel)
            let outsideNames = try directoryNames(at: outside)
            let outsidePermissions = try permissions(at: outside)
            let outsideBackupExclusion = try isExcludedFromBackup(at: outside)

            let applicationSupport = fixture.appendingPathComponent(
                "Application Support",
                isDirectory: true
            )
            if symlinkComponent == "anchor" {
                try FileManager.default.createSymbolicLink(
                    at: applicationSupport,
                    withDestinationURL: outside
                )
            } else {
                try FileManager.default.createDirectory(
                    at: applicationSupport,
                    withIntermediateDirectories: false
                )
            }
            let rootID = JournalRootID(
                identityMaterial: "production-symlink-\(symlinkComponent)"
            )
            let location = try JournalRepositorySupportLocation.applicationSupport(
                for: rootID,
                applicationSupportURL: applicationSupport
            )
            let localJournal = applicationSupport.appendingPathComponent(
                "LocalJournal",
                isDirectory: true
            )
            let repositories = localJournal.appendingPathComponent(
                "Repositories",
                isDirectory: true
            )

            switch symlinkComponent {
            case "LocalJournal":
                try FileManager.default.createSymbolicLink(
                    at: localJournal,
                    withDestinationURL: outside
                )
            case "Repositories":
                try FileManager.default.createDirectory(
                    at: localJournal,
                    withIntermediateDirectories: false
                )
                try FileManager.default.createSymbolicLink(
                    at: repositories,
                    withDestinationURL: outside
                )
            case "recovery":
                try FileManager.default.createDirectory(
                    at: repositories,
                    withIntermediateDirectories: true
                )
                try FileManager.default.createSymbolicLink(
                    at: location.recoveryRootURL,
                    withDestinationURL: outside
                )
            default:
                break
            }

            XCTAssertThrowsError(
                try location.prepare(),
                "\(symlinkComponent) symlink unexpectedly prepared."
            )
            XCTAssertEqual(try directoryNames(at: outside), outsideNames)
            XCTAssertEqual(try permissions(at: outside), outsidePermissions)
            XCTAssertEqual(
                try isExcludedFromBackup(at: outside),
                outsideBackupExclusion
            )
            XCTAssertEqual(try Data(contentsOf: sentinel), sentinelData)
        }
    }

    func testApplicationSupportNamespaceRejectsNonDirectoryComponents() throws {
        for nonDirectoryComponent in ["LocalJournal", "Repositories", "recovery"] {
            let applicationSupport = try makeDirectory(
                prefix: "LocalJournalSupportNonDirectory-\(nonDirectoryComponent)"
            )
            defer { try? FileManager.default.removeItem(at: applicationSupport) }
            let rootID = JournalRootID(
                identityMaterial: "production-nondirectory-\(nonDirectoryComponent)"
            )
            let location = try JournalRepositorySupportLocation.applicationSupport(
                for: rootID,
                applicationSupportURL: applicationSupport
            )
            let localJournal = applicationSupport.appendingPathComponent(
                "LocalJournal",
                isDirectory: true
            )
            let repositories = localJournal.appendingPathComponent(
                "Repositories",
                isDirectory: true
            )
            let target: URL
            switch nonDirectoryComponent {
            case "LocalJournal":
                target = localJournal
            case "Repositories":
                try FileManager.default.createDirectory(
                    at: localJournal,
                    withIntermediateDirectories: false
                )
                target = repositories
            default:
                try FileManager.default.createDirectory(
                    at: repositories,
                    withIntermediateDirectories: true
                )
                target = location.recoveryRootURL
            }
            let original = Data("ordinary-file-must-remain".utf8)
            try original.write(to: target)

            XCTAssertThrowsError(
                try location.prepare(),
                "\(nonDirectoryComponent) file unexpectedly prepared."
            ) { error in
                guard case JournalRepositorySupportError.unsafeSupportItem = error else {
                    return XCTFail("Unexpected non-directory error: \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
    }

    func testApplicationSupportNamespaceSwapFailsClosedWithoutWritingToReplacement() throws {
        let applicationSupport = try makeDirectory(prefix: "LocalJournalSupportSwap")
        let outside = try makeDirectory(prefix: "LocalJournalSupportSwapOutside")
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        defer { try? FileManager.default.removeItem(at: outside) }
        let sentinel = outside.appendingPathComponent("sentinel.txt")
        let sentinelData = Data("replacement-must-not-change".utf8)
        try sentinelData.write(to: sentinel)
        let outsideNames = try directoryNames(at: outside)
        let outsidePermissions = try permissions(at: outside)
        let outsideBackupExclusion = try isExcludedFromBackup(at: outside)
        let location = try JournalRepositorySupportLocation.applicationSupport(
            for: JournalRootID(identityMaterial: "production-namespace-swap"),
            applicationSupportURL: applicationSupport
        )
        let localJournal = applicationSupport.appendingPathComponent(
            "LocalJournal",
            isDirectory: true
        )
        let retained = applicationSupport.appendingPathComponent(
            "LocalJournal-retained",
            isDirectory: true
        )

        XCTAssertThrowsError(
            try location.prepare(beforeFinalValidation: {
                try FileManager.default.moveItem(at: localJournal, to: retained)
                try FileManager.default.createSymbolicLink(
                    at: localJournal,
                    withDestinationURL: outside
                )
            })
        ) { error in
            guard case JournalRepositorySupportError.supportIdentityChanged = error else {
                return XCTFail("Unexpected namespace-swap error: \(error)")
            }
        }
        XCTAssertEqual(try directoryNames(at: outside), outsideNames)
        XCTAssertEqual(try permissions(at: outside), outsidePermissions)
        XCTAssertEqual(try isExcludedFromBackup(at: outside), outsideBackupExclusion)
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelData)
    }

    func testCompositionRejectsSupportInsideJournalBeforeCreatingAnything() throws {
        let journal = try makeDirectory(prefix: "LocalJournalOverlapCanonical")
        defer { try? FileManager.default.removeItem(at: journal) }
        let location = try JournalRepositorySupportLocation(
            rootID: JournalRootID(identityMaterial: "overlap-root"),
            repositoriesRootURL: journal.appendingPathComponent(
                "private-recovery",
                isDirectory: true
            )
        )

        XCTAssertThrowsError(
            try JournalRepositoryComposition(
                journalRootURL: journal,
                supportLocation: location
            )
        ) { error in
            guard case JournalRepositorySupportError.supportOverlapsJournal = error else {
                return XCTFail("Unexpected overlap error: \(error)")
            }
        }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: journal,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }
}
