import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

enum JournalManagedAuthorityCutoverFixtureOwnership: Equatable, Sendable {
    case taskOwnedFixture
    case verifiedDisposableCopy
    case livePersonalJournal
    case unowned
}

struct JournalManagedAuthorityCutoverPreflightEvidence: Equatable, Sendable {
    let ownership: JournalManagedAuthorityCutoverFixtureOwnership
    let runID: UUID
    let runRootURL: URL
    let legacyRootURL: URL
    let databaseURL: URL
    let rootID: JournalRootID
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let manifestDigest: String
    let lineageDigest: String
    let parityDigest: String
    let backupDigest: String
    let writerLockDigest: String
    let writerLockHeld: Bool
    let unresolvedWorkCount: Int
    let requiredFreeBytes: Int64
    let availableFreeBytes: Int64
    let cloudEventPublishEnabled: Bool
    let cloudEventFetchEnabled: Bool
}

struct JournalManagedAuthorityCutoverArtifactSet: Equatable, Sendable {
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let writerLockURL: URL
}

struct JournalManagedAuthorityCutoverBinding: Equatable, Sendable {
    let runID: UUID
    let runRootURL: URL
    let legacyRootURL: URL
    let databaseURL: URL
    let rootID: JournalRootID
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let manifestDigest: String
    let lineageDigest: String
    let parityDigest: String
    let backupDigest: String
    let writerLockDigest: String
    let unresolvedWorkCount: Int
    let requiredFreeBytes: Int64
    let availableFreeBytes: Int64
    let cloudEventPublishEnabled: Bool
    let cloudEventFetchEnabled: Bool
    let fixtureRunAuthorityDigest: String
    let databaseIdentityDigest: String

    init(
        _ evidence: JournalManagedAuthorityCutoverPreflightEvidence,
        fixtureRunAuthorityDigest: String,
        databaseIdentityDigest: String
    ) {
        runID = evidence.runID
        runRootURL = evidence.runRootURL.standardizedFileURL
        legacyRootURL = evidence.legacyRootURL.standardizedFileURL
        databaseURL = evidence.databaseURL.standardizedFileURL
        rootID = evidence.rootID
        namespaceID = evidence.namespaceID
        localStoreID = evidence.localStoreID
        migrationEpochDigest = evidence.migrationEpochDigest
        manifestDigest = evidence.manifestDigest
        lineageDigest = evidence.lineageDigest
        parityDigest = evidence.parityDigest
        backupDigest = evidence.backupDigest
        writerLockDigest = evidence.writerLockDigest
        unresolvedWorkCount = evidence.unresolvedWorkCount
        requiredFreeBytes = evidence.requiredFreeBytes
        availableFreeBytes = evidence.availableFreeBytes
        cloudEventPublishEnabled = evidence.cloudEventPublishEnabled
        cloudEventFetchEnabled = evidence.cloudEventFetchEnabled
        self.fixtureRunAuthorityDigest = fixtureRunAuthorityDigest
        self.databaseIdentityDigest = databaseIdentityDigest
    }

    /// Compatibility seam for witness-file corruption tests. Production
    /// capability issuance always uses the provenance-bearing initializer.
    init(_ evidence: JournalManagedAuthorityCutoverPreflightEvidence) {
        self.init(
            evidence,
            fixtureRunAuthorityDigest: evidence.manifestDigest,
            databaseIdentityDigest: evidence.backupDigest
        )
    }
}

private final class JournalManagedAuthorityCapabilityState:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var consumed = false

    func requireAvailable() throws {
        try lock.withLock {
            guard !consumed else {
                throw JournalManagedAuthorityCutoverError.capabilityConsumed
            }
        }
    }

    func consume() throws {
        try lock.withLock {
            guard !consumed else {
                throw JournalManagedAuthorityCutoverError.capabilityConsumed
            }
            consumed = true
        }
    }
}

/// Intentionally non-Codable and single-use. Only the preflight verifier can
/// construct this value, so it cannot become a persisted or UI-issued fuse.
struct JournalManagedAuthorityCutoverCapability: Sendable {
    let binding: JournalManagedAuthorityCutoverBinding
    private let state: JournalManagedAuthorityCapabilityState
    fileprivate let writerLease: JournalRepositoryLock.CutoverLease
    fileprivate let fixtureRunVerification:
        JournalTaskOwnedFixtureRunVerification

    fileprivate init(
        binding: JournalManagedAuthorityCutoverBinding,
        writerLease: JournalRepositoryLock.CutoverLease,
        fixtureRunVerification: JournalTaskOwnedFixtureRunVerification
    ) {
        self.binding = binding
        self.state = JournalManagedAuthorityCapabilityState()
        self.writerLease = writerLease
        self.fixtureRunVerification = fixtureRunVerification
    }

    fileprivate func consume() throws {
        try state.consume()
    }

    fileprivate func requireAvailable() throws {
        try state.requireAvailable()
    }
}

