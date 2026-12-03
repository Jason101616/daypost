import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

enum JournalManagedAuthorityFinalFixedPointError:
    Error,
    Equatable,
    Sendable
{
    case fixtureAuthorityRejected
    case writerLeaseRejected
    case boundaryMismatch
    case unsafeLegacySource
    case unexplainedMismatch
    case invalidObservation
    case observationContextMismatch
    case fixedPointNotEstablished
    case sourceChanged
    case injectedFailure
}

enum JournalManagedAuthorityFinalFixedPointCheckpoint:
    Equatable,
    Sendable
{
    case afterSourceDiscoveryBeforeRead
    case afterSourceReadBeforePathRevalidation
    case beforeProofReturn
}

/// One verifier-derived scan receipt. Construction is intentionally
/// module-internal and non-Codable so callers cannot submit path or fingerprint
/// claims as a substitute for scanning the task-owned source.
struct JournalManagedAuthorityFinalFixedPointObservation:
    @unchecked Sendable
{
    let context: JournalLegacyParityScanContext
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt

    fileprivate let sourceFingerprint: JournalLegacySourceFingerprint
    fileprivate let runID: UUID
    fileprivate let fixtureRunAuthorityDigest: String
    fileprivate let writerLease: JournalRepositoryLock.CutoverLease
}

/// Content-free proof of two compatible fixed-point observations under one
/// exact task-owned run verification and writer lease. It deliberately retains
/// both opaque authority objects and has no Codable conformance.
struct JournalManagedAuthorityFinalFixedPointProof:
    @unchecked Sendable
{
    let runID: UUID
    let fixtureRunAuthorityDigest: String
    let sourceFingerprintDigest: String
    let contextDigest: String
    let managedTargetIntegrityGeneration: Int64
    let finalReceiptDigest: String

    private let runVerification: JournalTaskOwnedFixtureRunVerification
    private let writerLease: JournalRepositoryLock.CutoverLease

    fileprivate init(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease,
        fixtureRunAuthorityDigest: String,
        sourceFingerprint: JournalLegacySourceFingerprint,
        observation: JournalManagedAuthorityFinalFixedPointObservation
    ) {
        self.runVerification = runVerification
        self.writerLease = writerLease
        runID = runVerification.layout.runID
        self.fixtureRunAuthorityDigest = fixtureRunAuthorityDigest
        sourceFingerprintDigest = sourceFingerprint.fingerprintDigest
        contextDigest = observation.context.contextDigest
        managedTargetIntegrityGeneration =
            observation.context.managedTargetIntegrityGeneration
        finalReceiptDigest = observation.receipt.receiptDigest
    }

    func revalidateHeldBoundary() throws {
        let observed = try JournalManagedAuthorityFinalFixedPointVerifier
            .validateBoundary(
                runVerification: runVerification,
                writerLease: writerLease
            )
        guard observed == fixtureRunAuthorityDigest else {
            throw JournalManagedAuthorityFinalFixedPointError
                .fixtureAuthorityRejected
        }
    }
}

