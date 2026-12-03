import Darwin
import Foundation

@_silgen_name("flock")
private func journalWriterWitnessFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

public enum JournalWriterCapabilityWitnessState: String, Codable, Equatable, Sendable {
    case active
    case revoked
}

public enum JournalWriterCapabilityRollbackProtection: String, Codable, Equatable, Sendable {
    /// Durable app-local high-water state. Production registry construction uses
    /// this mode and fails closed if the witness cannot be prepared or updated.
    case persistent
    /// Test-only or caller-injected process-local protection.
    case ephemeral
    /// No high-water protection. This mode must never be presented as rollback
    /// protected; the append-only shared lineage still prevents pointer replay.
    case unavailable
}

/// Content-free high-water evidence for one required writer registration.
/// The digest covers the complete persisted acknowledgement, while the
/// explicit build/protocol fields make monotonic requirement checks auditable.
public struct JournalWriterCapabilityWitnessAcknowledgement:
    Codable,
    Equatable,
    Sendable
{
    public var deviceIdentityDigest: String
    public var appBuild: Int
    public var protocolVersion: JournalWriterProtocolVersion
    public var currentRegistrationDigest: String
    public var seenRegistrationDigests: [String]

    public init(
        deviceIdentityDigest: String,
        appBuild: Int,
        protocolVersion: JournalWriterProtocolVersion,
        currentRegistrationDigest: String,
        seenRegistrationDigests: [String]
    ) {
        self.deviceIdentityDigest = deviceIdentityDigest.lowercased()
        self.appBuild = appBuild
        self.protocolVersion = protocolVersion
        self.currentRegistrationDigest = currentRegistrationDigest.lowercased()
        self.seenRegistrationDigests = Array(
            Set(seenRegistrationDigests.map { $0.lowercased() })
        ).sorted()
    }
}

/// Content-free high-water evidence for one opaque journal-root identity.
/// Shared paths, journal names, device names, and entry data are deliberately
/// absent. The record lives in app-local support, never inside the journal.
public struct JournalWriterCapabilityWitness: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var lineageID: String
    public var headEventHash: String
    public var generation: UInt64
    public var minimumCompatibleBuild: Int
    public var minimumProtocolVersion: JournalWriterProtocolVersion
    public var requiredDeviceIdentityDigests: [String]
    public var acknowledgementHighWater: [
        JournalWriterCapabilityWitnessAcknowledgement
    ]
    public var state: JournalWriterCapabilityWitnessState

    public init(
        lineageID: String,
        headEventHash: String,
        generation: UInt64,
        minimumCompatibleBuild: Int,
        minimumProtocolVersion: JournalWriterProtocolVersion,
        requiredDeviceIdentityDigests: [String],
        acknowledgementHighWater: [
            JournalWriterCapabilityWitnessAcknowledgement
        ] = [],
        state: JournalWriterCapabilityWitnessState
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.lineageID = lineageID.lowercased()
        self.headEventHash = headEventHash.lowercased()
        self.generation = generation
        self.minimumCompatibleBuild = minimumCompatibleBuild
        self.minimumProtocolVersion = minimumProtocolVersion
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests.map {
            $0.lowercased()
        }.sorted()
        self.acknowledgementHighWater = acknowledgementHighWater.sorted {
            $0.deviceIdentityDigest < $1.deviceIdentityDigest
        }
        self.state = state
    }
}

/// App-local rollback witness seam. Implementations are bound to one opaque
/// root identity. A registry constructed without a store remains fail-safe for
/// malformed/divergent shared lineage, but cannot claim high-water rollback
/// detection after newer events disappear.
public protocol JournalWriterCapabilityWitnessStore: Sendable {
    var rollbackProtection: JournalWriterCapabilityRollbackProtection { get }
    func load() throws -> JournalWriterCapabilityWitness?
    /// Persist a monotonic high-water record. Durable implementations must
    /// reject a stale/equal-but-different record rather than overwrite a newer
    /// witness when validations race.
    func persist(_ witness: JournalWriterCapabilityWitness) throws
}

struct UnavailableJournalWriterCapabilityWitnessStore:
    JournalWriterCapabilityWitnessStore,
    Sendable
{
    let rollbackProtection: JournalWriterCapabilityRollbackProtection = .unavailable

    func load() throws -> JournalWriterCapabilityWitness? { nil }
    func persist(_ witness: JournalWriterCapabilityWitness) throws {
        _ = witness
    }
}