enum JournalManagedAuthorityPreflightCheckpoint: Equatable, Sendable {
    case afterWriterLeaseAcquiredBeforeValidation
    case beforeStoreValidation
    case afterStoreValidation
}

enum JournalManagedAuthorityCutoverPreflight {
    static func issueFixtureCapability(
        for evidence: JournalManagedAuthorityCutoverPreflightEvidence,
        artifacts: JournalManagedAuthorityCutoverArtifactSet
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        _ = evidence
        _ = artifacts
        throw JournalManagedAuthorityCutoverError.writerLeaseRequired
    }

    static func issueFixtureCapability(
        for evidence: JournalManagedAuthorityCutoverPreflightEvidence,
        artifacts: JournalManagedAuthorityCutoverArtifactSet,
        repositoryLock: JournalRepositoryLock
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        _ = evidence
        _ = artifacts
        _ = repositoryLock
        throw JournalManagedAuthorityCutoverError.fixtureRunTokenRequired
    }

    static func issueFixtureCapability(
        for evidence: JournalManagedAuthorityCutoverPreflightEvidence,
        artifacts: JournalManagedAuthorityCutoverArtifactSet,
        repositoryLock: JournalRepositoryLock,
        fixtureRunToken: JournalTaskOwnedFixtureRunToken,
        verificationHook: (
            (JournalManagedAuthorityPreflightCheckpoint) throws -> Void
        )? = nil
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        guard evidence.ownership == .taskOwnedFixture else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
        let layout = fixtureRunToken.layout
        let required: [(URL, URL, String)] = [
            (
                artifacts.manifestURL,
                layout.manifestURL,
                evidence.manifestDigest
            ),
            (
                artifacts.parityReportURL,
                layout.parityReportURL,
                evidence.parityDigest
            ),
            (
                artifacts.backupURL,
                layout.backupURL,
                evidence.backupDigest
            ),
            (
                artifacts.writerLockURL,
                layout.repositoryLockURL,
                evidence.writerLockDigest
            ),
        ]
        guard evidence.runID == layout.runID,
              sameStandardizedPath(evidence.runRootURL, layout.runRootURL),
              sameStandardizedPath(evidence.legacyRootURL, layout.legacyRootURL),
              sameStandardizedPath(evidence.databaseURL, layout.databaseURL),
              sameStandardizedPath(
                repositoryLock.rootURL,
                layout.legacyRootURL
              ),
              sameStandardizedPath(
                repositoryLock.recoveryRootURL,
                layout.recoveryRootURL
              ),
              sameStandardizedPath(
                repositoryLock.lockFileURL,
                layout.repositoryLockURL
              ),
              required.allSatisfy({
                  sameStandardizedPath($0.0, $0.1)
              }) else {
            throw JournalManagedAuthorityCutoverError
                .fixtureRunAuthorityMismatch
        }

        let fixtureVerification: JournalTaskOwnedFixtureRunVerification
        do {
            fixtureVerification = try fixtureRunToken.consumeForPreflight()
            try fixtureVerification.revalidate()
        } catch JournalTaskOwnedFixtureRunAuthorityError.tokenConsumed {
            throw JournalManagedAuthorityCutoverError.fixtureRunTokenConsumed
        } catch {
            throw JournalManagedAuthorityCutoverError
                .fixtureRunAuthorityMismatch
        }
        let fixtureRunAuthorityDigest: String
        do {
            fixtureRunAuthorityDigest = try fixtureVerification
                .fixtureRunAuthorityDigest()
        } catch {
            throw JournalManagedAuthorityCutoverError
                .fixtureRunAuthorityMismatch
        }

        guard canonicalRunRoot(layout.runRootURL) != nil,
              required.allSatisfy({ isDigest($0.2) }) else {
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }
        guard repositoryLock.hasDurableAuthorityFence(
            for: evidence.rootID
        ) else {
            throw JournalManagedAuthorityCutoverError
                .durableAuthorityFenceRequired
        }

        let writerLease: JournalRepositoryLock.CutoverLease
        do {
            writerLease = try repositoryLock.acquireCutoverLease(
                authorityRootID: evidence.rootID
            )
        } catch {
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }
        do {
            try verificationHook?(
                .afterWriterLeaseAcquiredBeforeValidation
            )
            try writerLease.revalidateAnchor()
            try fixtureVerification.revalidate()
        } catch {
            do {
                try writerLease.releaseAfterPreflightFailure()
            } catch {
                throw error
            }
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }

        var verifiedArtifacts: [VerifiedArtifact] = []
        var verifiedDatabase: VerifiedDatabase?
        defer {
            verifiedArtifacts.forEach {
                _ = Darwin.close($0.descriptor)
            }
            if let verifiedDatabase {
                _ = Darwin.close(verifiedDatabase.descriptor)
            }
        }
        do {
            verifiedDatabase = try openVerifiedDatabase(
                at: layout.databaseURL
            )
            for item in required {
                verifiedArtifacts.append(
                    try openVerifiedArtifact(
                        at: item.1,
                        expectedDigest: item.2
                    )
                )
            }
            try verificationHook?(.beforeStoreValidation)
            try fixtureVerification.revalidate()
            try writerLease.revalidateAnchor()

            guard let verifiedDatabase else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            let capability = try await issueVerifiedFixtureCapability(
                for: evidence,
                fixtureVerification: fixtureVerification,
                fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
                verifiedDatabase: verifiedDatabase,
                verifiedArtifacts: verifiedArtifacts,
                writerLease: writerLease
            )
            try verificationHook?(.afterStoreValidation)
            try fixtureVerification.revalidate()
            try writerLease.revalidateAnchor()
            try revalidate(verifiedDatabase)
            for artifact in verifiedArtifacts {
                try revalidate(artifact)
            }
            try writerLease.transferToCapability()
            return capability
        } catch {
            let original = error
            do {
                try writerLease.releaseAfterPreflightFailure()
            } catch {
                throw error
            }
            if original is JournalManagedAuthorityCutoverError {
                throw original
            }
            throw JournalManagedAuthorityCutoverError
                .fixtureRunAuthorityMismatch
        }
    }