struct JournalManagedAuthorityFinalFixedPointVerifier: Sendable {
    func observe(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease,
        inventory: JournalLegacyValidatedInventory,
        context: JournalLegacyParityScanContext,
        report: JournalLegacyParityReport,
        faultInjector: (
            @Sendable (
                JournalManagedAuthorityFinalFixedPointCheckpoint
            ) throws -> Void
        )? = nil
    ) throws -> JournalManagedAuthorityFinalFixedPointObservation {
        guard report.unexplainedMismatchCount == 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unexplainedMismatch
        }
        let fixtureDigest = try Self.validateBoundary(
            runVerification: runVerification,
            writerLease: writerLease
        )
        let first = try Self.fingerprint(
            inventory: inventory,
            rootURL: runVerification.layout.legacyRootURL,
            expectedRootIdentity: writerLease.rootIdentity,
            faultInjector: faultInjector
        )
        try runVerification.revalidate()
        try writerLease.revalidateAnchor()
        let second = try Self.fingerprint(
            inventory: inventory,
            rootURL: runVerification.layout.legacyRootURL,
            expectedRootIdentity: writerLease.rootIdentity,
            faultInjector: faultInjector
        )
        guard first == second else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        _ = try Self.validateBoundary(
            runVerification: runVerification,
            writerLease: writerLease
        )
        return JournalManagedAuthorityFinalFixedPointObservation(
            context: context,
            report: report,
            receipt: try JournalLegacyParityScanReceipt(
                context: context,
                sourceFingerprint: second,
                report: report
            ),
            sourceFingerprint: second,
            runID: runVerification.layout.runID,
            fixtureRunAuthorityDigest: fixtureDigest,
            writerLease: writerLease
        )
    }

    func verify(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease,
        inventory: JournalLegacyValidatedInventory,
        firstObservation: JournalManagedAuthorityFinalFixedPointObservation,
        secondObservation: JournalManagedAuthorityFinalFixedPointObservation,
        faultInjector: (
            @Sendable (
                JournalManagedAuthorityFinalFixedPointCheckpoint
            ) throws -> Void
        )? = nil
    ) throws -> JournalManagedAuthorityFinalFixedPointProof {
        let fixtureDigest = try Self.validateBoundary(
            runVerification: runVerification,
            writerLease: writerLease
        )
        try Self.validate(
            observation: firstObservation,
            runVerification: runVerification,
            writerLease: writerLease,
            fixtureDigest: fixtureDigest
        )
        try Self.validate(
            observation: secondObservation,
            runVerification: runVerification,
            writerLease: writerLease,
            fixtureDigest: fixtureDigest
        )
        guard firstObservation.context == secondObservation.context,
              firstObservation.context.managedTargetIntegrityGeneration
                == secondObservation.context
                    .managedTargetIntegrityGeneration else {
            throw JournalManagedAuthorityFinalFixedPointError
                .observationContextMismatch
        }

        switch JournalLegacyParityGate.evaluate(
            report: secondObservation.report,
            context: secondObservation.context,
            sourceFingerprintBefore: firstObservation.sourceFingerprint,
            sourceFingerprintAfter: secondObservation.sourceFingerprint,
            previousScan: firstObservation.receipt
        ) {
        case .advanceEligible:
            break
        case .noGo(.sourceFingerprintChanged), .noGo(.fixedPointChanged):
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        case .noGo(.unexplainedMismatch):
            throw JournalManagedAuthorityFinalFixedPointError
                .unexplainedMismatch
        case .noGo(.receiptContextMismatch):
            throw JournalManagedAuthorityFinalFixedPointError
                .observationContextMismatch
        case .noGo(.fixedPointNotEstablished):
            throw JournalManagedAuthorityFinalFixedPointError
                .fixedPointNotEstablished
        }

        let beforeHook = try Self.fingerprint(
            inventory: inventory,
            rootURL: runVerification.layout.legacyRootURL,
            expectedRootIdentity: writerLease.rootIdentity
        )
        guard beforeHook == secondObservation.sourceFingerprint else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        do {
            try faultInjector?(.beforeProofReturn)
        } catch {
            throw JournalManagedAuthorityFinalFixedPointError.injectedFailure
        }
        let afterHook = try Self.fingerprint(
            inventory: inventory,
            rootURL: runVerification.layout.legacyRootURL,
            expectedRootIdentity: writerLease.rootIdentity
        )
        guard beforeHook == afterHook else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        _ = try Self.validateBoundary(
            runVerification: runVerification,
            writerLease: writerLease
        )
        return JournalManagedAuthorityFinalFixedPointProof(
            runVerification: runVerification,
            writerLease: writerLease,
            fixtureRunAuthorityDigest: fixtureDigest,
            sourceFingerprint: afterHook,
            observation: secondObservation
        )
    }

    fileprivate static func validateBoundary(
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease
    ) throws -> String {
        do {
            try runVerification.revalidate()
        } catch {
            throw JournalManagedAuthorityFinalFixedPointError
                .fixtureAuthorityRejected
        }
        do {
            try writerLease.revalidateAnchor()
        } catch {
            throw JournalManagedAuthorityFinalFixedPointError
                .writerLeaseRejected
        }
        let expectedRoot = runVerification.layout.legacyRootURL
            .standardizedFileURL
        guard writerLease.rootURL.standardizedFileURL == expectedRoot else {
            throw JournalManagedAuthorityFinalFixedPointError.boundaryMismatch
        }
        let observed = try rootIdentity(at: expectedRoot)
        guard observed == writerLease.rootIdentity else {
            throw JournalManagedAuthorityFinalFixedPointError.boundaryMismatch
        }
        do {
            return try runVerification.fixtureRunAuthorityDigest()
        } catch {
            throw JournalManagedAuthorityFinalFixedPointError
                .fixtureAuthorityRejected
        }
    }

    private static func validate(
        observation: JournalManagedAuthorityFinalFixedPointObservation,
        runVerification: JournalTaskOwnedFixtureRunVerification,
        writerLease: JournalRepositoryLock.CutoverLease,
        fixtureDigest: String
    ) throws {
        guard observation.runID == runVerification.layout.runID,
              observation.fixtureRunAuthorityDigest == fixtureDigest,
              observation.writerLease === writerLease,
              observation.report.unexplainedMismatchCount == 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .invalidObservation
        }
        let expected = try JournalLegacyParityScanReceipt(
            context: observation.context,
            sourceFingerprint: observation.sourceFingerprint,
            report: observation.report
        )
        guard expected == observation.receipt else {
            throw JournalManagedAuthorityFinalFixedPointError
                .invalidObservation
        }
    }

    private static func fingerprint(
        inventory: JournalLegacyValidatedInventory,
        rootURL: URL,
        expectedRootIdentity: JournalRepositoryRootIdentity,
        faultInjector: (
            @Sendable (
                JournalManagedAuthorityFinalFixedPointCheckpoint
            ) throws -> Void
        )? = nil
    ) throws -> JournalLegacySourceFingerprint {
        do {
            return try LegacySourceScanner.scan(
                inventory: inventory,
                rootURL: rootURL,
                expectedRootIdentity: expectedRootIdentity,
                faultInjector: faultInjector
            )
        } catch let error as JournalManagedAuthorityFinalFixedPointError {
            throw error
        } catch {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
    }

    private static func rootIdentity(
        at url: URL
    ) throws -> JournalRepositoryRootIdentity {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFDIR else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        var fileSystem = statfs()
        guard statfs(url.path, &fileSystem) == 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        return JournalRepositoryRootIdentity(
            volumeDevice: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            fileSystemIDHigh: UInt32(
                bitPattern: fileSystem.f_fsid.val.0
            ),
            fileSystemIDLow: UInt32(
                bitPattern: fileSystem.f_fsid.val.1
            ),
            birthTimeSeconds: Int64(
                information.st_birthtimespec.tv_sec
            ),
            birthTimeNanoseconds: Int64(
                information.st_birthtimespec.tv_nsec
            ),
            generation: UInt32(information.st_gen)
        )
    }
}