/// Durable production witness stored below the existing opaque repository
/// support directory for this root. `JournalRepositorySupportLocation`
/// hardens permissions, excludes the directory from backup, and never embeds a
/// raw journal path in the directory name.
final class FileJournalWriterCapabilityWitnessStore:
    JournalWriterCapabilityWitnessStore,
    @unchecked Sendable
{
    private static let maximumWitnessBytes = 128 * 1024

    let rollbackProtection: JournalWriterCapabilityRollbackProtection = .persistent

    private let fileSystem: POSIXJournalFileSystem
    private let witnessURL: URL
    private let legacyWitnessURL: URL
    let lockFileURL: URL
    private let witnessLock: JournalWriterCapabilityWitnessFileLock

    convenience init(rootID: JournalRootID) throws {
        try self.init(
            supportLocation: .applicationSupport(for: rootID)
        )
    }

    init(supportLocation: JournalRepositorySupportLocation) throws {
        let support = supportLocation
        let supportRoot = try support.prepare()
        self.fileSystem = try POSIXJournalFileSystem(rootURL: supportRoot)
        self.witnessURL = supportRoot.appendingPathComponent(
            "writer-capability-witness-v2.json",
            isDirectory: false
        )
        self.legacyWitnessURL = supportRoot.appendingPathComponent(
            "writer-capability-witness-v1.json",
            isDirectory: false
        )
        self.lockFileURL = supportRoot.appendingPathComponent(
            "writer-capability-witness-v2.lock",
            isDirectory: false
        )
        self.witnessLock = try JournalWriterCapabilityWitnessFileLock(
            lockFileURL: lockFileURL,
            fileSystem: fileSystem
        )
    }

    func load() throws -> JournalWriterCapabilityWitness? {
        try witnessLock.withLock { try loadLocked() }
    }

    func persist(_ witness: JournalWriterCapabilityWitness) throws {
        try witnessLock.withLock {
            if let existing = try loadLocked() {
                guard Self.canAdvance(from: existing, to: witness) else {
                    throw JournalVersionedWriterRegistryError.rollbackDetected
                }
                if existing == witness { return }
            }
            let data = try Self.encode(witness)
            guard data.count <= Self.maximumWitnessBytes else {
                throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
            }
            let parent = witnessURL.deletingLastPathComponent()
            let temporary = parent.appendingPathComponent(
                ".writer-capability-witness-\(UUID().uuidString.lowercased()).tmp",
                isDirectory: false
            )
            try fileSystem.writeNewRegularFile(data, to: temporary)
            do {
                try fileSystem.moveReplacingRegularFile(at: temporary, to: witnessURL)
                try fileSystem.synchronizeDirectory(at: parent)
            } catch {
                if (try? fileSystem.itemType(at: temporary)) == .regularFile {
                    try? fileSystem.removeRegularFile(at: temporary)
                    try? fileSystem.synchronizeDirectory(at: parent)
                }
                throw error
            }
            guard try loadLocked() == witness else {
                throw JournalVersionedWriterRegistryError.temporarilyUnavailable
            }
        }
    }

    private func loadLocked() throws -> JournalWriterCapabilityWitness? {
        // Schema-v1 lacks registration high-water and cannot be safely
        // upgraded by inference. Never silently discard that prior evidence.
        // A future explicit migration may replace it after validating shared
        // lineage; until then its presence is a fail-closed rollback signal.
        switch try fileSystem.itemType(at: legacyWitnessURL) {
        case .missing:
            break
        case .regularFile:
            throw JournalVersionedWriterRegistryError.rollbackDetected
        default:
            throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
        }
        switch try fileSystem.itemType(at: witnessURL) {
        case .missing:
            return nil
        case .regularFile:
            let data = try fileSystem.readRegularFile(at: witnessURL)
            guard !data.isEmpty, data.count <= Self.maximumWitnessBytes else {
                throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
            }
            let decoder = JSONDecoder()
            guard let witness = try? decoder.decode(
                JournalWriterCapabilityWitness.self,
                from: data
            ), witness.schemaVersion == JournalWriterCapabilityWitness.currentSchemaVersion else {
                throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
            }
            return witness
        default:
            throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
        }
    }

    private static func encode(_ witness: JournalWriterCapabilityWitness) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(witness)
    }

    private static func canAdvance(
        from existing: JournalWriterCapabilityWitness,
        to proposed: JournalWriterCapabilityWitness
    ) -> Bool {
        guard proposed.generation >= existing.generation,
              proposed.minimumCompatibleBuild >= existing.minimumCompatibleBuild,
              proposed.minimumProtocolVersion >= existing.minimumProtocolVersion,
              Set(proposed.requiredDeviceIdentityDigests)
                .isSuperset(of: existing.requiredDeviceIdentityDigests) else {
            return false
        }
        if proposed.generation == existing.generation {
            guard proposed.lineageID == existing.lineageID,
                  proposed.headEventHash == existing.headEventHash,
                  proposed.state == existing.state,
                  proposed.minimumCompatibleBuild == existing.minimumCompatibleBuild,
                  proposed.minimumProtocolVersion == existing.minimumProtocolVersion,
                  proposed.requiredDeviceIdentityDigests
                    == existing.requiredDeviceIdentityDigests else {
                return false
            }
        }
        let proposedByID = Dictionary(
            uniqueKeysWithValues: proposed.acknowledgementHighWater.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        return existing.acknowledgementHighWater.allSatisfy { old in
            guard let new = proposedByID[old.deviceIdentityDigest],
                  new.appBuild >= old.appBuild,
                  new.protocolVersion >= old.protocolVersion,
                  Set(new.seenRegistrationDigests)
                    .isSuperset(of: old.seenRegistrationDigests) else {
                return false
            }
            if new.currentRegistrationDigest == old.currentRegistrationDigest {
                return true
            }
            return !old.seenRegistrationDigests.contains(
                new.currentRegistrationDigest
            )
        }
    }
}