    static func issueFixtureCapability(
        for evidence: JournalManagedAuthorityCutoverPreflightEvidence
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        _ = evidence
        throw JournalManagedAuthorityCutoverError.artifactEvidenceRequired
    }

    private static func issueVerifiedFixtureCapability(
        for evidence: JournalManagedAuthorityCutoverPreflightEvidence,
        fixtureVerification: JournalTaskOwnedFixtureRunVerification,
        fixtureRunAuthorityDigest: String,
        verifiedDatabase: VerifiedDatabase,
        verifiedArtifacts: [VerifiedArtifact],
        writerLease: JournalRepositoryLock.CutoverLease
    ) async throws -> JournalManagedAuthorityCutoverCapability {
        guard evidence.ownership == .taskOwnedFixture else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
        guard evidence.writerLockHeld,
              evidence.unresolvedWorkCount == 0,
              evidence.requiredFreeBytes > 0,
              evidence.availableFreeBytes >= evidence.requiredFreeBytes,
              !evidence.cloudEventPublishEnabled,
              !evidence.cloudEventFetchEnabled,
              isDigest(evidence.namespaceID),
              !evidence.localStoreID.isEmpty,
              isDigest(evidence.migrationEpochDigest),
              isDigest(evidence.manifestDigest),
              isDigest(evidence.lineageDigest),
              isDigest(evidence.parityDigest),
              isDigest(evidence.backupDigest),
              isDigest(evidence.writerLockDigest),
              isDigest(fixtureRunAuthorityDigest) else {
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }

        let store: JournalManagedStore
        do {
            store = try await JournalManagedStore.open(
                at: evidence.databaseURL
            )
        } catch {
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }
        do {
            let identity = try await store.authorityIdentity()
            let purgeRedactionCapable = try await store
                .supportsAtomicPurgeRedaction()
            await store.close()
            guard identity.namespaceID == evidence.namespaceID,
                  identity.localStoreID == evidence.localStoreID,
                  identity.migrationEpochDigest == evidence.migrationEpochDigest,
                  identity.authorityMode == .legacyFilePrimary,
                  purgeRedactionCapable else {
                throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
            }
        } catch {
            await store.close()
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }
        try fixtureVerification.revalidate()
        try writerLease.revalidateAnchor()
        try revalidate(verifiedDatabase)
        for artifact in verifiedArtifacts {
            try revalidate(artifact)
        }
        return JournalManagedAuthorityCutoverCapability(
            binding: JournalManagedAuthorityCutoverBinding(
                evidence,
                fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
                databaseIdentityDigest: verifiedDatabase.identityDigest
            ),
            writerLease: writerLease,
            fixtureRunVerification: fixtureVerification
        )
    }

