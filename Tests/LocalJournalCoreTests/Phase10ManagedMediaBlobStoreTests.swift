import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase10ManagedMediaBlobStoreTests: XCTestCase {
    private var fixtureRootURL: URL!
    private var sourceRootURL: URL!
    private var storeRootURL: URL!
    private var restoreRootURL: URL!

    override func setUpWithError() throws {
        fixtureRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournal-Phase10ManagedMedia-\(UUID().uuidString)",
                isDirectory: true
            )
        sourceRootURL = fixtureRootURL.appendingPathComponent(
            "authorized-source",
            isDirectory: true
        )
        storeRootURL = fixtureRootURL.appendingPathComponent(
            "managed-store",
            isDirectory: true
        )
        restoreRootURL = fixtureRootURL.appendingPathComponent(
            "authorized-restore",
            isDirectory: true
        )
        for directory in [fixtureRootURL!, sourceRootURL!, storeRootURL!, restoreRootURL!] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    override func tearDownWithError() throws {
        if let fixtureRootURL {
            try? FileManager.default.removeItem(at: fixtureRootURL)
        }
        fixtureRootURL = nil
        sourceRootURL = nil
        storeRootURL = nil
        restoreRootURL = nil
    }

    func testExplicitConsentImportsImmutableContentAddressedBlobAndReadsByteExact()
        throws
    {
        let bytes = deterministicBytes(count: 196_613)
        let sourceURL = try writeSource(
            bytes,
            relativePath: "album/original.bin"
        )
        let sourceBefore = try Data(contentsOf: sourceURL)
        let store = try makeStore()

        let identity = try store.importBlob(
            relativeSourcePath: "album/original.bin",
            consent: .explicitlyGranted
        )

        XCTAssertEqual(identity.sha256, sha256(bytes))
        XCTAssertEqual(identity.byteCount, Int64(bytes.count))
        XCTAssertEqual(
            identity.fileName,
            "\(sha256(bytes))-\(bytes.count)"
        )
        let blobURL = storeRootURL.appendingPathComponent(identity.fileName)
        XCTAssertEqual(try Data(contentsOf: blobURL), bytes)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBefore)
        try store.verifyBlob(identity)
        XCTAssertEqual(
            try store.readBlob(
                identity,
                maximumByteCount: Int64(bytes.count)
            ),
            bytes
        )
        XCTAssertTrue(try stagingNames(in: storeRootURL).isEmpty)
    }

    func testConsentAndRelativePathValidationFailBeforeAnyStoreMutation() throws {
        _ = try writeSource(Data("private".utf8), relativePath: "private.bin")
        let store = try makeStore()

        assertBlobError(.consentRequired) {
            _ = try store.importBlob(
                relativeSourcePath: "private.bin",
                consent: .denied
            )
        }
        for path in [
            "",
            "/tmp/private.bin",
            ".",
            "..",
            "../private.bin",
            "nested/../private.bin",
            "nested/./private.bin",
            "nested//private.bin",
        ] {
            assertBlobError(.invalidRelativePath) {
                _ = try store.importBlob(
                    relativeSourcePath: path,
                    consent: .explicitlyGranted
                )
            }
        }

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                atPath: storeRootURL.path
            ),
            []
        )
    }

    func testSymlinkedAndNonRegularSourceInputsFailClosed() throws {
        let bytes = Data("source".utf8)
        let originalURL = try writeSource(bytes, relativePath: "real/original.bin")
        let finalSymlinkURL = sourceRootURL.appendingPathComponent("final-link.bin")
        try FileManager.default.createSymbolicLink(
            at: finalSymlinkURL,
            withDestinationURL: originalURL
        )
        let directoryURL = sourceRootURL.appendingPathComponent(
            "directory-input",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )
        let linkedDirectoryURL = sourceRootURL.appendingPathComponent(
            "linked-directory",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: linkedDirectoryURL,
            withDestinationURL: originalURL.deletingLastPathComponent()
        )
        let store = try makeStore()

        assertBlobError(.sourceRejected) {
            _ = try store.importBlob(
                relativeSourcePath: "final-link.bin",
                consent: .explicitlyGranted
            )
        }
        assertBlobError(.sourceRejected) {
            _ = try store.importBlob(
                relativeSourcePath: "linked-directory/original.bin",
                consent: .explicitlyGranted
            )
        }
        assertBlobError(.sourceNotRegularFile) {
            _ = try store.importBlob(
                relativeSourcePath: "directory-input",
                consent: .explicitlyGranted
            )
        }
        XCTAssertTrue(try stagingNames(in: storeRootURL).isEmpty)
    }

    func testSymlinkedRootsAndPreexistingDestinationSymlinkFailClosed() throws {
        let sourceRootSymlink = fixtureRootURL.appendingPathComponent(
            "source-root-link",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: sourceRootSymlink,
            withDestinationURL: sourceRootURL
        )
        assertBlobError(.unsafeSourceRoot) {
            _ = try JournalManagedMediaBlobStore(
                authorizedSourceRoot: sourceRootSymlink,
                storeRoot: storeRootURL
            )
        }

        let storeRootSymlink = fixtureRootURL.appendingPathComponent(
            "store-root-link",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: storeRootSymlink,
            withDestinationURL: storeRootURL
        )
        assertBlobError(.unsafeStoreRoot) {
            _ = try JournalManagedMediaBlobStore(
                authorizedSourceRoot: sourceRootURL,
                storeRoot: storeRootSymlink
            )
        }

        let bytes = Data("destination-symlink".utf8)
        _ = try writeSource(bytes, relativePath: "asset.bin")
        let identity = try expectedIdentity(bytes)
        let outsideURL = fixtureRootURL.appendingPathComponent("outside.bin")
        try Data("outside".utf8).write(to: outsideURL)
        let destinationURL = storeRootURL.appendingPathComponent(identity.fileName)
        try FileManager.default.createSymbolicLink(
            at: destinationURL,
            withDestinationURL: outsideURL
        )
        let store = try makeStore()

        assertBlobError(.destinationRejected) {
            _ = try store.importBlob(
                relativeSourcePath: "asset.bin",
                consent: .explicitlyGranted
            )
        }
        XCTAssertEqual(try Data(contentsOf: outsideURL), Data("outside".utf8))
        XCTAssertTrue(try stagingNames(in: storeRootURL).isEmpty)
    }

    func testExactPreexistingBlobDeduplicatesAndMismatchFailsClosed() throws {
        let bytes = deterministicBytes(count: 131_081)
        _ = try writeSource(bytes, relativePath: "duplicate.bin")
        let store = try makeStore()
        let first = try store.importBlob(
            relativeSourcePath: "duplicate.bin",
            consent: .explicitlyGranted
        )
        let listingAfterFirst = try FileManager.default.contentsOfDirectory(
            atPath: storeRootURL.path
        )

        let duplicate = try store.importBlob(
            relativeSourcePath: "duplicate.bin",
            consent: .explicitlyGranted
        )

        XCTAssertEqual(duplicate, first)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storeRootURL.path),
            listingAfterFirst
        )

        let blobURL = storeRootURL.appendingPathComponent(first.fileName)
        XCTAssertEqual(Darwin.chmod(blobURL.path, S_IRUSR | S_IWUSR), 0)
        let corrupt = Data(repeating: 0xA5, count: bytes.count)
        try corrupt.write(to: blobURL)
        XCTAssertEqual(Darwin.chmod(blobURL.path, S_IRUSR), 0)

        assertBlobError(.blobMismatch) {
            _ = try store.importBlob(
                relativeSourcePath: "duplicate.bin",
                consent: .explicitlyGranted
            )
        }
        XCTAssertEqual(try Data(contentsOf: blobURL), corrupt)
        XCTAssertTrue(try stagingNames(in: storeRootURL).isEmpty)
    }

    func testInjectedImportFaultsPreserveSourceAndPriorDestinationAndCleanOnlyOwnedStage()
        throws
    {
        let bytes = deterministicBytes(count: 131_079)
        let sourceURL = try writeSource(bytes, relativePath: "fault.bin")
        let sourceBefore = try Data(contentsOf: sourceURL)
        let identity = try expectedIdentity(bytes)
        let priorDestinationURL = storeRootURL.appendingPathComponent(
            identity.fileName
        )
        let priorDestination = Data("prior-destination".utf8)
        try priorDestination.write(to: priorDestinationURL)
        XCTAssertEqual(Darwin.chmod(priorDestinationURL.path, S_IRUSR), 0)
        let unrelatedStagingURL = storeRootURL.appendingPathComponent(
            "user-owned.staging"
        )
        try Data("unrelated".utf8).write(to: unrelatedStagingURL)
        let store = try makeStore()

        for fault in [
            JournalManagedMediaBlobStoreFault.beforePublish,
            .writeFailure(afterByteCount: 1),
        ] {
            assertBlobError(.injectedFailure(fault)) {
                _ = try store.importBlob(
                    relativeSourcePath: "fault.bin",
                    consent: .explicitlyGranted,
                    fault: fault
                )
            }
            XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBefore)
            XCTAssertEqual(
                try Data(contentsOf: priorDestinationURL),
                priorDestination
            )
            XCTAssertEqual(
                try Data(contentsOf: unrelatedStagingURL),
                Data("unrelated".utf8)
            )
            XCTAssertTrue(try stagingNames(in: storeRootURL).isEmpty)
        }
    }

    func testVerifyAndReadRejectTamperedBlobWithoutChangingIt() throws {
        let bytes = Data("verified-original".utf8)
        _ = try writeSource(bytes, relativePath: "verified.bin")
        let store = try makeStore()
        let identity = try store.importBlob(
            relativeSourcePath: "verified.bin",
            consent: .explicitlyGranted
        )
        let blobURL = storeRootURL.appendingPathComponent(identity.fileName)
        XCTAssertEqual(Darwin.chmod(blobURL.path, S_IRUSR | S_IWUSR), 0)
        let tampered = Data("tampered-content!".utf8)
        XCTAssertEqual(tampered.count, bytes.count)
        try tampered.write(to: blobURL)
        XCTAssertEqual(Darwin.chmod(blobURL.path, S_IRUSR), 0)

        assertBlobError(.blobMismatch) {
            try store.verifyBlob(identity)
        }
        assertBlobError(.blobMismatch) {
            _ = try store.readBlob(
                identity,
                maximumByteCount: Int64(bytes.count)
            )
        }
        XCTAssertEqual(try Data(contentsOf: blobURL), tampered)
    }

    func testRestoreRehashesAndAtomicallyPublishesByteExactToExplicitNewLocation()
        throws
    {
        let bytes = deterministicBytes(count: 262_151)
        _ = try writeSource(bytes, relativePath: "restore-source.bin")
        let store = try makeStore()
        let identity = try store.importBlob(
            relativeSourcePath: "restore-source.bin",
            consent: .explicitlyGranted
        )
        let nestedRestoreURL = restoreRootURL.appendingPathComponent(
            "nested",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: nestedRestoreURL,
            withIntermediateDirectories: false
        )

        let restoredURL = try store.restoreBlob(
            identity,
            toAuthorizedRoot: restoreRootURL,
            relativeDestinationPath: "nested/restored.bin"
        )

        XCTAssertEqual(
            restoredURL,
            nestedRestoreURL.appendingPathComponent("restored.bin")
        )
        XCTAssertEqual(try Data(contentsOf: restoredURL), bytes)
        try store.verifyBlob(identity)
        XCTAssertTrue(try stagingNames(in: nestedRestoreURL).isEmpty)
    }

    func testRestoreRejectsTraversalSymlinkExistingDestinationAndCleansFaultStages()
        throws
    {
        let bytes = deterministicBytes(count: 98_311)
        _ = try writeSource(bytes, relativePath: "restore-fault.bin")
        let store = try makeStore()
        let identity = try store.importBlob(
            relativeSourcePath: "restore-fault.bin",
            consent: .explicitlyGranted
        )

        assertBlobError(.invalidRelativePath) {
            _ = try store.restoreBlob(
                identity,
                toAuthorizedRoot: restoreRootURL,
                relativeDestinationPath: "../outside.bin"
            )
        }

        let outsideDirectoryURL = fixtureRootURL.appendingPathComponent(
            "outside-restore",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: outsideDirectoryURL,
            withIntermediateDirectories: false
        )
        let linkedDirectoryURL = restoreRootURL.appendingPathComponent(
            "linked",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: linkedDirectoryURL,
            withDestinationURL: outsideDirectoryURL
        )
        assertBlobError(.destinationRejected) {
            _ = try store.restoreBlob(
                identity,
                toAuthorizedRoot: restoreRootURL,
                relativeDestinationPath: "linked/restored.bin"
            )
        }

        let existingURL = restoreRootURL.appendingPathComponent("existing.bin")
        let existingBytes = Data("existing".utf8)
        try existingBytes.write(to: existingURL)
        assertBlobError(.destinationAlreadyExists) {
            _ = try store.restoreBlob(
                identity,
                toAuthorizedRoot: restoreRootURL,
                relativeDestinationPath: "existing.bin"
            )
        }
        XCTAssertEqual(try Data(contentsOf: existingURL), existingBytes)

        for fault in [
            JournalManagedMediaBlobStoreFault.beforePublish,
            .writeFailure(afterByteCount: 1),
        ] {
            let relativePath = "fault-\(fault.description).bin"
            let destinationURL = restoreRootURL.appendingPathComponent(
                relativePath
            )
            assertBlobError(.injectedFailure(fault)) {
                _ = try store.restoreBlob(
                    identity,
                    toAuthorizedRoot: restoreRootURL,
                    relativeDestinationPath: relativePath,
                    fault: fault
                )
            }
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: destinationURL.path)
            )
            XCTAssertTrue(try stagingNames(in: restoreRootURL).isEmpty)
        }
    }

    private func makeStore() throws -> JournalManagedMediaBlobStore {
        try JournalManagedMediaBlobStore(
            authorizedSourceRoot: sourceRootURL,
            storeRoot: storeRootURL
        )
    }

    @discardableResult
    private func writeSource(
        _ data: Data,
        relativePath: String
    ) throws -> URL {
        let destinationURL = sourceRootURL.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destinationURL)
        return destinationURL
    }

    private func expectedIdentity(
        _ data: Data
    ) throws -> JournalManagedMediaBlobIdentity {
        try JournalManagedMediaBlobIdentity(
            sha256: sha256(data),
            byteCount: Int64(data.count)
        )
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func deterministicBytes(count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    private func stagingNames(in directoryURL: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
            .filter {
                $0.hasPrefix(".localjournal-managed-media-")
                    && $0.hasSuffix(".staging")
            }
    }

    private func assertBlobError(
        _ expected: JournalManagedMediaBlobStoreError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(
            try operation(),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedMediaBlobStoreError,
                expected,
                file: file,
                line: line
            )
        }
    }
}
