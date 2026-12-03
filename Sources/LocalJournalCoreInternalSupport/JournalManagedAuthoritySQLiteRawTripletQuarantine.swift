import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

enum JournalManagedAuthoritySQLiteRawTripletQuarantineError: Error {
    case unsafeRecoveryDirectory
    case allocationFailed
    case invalidSourceSet
    case unsafeSource
    case sourceChanged
    case sizeLimitExceeded
    case writeFailed
    case durabilityFailed
    case publishFailed
}

struct JournalManagedAuthoritySQLiteRawTripletSource: Sendable {
    let name: String
    let descriptor: Int32
}

/// Descriptor-anchored, fixture-only preservation for a poisoned SQLite lease.
final class RawTripletQuarantine: @unchecked Sendable {
    private enum State { case pending, failed, published, discarded, abandoned }

    private struct SourceSnapshot: Equatable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64
        let generation: UInt32
        let mode: UInt32
        let ownerUID: UInt32
        let linkCount: UInt64
        let byteLength: Int
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64

        init(_ value: stat) throws {
            guard value.st_mode & S_IFMT == S_IFREG,
                  value.st_uid == geteuid(),
                  value.st_size >= 0,
                  value.st_size <= off_t(Int.max) else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .unsafeSource
            }
            device = UInt64(bitPattern: Int64(value.st_dev))
            inode = UInt64(value.st_ino)
            birthSeconds = Int64(value.st_birthtimespec.tv_sec)
            birthNanoseconds = Int64(value.st_birthtimespec.tv_nsec)
            generation = UInt32(value.st_gen)
            mode = UInt32(value.st_mode)
            ownerUID = UInt32(value.st_uid)
            linkCount = UInt64(value.st_nlink)
            byteLength = Int(value.st_size)
            modificationSeconds = Int64(value.st_mtimespec.tv_sec)
            modificationNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        }

        var manifestObject: [String: Any] {
            [
                "device": String(device),
                "inode": String(inode),
                "birthSeconds": String(birthSeconds),
                "birthNanoseconds": String(birthNanoseconds),
                "generation": String(generation),
                "mode": String(mode),
                "ownerUID": String(ownerUID),
                "linkCount": String(linkCount),
                "byteLength": byteLength,
            ]
        }
    }

    private struct NamespaceIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64
        let generation: UInt32
        let mode: UInt32
        let ownerUID: UInt32
        let linkCount: UInt64

        init(_ value: stat) {
            device = UInt64(bitPattern: Int64(value.st_dev))
            inode = UInt64(value.st_ino)
            birthSeconds = Int64(value.st_birthtimespec.tv_sec)
            birthNanoseconds = Int64(value.st_birthtimespec.tv_nsec)
            generation = UInt32(value.st_gen)
            mode = UInt32(value.st_mode)
            ownerUID = UInt32(value.st_uid)
            linkCount = UInt64(value.st_nlink)
        }
    }

    private struct CopiedMember {
        let name: String
        let manifestObject: [String: Any]
        let sourceDescriptor: Int32
        let sourceSnapshot: SourceSnapshot
        let byteLength: Int
        let digest: String
    }

    private static let memberNames = [
        "journal.sqlite", "journal.sqlite-wal", "journal.sqlite-shm",
    ]

    private let lock = NSLock()
    private let fixtureDigest: String
    private let maximumMemberBytes: Int
    private let pendingName: String
    private let finalName: String
    private let recoveryDirectoryDescriptorValidator:
        @Sendable (Int32) throws -> Void
    private var recoveryFD: Int32 = -1
    private var stagingFD: Int32 = -1
    private var memberFDs: [String: Int32] = [:]
    private var manifestFD: Int32 = -1
    private var stagingIdentity: NamespaceIdentity?
    private var memberIdentities: [String: NamespaceIdentity] = [:]
    private var manifestIdentity: NamespaceIdentity?
    private var stagingNameIsFinal = false
    private var manifestNameIsFinal = false
    private var state = State.pending

    init(
        layout: JournalTaskOwnedFixtureRunLayout,
        fixtureRunAuthorityDigest: String,
        maximumMemberBytes: Int,
        recoveryDirectoryDescriptorValidator:
            @escaping @Sendable (Int32) throws -> Void,
        incidentIDGenerator: @escaping @Sendable () -> UUID = { UUID() },
        afterFixedChildrenCreatedForTesting:
            (@Sendable (Int32) throws -> Void)? = nil,
        afterRecoveryRootOpenForTesting: (() throws -> Void)? = nil
    ) throws {
        guard maximumMemberBytes > 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .sizeLimitExceeded
        }
        fixtureDigest = fixtureRunAuthorityDigest
        self.maximumMemberBytes = maximumMemberBytes
        self.recoveryDirectoryDescriptorValidator =
            recoveryDirectoryDescriptorValidator
        let incident = incidentIDGenerator().uuidString.lowercased()
        finalName = "sqlite-incident-\(incident)"
        pendingName = "\(finalName).pending"
        do {
            recoveryFD = layout.incidentRecoveryRootURL.path.withCString {
                Darwin.open(
                    $0,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                )
            }
            try Self.requirePrivateDirectory(recoveryFD)
            try afterRecoveryRootOpenForTesting?()
            try validateRecoveryDirectory()
            guard pendingName.withCString({
                Darwin.mkdirat(recoveryFD, $0, mode_t(0o700))
            }) == 0 else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .allocationFailed
            }
            stagingFD = pendingName.withCString {
                Darwin.openat(
                    recoveryFD,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                )
            }
            try Self.requirePrivateDirectory(stagingFD)
            for name in Self.memberNames {
                let descriptor = try Self.createPrivateFile(
                    parent: stagingFD,
                    name: name
                )
                memberFDs[name] = descriptor
                memberIdentities[name] = try Self.namespaceIdentity(
                    descriptor: descriptor,
                    expectedType: S_IFREG
                )
            }
            manifestFD = try Self.createPrivateFile(
                parent: stagingFD,
                name: "manifest.json.pending"
            )
            manifestIdentity = try Self.namespaceIdentity(
                descriptor: manifestFD,
                expectedType: S_IFREG
            )
            try afterFixedChildrenCreatedForTesting?(stagingFD)
            // APFS increments a directory's link count for regular children.
            // Capture the stable staging identity only after the fixed child
            // set exists, then bind that held descriptor back to its name.
            stagingIdentity = try Self.namespaceIdentity(
                descriptor: stagingFD,
                expectedType: S_IFDIR
            )
            try validateArtifactNamespace()
            try Self.syncDirectory(stagingFD)
            try validateArtifactNamespace()
            try Self.syncDirectory(recoveryFD)
            try validateArtifactNamespace()
        } catch {
            closeArtifactsOnly()
            throw error
        }
    }

    deinit { discardUnused() }

    func publish(
        runID: UUID,
        sourceAnchors: [JournalManagedAuthoritySQLiteRawTripletSource],
        safetyReason: String,
        safetyStage: String,
        faultInjector: (@Sendable () throws -> Void)? = nil
    ) throws {
        try lock.withLock {
            guard state == .pending,
                  sourceAnchors.count == Self.memberNames.count,
                  Set(sourceAnchors.map(\.name))
                    == Set(Self.memberNames) else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .invalidSourceSet
            }
            do {
                try validateArtifactNamespace()
                var members: [CopiedMember] = []
                for source in sourceAnchors.sorted(by: {
                    $0.name < $1.name
                }) {
                    try validateArtifactNamespace()
                    guard let destination = memberFDs[source.name] else {
                        throw
                            JournalManagedAuthoritySQLiteRawTripletQuarantineError
                                .invalidSourceSet
                    }
                    members.append(
                        try copyAndVerify(source, destination: destination)
                    )
                    try Self.fullSync(destination)
                    try validateArtifactNamespace()
                }
                try validateArtifactNamespace()
                try Self.syncDirectory(stagingFD)
                try validateArtifactNamespace()
                try faultInjector?()
                try validateArtifactNamespace()
                let manifest = try Self.manifest(
                    runID: runID,
                    fixtureDigest: fixtureDigest,
                    reason: safetyReason,
                    stage: safetyStage,
                    members: members.map(\.manifestObject)
                )
                try Self.requireValidManifestSelfDigest(manifest)
                try validateArtifactNamespace()
                try Self.replace(manifest, descriptor: manifestFD)
                try Self.fullSync(manifestFD)
                try validateArtifactNamespace()
                try Self.requireExactData(
                    manifest,
                    descriptor: manifestFD
                )
                guard "manifest.json.pending".withCString({ oldName in
                    "manifest.json".withCString { newName in
                        Darwin.renameatx_np(
                            stagingFD,
                            oldName,
                            stagingFD,
                            newName,
                            UInt32(RENAME_EXCL)
                        )
                    }
                }) == 0 else {
                    throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                        .publishFailed
                }
                manifestNameIsFinal = true
                try Self.requireNameMissing(
                    parent: stagingFD,
                    name: "manifest.json.pending"
                )
                try validateArtifactNamespace()
                try Self.syncDirectory(stagingFD)
                try validateArtifactNamespace()
                guard pendingName.withCString({ oldName in
                    finalName.withCString { newName in
                        Darwin.renameatx_np(
                            recoveryFD,
                            oldName,
                            recoveryFD,
                            newName,
                            UInt32(RENAME_EXCL)
                        )
                    }
                }) == 0 else {
                    throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                        .publishFailed
                }
                stagingNameIsFinal = true
                try Self.requireNameMissing(
                    parent: recoveryFD,
                    name: pendingName
                )
                try validateArtifactNamespace()
                try Self.syncDirectory(recoveryFD)
                try validateArtifactNamespace()
                for member in members {
                    guard let destination = memberFDs[member.name] else {
                        throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                            .invalidSourceSet
                    }
                    try Self.requireUnchangedCopiedMember(
                        member,
                        destination: destination
                    )
                }
                try Self.requireValidManifestSelfDigest(manifest)
                try Self.requireExactData(
                    manifest,
                    descriptor: manifestFD
                )
                try validateArtifactNamespace()
                closeMemberFDs()
                _ = Darwin.close(manifestFD)
                manifestFD = -1
                closeDirectoryFDs()
                state = .published
            } catch {
                state = .failed
                throw error
            }
        }
    }

    func discardUnused() {
        lock.withLock {
            if state == .pending {
                closeArtifactsOnly()
                state = .discarded
            } else if state == .published {
                closeMemberFDs()
                if manifestFD >= 0 { _ = Darwin.close(manifestFD) }
                manifestFD = -1
                closeDirectoryFDs()
                state = .discarded
            }
        }
    }

    func abandonPendingIncident() {
        lock.withLock { state = .abandoned }
    }
}