    private static func canonicalRunRoot(_ lexicalRoot: URL) -> URL? {
        let resolved = lexicalRoot.resolvingSymlinksInPath()
        let expectedPath: String
        let aliases = [
            ("/var", "/private/var"),
            ("/tmp", "/private/tmp"),
            ("/etc", "/private/etc"),
        ]
        if let alias = aliases.first(where: {
            lexicalRoot.path == $0.0
                || lexicalRoot.path.hasPrefix($0.0 + "/")
        }) {
            let platformAliasRoot = URL(
                fileURLWithPath: alias.0,
                isDirectory: true
            ).resolvingSymlinksInPath().path
            let trustedAliasRoot = platformAliasRoot == alias.0
                ? alias.0
                : alias.1
            expectedPath = trustedAliasRoot
                + String(lexicalRoot.path.dropFirst(alias.0.count))
        } else {
            expectedPath = lexicalRoot.path
        }
        guard resolved.path == expectedPath else {
            return nil
        }
        var information = stat()
        let inspected = lexicalRoot.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &information)
        }
        guard inspected == 0,
              information.st_mode & S_IFMT == S_IFDIR else {
            return nil
        }
        return resolved
    }

    private static func sameStandardizedPath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL == rhs.standardizedFileURL
    }

    private static func openVerifiedDatabase(
        at url: URL
    ) throws -> VerifiedDatabase {
        let standardized = url.standardizedFileURL
        let beforePath = try inspectArtifactPath(standardized)
        try requireSafeDatabase(beforePath)

        var capturedErrno: Int32 = 0
        let descriptor = standardized.withUnsafeFileSystemRepresentation {
            path -> Int32 in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let value = Darwin.open(
                path,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            )
            if value < 0 { capturedErrno = errno }
            return value
        }
        guard descriptor >= 0 else {
            if capturedErrno == ENOENT {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
        do {
            var descriptorInformation = stat()
            guard Darwin.fstat(descriptor, &descriptorInformation) == 0 else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            try requireSafeDatabase(descriptorInformation)
            guard sameDatabaseIdentity(
                beforePath,
                descriptorInformation
            ) else {
                throw JournalManagedAuthorityCutoverError
                    .fixtureOwnershipRequired
            }
            return VerifiedDatabase(
                url: standardized,
                descriptor: descriptor,
                stableInformation: descriptorInformation,
                identityDigest: try databaseIdentityDigest(
                    descriptorInformation
                )
            )
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func revalidate(_ database: VerifiedDatabase) throws {
        var descriptorInformation = stat()
        guard Darwin.fstat(
            database.descriptor,
            &descriptorInformation
        ) == 0 else {
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }
        try requireSafeDatabase(descriptorInformation)
        let pathInformation = try inspectArtifactPath(database.url)
        try requireSafeDatabase(pathInformation)
        guard sameDatabaseIdentity(
            database.stableInformation,
            descriptorInformation
        ),
        sameDatabaseIdentity(descriptorInformation, pathInformation),
        try databaseIdentityDigest(descriptorInformation)
            == database.identityDigest else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
    }

    fileprivate static func validateDatabaseIdentity(
        at url: URL,
        expectedDigest: String
    ) throws {
        guard isDigest(expectedDigest) else {
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }
        let database = try openVerifiedDatabase(at: url)
        defer { _ = Darwin.close(database.descriptor) }
        try revalidate(database)
        guard database.identityDigest == expectedDigest else {
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }
    }

    private static func requireSafeDatabase(_ information: stat) throws {
        guard information.st_mode & S_IFMT == S_IFREG,
              information.st_nlink == 1 else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
    }

    private static func sameDatabaseIdentity(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_birthtimespec.tv_sec == rhs.st_birthtimespec.tv_sec
            && lhs.st_birthtimespec.tv_nsec == rhs.st_birthtimespec.tv_nsec
            && lhs.st_gen == rhs.st_gen
            && lhs.st_mode == rhs.st_mode
            && lhs.st_nlink == rhs.st_nlink
    }

    private static func databaseIdentityDigest(
        _ information: stat
    ) throws -> String {
        let material = DatabaseIdentityMaterial(
            device: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            birthSeconds: Int64(information.st_birthtimespec.tv_sec),
            birthNanoseconds: Int64(information.st_birthtimespec.tv_nsec),
            generation: UInt32(information.st_gen),
            mode: UInt32(information.st_mode),
            linkCount: UInt64(information.st_nlink)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data(
            "LocalJournal.ManagedAuthority.DatabaseIdentity.v1\0".utf8
        )
        data.append(try encoder.encode(material))
        return SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func openVerifiedArtifact(
        at url: URL,
        expectedDigest: String
    ) throws -> VerifiedArtifact {
        let beforePath = try inspectArtifactPath(url)
        try requireSafeArtifact(beforePath)

        var capturedErrno: Int32 = 0
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let value = Darwin.open(
                path,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            )
            if value < 0 { capturedErrno = errno }
            return value
        }
        guard descriptor >= 0 else {
            if capturedErrno == ENOENT {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
        do {
            var beforeDescriptor = stat()
            guard Darwin.fstat(descriptor, &beforeDescriptor) == 0 else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            try requireSafeArtifact(beforeDescriptor)
            guard sameStableArtifact(beforePath, beforeDescriptor) else {
                throw JournalManagedAuthorityCutoverError
                    .fixtureOwnershipRequired
            }

            var hash = SHA256()
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                    guard let address = bytes.baseAddress else { return -1 }
                    return Darwin.read(descriptor, address, bytes.count)
                }
                if count == 0 { break }
                guard count > 0 else {
                    throw JournalManagedAuthorityCutoverError
                        .preflightEvidenceMismatch
                }
                hash.update(data: Data(buffer[0..<count]))
            }

            var afterDescriptor = stat()
            guard Darwin.fstat(descriptor, &afterDescriptor) == 0 else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            try requireSafeArtifact(afterDescriptor)
            let afterPath = try inspectArtifactPath(url)
            try requireSafeArtifact(afterPath)
            guard sameStableArtifact(beforeDescriptor, afterDescriptor),
                  sameStableArtifact(afterDescriptor, afterPath) else {
                throw JournalManagedAuthorityCutoverError
                    .fixtureOwnershipRequired
            }
            let digest = hash.finalize().map {
                String(format: "%02x", $0)
            }.joined()
            guard digest == expectedDigest else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            return VerifiedArtifact(
                url: url,
                descriptor: descriptor,
                stableInformation: afterDescriptor
            )
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func revalidate(_ artifact: VerifiedArtifact) throws {
        var descriptorInformation = stat()
        guard Darwin.fstat(
            artifact.descriptor,
            &descriptorInformation
        ) == 0 else {
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }
        try requireSafeArtifact(descriptorInformation)
        let pathInformation = try inspectArtifactPath(artifact.url)
        try requireSafeArtifact(pathInformation)
        guard sameStableArtifact(
            artifact.stableInformation,
            descriptorInformation
        ),
        sameStableArtifact(descriptorInformation, pathInformation) else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
    }

    private static func inspectArtifactPath(_ url: URL) throws -> stat {
        var information = stat()
        var capturedErrno: Int32 = 0
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let value = Darwin.lstat(path, &information)
            if value != 0 { capturedErrno = errno }
            return value
        }
        guard result == 0 else {
            if capturedErrno == ENOENT {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
        return information
    }

    private static func requireSafeArtifact(_ information: stat) throws {
        guard information.st_mode & S_IFMT == S_IFREG,
              information.st_nlink == 1 else {
            throw JournalManagedAuthorityCutoverError.fixtureOwnershipRequired
        }
    }

    private static func sameStableArtifact(
        _ lhs: stat,
        _ rhs: stat
    ) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_mode == rhs.st_mode
            && lhs.st_nlink == rhs.st_nlink
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private struct VerifiedArtifact {
        let url: URL
        let descriptor: Int32
        let stableInformation: stat
    }

    private struct VerifiedDatabase {
        let url: URL
        let descriptor: Int32
        let stableInformation: stat
        let identityDigest: String
    }

    private struct DatabaseIdentityMaterial: Codable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64
        let generation: UInt32
        let mode: UInt32
        let linkCount: UInt64
    }

    fileprivate static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

struct JournalManagedAuthorityWitness: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let runID: UUID
    let rootIdentityDigest: String
    let namespaceID: String
    let localStoreID: String
    let migrationEpochDigest: String
    let manifestDigest: String
    let lineageDigest: String
    let parityDigest: String
    let backupDigest: String
    let writerLockDigest: String
    let fixtureRunAuthorityDigest: String
    let databaseIdentityDigest: String
    let selfDigest: String

    private init(
        schemaVersion: Int,
        runID: UUID,
        rootIdentityDigest: String,
        namespaceID: String,
        localStoreID: String,
        migrationEpochDigest: String,
        manifestDigest: String,
        lineageDigest: String,
        parityDigest: String,
        backupDigest: String,
        writerLockDigest: String,
        fixtureRunAuthorityDigest: String,
        databaseIdentityDigest: String,
        selfDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.runID = runID
        self.rootIdentityDigest = rootIdentityDigest
        self.namespaceID = namespaceID
        self.localStoreID = localStoreID
        self.migrationEpochDigest = migrationEpochDigest
        self.manifestDigest = manifestDigest
        self.lineageDigest = lineageDigest
        self.parityDigest = parityDigest
        self.backupDigest = backupDigest
        self.writerLockDigest = writerLockDigest
        self.fixtureRunAuthorityDigest = fixtureRunAuthorityDigest
        self.databaseIdentityDigest = databaseIdentityDigest
        self.selfDigest = selfDigest
    }

    static func issue(
        binding: JournalManagedAuthorityCutoverBinding
    ) throws -> Self {
        let material = Material(
            schemaVersion: currentSchemaVersion,
            runID: binding.runID,
            rootIdentityDigest: binding.rootID.opaqueValue,
            namespaceID: binding.namespaceID,
            localStoreID: binding.localStoreID,
            migrationEpochDigest: binding.migrationEpochDigest,
            manifestDigest: binding.manifestDigest,
            lineageDigest: binding.lineageDigest,
            parityDigest: binding.parityDigest,
            backupDigest: binding.backupDigest,
            writerLockDigest: binding.writerLockDigest,
            fixtureRunAuthorityDigest: binding.fixtureRunAuthorityDigest,
            databaseIdentityDigest: binding.databaseIdentityDigest
        )
        return Self(
            schemaVersion: material.schemaVersion,
            runID: material.runID,
            rootIdentityDigest: material.rootIdentityDigest,
            namespaceID: material.namespaceID,
            localStoreID: material.localStoreID,
            migrationEpochDigest: material.migrationEpochDigest,
            manifestDigest: material.manifestDigest,
            lineageDigest: material.lineageDigest,
            parityDigest: material.parityDigest,
            backupDigest: material.backupDigest,
            writerLockDigest: material.writerLockDigest,
            fixtureRunAuthorityDigest: material.fixtureRunAuthorityDigest,
            databaseIdentityDigest: material.databaseIdentityDigest,
            selfDigest: try digest(material)
        )
    }

    func validated(rootID: JournalRootID) throws -> Self {
        let material = Material(
            schemaVersion: schemaVersion,
            runID: runID,
            rootIdentityDigest: rootIdentityDigest,
            namespaceID: namespaceID,
            localStoreID: localStoreID,
            migrationEpochDigest: migrationEpochDigest,
            manifestDigest: manifestDigest,
            lineageDigest: lineageDigest,
            parityDigest: parityDigest,
            backupDigest: backupDigest,
            writerLockDigest: writerLockDigest,
            fixtureRunAuthorityDigest: fixtureRunAuthorityDigest,
            databaseIdentityDigest: databaseIdentityDigest
        )
        guard schemaVersion == Self.currentSchemaVersion,
              rootIdentityDigest == rootID.opaqueValue,
              [rootIdentityDigest, namespaceID, migrationEpochDigest,
               manifestDigest, lineageDigest, parityDigest, backupDigest,
               writerLockDigest, fixtureRunAuthorityDigest,
               databaseIdentityDigest, selfDigest].allSatisfy(
                JournalManagedAuthorityCutoverPreflight.isDigest
               ),
              !localStoreID.isEmpty,
              selfDigest == (try Self.digest(material)) else {
            throw JournalManagedAuthorityCutoverError.witnessMismatch
        }
        return self
    }

    private static func digest(_ material: Material) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = Data("LocalJournal.ManagedAuthorityWitness.v2\0".utf8)
        bytes.append(try encoder.encode(material))
        return SHA256.hash(data: bytes).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private struct Material: Codable {
        let schemaVersion: Int
        let runID: UUID
        let rootIdentityDigest: String
        let namespaceID: String
        let localStoreID: String
        let migrationEpochDigest: String
        let manifestDigest: String
        let lineageDigest: String
        let parityDigest: String
        let backupDigest: String
        let writerLockDigest: String
        let fixtureRunAuthorityDigest: String
        let databaseIdentityDigest: String
    }
}

protocol JournalManagedAuthorityWitnessStore: Sendable {
    func load() throws -> JournalManagedAuthorityWitness?
    func persist(_ witness: JournalManagedAuthorityWitness) throws
}

enum JournalManagedAuthorityDisposition: Equatable, Sendable {
    case legacyFileWritable
    case managedSQLiteWritable
    case failClosedRecoveryRequired
}

enum JournalManagedAuthorityCutoverPoint: String, CaseIterable, Sendable {
    case afterCapabilityConsumed
    case afterWitnessPrepared
    case afterHighWaterPreparing
    case afterSQLiteAuthority
    case afterWitnessCommitted
    case afterHighWaterCommitted
}

enum JournalManagedAuthorityCutoverError: Error, Equatable, Sendable {
    case capabilityConsumed
    case artifactEvidenceRequired
    case writerLeaseRequired
    case fixtureRunTokenRequired
    case fixtureRunTokenConsumed
    case fixtureRunAuthorityMismatch
    case durableAuthorityFenceRequired
    case fixtureOwnershipRequired
    case preflightEvidenceMismatch
    case witnessMismatch
    case storeMismatch
    case invalidTransition
    case injectedFailure(JournalManagedAuthorityCutoverPoint)
}

actor JournalManagedAuthorityCutoverCoordinator {
    private let rootID: JournalRootID
    private let databaseURL: URL
    private let highWaterLedger: JournalManagedAuthorityHighWaterLedger
    private let witnessStore: any JournalManagedAuthorityWitnessStore
    private var pendingWriterLease: JournalRepositoryLock.CutoverLease?
    private var pendingBinding: JournalManagedAuthorityCutoverBinding?
    private var pendingFixtureRunVerification:
        JournalTaskOwnedFixtureRunVerification?

    init(
        rootID: JournalRootID,
        databaseURL: URL,
        highWaterLedger: JournalManagedAuthorityHighWaterLedger,
        witnessStore: any JournalManagedAuthorityWitnessStore
    ) {
        self.rootID = rootID
        self.databaseURL = databaseURL.standardizedFileURL
        self.highWaterLedger = highWaterLedger
        self.witnessStore = witnessStore
    }

    func prepare(
        capability: JournalManagedAuthorityCutoverCapability
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        try await prepare(capability: capability, failurePoint: nil)
    }

    func commitManagedAuthority(
        preparation: JournalManagedAuthorityHighWaterRecord
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        try await commitManagedAuthority(
            preparation: preparation,
            failurePoint: nil
        )
    }

    func cutOver(
        capability: JournalManagedAuthorityCutoverCapability,
        failurePoint: JournalManagedAuthorityCutoverPoint? = nil
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        let preparation = try await prepare(
            capability: capability,
            failurePoint: failurePoint
        )
        return try await commitManagedAuthority(
            preparation: preparation,
            failurePoint: failurePoint
        )
    }

    /// Resumes only an in-process cutover whose exact capability and kernel
    /// lease were already consumed by this coordinator. No caller-supplied
    /// preparation or reconstructed token can enter this path.
    func resumeManagedAuthorityCutover()
        async throws -> JournalManagedAuthorityHighWaterRecord
    {
        guard let writerLease = pendingWriterLease,
              let binding = pendingBinding else {
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
        try revalidatePendingAuthority(binding: binding)
        let current = try highWaterLedger.load()
        switch current?.state {
        case .legacyFileConfirmed:
            let preparation = try await continuePreparation(
                binding: binding,
                failurePoint: nil
            )
            return try await commitManagedAuthority(
                preparation: preparation,
                failurePoint: nil
            )
        case .cutoverPreparing:
            return try await commitManagedAuthority(
                preparation: current!,
                failurePoint: nil
            )
        case .managedCommitted:
            guard let committed = current,
                  let witnessDigest = committed.managedWitnessDigest,
                  let witness = try witnessStore.load(),
                  try witness.validated(rootID: rootID).selfDigest
                    == witnessDigest else {
                throw JournalManagedAuthorityCutoverError.invalidTransition
            }
            try await validateStore(
                binding: binding,
                expectedMode: .managedLocalPrimary
            )
            try revalidatePendingAuthority(binding: binding)
            try writerLease.releaseAfterManagedCommit()
            pendingWriterLease = nil
            pendingBinding = nil
            pendingFixtureRunVerification = nil
            return committed
        case nil:
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
    }

    func discoverAuthority() async throws -> JournalManagedAuthorityDisposition {
        do {
            guard let highWater = try highWaterLedger.load() else {
                return .failClosedRecoveryRequired
            }
            let store = try await JournalManagedStore.open(at: databaseURL)
            let identity: JournalManagedStoreAuthorityIdentity
            do {
                identity = try await store.authorityIdentity()
                await store.close()
            } catch {
                await store.close()
                throw error
            }
            switch highWater.state {
            case .legacyFileConfirmed:
                guard pendingWriterLease == nil,
                      identity.authorityMode == .legacyFilePrimary else {
                    return .failClosedRecoveryRequired
                }
                return .legacyFileWritable
            case .cutoverPreparing, .managedCommitted:
                guard let expectedDigest = highWater.managedWitnessDigest,
                      let witness = try witnessStore.load() else {
                    return .failClosedRecoveryRequired
                }
                try JournalManagedAuthorityCutoverPreflight
                    .validateDatabaseIdentity(
                        at: databaseURL,
                        expectedDigest: witness.databaseIdentityDigest
                    )
                guard try witness.validated(rootID: rootID).selfDigest
                        == expectedDigest,
                      witness.namespaceID == identity.namespaceID,
                      witness.localStoreID == identity.localStoreID,
                      witness.migrationEpochDigest
                        == identity.migrationEpochDigest else {
                    return .failClosedRecoveryRequired
                }
                guard identity.authorityMode == .managedLocalPrimary else {
                    return .failClosedRecoveryRequired
                }
                return .managedSQLiteWritable
            }
        } catch {
            return .failClosedRecoveryRequired
        }
    }

    private func prepare(
        capability: JournalManagedAuthorityCutoverCapability,
        failurePoint: JournalManagedAuthorityCutoverPoint?
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        try capability.requireAvailable()
        guard pendingWriterLease == nil, pendingBinding == nil else {
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
        let binding = capability.binding
        guard binding.rootID == rootID,
              binding.databaseURL.standardizedFileURL == databaseURL,
              capability.writerLease.isBound(
                to: highWaterLedger,
                rootID: rootID
              ) else {
            throw JournalManagedAuthorityCutoverError.preflightEvidenceMismatch
        }
        do {
            try capability.fixtureRunVerification.revalidate()
            try capability.writerLease.revalidateAnchor()
            try JournalManagedAuthorityCutoverPreflight
                .validateDatabaseIdentity(
                    at: databaseURL,
                    expectedDigest: binding.databaseIdentityDigest
                )
            guard try capability.fixtureRunVerification
                .fixtureRunAuthorityDigest()
                    == binding.fixtureRunAuthorityDigest else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
        } catch {
            throw JournalManagedAuthorityCutoverError
                .preflightEvidenceMismatch
        }
        try capability.consume()
        pendingWriterLease = capability.writerLease
        pendingBinding = binding
        pendingFixtureRunVerification = capability.fixtureRunVerification
        try revalidatePendingAuthority(binding: binding)
        try inject(.afterCapabilityConsumed, requested: failurePoint)
        return try await continuePreparation(
            binding: binding,
            failurePoint: failurePoint
        )
    }

    private func continuePreparation(
        binding: JournalManagedAuthorityCutoverBinding,
        failurePoint: JournalManagedAuthorityCutoverPoint?
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        guard pendingWriterLease != nil,
              pendingFixtureRunVerification != nil,
              pendingBinding == binding,
              binding.rootID == rootID,
              binding.databaseURL.standardizedFileURL == databaseURL,
              try highWaterLedger.load()?.state == .legacyFileConfirmed else {
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
        try revalidatePendingAuthority(binding: binding)
        try await validateStore(binding: binding, expectedMode: .legacyFilePrimary)
        try revalidatePendingAuthority(binding: binding)
        let witness = try JournalManagedAuthorityWitness.issue(binding: binding)
        try witnessStore.persist(witness)
        try revalidatePendingAuthority(binding: binding)
        try inject(.afterWitnessPrepared, requested: failurePoint)
        let preparation = try highWaterLedger.advanceManagedAuthority(
            to: .cutoverPreparing,
            witnessDigest: witness.selfDigest
        )
        try revalidatePendingAuthority(binding: binding)
        try inject(.afterHighWaterPreparing, requested: failurePoint)
        return preparation
    }

    private func commitManagedAuthority(
        preparation: JournalManagedAuthorityHighWaterRecord,
        failurePoint: JournalManagedAuthorityCutoverPoint?
    ) async throws -> JournalManagedAuthorityHighWaterRecord {
        guard let writerLease = pendingWriterLease,
              let binding = pendingBinding,
              preparation.state == .cutoverPreparing,
              let witnessDigest = preparation.managedWitnessDigest,
              let current = try highWaterLedger.load(),
              current == preparation,
              let witness = try witnessStore.load(),
              try witness.validated(rootID: rootID).selfDigest == witnessDigest,
              witness.fixtureRunAuthorityDigest
                == binding.fixtureRunAuthorityDigest,
              witness.databaseIdentityDigest == binding.databaseIdentityDigest
        else {
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
        try revalidatePendingAuthority(binding: binding)
        let store = try await JournalManagedStore.open(at: databaseURL)
        do {
            let identity = try await store.authorityIdentity()
            guard identity.namespaceID == witness.namespaceID,
                  identity.localStoreID == witness.localStoreID,
                  identity.migrationEpochDigest
                    == witness.migrationEpochDigest else {
                throw JournalManagedAuthorityCutoverError.storeMismatch
            }
            switch identity.authorityMode {
            case .legacyFilePrimary:
                try await store.commitManagedLocalAuthority(
                    expectedNamespaceID: witness.namespaceID,
                    expectedLocalStoreID: witness.localStoreID,
                    expectedMigrationEpochDigest: witness.migrationEpochDigest
                )
            case .managedLocalPrimary:
                break
            }
            await store.close()
        } catch {
            await store.close()
            throw error
        }
        try revalidatePendingAuthority(binding: binding)
        try inject(.afterSQLiteAuthority, requested: failurePoint)
        try witnessStore.persist(witness)
        try revalidatePendingAuthority(binding: binding)
        try inject(.afterWitnessCommitted, requested: failurePoint)
        let committed = try highWaterLedger.advanceManagedAuthority(
            to: .managedCommitted,
            witnessDigest: witnessDigest
        )
        try revalidatePendingAuthority(binding: binding)
        try writerLease.releaseAfterManagedCommit()
        pendingWriterLease = nil
        pendingBinding = nil
        pendingFixtureRunVerification = nil
        try inject(.afterHighWaterCommitted, requested: failurePoint)
        return committed
    }

    private func validateStore(
        binding: JournalManagedAuthorityCutoverBinding,
        expectedMode: JournalManagedLocalAuthorityMode
    ) async throws {
        let store = try await JournalManagedStore.open(at: databaseURL)
        do {
            let identity = try await store.authorityIdentity()
            await store.close()
            guard identity.namespaceID == binding.namespaceID,
                  identity.localStoreID == binding.localStoreID,
                  identity.migrationEpochDigest == binding.migrationEpochDigest,
                  identity.authorityMode == expectedMode else {
                throw JournalManagedAuthorityCutoverError.storeMismatch
            }
        } catch {
            await store.close()
            throw error
        }
    }

    private func revalidatePendingAuthority(
        binding: JournalManagedAuthorityCutoverBinding
    ) throws {
        guard pendingBinding == binding,
              let writerLease = pendingWriterLease,
              let fixtureVerification = pendingFixtureRunVerification else {
            throw JournalManagedAuthorityCutoverError.invalidTransition
        }
        do {
            try fixtureVerification.revalidate()
            try writerLease.revalidateAnchor()
            try JournalManagedAuthorityCutoverPreflight
                .validateDatabaseIdentity(
                    at: databaseURL,
                    expectedDigest: binding.databaseIdentityDigest
                )
            guard try fixtureVerification.fixtureRunAuthorityDigest()
                    == binding.fixtureRunAuthorityDigest else {
                throw JournalManagedAuthorityCutoverError
                    .preflightEvidenceMismatch
            }
        } catch let error as JournalManagedAuthorityCutoverError {
            throw error
        } catch {
            throw JournalManagedAuthorityCutoverError
                .fixtureRunAuthorityMismatch
        }
    }

    private func inject(
        _ point: JournalManagedAuthorityCutoverPoint,
        requested: JournalManagedAuthorityCutoverPoint?
    ) throws {
        guard point != requested else {
            throw JournalManagedAuthorityCutoverError.injectedFailure(point)
        }
    }
}