private enum LegacySourceScanner {
    private final class RetainedDirectory {
        let descriptor: Int32
        let relativePath: String
        let information: stat
        let parentDescriptor: Int32?
        let nameInParent: String?
        var expectedChildren: [Entry] = []

        init(
            descriptor: Int32,
            relativePath: String,
            information: stat,
            parentDescriptor: Int32?,
            nameInParent: String?
        ) {
            self.descriptor = descriptor
            self.relativePath = relativePath
            self.information = information
            self.parentDescriptor = parentDescriptor
            self.nameInParent = nameInParent
        }

        deinit {
            _ = Darwin.close(descriptor)
        }
    }

    private struct Entry {
        let name: String
        let relativePath: String
        let information: stat
    }

    private struct FileItem {
        let parent: RetainedDirectory
        let entry: Entry
    }

    static func scan(
        inventory: JournalLegacyValidatedInventory,
        rootURL: URL,
        expectedRootIdentity: JournalRepositoryRootIdentity,
        faultInjector: (
            @Sendable (
                JournalManagedAuthorityFinalFixedPointCheckpoint
            ) throws -> Void
        )?
    ) throws -> JournalLegacySourceFingerprint {
        let rootDescriptor = rootURL.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return Int32(-1) }
            return Darwin.open(
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard rootDescriptor >= 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        var scannerOwnsRootDescriptor = true
        defer {
            if scannerOwnsRootDescriptor {
                _ = Darwin.close(rootDescriptor)
            }
        }
        var rootInformation = stat()
        guard Darwin.fstat(rootDescriptor, &rootInformation) == 0,
              try rootIdentity(
                rootInformation,
                descriptor: rootDescriptor
              ) == expectedRootIdentity,
              try pathIdentity(at: rootURL) == expectedRootIdentity else {
            throw JournalManagedAuthorityFinalFixedPointError
                .boundaryMismatch
        }

        let root = RetainedDirectory(
            descriptor: rootDescriptor,
            relativePath: "",
            information: rootInformation,
            parentDescriptor: nil,
            nameInParent: nil
        )
        scannerOwnsRootDescriptor = false
        var directories = [root]
        var files: [FileItem] = []
        try discover(
            directory: root,
            directories: &directories,
            files: &files
        )
        directories.sort { $0.relativePath < $1.relativePath }
        files.sort {
            $0.entry.relativePath < $1.entry.relativePath
        }
        try faultInjector?(.afterSourceDiscoveryBeforeRead)

        var contentMaterial = Data()
        var metadataMaterial = Data()
        for directory in directories {
            appendRecord(
                kind: 0x44,
                relativePath: directory.relativePath,
                mode: directory.information.st_mode,
                size: 0,
                digest: nil,
                to: &metadataMaterial
            )
        }

        var totalByteCount: Int64 = 0
        for file in files {
            let fileDigest = try readDigest(file)
            let size = Int64(file.entry.information.st_size)
            let (sum, overflow) = totalByteCount
                .addingReportingOverflow(size)
            guard !overflow else {
                throw JournalManagedAuthorityFinalFixedPointError
                    .unsafeLegacySource
            }
            totalByteCount = sum
            appendRecord(
                kind: 0x46,
                relativePath: file.entry.relativePath,
                mode: file.entry.information.st_mode,
                size: size,
                digest: fileDigest,
                to: &contentMaterial
            )
            appendRecord(
                kind: 0x46,
                relativePath: file.entry.relativePath,
                mode: file.entry.information.st_mode,
                size: size,
                digest: nil,
                to: &metadataMaterial
            )
        }
        try faultInjector?(.afterSourceReadBeforePathRevalidation)

        for directory in directories {
            try revalidate(directory)
        }
        guard try pathIdentity(at: rootURL) == expectedRootIdentity else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }

