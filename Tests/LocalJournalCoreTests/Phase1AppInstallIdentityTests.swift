import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1AppInstallIdentityTests: XCTestCase {
    func testConcurrentCreatorsAndRelaunchReuseOneOpaqueIdentity() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundleID = "local.test.LocalJournal.concurrent"

        let identities = try await withThrowingTaskGroup(
            of: JournalAppInstallIdentity.self
        ) { group in
            for _ in 0..<64 {
                group.addTask {
                    try JournalAppInstallIdentity.loadOrCreate(
                        bundleIdentifier: bundleID,
                        applicationSupportBaseURL: root
                    )
                }
            }
            var values: [JournalAppInstallIdentity] = []
            for try await value in group {
                values.append(value)
            }
            return values
        }

        let first = try XCTUnwrap(identities.first)
        XCTAssertTrue(identities.allSatisfy { $0 == first })
        XCTAssertEqual(first.deviceIdentityDigest.count, 64)
        XCTAssertTrue(first.writerID.hasPrefix("writer-"))
        XCTAssertFalse(first.writerID.contains(bundleID))
        XCTAssertEqual(
            try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: bundleID,
                applicationSupportBaseURL: root
            ),
            first
        )

        let identityURL = try JournalAppInstallIdentity.identityFileURL(
            bundleIdentifier: bundleID,
            applicationSupportBaseURL: root
        )
        var information = stat()
        XCTAssertEqual(identityURL.path.withCString { Darwin.lstat($0, &information) }, 0)
        XCTAssertEqual(information.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(information.st_mode & 0o777, 0o600)
        XCTAssertEqual(information.st_nlink, 1)
        XCTAssertEqual(information.st_size, 36)

        let namespaceURL = identityURL.deletingLastPathComponent()
        var namespaceInformation = stat()
        XCTAssertEqual(
            namespaceURL.path.withCString { Darwin.lstat($0, &namespaceInformation) },
            0
        )
        XCTAssertEqual(namespaceInformation.st_mode & 0o777, 0o700)
        let identitiesURL = namespaceURL.deletingLastPathComponent()
        XCTAssertEqual(
            try identitiesURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
                .isExcludedFromBackup,
            true
        )
    }

    func testBundleNamespaceSeparatesOfficialAndLocalInstallations() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let official = try JournalAppInstallIdentity.loadOrCreate(
            bundleIdentifier: "com.example.daypost.LocalJournal",
            applicationSupportBaseURL: root
        )
        let local = try JournalAppInstallIdentity.loadOrCreate(
            bundleIdentifier: "com.example.daypost.LocalJournal.local",
            applicationSupportBaseURL: root
        )
        XCTAssertNotEqual(official, local)
        XCTAssertNotEqual(official.writerID, local.writerID)
        XCTAssertNotEqual(official.deviceIdentityDigest, local.deviceIdentityDigest)
    }

    func testCorruptExistingIdentityFailsWithoutRotation() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundleID = "local.test.LocalJournal.corrupt"
        _ = try JournalAppInstallIdentity.loadOrCreate(
            bundleIdentifier: bundleID,
            applicationSupportBaseURL: root
        )
        let identityURL = try JournalAppInstallIdentity.identityFileURL(
            bundleIdentifier: bundleID,
            applicationSupportBaseURL: root
        )
        let handle = try FileHandle(forWritingTo: identityURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(repeating: 120, count: 36))
        try handle.close()

        XCTAssertThrowsError(
            try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: bundleID,
                applicationSupportBaseURL: root
            )
        ) { error in
            XCTAssertEqual(error as? JournalAppInstallIdentityError, .corruptIdentity)
        }
        XCTAssertEqual(try Data(contentsOf: identityURL), Data(repeating: 120, count: 36))
    }

    func testIdentitySymlinkFailsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundleID = "local.test.LocalJournal.symlink"
        _ = try JournalAppInstallIdentity.loadOrCreate(
            bundleIdentifier: bundleID,
            applicationSupportBaseURL: root
        )
        let identityURL = try JournalAppInstallIdentity.identityFileURL(
            bundleIdentifier: bundleID,
            applicationSupportBaseURL: root
        )
        let target = root.appendingPathComponent("target")
        try Data(UUID().uuidString.lowercased().utf8).write(to: target)
        try FileManager.default.removeItem(at: identityURL)
        try FileManager.default.createSymbolicLink(at: identityURL, withDestinationURL: target)

        XCTAssertThrowsError(
            try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: bundleID,
                applicationSupportBaseURL: root
            )
        ) { error in
            XCTAssertEqual(error as? JournalAppInstallIdentityError, .unsafeIdentityFile)
        }
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: identityURL.path),
            target.path
        )
    }

    func testApplicationSupportAncestorSymlinkCannotRedirectIdentityWrites() throws {
        let container = try temporaryRoot()
        let outside = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: container) }
        defer { try? FileManager.default.removeItem(at: outside) }
        let linkedAncestor = container.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: linkedAncestor,
            withDestinationURL: outside
        )
        let requestedBase = linkedAncestor.appendingPathComponent(
            "Application Support",
            isDirectory: true
        )

        XCTAssertThrowsError(
            try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: "local.test.LocalJournal.ancestor-symlink",
                applicationSupportBaseURL: requestedBase
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalAppInstallIdentityError,
                .unsafeIdentityDirectory
            )
        }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: outside,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testMissingApplicationSupportPathIsCreatedWithoutFollowingComponents() throws {
        let container = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(
            "LocalJournalInstallIdentityMissingBase-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: container) }
        let base = container
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)

        let identity = try JournalAppInstallIdentity.loadOrCreate(
            bundleIdentifier: "local.test.LocalJournal.missing-base",
            applicationSupportBaseURL: base
        )

        XCTAssertEqual(identity.writerID.count, "writer-".count + 64)
        var information = stat()
        XCTAssertEqual(base.path.withCString { Darwin.lstat($0, &information) }, 0)
        XCTAssertEqual(information.st_mode & S_IFMT, S_IFDIR)
    }

    func testIOSApplicationContainerSystemAliasUsesDescriptorSafePrivateVarPath() {
        let publicURL = URL(
            fileURLWithPath:
                "/var/mobile/Containers/Data/Application/01234567-89AB-CDEF-0123-456789ABCDEF/Library/Application Support",
            isDirectory: true
        )
        let normalized = JournalAppInstallIdentity
            .descriptorSafeApplicationSupportBaseURL(
                publicURL,
                acceptsIOSContainerAlias: true
            )

        XCTAssertEqual(
            normalized.path,
            "/private/var/mobile/Containers/Data/Application/01234567-89AB-CDEF-0123-456789ABCDEF/Library/Application Support"
        )
        XCTAssertEqual(
            JournalAppInstallIdentity.descriptorSafeApplicationSupportBaseURL(
                publicURL,
                acceptsIOSContainerAlias: false
            ),
            publicURL
        )
    }

    func testIOSSystemAliasRewriteDoesNotAcceptOtherVarNamespaces() {
        let unrelated = URL(
            fileURLWithPath: "/var/tmp/LocalJournal/Application Support",
            isDirectory: true
        )
        XCTAssertEqual(
            JournalAppInstallIdentity.descriptorSafeApplicationSupportBaseURL(
                unrelated,
                acceptsIOSContainerAlias: true
            ),
            unrelated
        )
    }

    private func temporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(
            "LocalJournalInstallIdentityTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