/// Dedicated app-local cross-process lock for the witness read/compare/write
/// critical section. It is intentionally distinct from `repository.lock` so a
/// live fence may advance the witness while already holding the repository
/// mutation lock without recursive-flock inversion.
private final class JournalWriterCapabilityWitnessFileLock: @unchecked Sendable {
    private static let processLock = NSRecursiveLock()

    private struct FileIdentity: Equatable {
        var device: UInt64
        var inode: UInt64

        init(_ information: stat) {
            device = UInt64(bitPattern: Int64(information.st_dev))
            inode = UInt64(information.st_ino)
        }
    }

    private let descriptor: Int32
    private let ownerPID: Int32
    private let lockFileURL: URL
    private let fileSystem: POSIXJournalFileSystem
    private let expectedIdentity: FileIdentity

    init(
        lockFileURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        switch try fileSystem.itemType(at: lockFileURL) {
        case .missing:
            do {
                try fileSystem.writeNewRegularFile(Data([0]), to: lockFileURL)
                try fileSystem.synchronizeDirectory(
                    at: lockFileURL.deletingLastPathComponent()
                )
            } catch {
                guard try fileSystem.itemType(at: lockFileURL) == .regularFile else {
                    throw JournalVersionedWriterRegistryError.temporarilyUnavailable
                }
            }
        case .regularFile:
            break
        default:
            throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
        }

        let opened = lockFileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        }
        guard opened >= 0 else {
            throw JournalVersionedWriterRegistryError.temporarilyUnavailable
        }
        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = lockFileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &pathInformation) } ?? -1
        }
        guard Darwin.fstat(opened, &descriptorInformation) == 0,
              pathStatus == 0,
              (descriptorInformation.st_mode & S_IFMT) == S_IFREG,
              (pathInformation.st_mode & S_IFMT) == S_IFREG,
              descriptorInformation.st_nlink == 1,
              pathInformation.st_nlink == 1,
              FileIdentity(descriptorInformation) == FileIdentity(pathInformation),
              (try? fileSystem.itemType(at: lockFileURL)) == .regularFile else {
            _ = Darwin.close(opened)
            throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
        }
        self.descriptor = opened
        self.ownerPID = getpid()
        self.lockFileURL = lockFileURL
        self.fileSystem = fileSystem
        self.expectedIdentity = FileIdentity(descriptorInformation)
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        guard getpid() == ownerPID else {
            throw JournalVersionedWriterRegistryError.temporarilyUnavailable
        }
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        try Task.checkCancellation()
        try validateAnchor()
        try perform(operation: LOCK_EX)
        let result: Result<Value, Error>
        do {
            try validateAnchor()
            try Task.checkCancellation()
            let value = try operation()
            try validateAnchor()
            result = .success(value)
        } catch {
            result = .failure(error)
        }
        do {
            try perform(operation: LOCK_UN)
            try validateAnchor()
        } catch {
            throw JournalVersionedWriterRegistryError.temporarilyUnavailable
        }
        return try result.get()
    }

    private func perform(operation: Int32) throws {
        while journalWriterWitnessFlock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            throw JournalVersionedWriterRegistryError.temporarilyUnavailable
        }
    }

    private func validateAnchor() throws {
        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = lockFileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &pathInformation) } ?? -1
        }
        guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
              pathStatus == 0,
              (descriptorInformation.st_mode & S_IFMT) == S_IFREG,
              (pathInformation.st_mode & S_IFMT) == S_IFREG,
              descriptorInformation.st_nlink == 1,
              pathInformation.st_nlink == 1,
              FileIdentity(descriptorInformation) == expectedIdentity,
              FileIdentity(pathInformation) == expectedIdentity,
              (try? fileSystem.itemType(at: lockFileURL)) == .regularFile else {
            throw JournalVersionedWriterRegistryError.unsafeOrMalformedRegistry
        }
    }
}