        return try JournalLegacySourceFingerprint(
            regularFileCount: files.count,
            directoryCount: directories.count,
            totalByteCount: totalByteCount,
            canonicalListingDigest: inventory.sourceFingerprint,
            sourcePairSetDigest: digest(
                domain: "LocalJournal.FinalFixedPoint.SourceContent.v1",
                data: contentMaterial
            ),
            metadataDigest: digest(
                domain: "LocalJournal.FinalFixedPoint.SourceMetadata.v1",
                data: metadataMaterial
            )
        )
    }

    private static func discover(
        directory: RetainedDirectory,
        directories: inout [RetainedDirectory],
        files: inout [FileItem]
    ) throws {
        let entries = try enumerate(directory)
        directory.expectedChildren = entries
        for entry in entries {
            switch entry.information.st_mode & S_IFMT {
            case S_IFDIR:
                let descriptor = entry.name.withCString {
                    Darwin.openat(
                        directory.descriptor,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                    )
                }
                guard descriptor >= 0 else {
                    throw JournalManagedAuthorityFinalFixedPointError
                        .sourceChanged
                }
                var opened = stat()
                guard Darwin.fstat(descriptor, &opened) == 0,
                      sameIdentity(entry.information, opened),
                      isDirectory(opened) else {
                    _ = Darwin.close(descriptor)
                    throw JournalManagedAuthorityFinalFixedPointError
                        .sourceChanged
                }
                let child = RetainedDirectory(
                    descriptor: descriptor,
                    relativePath: entry.relativePath,
                    information: opened,
                    parentDescriptor: directory.descriptor,
                    nameInParent: entry.name
                )
                directories.append(child)
                try discover(
                    directory: child,
                    directories: &directories,
                    files: &files
                )
            case S_IFREG:
                guard entry.information.st_nlink == 1,
                      entry.information.st_size >= 0 else {
                    throw JournalManagedAuthorityFinalFixedPointError
                        .unsafeLegacySource
                }
                files.append(FileItem(parent: directory, entry: entry))
            default:
                throw JournalManagedAuthorityFinalFixedPointError
                    .unsafeLegacySource
            }
        }
    }

    private static func enumerate(
        _ directory: RetainedDirectory
    ) throws -> [Entry] {
        let enumerationDescriptor = ".".withCString {
            Darwin.openat(
                directory.descriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard enumerationDescriptor >= 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        var reopened = stat()
        guard Darwin.fstat(enumerationDescriptor, &reopened) == 0,
              sameIdentity(directory.information, reopened),
              isDirectory(reopened) else {
            _ = Darwin.close(enumerationDescriptor)
            throw JournalManagedAuthorityFinalFixedPointError
                .sourceChanged
        }
        guard let stream = Darwin.fdopendir(enumerationDescriptor) else {
            _ = Darwin.close(enumerationDescriptor)
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        defer { _ = Darwin.closedir(stream) }

        var names: [String] = []
        while true {
            errno = 0
            guard let raw = Darwin.readdir(stream) else {
                guard errno == 0 else {
                    throw JournalManagedAuthorityFinalFixedPointError
                        .unsafeLegacySource
                }
                break
            }
            let length = Int(raw.pointee.d_namlen)
            let name = withUnsafePointer(to: &raw.pointee.d_name) {
                pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: length + 1
                ) {
                    String(validatingCString: $0)
                }
            }
            guard let name, !name.contains("/") else {
                throw JournalManagedAuthorityFinalFixedPointError
                    .unsafeLegacySource
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        names.sort()
        guard Set(names).count == names.count else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }

        return try names.map { name in
            var information = stat()
            let result = name.withCString {
                Darwin.fstatat(
                    directory.descriptor,
                    $0,
                    &information,
                    AT_SYMLINK_NOFOLLOW
                )
            }
            guard result == 0 else {
                throw JournalManagedAuthorityFinalFixedPointError
                    .sourceChanged
            }
            return Entry(
                name: name,
                relativePath: directory.relativePath.isEmpty
                    ? name
                    : "\(directory.relativePath)/\(name)",
                information: information
            )
        }
    }

    private static func readDigest(_ file: FileItem) throws -> Data {
        let descriptor = file.entry.name.withCString {
            Darwin.openat(
                file.parent.descriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        defer { _ = Darwin.close(descriptor) }
        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0,
              sameIdentity(file.entry.information, opened),
              stableFile(file.entry.information, opened),
              isSafeRegularFile(opened) else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw JournalManagedAuthorityFinalFixedPointError
                    .unsafeLegacySource
            }
            hasher.update(data: Data(buffer.prefix(count)))
        }

        var descriptorAfter = stat()
        var pathAfter = stat()
        let pathResult = file.entry.name.withCString {
            Darwin.fstatat(
                file.parent.descriptor,
                $0,
                &pathAfter,
                AT_SYMLINK_NOFOLLOW
            )
        }
        guard Darwin.fstat(descriptor, &descriptorAfter) == 0,
              pathResult == 0,
              stableFile(opened, descriptorAfter),
              stableFile(opened, pathAfter),
              sameIdentity(opened, pathAfter) else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        return Data(hasher.finalize())
    }

    private static func revalidate(
        _ directory: RetainedDirectory
    ) throws {
        var descriptorAfter = stat()
        guard Darwin.fstat(
                directory.descriptor,
                &descriptorAfter
              ) == 0,
              sameIdentity(directory.information, descriptorAfter),
              isDirectory(descriptorAfter) else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        if let parent = directory.parentDescriptor,
           let name = directory.nameInParent {
            var pathAfter = stat()
            let result = name.withCString {
                Darwin.fstatat(
                    parent,
                    $0,
                    &pathAfter,
                    AT_SYMLINK_NOFOLLOW
                )
            }
            guard result == 0,
                  sameIdentity(directory.information, pathAfter),
                  isDirectory(pathAfter) else {
                throw JournalManagedAuthorityFinalFixedPointError
                    .sourceChanged
            }
        }

        let currentChildren = try enumerate(directory)
        guard currentChildren.count == directory.expectedChildren.count else {
            throw JournalManagedAuthorityFinalFixedPointError.sourceChanged
        }
        for (expected, current) in zip(
            directory.expectedChildren,
            currentChildren
        ) {
            guard expected.name == current.name,
                  expected.relativePath == current.relativePath,
                  sameIdentity(expected.information, current.information),
                  sameShape(expected.information, current.information) else {
                throw JournalManagedAuthorityFinalFixedPointError
                    .sourceChanged
            }
        }
    }

    private static func isDirectory(_ information: stat) -> Bool {
        (information.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isSafeRegularFile(_ information: stat) -> Bool {
        (information.st_mode & S_IFMT) == S_IFREG
            && information.st_nlink == 1
            && information.st_size >= 0
    }

    private static func sameIdentity(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev
            && first.st_ino == second.st_ino
            && first.st_birthtimespec.tv_sec
                == second.st_birthtimespec.tv_sec
            && first.st_birthtimespec.tv_nsec
                == second.st_birthtimespec.tv_nsec
            && first.st_gen == second.st_gen
    }

    private static func sameShape(_ first: stat, _ second: stat) -> Bool {
        (first.st_mode & S_IFMT) == (second.st_mode & S_IFMT)
            && (first.st_mode & 0o7777) == (second.st_mode & 0o7777)
            && first.st_nlink == second.st_nlink
            && ((first.st_mode & S_IFMT) == S_IFDIR
                || first.st_size == second.st_size)
    }

    private static func stableFile(_ first: stat, _ second: stat) -> Bool {
        sameIdentity(first, second)
            && sameShape(first, second)
            && first.st_size == second.st_size
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
            && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
            && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }

    private static func rootIdentity(
        _ information: stat,
        descriptor: Int32
    ) throws -> JournalRepositoryRootIdentity {
        var fileSystem = statfs()
        guard Darwin.fstatfs(descriptor, &fileSystem) == 0 else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        return JournalRepositoryRootIdentity(
            volumeDevice: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            fileSystemIDHigh: UInt32(
                bitPattern: fileSystem.f_fsid.val.0
            ),
            fileSystemIDLow: UInt32(
                bitPattern: fileSystem.f_fsid.val.1
            ),
            birthTimeSeconds: Int64(
                information.st_birthtimespec.tv_sec
            ),
            birthTimeNanoseconds: Int64(
                information.st_birthtimespec.tv_nsec
            ),
            generation: UInt32(information.st_gen)
        )
    }

    private static func pathIdentity(
        at url: URL
    ) throws -> JournalRepositoryRootIdentity {
        var information = stat()
        var fileSystem = statfs()
        guard lstat(url.path, &information) == 0,
              statfs(url.path, &fileSystem) == 0,
              isDirectory(information) else {
            throw JournalManagedAuthorityFinalFixedPointError
                .unsafeLegacySource
        }
        return JournalRepositoryRootIdentity(
            volumeDevice: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            fileSystemIDHigh: UInt32(
                bitPattern: fileSystem.f_fsid.val.0
            ),
            fileSystemIDLow: UInt32(
                bitPattern: fileSystem.f_fsid.val.1
            ),
            birthTimeSeconds: Int64(
                information.st_birthtimespec.tv_sec
            ),
            birthTimeNanoseconds: Int64(
                information.st_birthtimespec.tv_nsec
            ),
            generation: UInt32(information.st_gen)
        )
    }

    private static func appendRecord(
        kind: UInt8,
        relativePath: String,
        mode: mode_t,
        size: Int64,
        digest: Data?,
        to data: inout Data
    ) {
        data.append(kind)
        append(Data(relativePath.utf8), to: &data)
        append(UInt64(mode & 0o7777), to: &data)
        append(UInt64(bitPattern: size), to: &data)
        if let digest {
            append(digest, to: &data)
        }
    }

    private static func append(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: Data, to data: inout Data) {
        append(UInt64(value.count), to: &data)
        data.append(value)
    }

    private static func digest(domain: String, data: Data) -> String {
        var material = Data(domain.utf8)
        material.append(0)
        material.append(data)
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