private extension RawTripletQuarantine {
    func validateRecoveryDirectory() throws {
        do {
            try recoveryDirectoryDescriptorValidator(recoveryFD)
        } catch {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeRecoveryDirectory
        }
    }

    func validateArtifactNamespace() throws {
        try validateRecoveryDirectory()
        guard let stagingIdentity else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeRecoveryDirectory
        }
        try Self.requireNamedDescriptor(
            parent: recoveryFD,
            name: stagingNameIsFinal ? finalName : pendingName,
            descriptor: stagingFD,
            expectedIdentity: stagingIdentity,
            expectedType: S_IFDIR
        )
        for name in Self.memberNames {
            guard let descriptor = memberFDs[name],
                  let identity = memberIdentities[name] else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .invalidSourceSet
            }
            try Self.requireNamedDescriptor(
                parent: stagingFD,
                name: name,
                descriptor: descriptor,
                expectedIdentity: identity,
                expectedType: S_IFREG
            )
        }
        guard manifestFD >= 0, let manifestIdentity else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .invalidSourceSet
        }
        try Self.requireNamedDescriptor(
            parent: stagingFD,
            name: manifestNameIsFinal
                ? "manifest.json"
                : "manifest.json.pending",
            descriptor: manifestFD,
            expectedIdentity: manifestIdentity,
            expectedType: S_IFREG
        )
        try validateRecoveryDirectory()
    }

    private static func namespaceIdentity(
        descriptor: Int32,
        expectedType: mode_t
    ) throws -> NamespaceIdentity {
        var information = stat()
        guard descriptor >= 0,
              Darwin.fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == expectedType,
              information.st_uid == geteuid(),
              expectedType != S_IFREG || information.st_nlink == 1 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeRecoveryDirectory
        }
        return NamespaceIdentity(information)
    }

    private static func requireNamedDescriptor(
        parent: Int32,
        name: String,
        descriptor: Int32,
        expectedIdentity: NamespaceIdentity,
        expectedType: mode_t
    ) throws {
        let held = try namespaceIdentity(
            descriptor: descriptor,
            expectedType: expectedType
        )
        var namedInformation = stat()
        guard held == expectedIdentity,
              name.withCString({
                Darwin.fstatat(
                    parent,
                    $0,
                    &namedInformation,
                    AT_SYMLINK_NOFOLLOW
                )
              }) == 0,
              namedInformation.st_mode & S_IFMT == expectedType,
              NamespaceIdentity(namedInformation) == expectedIdentity else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeRecoveryDirectory
        }
    }

    static func requireNameMissing(parent: Int32, name: String) throws {
        var information = stat()
        let result = name.withCString {
            Darwin.fstatat(parent, $0, &information, AT_SYMLINK_NOFOLLOW)
        }
        guard result != 0, errno == ENOENT else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .publishFailed
        }
    }

    private static func requireUnchangedCopiedMember(
        _ member: CopiedMember,
        destination: Int32
    ) throws {
        let sourceNow = try snapshot(member.sourceDescriptor)
        let destinationNow = try snapshot(destination)
        guard sourceNow == member.sourceSnapshot,
              destinationNow.byteLength == member.byteLength,
              try digest(
                descriptor: member.sourceDescriptor,
                byteLength: member.byteLength
              ) == member.digest,
              try digest(
                descriptor: destination,
                byteLength: member.byteLength
              ) == member.digest else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .sourceChanged
        }
    }

    static func requireExactData(
        _ expected: Data,
        descriptor: Int32
    ) throws {
        let observed = try snapshot(descriptor)
        let expectedDigest = SHA256.hash(data: expected).map {
            String(format: "%02x", $0)
        }.joined()
        guard observed.byteLength == expected.count,
              try digest(
                descriptor: descriptor,
                byteLength: expected.count
              ) == expectedDigest else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .sourceChanged
        }
    }

    static func requireValidManifestSelfDigest(_ data: Data) throws {
        guard var object = try JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let observed = object["selfDigest"] as? String else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .publishFailed
        }
        object["selfDigest"] = ""
        var material = Data(
            "LocalJournal.SQLiteRawTripletIncident.Manifest.v1\0".utf8
        )
        material.append(
            try JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
            )
        )
        let expected = SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
        guard observed == expected else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .publishFailed
        }
    }

    private func copyAndVerify(
        _ source: JournalManagedAuthoritySQLiteRawTripletSource,
        destination: Int32
    ) throws -> CopiedMember {
        let before = try Self.snapshot(source.descriptor)
        guard before.byteLength <= maximumMemberBytes,
              Darwin.ftruncate(destination, 0) == 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .sizeLimitExceeded
        }
        var hasher = SHA256()
        var offset = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while offset < before.byteLength {
            let requested = min(buffer.count, before.byteLength - offset)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.pread(
                    source.descriptor,
                    $0.baseAddress,
                    requested,
                    off_t(offset)
                )
            }
            guard count > 0 else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .sourceChanged
            }
            let chunk = Data(buffer.prefix(count))
            hasher.update(data: chunk)
            try Self.write(chunk, descriptor: destination, offset: offset)
            offset += count
        }
        let digest = hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()
        guard before == (try Self.snapshot(source.descriptor)),
              digest == (try Self.digest(
                  descriptor: source.descriptor,
                  byteLength: before.byteLength
              )),
              digest == (try Self.digest(
                  descriptor: destination,
                  byteLength: before.byteLength
              )) else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .sourceChanged
        }
        var member = before.manifestObject
        member["name"] = source.name
        member["sha256"] = digest
        return CopiedMember(
            name: source.name,
            manifestObject: member,
            sourceDescriptor: source.descriptor,
            sourceSnapshot: before,
            byteLength: before.byteLength,
            digest: digest
        )
    }

    private static func snapshot(_ descriptor: Int32) throws
        -> SourceSnapshot
    {
        var value = stat()
        guard descriptor >= 0, Darwin.fstat(descriptor, &value) == 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeSource
        }
        return try SourceSnapshot(value)
    }

    static func digest(descriptor: Int32, byteLength: Int) throws -> String {
        var hasher = SHA256()
        var offset = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while offset < byteLength {
            let requested = min(buffer.count, byteLength - offset)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.pread(
                    descriptor,
                    $0.baseAddress,
                    requested,
                    off_t(offset)
                )
            }
            guard count > 0 else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .sourceChanged
            }
            hasher.update(data: Data(buffer.prefix(count)))
            offset += count
        }
        return hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func manifest(
        runID: UUID,
        fixtureDigest: String,
        reason: String,
        stage: String,
        members: [[String: Any]]
    ) throws -> Data {
        var object: [String: Any] = [
            "format": "LocalJournal.SQLiteRawTripletIncident.v1",
            "runID": runID.uuidString.lowercased(),
            "fixtureRunAuthorityDigest": fixtureDigest,
            "safetyReason": reason,
            "safetyStage": stage,
            "timestampMilliseconds":
                Int64(Date().timeIntervalSince1970 * 1_000),
            "complete": true,
            "members": members,
            "selfDigest": "",
        ]
        let canonical = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        var material = Data(
            "LocalJournal.SQLiteRawTripletIncident.Manifest.v1\0".utf8
        )
        material.append(canonical)
        object["selfDigest"] = SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
    }

    static func createPrivateFile(parent: Int32, name: String) throws
        -> Int32
    {
        let descriptor = name.withCString {
            Darwin.openat(
                parent,
                $0,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0,
              Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            if descriptor >= 0 { _ = Darwin.close(descriptor) }
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .allocationFailed
        }
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0,
              value.st_mode & S_IFMT == S_IFREG,
              value.st_mode & 0o777 == 0o600,
              value.st_uid == geteuid(),
              value.st_nlink == 1 else {
            _ = Darwin.close(descriptor)
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .allocationFailed
        }
        return descriptor
    }

    static func requirePrivateDirectory(_ descriptor: Int32) throws {
        var value = stat()
        guard descriptor >= 0,
              Darwin.fstat(descriptor, &value) == 0,
              value.st_mode & S_IFMT == S_IFDIR,
              value.st_uid == geteuid(),
              value.st_mode & 0o077 == 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .unsafeRecoveryDirectory
        }
    }

    static func replace(_ data: Data, descriptor: Int32) throws {
        guard Darwin.ftruncate(descriptor, 0) == 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .writeFailed
        }
        try write(data, descriptor: descriptor, offset: 0)
        guard Darwin.ftruncate(descriptor, off_t(data.count)) == 0 else {
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .writeFailed
        }
    }

    static func write(_ data: Data, descriptor: Int32, offset: Int) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let result = Darwin.pwrite(
                    descriptor,
                    bytes.baseAddress?.advanced(by: written),
                    bytes.count - written,
                    off_t(offset + written)
                )
                if result < 0, errno == EINTR { continue }
                guard result > 0 else {
                    throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                        .writeFailed
                }
                written += result
            }
        }
    }

    static func fullSync(_ descriptor: Int32) throws {
        while Darwin.fcntl(descriptor, F_FULLFSYNC) != 0 {
            let code = errno
            if code == EINTR { continue }
            guard [EINVAL, ENOTSUP, ENOTTY, ENOSYS].contains(code) else {
                throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                    .durabilityFailed
            }
            try syncDirectory(descriptor)
            return
        }
    }

    static func syncDirectory(_ descriptor: Int32) throws {
        while Darwin.fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw JournalManagedAuthoritySQLiteRawTripletQuarantineError
                .durabilityFailed
        }
    }

    func closeMemberFDs() {
        for descriptor in memberFDs.values { _ = Darwin.close(descriptor) }
        memberFDs.removeAll()
    }

    func closeDirectoryFDs() {
        if stagingFD >= 0 { _ = Darwin.close(stagingFD) }
        if recoveryFD >= 0 { _ = Darwin.close(recoveryFD) }
        stagingFD = -1
        recoveryFD = -1
    }

    func closeArtifactsOnly() {
        closeMemberFDs()
        if manifestFD >= 0 { _ = Darwin.close(manifestFD) }
        manifestFD = -1
        closeDirectoryFDs()
    }
}
