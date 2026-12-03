import CryptoKit
import Darwin
import Foundation

public struct JournalProductionScanGeneration: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public var description: String { "<production-scan-generation>" }
    public var debugDescription: String { description }
}

public struct JournalProductionBranchGeneration: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public var description: String { "<production-branch-generation>" }
    public var debugDescription: String { description }
}

public enum JournalProductionBackupBlocker: String, Codable, Equatable, Sendable {
    case notConfigured
    case notReady
    case unavailable
    case verificationFailed
    case wrongRoot
    case staleGeneration
}

public struct JournalProductionBackupRequirement: Equatable, Sendable {
    public var rootID: JournalRootID
    public var scanGeneration: JournalProductionScanGeneration

    public init(
        rootID: JournalRootID,
        scanGeneration: JournalProductionScanGeneration
    ) {
        self.rootID = rootID
        self.scanGeneration = scanGeneration
    }
}

public struct JournalProductionBackupEvidence: Equatable, Sendable {
    public var backupID: UUID
    public var rootID: JournalRootID
    public var scanGeneration: JournalProductionScanGeneration
    public var completedAt: Date

    public init(
        backupID: UUID,
        rootID: JournalRootID,
        scanGeneration: JournalProductionScanGeneration,
        completedAt: Date
    ) {
        self.backupID = backupID
        self.rootID = rootID
        self.scanGeneration = scanGeneration
        self.completedAt = completedAt
    }
}

public enum JournalProductionBackupReadiness: Equatable, Sendable {
    case ready(JournalProductionBackupEvidence)
    case blocked(JournalProductionBackupBlocker)
}

/// A backup implementation must return evidence for the exact inventory the
/// controller supplies. The controller independently checks root and scan
/// bindings and never treats an untyped boolean as production readiness.
public protocol JournalProductionBackupReadinessProviding: Sendable {
    func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness
}

public struct UnavailableJournalProductionBackupReadinessProvider:
    JournalProductionBackupReadinessProviding,
    Sendable
{
    public init() {}

    public func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness {
        _ = requirement
        return .blocked(.notConfigured)
    }
}

enum JournalLegacyAuthorityAccountScopeError: Error, Equatable, Sendable {
    case unavailable
    case invalidEvidence
    case staleAccountScope
}

enum JournalLegacyAuthorityReceiptError: Error, Equatable, Sendable {
    case staleRootEvidence
}

/// Content-free identity for one verified account session. The verifier ID
/// prevents a witness from one trusted verifier instance being replayed into
/// another, while the monotonic session generation detects sign-out/sign-in or
/// account refresh even when the resulting opaque account digest is unchanged.
struct JournalLegacyAuthorityAccountScopeWitness: Equatable, Sendable {
    let opaqueDigest: String
    let sessionGeneration: UInt64
    private let verifierID: UUID

    init(
        opaqueDigest: String,
        sessionGeneration: UInt64,
        verifierID: UUID
    ) throws {
        let digest = opaqueDigest.lowercased()
        guard JournalProductionCrypto.isDigest(digest),
              sessionGeneration > 0 else {
            throw JournalLegacyAuthorityAccountScopeError.invalidEvidence
        }
        self.opaqueDigest = digest
        self.sessionGeneration = sessionGeneration
        self.verifierID = verifierID
    }
}

/// Trusted Core injection seam for account identity. Implementations must
/// serialize account-session changes while `operation` executes. This lets the
/// controller bind the inspection's initial witness to the exact synchronous
/// high-water persist without accepting caller-authored digest strings.
protocol JournalLegacyAuthorityAccountScopeVerifying: Sendable {
    func captureCurrentAccountScope() async throws
        -> JournalLegacyAuthorityAccountScopeWitness

    func revalidateAndIssue(
        _ captured: JournalLegacyAuthorityAccountScopeWitness,
        operation: @escaping @Sendable (
            JournalLegacyAuthorityAccountScopeWitness
        ) async throws -> JournalLegacyAuthorityReceipt
    ) async throws -> JournalLegacyAuthorityReceipt
}

/// Phase 1 production composition has no account provider. Receipt issuance is
/// therefore fail-closed until a later, explicitly scoped adapter supplies the
/// trusted verifier; ordinary file authority does not depend on this path.
struct UnavailableJournalLegacyAuthorityAccountScopeVerifier:
    JournalLegacyAuthorityAccountScopeVerifying,
    Sendable
{
    func captureCurrentAccountScope() async throws
        -> JournalLegacyAuthorityAccountScopeWitness
    {
        throw JournalLegacyAuthorityAccountScopeError.unavailable
    }

    func revalidateAndIssue(
        _ captured: JournalLegacyAuthorityAccountScopeWitness,
        operation: @escaping @Sendable (
            JournalLegacyAuthorityAccountScopeWitness
        ) async throws -> JournalLegacyAuthorityReceipt
    ) async throws -> JournalLegacyAuthorityReceipt {
        _ = captured
        _ = operation
        throw JournalLegacyAuthorityAccountScopeError.unavailable
    }
}

public enum JournalProductionAccessPhase: String, Codable, Equatable, Sendable {
    case readOnlyInspection
    case prepareDevices
    case approvalRequired
    case approvalPending
    case baselineBootstrap
    /// Canonical healthy entries are already covered by deterministic branch
    /// baselines, but legacy conflict copies still exist. No ordinary
    /// repository mutation service is exposed. A remediator must use a future
    /// operation-scoped capability bound to rootID + ConflictScanGeneration +
    /// occurrence token; it must never receive the general writer capability.
    case conflictRemediation
    case writable
    case blocked
}

public enum JournalProductionInspectionStage: String, Codable, Equatable, Sendable {
    case conflictInventory
    case canonicalJournal
    case activationState
}

public enum JournalProductionAccessBlocker: Equatable, Sendable {
    case registry(JournalVersionedWriterReadOnlyReason)
    case registrySnapshotUnavailable
    case currentDeviceRegistrationRequired
    case requiredDeviceRegistrationMissing
    case requiredDeviceIncompatible
    case canonicalDiagnostics
    case conflictScanIncomplete
    case conflictsPresent
    case branchConflict
    case branchOperationIncomplete
    /// Revision history holds an event that the approval history this device
    /// can read does not authorize: its approval has not arrived yet, or this
    /// device's checks disagree with the writer's. Not an iCloud download.
    case branchHistoryUnverified
    case branchOutboxPending
    case canonicalDivergence
    case baselineIncomplete
    case backup(JournalProductionBackupBlocker)
    case inspectionTemporarilyUnavailable(JournalProductionInspectionStage)
    case activationIntentInvalid
    case rootChanged
}

/// One entry whose writes stay closed while the rest of the journal stays
/// writable. Content-free: an opaque entry ID and a reason only.
public struct JournalProductionEntryHold: Equatable, Sendable {
    public enum Reason: String, Codable, Equatable, Sendable {
        /// Another device's change is still arriving: half a pair, an event
        /// before its files, or an operation that has not finished. It
        /// clears on its own once iCloud delivers the rest.
        case arriving
        /// Two devices edited the entry offline; it needs a merge.
        case branchConflict
        /// The entry's files do not match its recorded history.
        case divergence
    }

    public var entryID: EntryID
    public var reason: Reason

    public init(entryID: EntryID, reason: Reason) {
        self.entryID = entryID
        self.reason = reason
    }
}

public struct JournalProductionAccessSnapshot: Equatable, Sendable {
    public var phase: JournalProductionAccessPhase
    public var blockers: [JournalProductionAccessBlocker]
    public var registry: JournalVersionedWriterRegistryInspection
    public var registryGeneration: JournalWriterRegistrySnapshotGeneration?
    public var scanGeneration: JournalProductionScanGeneration?
    public var branchGeneration: JournalProductionBranchGeneration?
    public var canonicalEntryCount: Int
    public var conflictArtifactCount: Int
    public var baselineEntryCount: Int
    /// Entries that need their own wait or review. Once a shared writer is
    /// active these never close writing for other entries; before that they
    /// are also reported as whole-journal blockers.
    public var entryHolds: [JournalProductionEntryHold]

    public var isWritable: Bool {
        phase == .writable && blockers.isEmpty
    }

    public init(
        phase: JournalProductionAccessPhase,
        blockers: [JournalProductionAccessBlocker],
        registry: JournalVersionedWriterRegistryInspection,
        registryGeneration: JournalWriterRegistrySnapshotGeneration?,
        scanGeneration: JournalProductionScanGeneration?,
        branchGeneration: JournalProductionBranchGeneration?,
        canonicalEntryCount: Int,
        conflictArtifactCount: Int,
        baselineEntryCount: Int,
        entryHolds: [JournalProductionEntryHold] = []
    ) {
        self.phase = phase
        self.blockers = blockers
        self.registry = registry
        self.registryGeneration = registryGeneration
        self.scanGeneration = scanGeneration
        self.branchGeneration = branchGeneration
        self.canonicalEntryCount = canonicalEntryCount
        self.conflictArtifactCount = conflictArtifactCount
        self.baselineEntryCount = baselineEntryCount
        self.entryHolds = entryHolds
    }
}

public enum JournalProductionConflictResolution: Equatable, Sendable {
    case resolved(JournalMutationChangeSet, sourceArchived: Bool)
    case conflict(current: VersionedEntry)
    case pending(JournalRepositoryOperation)
    case copyCommittedArchivePending(JournalMutationChangeSet)
    case copyCommittedArchiveBlocked(JournalMutationChangeSet)
    case rejected(RepositoryRejection)
    case staleSelection
    case failed(JournalRepositoryMutationFailure)
}

public struct JournalProductionApprovalRequest: Equatable, Sendable {
    public var requiredDeviceIdentityDigests: [String]
    public var minimumCompatibleBuild: Int

    public init(
        requiredDeviceIdentityDigests: [String],
        minimumCompatibleBuild: Int
    ) {
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests.map {
            $0.lowercased()
        }
        self.minimumCompatibleBuild = minimumCompatibleBuild
    }
}

/// Opaque registration handle. The app can request one, display the planned
/// build/protocol transition, and return it unchanged; it cannot choose the
/// registration UUID, timestamp, root binding, or acknowledgement payload.
public struct JournalProductionRegistrationTicket: Equatable, Sendable {
    public let ticketID: UUID
    public let rootID: JournalRootID
    public let registryGeneration: JournalWriterRegistrySnapshotGeneration
    public let deviceIdentityDigest: String
    public let appBuild: Int
    public let protocolVersion: JournalWriterProtocolVersion
    public let registrationID: UUID
    public let registeredAt: Date
    public let explicitReplacementID: UUID?
    let selfHash: String

    init(
        ticketID: UUID,
        rootID: JournalRootID,
        registryGeneration: JournalWriterRegistrySnapshotGeneration,
        deviceIdentityDigest: String,
        appBuild: Int,
        protocolVersion: JournalWriterProtocolVersion,
        registrationID: UUID,
        registeredAt: Date,
        explicitReplacementID: UUID?,
        selfHash: String
    ) {
        self.ticketID = ticketID
        self.rootID = rootID
        self.registryGeneration = registryGeneration
        self.deviceIdentityDigest = deviceIdentityDigest
        self.appBuild = appBuild
        self.protocolVersion = protocolVersion
        self.registrationID = registrationID
        self.registeredAt = registeredAt
        self.explicitReplacementID = explicitReplacementID
        self.selfHash = selfHash
    }
}

/// Opaque, non-Codable authorization handle. Only Core can construct it; the
/// durable copy is self-hashed in app-local root-bound recovery storage.
public struct JournalProductionApprovalTicket: Equatable, Sendable {
    public let ticketID: UUID
    public let rootID: JournalRootID
    public let registryGeneration: JournalWriterRegistrySnapshotGeneration
    public let scanGeneration: JournalProductionScanGeneration
    public let branchGeneration: JournalProductionBranchGeneration
    public let approvingDeviceIdentityDigest: String
    public let requiredDeviceIdentityDigests: [String]
    public let minimumCompatibleBuild: Int
    public let explicitApprovalID: UUID
    public let approvedAt: Date
    let selfHash: String

    init(
        ticketID: UUID,
        rootID: JournalRootID,
        registryGeneration: JournalWriterRegistrySnapshotGeneration,
        scanGeneration: JournalProductionScanGeneration,
        branchGeneration: JournalProductionBranchGeneration,
        approvingDeviceIdentityDigest: String,
        requiredDeviceIdentityDigests: [String],
        minimumCompatibleBuild: Int,
        explicitApprovalID: UUID,
        approvedAt: Date,
        selfHash: String
    ) {
        self.ticketID = ticketID
        self.rootID = rootID
        self.registryGeneration = registryGeneration
        self.scanGeneration = scanGeneration
        self.branchGeneration = branchGeneration
        self.approvingDeviceIdentityDigest = approvingDeviceIdentityDigest
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests
        self.minimumCompatibleBuild = minimumCompatibleBuild
        self.explicitApprovalID = explicitApprovalID
        self.approvedAt = approvedAt
        self.selfHash = selfHash
    }
}

public enum JournalProductionAccessError: Error, LocalizedError, Equatable, Sendable {
    case invalidRequest
    case blocked(JournalProductionAccessBlocker)
    case staleTicket
    case replayedTicket
    case recoveryRequired

    public var errorDescription: String? {
        switch self {
        case .invalidRequest:
            return "The production writer request is invalid."
        case .blocked:
            return "Production journal mutation remains safely blocked."
        case .staleTicket:
            return "The approval ticket is stale and must be recreated."
        case .replayedTicket:
            return "The approval ticket has already been consumed."
        case .recoveryRequired:
            return "Production access recovery is required."
        }
    }
}

enum JournalProductionAccessFaultPoint: Equatable, Sendable {
    case afterRegistrationTicketPersist
    case afterRegistrationIntentPersist
    case afterRegistryRegistration
    case afterTicketPersist
    case afterApprovalIntentPersist
    case afterRegistryApproval
    case afterBootstrapIntentPersist
    case afterTransactionRecovery
    case afterBaselineAppend(Int)
    case beforeBaselineCompletePersist
}

typealias JournalProductionAccessFaultInjector =
    @Sendable (JournalProductionAccessFaultPoint) throws -> Void

private struct JournalProductionInspection: Sendable {
    var publicSnapshot: JournalProductionAccessSnapshot
    var canonical: JournalSnapshot
    var conflicts: JournalConflictInboxSnapshot
    var branches: JournalEntryBranchSnapshot
    var outboxCount: Int
    var backup: JournalProductionBackupReadiness
    var baselineComplete: Bool
    var currentRegistrationMatchesLocalRoot: Bool
    var entryHolds: [JournalProductionEntryHold]
    /// True when holds are entry-scoped rather than whole-journal blockers.
    var entryScoped: Bool
}

private enum JournalProductionIntentStage: String, Codable, Sendable {
    case ticketIssued
    case approvalPending
    case bootstrapPending
    case baselineComplete
}

private enum JournalProductionRegistrationStage: String, Codable, Sendable {
    case ticketIssued
    case registrationPending
    case complete
}

private struct JournalProductionPersistedRegistrationTicket:
    Codable,
    Equatable,
    Sendable
{
    var ticketID: UUID
    var rootID: JournalRootID
    var registryGeneration: String
    var deviceIdentityDigest: String
    var appBuild: Int
    var protocolVersion: JournalWriterProtocolVersion
    var registrationID: UUID
    var registeredAt: Date
    var explicitReplacementID: UUID?

    var publicTicket: JournalProductionRegistrationTicket {
        JournalProductionRegistrationTicket(
            ticketID: ticketID,
            rootID: rootID,
            registryGeneration: JournalWriterRegistrySnapshotGeneration(
                rawValue: registryGeneration
            ),
            deviceIdentityDigest: deviceIdentityDigest,
            appBuild: appBuild,
            protocolVersion: protocolVersion,
            registrationID: registrationID,
            registeredAt: registeredAt,
            explicitReplacementID: explicitReplacementID,
            selfHash: (try? Self.ticketHash(self)) ?? ""
        )
    }

    static func ticketHash(_ ticket: Self) throws -> String {
        JournalProductionCrypto.digest(
            domain: "LocalJournal.ProductionRegistrationTicket.v1\0",
            data: try JournalProductionCrypto.encode(ticket)
        )
    }
}

private struct JournalProductionRegistrationRecord:
    Codable,
    Equatable,
    Sendable
{
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var rootID: JournalRootID
    var stage: JournalProductionRegistrationStage
    var ticket: JournalProductionPersistedRegistrationTicket
    var selfHash: String

    static func make(
        rootID: JournalRootID,
        stage: JournalProductionRegistrationStage,
        ticket: JournalProductionPersistedRegistrationTicket
    ) throws -> Self {
        var record = Self(
            schemaVersion: currentSchemaVersion,
            rootID: rootID,
            stage: stage,
            ticket: ticket,
            selfHash: String(repeating: "0", count: 64)
        )
        record.selfHash = try record.recomputedHash()
        return record
    }

    func validated(for expectedRootID: JournalRootID) throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion,
              rootID == expectedRootID,
              ticket.rootID == expectedRootID,
              JournalProductionCrypto.isDigest(selfHash),
              JournalProductionCrypto.isDigest(ticket.registryGeneration),
              JournalProductionCrypto.isDigest(ticket.deviceIdentityDigest),
              ticket.appBuild > 0,
              ticket.protocolVersion >= .branchSnapshotV4,
              try recomputedHash() == selfHash else {
            throw JournalProductionAccessError.recoveryRequired
        }
        return self
    }

    private func recomputedHash() throws -> String {
        JournalProductionCrypto.digest(
            domain: "LocalJournal.ProductionRegistrationIntent.v1\0",
            data: try JournalProductionCrypto.encode(HashMaterial(record: self))
        )
    }

    private struct HashMaterial: Codable {
        var schemaVersion: Int
        var rootID: JournalRootID
        var stage: JournalProductionRegistrationStage
        var ticket: JournalProductionPersistedRegistrationTicket

        init(record: JournalProductionRegistrationRecord) {
            schemaVersion = record.schemaVersion
            rootID = record.rootID
            stage = record.stage
            ticket = record.ticket
        }
    }
}

private struct JournalProductionRegistrationStore: Sendable {
    private static let maximumBytes = 128 * 1024

    let rootID: JournalRootID
    let recoveryRootURL: URL
    let fileSystem: POSIXJournalFileSystem

    private var stateURL: URL {
        recoveryRootURL.appendingPathComponent(
            "production-registration-intent-v1.json",
            isDirectory: false
        )
    }

    func load() throws -> JournalProductionRegistrationRecord? {
        switch try fileSystem.itemType(at: stateURL) {
        case .missing:
            return nil
        case .regularFile:
            let data = try fileSystem.readRegularFile(
                at: stateURL,
                maximumBytes: Self.maximumBytes
            )
            let record: JournalProductionRegistrationRecord = try
                JournalProductionCrypto.decode(data)
            return try record.validated(for: rootID)
        default:
            throw JournalProductionAccessError.recoveryRequired
        }
    }

    func persist(_ record: JournalProductionRegistrationRecord) throws {
        let data = try JournalProductionCrypto.encode(
            record.validated(for: rootID)
        )
        guard data.count <= Self.maximumBytes else {
            throw JournalProductionAccessError.recoveryRequired
        }
        let temporary = recoveryRootURL.appendingPathComponent(
            ".production-registration-\(UUID().uuidString.lowercased()).tmp",
            isDirectory: false
        )
        try fileSystem.writeNewRegularFile(data, to: temporary)
        do {
            try fileSystem.moveReplacingRegularFile(
                at: temporary,
                to: stateURL
            )
            try fileSystem.synchronizeDirectory(at: recoveryRootURL)
        } catch {
            try? fileSystem.removeRegularFile(at: temporary)
            throw JournalProductionAccessError.recoveryRequired
        }
    }
}

private struct JournalProductionPersistedTicket: Codable, Equatable, Sendable {
    var ticketID: UUID
    var rootID: JournalRootID
    var registryGeneration: String
    var scanGeneration: JournalProductionScanGeneration
    var branchGeneration: JournalProductionBranchGeneration
    var approvingDeviceIdentityDigest: String
    var requiredDeviceIdentityDigests: [String]
    var minimumCompatibleBuild: Int
    var explicitApprovalID: UUID
    var approvedAt: Date

    var publicTicket: JournalProductionApprovalTicket {
        JournalProductionApprovalTicket(
            ticketID: ticketID,
            rootID: rootID,
            registryGeneration: JournalWriterRegistrySnapshotGeneration(
                rawValue: registryGeneration
            ),
            scanGeneration: scanGeneration,
            branchGeneration: branchGeneration,
            approvingDeviceIdentityDigest: approvingDeviceIdentityDigest,
            requiredDeviceIdentityDigests: requiredDeviceIdentityDigests,
            minimumCompatibleBuild: minimumCompatibleBuild,
            explicitApprovalID: explicitApprovalID,
            approvedAt: approvedAt,
            selfHash: (try? Self.ticketHash(self)) ?? ""
        )
    }

    static func ticketHash(_ ticket: Self) throws -> String {
        JournalProductionCrypto.digest(
            domain: "LocalJournal.ProductionApprovalTicket.v1\0",
            data: try JournalProductionCrypto.encode(ticket)
        )
    }
}

private struct JournalProductionIntentRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var rootID: JournalRootID
    var stage: JournalProductionIntentStage
    var ticket: JournalProductionPersistedTicket
    var bootstrapScanGeneration: JournalProductionScanGeneration
    var selfHash: String

    static func make(
        rootID: JournalRootID,
        stage: JournalProductionIntentStage,
        ticket: JournalProductionPersistedTicket,
        bootstrapScanGeneration: JournalProductionScanGeneration
    ) throws -> Self {
        var record = Self(
            schemaVersion: currentSchemaVersion,
            rootID: rootID,
            stage: stage,
            ticket: ticket,
            bootstrapScanGeneration: bootstrapScanGeneration,
            selfHash: String(repeating: "0", count: 64)
        )
        record.selfHash = try record.recomputedHash()
        return record
    }

    func validated(for expectedRootID: JournalRootID) throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion,
              rootID == expectedRootID,
              ticket.rootID == expectedRootID,
              JournalProductionCrypto.isDigest(selfHash),
              JournalProductionCrypto.isDigest(ticket.registryGeneration),
              JournalProductionCrypto.isDigest(ticket.scanGeneration.rawValue),
              JournalProductionCrypto.isDigest(ticket.branchGeneration.rawValue),
              JournalProductionCrypto.isDigest(
                  bootstrapScanGeneration.rawValue
              ),
              try recomputedHash() == selfHash else {
            throw JournalProductionAccessError.recoveryRequired
        }
        return self
    }

    private func recomputedHash() throws -> String {
        JournalProductionCrypto.digest(
            domain: "LocalJournal.ProductionAccessIntent.v1\0",
            data: try JournalProductionCrypto.encode(
                HashMaterial(record: self)
            )
        )
    }

    private struct HashMaterial: Codable {
        var schemaVersion: Int
        var rootID: JournalRootID
        var stage: JournalProductionIntentStage
        var ticket: JournalProductionPersistedTicket
        var bootstrapScanGeneration: JournalProductionScanGeneration

        init(record: JournalProductionIntentRecord) {
            schemaVersion = record.schemaVersion
            rootID = record.rootID
            stage = record.stage
            ticket = record.ticket
            bootstrapScanGeneration = record.bootstrapScanGeneration
        }
    }
}

private struct JournalProductionIntentStore: Sendable {
    private static let maximumBytes = 256 * 1024

    let rootID: JournalRootID
    let recoveryRootURL: URL
    let fileSystem: POSIXJournalFileSystem

    var stateURL: URL {
        recoveryRootURL.appendingPathComponent(
            "production-access-intent-v1.json",
            isDirectory: false
        )
    }

    func load() throws -> JournalProductionIntentRecord? {
        switch try fileSystem.itemType(at: stateURL) {
        case .missing:
            return nil
        case .regularFile:
            let data = try fileSystem.readRegularFile(
                at: stateURL,
                maximumBytes: Self.maximumBytes
            )
            let record: JournalProductionIntentRecord = try JournalProductionCrypto
                .decode(data)
            return try record.validated(for: rootID)
        default:
            throw JournalProductionAccessError.recoveryRequired
        }
    }

    func persist(_ record: JournalProductionIntentRecord) throws {
        let validated = try record.validated(for: rootID)
        let data = try JournalProductionCrypto.encode(validated)
        guard data.count <= Self.maximumBytes else {
            throw JournalProductionAccessError.recoveryRequired
        }
        let temporary = recoveryRootURL.appendingPathComponent(
            ".production-access-\(UUID().uuidString.lowercased()).tmp",
            isDirectory: false
        )
        try fileSystem.writeNewRegularFile(data, to: temporary)
        do {
            try fileSystem.moveReplacingRegularFile(
                at: temporary,
                to: stateURL
            )
            try fileSystem.synchronizeDirectory(at: recoveryRootURL)
        } catch {
            try? fileSystem.removeRegularFile(at: temporary)
            throw JournalProductionAccessError.recoveryRequired
        }
    }
}

private enum JournalProductionCrypto {
    static func digest(domain: String, data: Data) -> String {
        var material = Data(domain.utf8)
        material.append(data)
        return SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 64
            && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<Value: Decodable>(_ data: Data) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(Value.self, from: data)
    }
}

/// The sole production factory for a mutation service. Ordinary inspection is
/// read-only; shared writes happen only after an explicit registration or
/// approval API, and all bootstrap writes use the composition's canonical
/// coordinator and root lock.
public actor JournalProductionAccessController {
    public nonisolated let journalRootURL: URL
    public nonisolated let rootID: JournalRootID

    private let composition: JournalRepositoryComposition
    private let registry: JournalVersionedWriterActivationRegistry
    private let scanner: JournalConflictInboxScanner
    private let writerContext: JournalRepositoryWriterContext
    private let currentWriter: JournalWriterDeviceAcknowledgement
    private let backupProvider: any JournalProductionBackupReadinessProviding
    private let stateStore: JournalProductionIntentStore
    private let registrationStore: JournalProductionRegistrationStore
    private let clock: any JournalRepositoryClock
    private let faultInjector: JournalProductionAccessFaultInjector?
    private let legacyAuthorityAccountScopeVerifier:
        any JournalLegacyAuthorityAccountScopeVerifying
    private let legacyAuthorityLedger: JournalManagedAuthorityHighWaterLedger?

    public static func production(
        journalRootURL: URL,
        writerContext: JournalRepositoryWriterContext,
        backupProvider: any JournalProductionBackupReadinessProviding =
            UnavailableJournalProductionBackupReadinessProvider()
    ) throws -> JournalProductionAccessController {
        let composition = try JournalRepositoryComposition.production(
            journalRootURL: journalRootURL
        )
        return try JournalProductionAccessController(
            composition: composition,
            writerContext: writerContext,
            backupProvider: backupProvider,
            clock: writerContext.clock,
            faultInjector: nil
        )
    }

    init(
        composition: JournalRepositoryComposition,
        writerContext: JournalRepositoryWriterContext,
        backupProvider: any JournalProductionBackupReadinessProviding,
        clock: any JournalRepositoryClock,
        faultInjector: JournalProductionAccessFaultInjector?,
        legacyAuthorityAccountScopeVerifier:
            any JournalLegacyAuthorityAccountScopeVerifying =
                UnavailableJournalLegacyAuthorityAccountScopeVerifier(),
        legacyAuthorityLedger: JournalManagedAuthorityHighWaterLedger? = nil
    ) throws {
        let rootID = composition.supportLocation.rootID
        guard writerContext.rootIdentityDigest == rootID.opaqueValue,
              writerContext.currentBuild > 0 else {
            throw JournalProductionAccessError.invalidRequest
        }
        let currentWriter = JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: writerContext.deviceIdentityDigest,
            appBuild: writerContext.currentBuild,
            protocolVersion: .branchSnapshotV4
        )
        guard JournalProductionCrypto.isDigest(
            currentWriter.deviceIdentityDigest
        ) else {
            throw JournalProductionAccessError.invalidRequest
        }
        self.journalRootURL = composition.journalRootURL
        self.rootID = rootID
        self.composition = composition
        self.registry = try composition.makeProductionWriterRegistry()
        self.scanner = try JournalConflictInboxScanner(
            rootURL: composition.journalRootURL
        )
        self.writerContext = writerContext
        self.currentWriter = currentWriter
        self.backupProvider = backupProvider
        self.stateStore = JournalProductionIntentStore(
            rootID: rootID,
            recoveryRootURL: composition.supportLocation.recoveryRootURL,
            fileSystem: composition.recoveryFileSystem
        )
        self.registrationStore = JournalProductionRegistrationStore(
            rootID: rootID,
            recoveryRootURL: composition.supportLocation.recoveryRootURL,
            fileSystem: composition.recoveryFileSystem
        )
        self.clock = clock
        self.faultInjector = faultInjector
        self.legacyAuthorityAccountScopeVerifier =
            legacyAuthorityAccountScopeVerifier
        self.legacyAuthorityLedger = legacyAuthorityLedger
    }

    public func inspect() async -> JournalProductionAccessSnapshot {
        do {
            return try await collectInspection(
                evaluatesUnrequiredBackup: false
            ).publicSnapshot
        } catch {
            return await blockedSnapshot(for: error)
        }
    }

    /// Returns the controller's retained descriptor-rooted, zero-write reader.
    /// App root preparation must use this seam instead of opening a second
    /// production composition for the same path.
    public func makeReadOnlyRepository() -> FileJournalRepository {
        composition.makeProductionReadOnlyRepository()
    }

    /// Registration is never inferred from inspection or app launch. Core
    /// owns every exact field; callers can request a fresh replacement intent
    /// but cannot synthesize its UUID, timestamp, or acknowledgement payload.
    public func issueRegistrationTicket(
        replacingCurrentRegistration: Bool = false
    ) async throws -> JournalProductionRegistrationTicket {
        let inspection = await registry.inspectReadOnly(for: currentWriter)
        guard let generation = inspection.generation else {
            throw JournalProductionAccessError.blocked(
                .registrySnapshotUnavailable
            )
        }
        if case .unavailable(let reason) = inspection.inspection.status {
            throw JournalProductionAccessError.blocked(.registry(reason))
        }
        let ticket = JournalProductionPersistedRegistrationTicket(
            ticketID: UUID(),
            rootID: rootID,
            registryGeneration: generation.rawValue,
            deviceIdentityDigest: currentWriter.deviceIdentityDigest,
            appBuild: currentWriter.appBuild,
            protocolVersion: .branchSnapshotV4,
            registrationID: UUID(),
            registeredAt: Date(
                timeIntervalSince1970: floor(clock.now().timeIntervalSince1970)
            ),
            explicitReplacementID:
                replacingCurrentRegistration ? UUID() : nil
        )
        let record = try JournalProductionRegistrationRecord.make(
            rootID: rootID,
            stage: .ticketIssued,
            ticket: ticket
        )
        try registrationStore.persist(record)
        try faultInjector?(.afterRegistrationTicketPersist)
        return ticket.publicTicket
    }

    public func registerDevice(
        _ ticket: JournalProductionRegistrationTicket
    ) async throws -> JournalProductionAccessSnapshot {
        guard let record = try registrationStore.load() else {
            throw JournalProductionAccessError.staleTicket
        }
        guard record.stage == .ticketIssued else {
            if record.ticket.ticketID == ticket.ticketID {
                throw JournalProductionAccessError.replayedTicket
            }
            throw JournalProductionAccessError.staleTicket
        }
        guard try registrationTicketMatches(
            ticket,
            persisted: record.ticket
        ), ticket.rootID == rootID else {
            throw JournalProductionAccessError.staleTicket
        }
        let inspection = await registry.inspectReadOnly(for: currentWriter)
        guard inspection.generation == ticket.registryGeneration else {
            throw JournalProductionAccessError.staleTicket
        }
        let pending = try JournalProductionRegistrationRecord.make(
            rootID: rootID,
            stage: .registrationPending,
            ticket: record.ticket
        )
        try registrationStore.persist(pending)
        try faultInjector?(.afterRegistrationIntentPersist)
        return try await continueRegistration(pending)
    }

    public func resumeRegistration() async throws
        -> JournalProductionAccessSnapshot
    {
        guard let record = try registrationStore.load() else {
            return try await collectInspection().publicSnapshot
        }
        switch record.stage {
        case .ticketIssued:
            return try await collectInspection().publicSnapshot
        case .registrationPending:
            return try await continueRegistration(record)
        case .complete:
            return try await collectInspection().publicSnapshot
        }
    }

    public func issueApprovalTicket(
        _ request: JournalProductionApprovalRequest
    ) async throws -> JournalProductionApprovalTicket {
        let requested = request.requiredDeviceIdentityDigests.map {
            $0.lowercased()
        }.sorted()
        guard !requested.isEmpty,
              Set(requested).count == requested.count,
              requested.allSatisfy(JournalProductionCrypto.isDigest),
              requested.contains(currentWriter.deviceIdentityDigest),
              request.minimumCompatibleBuild > 0 else {
            throw JournalProductionAccessError.invalidRequest
        }
        let inspection = try await collectInspection()
        var required = Set(requested)
        var minimumCompatibleBuild = request.minimumCompatibleBuild
        if case .available(let registrySnapshot)
                = inspection.publicSnapshot.registry.status,
           case .activated(let active) = registrySnapshot.activationState {
            // Adding a writer must never silently remove devices that were
            // already approved. Preserve the active capability payload in
            // Core so every caller receives the same monotonic behavior.
            required.formUnion(active.requiredDeviceIdentityDigests)
            minimumCompatibleBuild = max(
                minimumCompatibleBuild,
                active.minimumCompatibleBuild
            )
        }
        let effectiveRequest = JournalProductionApprovalRequest(
            requiredDeviceIdentityDigests: required.sorted(),
            minimumCompatibleBuild: minimumCompatibleBuild
        )
        try requireTicketSafe(
            inspection,
            request: effectiveRequest,
            required: effectiveRequest.requiredDeviceIdentityDigests
        )
        guard let registryGeneration = inspection.publicSnapshot.registryGeneration,
              let scanGeneration = inspection.publicSnapshot.scanGeneration,
              let branchGeneration = inspection.publicSnapshot.branchGeneration else {
            throw JournalProductionAccessError.blocked(
                .registrySnapshotUnavailable
            )
        }
        let approvedAt = Date(
            timeIntervalSince1970: floor(clock.now().timeIntervalSince1970)
        )
        let persisted = JournalProductionPersistedTicket(
            ticketID: UUID(),
            rootID: rootID,
            registryGeneration: registryGeneration.rawValue,
            scanGeneration: scanGeneration,
            branchGeneration: branchGeneration,
            approvingDeviceIdentityDigest: currentWriter.deviceIdentityDigest,
            requiredDeviceIdentityDigests:
                effectiveRequest.requiredDeviceIdentityDigests,
            minimumCompatibleBuild: effectiveRequest.minimumCompatibleBuild,
            explicitApprovalID: UUID(),
            approvedAt: approvedAt
        )
        let record = try JournalProductionIntentRecord.make(
            rootID: rootID,
            stage: .ticketIssued,
            ticket: persisted,
            bootstrapScanGeneration: scanGeneration
        )
        try stateStore.persist(record)
        try faultInjector?(.afterTicketPersist)
        return persisted.publicTicket
    }

    /// Issues the zero-configuration approval used by the shipping app when
    /// the current installation joins an already-active journal.
    ///
    /// `minimumCompatibleBuild` is a capability floor, not a demand that every
    /// previously approved device already be running the newest App Store
    /// build. Raising it to `currentWriter.appBuild` while adding a device
    /// makes an offline Mac/iPhone permanently block setup on the new device.
    /// Preserve the active floor when a capability already exists; the
    /// registry still requires the current installation's own registration to
    /// describe its actual build and the V4 protocol before issuing a ticket.
    public func issueAutomaticApprovalTicketForCurrentDevice() async throws
        -> JournalProductionApprovalTicket
    {
        let inspection = try await collectInspection()
        let minimumCompatibleBuild: Int
        if case .available(let registrySnapshot)
                = inspection.publicSnapshot.registry.status,
           case .activated(let active) = registrySnapshot.activationState {
            minimumCompatibleBuild = active.minimumCompatibleBuild
        } else {
            minimumCompatibleBuild = currentWriter.appBuild
        }
        return try await issueApprovalTicket(
            JournalProductionApprovalRequest(
                requiredDeviceIdentityDigests: [
                    currentWriter.deviceIdentityDigest,
                ],
                minimumCompatibleBuild: minimumCompatibleBuild
            )
        )
    }

    public func activate(
        _ ticket: JournalProductionApprovalTicket
    ) async throws -> JournalProductionAccessSnapshot {
        guard let record = try stateStore.load() else {
            throw JournalProductionAccessError.staleTicket
        }
        guard record.stage == .ticketIssued else {
            if record.ticket.ticketID == ticket.ticketID {
                throw JournalProductionAccessError.replayedTicket
            }
            throw JournalProductionAccessError.staleTicket
        }
        guard try ticketMatches(ticket, persisted: record.ticket) else {
            throw JournalProductionAccessError.staleTicket
        }
        let inspection = try await collectInspection()
        try requireExactTicketSnapshot(ticket, inspection: inspection)
        try requireBackupReady(inspection.backup)

        let approvalPending = try JournalProductionIntentRecord.make(
            rootID: rootID,
            stage: .approvalPending,
            ticket: record.ticket,
            bootstrapScanGeneration: ticket.scanGeneration
        )
        try stateStore.persist(approvalPending)
        try faultInjector?(.afterApprovalIntentPersist)
        return try await continueApprovedIntent(approvalPending)
    }

    /// Resumes only an operation whose explicit intent was already durable.
    /// A merely issued ticket is never auto-approved.
    public func resumeActivation() async throws -> JournalProductionAccessSnapshot {
        await recoverInterruptedLocalOperations()
        guard let record = try stateStore.load() else {
            let inspection = try await collectInspection()
            return try await resumeDurableSharedActivation(
                inspection: inspection,
                priorRecord: nil
            )
        }
        switch record.stage {
        case .ticketIssued:
            return try await collectInspection().publicSnapshot
        case .approvalPending:
            return try await continueApprovedIntent(record)
        case .bootstrapPending:
            return try await continueBootstrap(record)
        case .baselineComplete:
            // Incomplete coverage always requires (and so evaluates) backup
            // evidence; a complete one returns without consuming it.
            let inspection = try await collectInspection(
                evaluatesUnrequiredBackup: false
            )
            guard !inspection.baselineComplete else {
                return inspection.publicSnapshot
            }
            return try await resumeDurableSharedActivation(
                inspection: inspection,
                priorRecord: record
            )
        }
    }

    /// Finishes this device's own interrupted multi-entry operation. Its
    /// outbox record lives only in this app's storage, inspection reports it
    /// as a blocker, and the writer that would replay it is never built while
    /// it blocks, so without this one interrupted batch would stop writing
    /// for good. Replay is the same idempotent roll-forward a writer runs:
    /// only this device's own committed intent, validated against branch
    /// authorization history, appended exactly once and then projected.
    /// It needs no writer approval, like status reconciliation after
    /// revocation. Failures leave the record for the next pass.
    private func recoverInterruptedLocalOperations() async {
        guard let records = try? composition.branchOutbox.load(),
              !records.isEmpty else { return }
        let recovery = composition.makeRepository(
            writerPolicy: .readOnlyCompatibility,
            writerContext: writerContext
        )
        _ = try? await recovery.snapshot()
    }

    public func makeMutationService() async throws
        -> JournalRepositoryMutationService
    {
        JournalRepositoryMutationService(
            repository: try await makeMutationRepository()
        )
    }

    /// Returns the exact live repository actor created after the full
    /// production inspection and writer-capability fence. Session composition
    /// can retain this one actor for both reads and mutation policy, avoiding a
    /// separately constructed mutation repository with a mismatched identity.
    public func makeMutationRepository() async throws -> any JournalRepository {
        let inspection = try await collectInspection(
            evaluatesUnrequiredBackup: false
        )
        try requireNoMutationBlockers(inspection)
        guard inspection.baselineComplete else {
            throw JournalProductionAccessError.blocked(.baselineIncomplete)
        }
        return try await makeLiveMutationRepository(inspection: inspection)
    }

    /// Issues content-free bridge evidence only after the same exact
    /// descriptor-rooted inspection that authorizes the current file writer.
    /// Phase 1 does not consult this receipt to choose or change authority.
    public func issueLegacyAuthorityReceipt() async throws
        -> JournalLegacyAuthorityReceipt
    {
        let capturedAccountScope = try await legacyAuthorityAccountScopeVerifier
            .captureCurrentAccountScope()
        let inspection = try await collectInspection()
        try requireNoMutationBlockers(inspection)
        // Authority evidence describes the whole root, so it still needs
        // every entry settled.
        if let hold = inspection.entryHolds.first {
            throw JournalProductionAccessError.blocked(
                Self.legacyBlocker(for: hold)
            )
        }
        guard inspection.baselineComplete,
              inspection.publicSnapshot.isWritable,
              let registryGeneration =
                inspection.publicSnapshot.registryGeneration,
              let scanGeneration = inspection.publicSnapshot.scanGeneration,
              let branchGeneration =
                inspection.publicSnapshot.branchGeneration,
              case .activated(let activation) =
                inspection.publicSnapshot.registry.resolution,
              let capabilityLineage = activation.capabilityLineage else {
            throw JournalProductionAccessError.blocked(.baselineIncomplete)
        }
        let rootFingerprint = try JournalLegacyAuthorityRootFingerprint.make(
            rootID: rootID,
            writerRegistryGenerationDigest: registryGeneration.rawValue,
            scanGenerationDigest: scanGeneration.rawValue,
            branchGenerationDigest: branchGeneration.rawValue,
            canonicalEntryCount: inspection.publicSnapshot.canonicalEntryCount,
            baselineEntryCount: inspection.publicSnapshot.baselineEntryCount
        )
        let rootID = self.rootID
        let writer = currentWriter
        let fenceExpectation = JournalWriterCapabilityFenceExpectation(
            lineage: capabilityLineage,
            currentWriter: writer
        )
        let exactRegistryFence = await registry.makeExactSnapshotFence()
        let scanner = self.scanner
        let composition = self.composition
        let initialCanonicalEntryCount =
            inspection.publicSnapshot.canonicalEntryCount
        let initialBaselineEntryCount =
            inspection.publicSnapshot.baselineEntryCount
        let injectedLedger = legacyAuthorityLedger
        return try await legacyAuthorityAccountScopeVerifier.revalidateAndIssue(
            capturedAccountScope
        ) { revalidatedAccountScope in
            guard revalidatedAccountScope == capturedAccountScope else {
                throw JournalLegacyAuthorityAccountScopeError.staleAccountScope
            }
            return try await composition
                .withLegacyAuthorityReceiptCriticalSection { repository in
                    do {
                        try exactRegistryFence.validate(
                            fenceExpectation,
                            exactGeneration: registryGeneration
                        )
                    } catch {
                        throw JournalLegacyAuthorityReceiptError
                            .staleRootEvidence
                    }

                    let conflicts = try scanner.scan()
                    let finalScanGeneration = try Self.scanGeneration(
                        canonical: repository.canonical,
                        conflicts: conflicts
                    )
                    let finalBranchGeneration = try Self.branchGeneration(
                        repository.branches
                    )
                    let finalCanonicalEntryCount =
                        repository.canonical.active.count
                        + repository.canonical.trash.count
                    let finalBaselineEntryCount = Self.baselineCount(
                        repository.branches
                    )
                    let finalBaselineComplete = try Self
                        .hasCompleteBaselineCoverage(
                            canonical: repository.canonical,
                            branches: repository.branches
                        )
                    let finalCanonicalDiverges = try Self
                        .canonicalBranchDiverges(
                            canonical: repository.canonical,
                            branches: repository.branches
                        )
                    let finalRootFingerprint = try
                        JournalLegacyAuthorityRootFingerprint.make(
                            rootID: rootID,
                            writerRegistryGenerationDigest:
                                registryGeneration.rawValue,
                            scanGenerationDigest:
                                finalScanGeneration.rawValue,
                            branchGenerationDigest:
                                finalBranchGeneration.rawValue,
                            canonicalEntryCount: finalCanonicalEntryCount,
                            baselineEntryCount: finalBaselineEntryCount
                        )
                    guard finalScanGeneration == scanGeneration,
                          finalBranchGeneration == branchGeneration,
                          finalCanonicalEntryCount
                            == initialCanonicalEntryCount,
                          finalBaselineEntryCount
                            == initialBaselineEntryCount,
                          repository.outboxCount == 0,
                          conflicts.artifacts.isEmpty,
                          finalBaselineComplete,
                          !finalCanonicalDiverges,
                          finalRootFingerprint == rootFingerprint else {
                        throw JournalLegacyAuthorityReceiptError
                            .staleRootEvidence
                    }

                    let verification = try
                        JournalLegacyAuthorityVerification(
                            rootID: rootID,
                            writerRegistryGenerationDigest:
                                registryGeneration.rawValue,
                            accountScopeDigest:
                                revalidatedAccountScope.opaqueDigest,
                            rootFingerprint: finalRootFingerprint,
                            minimumWriterBuild: writer.appBuild,
                            writerProtocolVersion: writer.protocolVersion
                        )
                    let ledger = try injectedLedger
                        ?? JournalManagedAuthorityHighWaterLedger.production(
                            rootID: rootID
                        )
                    return try ledger.confirmLegacyAuthority(verification)
                }
        }
    }

    /// Returns a capability that can only join an existing V4 entry conflict.
    /// Ordinary writes remain blocked until the merge event is durable and a
    /// fresh production inspection observes a single exact head.
    public func makeBranchConflictResolutionService() async throws
        -> JournalBranchConflictResolutionService
    {
        let inspection = try await collectInspection()
        guard inspection.baselineComplete,
              !inspection.branches.conflicts.isEmpty else {
            throw JournalProductionAccessError.blocked(.branchConflict)
        }
        let nonBranchBlockers = inspection.publicSnapshot.blockers.filter {
            $0 != .branchConflict && $0 != .conflictsPresent
        }
        guard nonBranchBlockers.isEmpty else {
            throw JournalProductionAccessError.blocked(nonBranchBlockers[0])
        }
        let repository = try await makeLiveMutationRepository(
            inspection: inspection,
            validation: .branchConflictResolution
        )
        return JournalBranchConflictResolutionService(
            mutations: JournalRepositoryMutationService(repository: repository)
        )
    }

    /// Operation-scoped composition seam for the conflict importer. Healthy
    /// canonical entries must already have authoritative branch coverage and
    /// the sole remaining safety blocker must be legacy conflict artifacts.
    /// The importer does not receive delete/quarantine authority; retaining the
    /// source artifact keeps the controller in `conflictRemediation` until a
    /// separately authorized resolver removes it.
    func makeConflictRemediationMutationService() async throws
        -> JournalRepositoryMutationService
    {
        let inspection = try await collectInspection()
        guard inspection.baselineComplete,
              !inspection.conflicts.artifacts.isEmpty else {
            throw JournalProductionAccessError.blocked(.conflictsPresent)
        }
        let nonConflict = inspection.publicSnapshot.blockers.filter {
            $0 != .conflictsPresent
        }
        guard nonConflict.isEmpty else {
            throw JournalProductionAccessError.blocked(nonConflict[0])
        }
        return JournalRepositoryMutationService(
            repository: try await makeLiveMutationRepository(
                inspection: inspection
            )
        )
    }

    /// Returns only content-free, opaque handles for canonical half-pairs.
    /// Titles, bodies, filenames, dates, paths, and device metadata never cross
    /// this API. Inspection itself is zero-write.
    public func canonicalDiagnosticInbox() async throws
        -> JournalCanonicalDiagnosticInboxSnapshot
    {
        let inspection = try await collectInspection()
        let diagnosticScanner = try JournalCanonicalDiagnosticScanner(
            rootURL: composition.journalRootURL,
            fileSystem: composition.canonicalFileSystem
        )
        let scan = try diagnosticScanner.scan()
        let archivable = archivableDiagnosticArtifactIDs(
            scan,
            branches: inspection.branches
        )
        let artifacts = scan.artifacts.map { artifact in
            var artifact = artifact
            if artifact.state == .ready, !archivable.contains(artifact.id) {
                artifact.state = .blocked
            }
            return artifact
        }
        return JournalCanonicalDiagnosticInboxSnapshot(
            scanGeneration: inspection.publicSnapshot.scanGeneration,
            artifacts: artifacts,
            coverageComplete: scan.coverageComplete
                && artifacts.allSatisfy { $0.state == .ready }
        )
    }

    /// How long the surviving half of a pair must have been alone before it
    /// can be moved out of the shared folder. Its partner is written within
    /// milliseconds of it, so a younger half is most likely still arriving.
    static let canonicalDiagnosticArchiveGracePeriod: TimeInterval = 60 * 60

    /// Halves that may be archived: old enough that the partner is not just
    /// in flight, and never part of a branch-managed entry, whose history
    /// already says what its files must be (projection repairs those).
    private func archivableDiagnosticArtifactIDs(
        _ scan: JournalCanonicalDiagnosticScanResult,
        branches: JournalEntryBranchSnapshot
    ) -> Set<JournalCanonicalDiagnosticArtifactID> {
        var managedBasenames: Set<String> = []
        for event in branches.events {
            switch event.payload {
            case .snapshot(let content):
                managedBasenames.insert(content.locator.storageBasename)
            case .tombstone(let tombstone):
                managedBasenames.formUnion(
                    tombstone.deletedLocators.map(\.storageBasename)
                )
            }
        }
        let now = clock.now()
        var result: Set<JournalCanonicalDiagnosticArtifactID> = []
        for (id, material) in scan.materials {
            let url = composition.journalRootURL.appendingPathComponent(
                material.sourceRelativePath
            )
            let basename = url.deletingPathExtension().lastPathComponent
            guard !managedBasenames.contains(basename),
                  let written = try? composition.canonicalFileSystem
                    .modificationDate(at: url),
                  now.timeIntervalSince(written)
                    >= Self.canonicalDiagnosticArchiveGracePeriod else {
                continue
            }
            result.insert(id)
        }
        return result
    }

    /// Explicit, backup-gated pre-activation migration for incomplete canonical
    /// pairs. Exact surviving bytes and a restoration manifest are moved into
    /// `diagnostic-archive`; no body or metadata is fabricated. The caller must
    /// take a fresh exact backup after this changes the scan generation and
    /// before requesting approval.
    public func archiveCanonicalDiagnostics(
        _ selections: [JournalCanonicalDiagnosticRemediationSelection]
    ) async -> JournalCanonicalDiagnosticRemediationOutcome {
        do {
            guard !selections.isEmpty,
                  Set(selections.map(\.artifactID)).count == selections.count,
                  Set(selections.map(\.scanGeneration)).count == 1 else {
                return .staleSelection
            }
            let inspection = try await collectInspection()
            guard let generation = inspection.publicSnapshot.scanGeneration,
                  selections.allSatisfy({ $0.scanGeneration == generation }) else {
                return .staleSelection
            }
            try requireCanonicalDiagnosticRemediationSafe(inspection)

            let diagnosticScanner = try JournalCanonicalDiagnosticScanner(
                rootURL: composition.journalRootURL,
                fileSystem: composition.canonicalFileSystem
            )
            let scan = try diagnosticScanner.scan()
            guard scan.coverageComplete,
                  selections.allSatisfy({ selection in
                      scan.materials[selection.artifactID]?.artifact.state == .ready
                  }) else {
                return .staleSelection
            }
            // A half that may still be arriving stays where it is; the
            // caller waits for iCloud instead of moving it out of the shared
            // folder on every device.
            let archivable = archivableDiagnosticArtifactIDs(
                scan,
                branches: inspection.branches
            )
            guard selections.allSatisfy({ archivable.contains($0.artifactID) })
            else {
                return .blocked(.canonicalDiagnostics)
            }
            let archive = JournalCanonicalDiagnosticArchiveService(
                rootURL: composition.journalRootURL,
                scanner: diagnosticScanner,
                fileSystem: composition.canonicalFileSystem,
                transaction: composition.transactionEngine,
                repositoryLock: composition.repositoryLock,
                coordinator: composition.canonicalAccessCoordinator
            )
            switch try await archive.archive(selections) {
            case .archived(let count):
                return .archived(count: count)
            case .alreadyArchived:
                return .alreadyArchived
            case .staleSelection:
                return .staleSelection
            }
        } catch JournalCanonicalDiagnosticArchiveError.outcomePending {
            return .outcomePending
        } catch let error as JournalProductionAccessError {
            if case .blocked(let blocker) = error { return .blocked(blocker) }
            return .blocked(.canonicalDiagnostics)
        } catch {
            return .blocked(.canonicalDiagnostics)
        }
    }

    private func requireCanonicalDiagnosticRemediationSafe(
        _ inspection: JournalProductionInspection
    ) throws {
        try requireBackupReady(inspection.backup)
        guard case .available(let registry) = inspection.publicSnapshot.registry.status,
              let registration = registry.registrations.first(where: {
                  $0.deviceIdentityDigest == currentWriter.deviceIdentityDigest
              }), registration.protocolVersion >= .branchSnapshotV4,
              registration.appBuild >= currentWriter.appBuild else {
            throw JournalProductionAccessError.blocked(
                .currentDeviceRegistrationRequired
            )
        }
        guard inspection.publicSnapshot.blockers.contains(.canonicalDiagnostics)
        else {
            throw JournalProductionAccessError.blocked(.canonicalDiagnostics)
        }
        let forbidden = inspection.publicSnapshot.blockers.first { blocker in
            switch blocker {
            case .canonicalDiagnostics,
                 .conflictsPresent,
                 .baselineIncomplete,
                 .backup:
                return false
            default:
                return true
            }
        }
        if let forbidden {
            throw JournalProductionAccessError.blocked(forbidden)
        }
    }

    /// Explicit, backup-gated preservation path for conflict copies which are
    /// structurally unimportable. Only exact source bytes and a restoration
    /// manifest are archived; missing or malformed content is never invented.
    /// Nonresident, permission-denied, racing, oversized, or unsafe items stay
    /// blocked. A fresh exact backup is required before any later remediation.
    public func archiveConflictDiagnostics(
        _ selections: [JournalConflictRemediationSelection]
    ) async -> JournalConflictDiagnosticRemediationOutcome {
        do {
            guard !selections.isEmpty,
                  selections.count
                    <= JournalConflictDiagnosticArchiveService.maximumSelectionCount,
                  Set(selections.map(\.occurrenceToken)).count == selections.count,
                  Set(selections.map(\.scanGeneration)).count == 1 else {
                return .staleSelection
            }
            let inspection = try await collectInspection()
            guard selections.allSatisfy({
                $0.scanGeneration == inspection.conflicts.generation
            }) else {
                return .staleSelection
            }
            try requireConflictDiagnosticRemediationSafe(inspection)

            let scanner = try JournalConflictInboxScanner(
                rootURL: composition.journalRootURL
            )
            let scan = try scanner.scan()
            guard scan.coverage.isComplete,
                  scan.issues.isEmpty,
                  scan.generation == inspection.conflicts.generation else {
                return .staleSelection
            }
            let archive = JournalConflictDiagnosticArchiveService(
                rootURL: composition.journalRootURL,
                scanner: scanner,
                fileSystem: composition.canonicalFileSystem,
                transaction: composition.transactionEngine,
                repositoryLock: composition.repositoryLock,
                coordinator: composition.canonicalAccessCoordinator
            )
            switch try await archive.archive(selections) {
            case .archived(let count):
                return .archived(count: count)
            case .alreadyArchived:
                return .alreadyArchived
            case .staleSelection:
                return .staleSelection
            }
        } catch JournalConflictDiagnosticArchiveError.outcomePending {
            return .outcomePending
        } catch let error as JournalProductionAccessError {
            if case .blocked(let blocker) = error { return .blocked(blocker) }
            return .blocked(.conflictsPresent)
        } catch {
            return .blocked(.conflictsPresent)
        }
    }

    private func requireConflictDiagnosticRemediationSafe(
        _ inspection: JournalProductionInspection
    ) throws {
        try requireBackupReady(inspection.backup)
        guard inspection.baselineComplete else {
            throw JournalProductionAccessError.blocked(.baselineIncomplete)
        }
        guard !inspection.conflicts.artifacts.isEmpty else {
            throw JournalProductionAccessError.blocked(.conflictsPresent)
        }
        if let forbidden = inspection.publicSnapshot.blockers.first(where: {
            $0 != .conflictsPresent
        }) {
            throw JournalProductionAccessError.blocked(forbidden)
        }
    }

    /// The only public conflict mutation surface. It first proves or creates a
    /// deterministic canonical copy, then transactionally replaces the exact
    /// source pair with a root-local archive copy. A crash between those steps
    /// is safe to retry with the same opaque selection.
    public func importAndArchiveConflict(
        _ selection: JournalConflictRemediationSelection
    ) async -> JournalProductionConflictResolution {
        do {
            let mutations = try await makeConflictRemediationMutationService()
            let scanner = try JournalConflictInboxScanner(
                rootURL: composition.journalRootURL
            )
            _ = try scanner.scan()
            let archive = JournalConflictArchiveService(
                rootURL: composition.journalRootURL,
                scanner: scanner,
                fileSystem: composition.canonicalFileSystem,
                transaction: composition.transactionEngine,
                repositoryLock: composition.repositoryLock,
                coordinator: composition.canonicalAccessCoordinator
            )

            switch try await archive.archiveImportedConflict(selection) {
            case .archived, .alreadyArchived:
                return .resolved(JournalMutationChangeSet(), sourceArchived: true)
            case .staleSelection:
                return .staleSelection
            case .importedCopyMissingOrChanged:
                break
            }

            let importer = try JournalConflictCopyImporter(
                rootURL: composition.journalRootURL,
                mutationService: mutations
            )
            switch await importer.importCopy(selection) {
            case .committed(let changes, sourceRetained: true):
                do {
                    switch try await archive.archiveImportedConflict(selection) {
                    case .archived, .alreadyArchived:
                        return .resolved(changes, sourceArchived: true)
                    case .staleSelection, .importedCopyMissingOrChanged:
                        return .copyCommittedArchiveBlocked(changes)
                    }
                } catch JournalConflictArchiveError.outcomePending {
                    return .copyCommittedArchivePending(changes)
                } catch {
                    return .copyCommittedArchiveBlocked(changes)
                }
            case .committed(let changes, sourceRetained: false):
                return .copyCommittedArchiveBlocked(changes)
            case .conflict(let current):
                return .conflict(current: current)
            case .pending(let operation):
                return .pending(operation)
            case .rejected(let rejection):
                return .rejected(rejection)
            case .staleSelection:
                return .staleSelection
            case .failed(let failure):
                return .failed(failure)
            }
        } catch JournalConflictArchiveError.outcomePending {
            return .copyCommittedArchivePending(JournalMutationChangeSet())
        } catch {
            return .rejected(RepositoryRejection(code: .recoveryRequired))
        }
    }

    private enum LiveMutationValidation {
        case normal
        case branchConflictResolution
    }

    private func makeLiveMutationRepository(
        inspection: JournalProductionInspection,
        validation: LiveMutationValidation = .normal
    ) async throws -> FileJournalRepository {
        _ = inspection

        // This advancing inspection is deliberately delayed until the caller
        // asks for mutation. It reconciles rollback protection, then the live
        // fence repeats the same lineage check under every root-locked write.
        let live = await registry.inspect(for: currentWriter)
        guard case .activated(let activation) = live.resolution,
              let lineage = activation.capabilityLineage else {
            throw JournalProductionAccessError.blocked(
                .registry(Self.readOnlyReason(live.resolution))
            )
        }
        let fence = await registry.makeLiveFence()
        let repository = composition.makeRepository(
            writerPolicy: .activated(activation),
            writerContext: writerContext,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: JournalWriterCapabilityFenceExpectation(
                    lineage: lineage,
                    currentWriter: currentWriter
                )
            )
        )
        switch validation {
        case .normal:
            // `makeMutationRepository()` already completed an exact production
            // inspection immediately before advancing the registry witness.
            // Re-reading the full canonical namespace and branch projection
            // here duplicated that scan on every launch and user-initiated
            // create. It was never the mutation security boundary: every
            // actual write still validates the live capability fence, root
            // identity, root lock, branch authorization, and canonical CAS in
            // the operation's coordinated transaction.
            break
        case .branchConflictResolution:
            // A forked entry's files may match neither version (both halves
            // of the pair came from different devices); merging writes
            // exact new bytes over exactly those files, so that divergence
            // is what the merge repairs. Any other divergence stays closed.
            let branches = try await repository.branchSnapshot()
            let conflicted = Set(branches.conflicts.map(\.entryID))
            guard !branches.conflicts.isEmpty,
                  branches.incompleteOperationIDs.isEmpty,
                  branches.canonicalDivergences.allSatisfy({
                      conflicted.contains($0.entryID)
                  }) else {
                throw JournalProductionAccessError.blocked(.branchConflict)
            }
        }
        return repository
    }

    private func continueRegistration(
        _ record: JournalProductionRegistrationRecord
    ) async throws -> JournalProductionAccessSnapshot {
        let registration = JournalWriterDeviceRegistration(
            acknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: record.ticket.deviceIdentityDigest,
                appBuild: record.ticket.appBuild,
                protocolVersion: record.ticket.protocolVersion
            ),
            registrationID: record.ticket.registrationID,
            registeredAt: record.ticket.registeredAt,
            explicitReplacementID: record.ticket.explicitReplacementID
        )
        do {
            try await registry.register(
                registration,
                requiring: JournalWriterRegistrySnapshotGeneration(
                    rawValue: record.ticket.registryGeneration
                )
            )
        } catch JournalVersionedWriterRegistryError.stalePrecondition {
            throw JournalProductionAccessError.staleTicket
        }
        try faultInjector?(.afterRegistryRegistration)
        let complete = try JournalProductionRegistrationRecord.make(
            rootID: rootID,
            stage: .complete,
            ticket: record.ticket
        )
        try registrationStore.persist(complete)
        // Registration is durable now. A journal this device cannot fully
        // inspect yet reports that as a blocker instead of failing the step
        // that already succeeded.
        return await inspect()
    }

    private func continueApprovedIntent(
        _ record: JournalProductionIntentRecord
    ) async throws -> JournalProductionAccessSnapshot {
        let approval = JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest:
                record.ticket.approvingDeviceIdentityDigest,
            requiredDeviceIdentityDigests:
                record.ticket.requiredDeviceIdentityDigests,
            minimumCompatibleBuild: record.ticket.minimumCompatibleBuild,
            minimumProtocolVersion: .branchSnapshotV4,
            explicitApprovalID: record.ticket.explicitApprovalID,
            approvedAt: record.ticket.approvedAt
        )
        do {
            try await registry.approve(
                approval,
                requiring: JournalWriterRegistrySnapshotGeneration(
                    rawValue: record.ticket.registryGeneration
                )
            )
        } catch JournalVersionedWriterRegistryError.operationOutcomePending {
            throw JournalProductionAccessError.recoveryRequired
        } catch JournalVersionedWriterRegistryError.stalePrecondition {
            throw JournalProductionAccessError.staleTicket
        }
        try faultInjector?(.afterRegistryApproval)

        let live = await registry.inspect(for: currentWriter)
        guard case .activated(let activation) = live.resolution,
              activation.explicitApprovalID
                == record.ticket.explicitApprovalID else {
            throw JournalProductionAccessError.staleTicket
        }
        let inspection = try await collectInspection()
        try requireBackupReady(inspection.backup)
        guard let scan = inspection.publicSnapshot.scanGeneration else {
            throw JournalProductionAccessError.recoveryRequired
        }
        let bootstrapPending = try JournalProductionIntentRecord.make(
            rootID: rootID,
            stage: .bootstrapPending,
            ticket: record.ticket,
            bootstrapScanGeneration: scan
        )
        try stateStore.persist(bootstrapPending)
        try faultInjector?(.afterBootstrapIntentPersist)
        return try await continueBootstrap(bootstrapPending)
    }

    private func continueBootstrap(
        _ record: JournalProductionIntentRecord
    ) async throws -> JournalProductionAccessSnapshot {
        let live = await registry.inspect(for: currentWriter)
        guard case .activated(let activation) = live.resolution,
              activation.requiredDeviceIdentityDigests.contains(
                currentWriter.deviceIdentityDigest
              ) else {
            throw JournalProductionAccessError.blocked(
                .registry(Self.readOnlyReason(live.resolution))
            )
        }
        let before = try await collectInspection()
        try requireBackupReady(before.backup)
        try requireNoBootstrapBlockers(before)
        guard let currentScan = before.publicSnapshot.scanGeneration else {
            throw JournalProductionAccessError.recoveryRequired
        }
        var activeRecord = record
        if currentScan != record.bootstrapScanGeneration {
            // Approval is already durable, so a changed inventory does not
            // require replaying user approval. It does require new exact
            // backup evidence (checked above) and a durable replacement of the
            // bootstrap precondition before any branch append.
            activeRecord = try JournalProductionIntentRecord.make(
                rootID: rootID,
                stage: .bootstrapPending,
                ticket: record.ticket,
                bootstrapScanGeneration: currentScan
            )
            try stateStore.persist(activeRecord)
        }

        try await composition.bootstrapProductionBaselines(
            expectedCanonical: before.canonical,
            faultInjector: faultInjector
        )
        try faultInjector?(.beforeBaselineCompletePersist)
        let after = try await collectInspection()
        guard after.baselineComplete,
              let afterScan = after.publicSnapshot.scanGeneration else {
            throw JournalProductionAccessError.recoveryRequired
        }
        let complete = try JournalProductionIntentRecord.make(
            rootID: rootID,
            stage: .baselineComplete,
            ticket: activeRecord.ticket,
            bootstrapScanGeneration: afterScan
        )
        try stateStore.persist(complete)
        return try await collectInspection().publicSnapshot
    }

    private func resumeDurableSharedActivation(
        inspection: JournalProductionInspection,
        priorRecord: JournalProductionIntentRecord?
    ) async throws -> JournalProductionAccessSnapshot {
        guard case .activated(let activation)
                = inspection.publicSnapshot.registry.resolution,
              let scan = inspection.publicSnapshot.scanGeneration else {
            return inspection.publicSnapshot
        }
        try requireBackupReady(inspection.backup)
        try requireNoBootstrapBlockers(inspection)

        let ticket: JournalProductionPersistedTicket
        if let priorRecord {
            ticket = priorRecord.ticket
        } else {
            guard let registryGeneration = inspection.publicSnapshot
                    .registryGeneration,
                  let branchGeneration = inspection.publicSnapshot
                    .branchGeneration else {
                throw JournalProductionAccessError.recoveryRequired
            }
            ticket = JournalProductionPersistedTicket(
                ticketID: UUID(),
                rootID: rootID,
                registryGeneration: registryGeneration.rawValue,
                scanGeneration: scan,
                branchGeneration: branchGeneration,
                approvingDeviceIdentityDigest:
                    currentWriter.deviceIdentityDigest,
                requiredDeviceIdentityDigests:
                    activation.requiredDeviceIdentityDigests,
                minimumCompatibleBuild: activation.minimumCompatibleBuild,
                explicitApprovalID: activation.explicitApprovalID,
                approvedAt: activation.approvedAt
            )
        }
        let pending = try JournalProductionIntentRecord.make(
            rootID: rootID,
            stage: .bootstrapPending,
            ticket: ticket,
            bootstrapScanGeneration: scan
        )
        try stateStore.persist(pending)
        return try await continueBootstrap(pending)
    }

    /// `evaluatesUnrequiredBackup: false` is only for callers that never pass
    /// `inspection.backup` to `requireBackupReady`. Backup readiness re-reads
    /// and re-hashes every file of the automatic backup, and an activated
    /// journal with complete coverage does not require it, so the healthy
    /// launch and foreground paths skip that work.
    private func collectInspection(
        evaluatesUnrequiredBackup: Bool = true
    ) async throws -> JournalProductionInspection {
        let registryRead = await registry.inspectReadOnly(for: currentWriter)
        let conflicts: JournalConflictInboxSnapshot
        do {
            conflicts = try scanner.scan()
        } catch {
            throw Self.classifyInspectionFailure(
                error,
                stage: .conflictInventory
            )
        }
        let repository: JournalProductionRepositoryInspection
        do {
            repository = try await composition.productionInspection()
        } catch {
            throw Self.classifyInspectionFailure(
                error,
                stage: .canonicalJournal
            )
        }
        let scanGeneration = try Self.scanGeneration(
            canonical: repository.canonical,
            conflicts: conflicts
        )
        let branchGeneration = try Self.branchGeneration(repository.branches)
        let baselineCount = Self.baselineCount(repository.branches)
        let divergentEntryIDs = try Self.canonicalDivergentEntryIDs(
            canonical: repository.canonical,
            branches: repository.branches
        )
        let entryHolds = Self.entryHolds(
            canonical: repository.canonical,
            branches: repository.branches,
            divergentEntryIDs: divergentEntryIDs
        )
        // Holds become entry-scoped only in the steady state: a shared v4
        // writer is active and every entry outside the holds is covered.
        // Registration, approval and baseline bootstrap stay whole-journal
        // fail-closed exactly as before.
        let holdTolerantBaseline = try Self.hasCompleteBaselineCoverage(
            canonical: repository.canonical,
            branches: repository.branches,
            ignoring: Set(entryHolds.map(\.entryID))
        )
        let entryScoped: Bool
        if case .activated = registryRead.inspection.resolution {
            entryScoped = holdTolerantBaseline
        } else {
            entryScoped = false
        }
        let baselineComplete = entryScoped
            ? true
            : try Self.hasCompleteBaselineCoverage(
                canonical: repository.canonical,
                branches: repository.branches
            )
        let requirement = JournalProductionBackupRequirement(
            rootID: rootID,
            scanGeneration: scanGeneration
        )
        let backup: JournalProductionBackupReadiness
        if evaluatesUnrequiredBackup || Self.requiresBackup(
            registry: registryRead,
            baselineComplete: baselineComplete
        ) {
            let rawBackup = await backupProvider.readiness(for: requirement)
            backup = Self.validatedBackup(rawBackup, requirement: requirement)
        } else {
            // Never consumed: no blocker is derived from it and these callers
            // never require backup evidence.
            backup = .blocked(.notReady)
        }

        var blockers = Self.safetyBlockers(
            registry: registryRead,
            canonical: repository.canonical,
            conflicts: conflicts,
            branches: repository.branches,
            outboxCount: repository.outboxCount,
            canonicalDiverges: !divergentEntryIDs.isEmpty,
            baselineComplete: baselineComplete,
            backup: backup,
            entryScoped: entryScoped
        )
        if case .available(let status) = registryRead.inspection.status,
           status.registrations.contains(where: {
               $0.deviceIdentityDigest == currentWriter.deviceIdentityDigest
           }), !registryRead.currentRegistrationMatchesLocalRoot,
           !blockers.contains(.currentDeviceRegistrationRequired) {
            blockers.append(.currentDeviceRegistrationRequired)
        }
        let activationIntent: JournalProductionIntentRecord?
        do {
            activationIntent = try stateStore.load()
        } catch {
            // This store lives in app-local recovery storage, not iCloud. A
            // decode/root/hash failure is therefore a real action-required
            // activation-state problem, never a File Provider wait.
            throw JournalProductionAccessError.blocked(
                .activationIntentInvalid
            )
        }
        let phase = Self.phase(
            registry: registryRead.inspection,
            canonical: repository.canonical,
            conflicts: conflicts,
            baselineComplete: baselineComplete,
            blockers: blockers,
            currentWriter: currentWriter,
            intent: activationIntent
        )
        let snapshot = JournalProductionAccessSnapshot(
            phase: phase,
            blockers: blockers,
            registry: registryRead.inspection,
            registryGeneration: registryRead.generation,
            scanGeneration: scanGeneration,
            branchGeneration: branchGeneration,
            canonicalEntryCount:
                repository.canonical.active.count + repository.canonical.trash.count,
            conflictArtifactCount: conflicts.artifacts.count,
            baselineEntryCount: baselineCount,
            entryHolds: entryHolds
        )
        return JournalProductionInspection(
            publicSnapshot: snapshot,
            canonical: repository.canonical,
            conflicts: conflicts,
            branches: repository.branches,
            outboxCount: repository.outboxCount,
            backup: backup,
            baselineComplete: baselineComplete,
            currentRegistrationMatchesLocalRoot:
                registryRead.currentRegistrationMatchesLocalRoot,
            entryHolds: entryHolds,
            entryScoped: entryScoped
        )
    }

    private func requireTicketSafe(
        _ inspection: JournalProductionInspection,
        request: JournalProductionApprovalRequest,
        required: [String]
    ) throws {
        try requireNoBootstrapBlockers(inspection)
        try requireBackupReady(inspection.backup)
        guard inspection.currentRegistrationMatchesLocalRoot else {
            throw JournalProductionAccessError.blocked(
                .currentDeviceRegistrationRequired
            )
        }
        guard case .available(let registrySnapshot)
                = inspection.publicSnapshot.registry.status else {
            throw JournalProductionAccessError.blocked(
                .registrySnapshotUnavailable
            )
        }
        let registrations = Dictionary(
            uniqueKeysWithValues: registrySnapshot.registrations.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        for device in required {
            guard let registration = registrations[device] else {
                throw JournalProductionAccessError.blocked(
                    .requiredDeviceRegistrationMissing
                )
            }
            guard registration.protocolVersion >= .branchSnapshotV4,
                  registration.appBuild >= request.minimumCompatibleBuild else {
                throw JournalProductionAccessError.blocked(
                    .requiredDeviceIncompatible
                )
            }
        }
    }

    private func requireExactTicketSnapshot(
        _ ticket: JournalProductionApprovalTicket,
        inspection: JournalProductionInspection
    ) throws {
        guard ticket.rootID == rootID,
              inspection.publicSnapshot.registryGeneration
                == ticket.registryGeneration,
              inspection.publicSnapshot.scanGeneration
                == ticket.scanGeneration,
              inspection.publicSnapshot.branchGeneration
                == ticket.branchGeneration else {
            throw JournalProductionAccessError.staleTicket
        }
        try requireNoBootstrapBlockers(inspection)
    }

    private func requireNoBootstrapBlockers(
        _ inspection: JournalProductionInspection
    ) throws {
        let forbidden = inspection.publicSnapshot.blockers.first { blocker in
            switch blocker {
            case .conflictsPresent, .baselineIncomplete, .backup:
                return false
            default:
                return true
            }
        }
        if let forbidden {
            throw JournalProductionAccessError.blocked(forbidden)
        }
        // Approval and bootstrap still need every entry settled, exactly as
        // before holds became entry-scoped for ordinary writes.
        if inspection.entryScoped, let hold = inspection.entryHolds.first {
            throw JournalProductionAccessError.blocked(
                Self.legacyBlocker(for: hold)
            )
        }
    }

    private func requireNoMutationBlockers(
        _ inspection: JournalProductionInspection
    ) throws {
        if let blocker = inspection.publicSnapshot.blockers.first {
            throw JournalProductionAccessError.blocked(blocker)
        }
        guard inspection.conflicts.artifacts.isEmpty else {
            throw JournalProductionAccessError.blocked(.conflictsPresent)
        }
    }

    private func requireBackupReady(
        _ backup: JournalProductionBackupReadiness
    ) throws {
        guard case .ready = backup else {
            if case .blocked(let blocker) = backup {
                throw JournalProductionAccessError.blocked(.backup(blocker))
            }
            throw JournalProductionAccessError.blocked(.backup(.notReady))
        }
    }

    private func ticketMatches(
        _ ticket: JournalProductionApprovalTicket,
        persisted: JournalProductionPersistedTicket
    ) throws -> Bool {
        let expected = persisted.publicTicket
        let expectedHash = try JournalProductionPersistedTicket
            .ticketHash(persisted)
        return ticket == expected
            && JournalProductionCrypto.isDigest(ticket.selfHash)
            && ticket.selfHash == expectedHash
    }

    private func registrationTicketMatches(
        _ ticket: JournalProductionRegistrationTicket,
        persisted: JournalProductionPersistedRegistrationTicket
    ) throws -> Bool {
        let expected = persisted.publicTicket
        let expectedHash = try JournalProductionPersistedRegistrationTicket
            .ticketHash(persisted)
        return ticket == expected
            && JournalProductionCrypto.isDigest(ticket.selfHash)
            && ticket.selfHash == expectedHash
    }

    private func blockedSnapshot(
        for error: Error
    ) async -> JournalProductionAccessSnapshot {
        let blocker: JournalProductionAccessBlocker
        if let access = error as? JournalProductionAccessError,
           case .blocked(let value) = access {
            blocker = value
        } else {
            blocker = .inspectionTemporarilyUnavailable(.canonicalJournal)
        }
        let phase: JournalProductionAccessPhase
        if case .inspectionTemporarilyUnavailable = blocker {
            phase = .readOnlyInspection
        } else {
            phase = .blocked
        }
        var blockers = [blocker]
        // Keep the real registry read. Reporting a readable registry as
        // "temporarily unavailable" hid why writing was blocked and kept an
        // installation from registering while another device's history
        // failed this device's checks (the July stall). The registry read is
        // independent of the canonical inspection that failed.
        guard blocker != .rootChanged else {
            return JournalProductionAccessSnapshot(
                phase: phase,
                blockers: blockers,
                registry: JournalVersionedWriterRegistryInspection(
                    status: .unavailable(.rootIdentityChanged),
                    resolution: .readOnly(.rootIdentityChanged),
                    rollbackProtection: .unavailable
                ),
                registryGeneration: nil,
                scanGeneration: nil,
                branchGeneration: nil,
                canonicalEntryCount: 0,
                conflictArtifactCount: 0,
                baselineEntryCount: 0
            )
        }
        let registryRead = await registry.inspectReadOnly(for: currentWriter)
        for registryBlocker in Self.registryBlockers(registryRead)
            where !blockers.contains(registryBlocker) {
            blockers.append(registryBlocker)
        }
        if case .available(let status) = registryRead.inspection.status,
           status.registrations.contains(where: {
               $0.deviceIdentityDigest == currentWriter.deviceIdentityDigest
           }), !registryRead.currentRegistrationMatchesLocalRoot,
           !blockers.contains(.currentDeviceRegistrationRequired) {
            blockers.append(.currentDeviceRegistrationRequired)
        }
        return JournalProductionAccessSnapshot(
            phase: phase,
            blockers: blockers,
            registry: registryRead.inspection,
            registryGeneration: registryRead.generation,
            scanGeneration: nil,
            branchGeneration: nil,
            canonicalEntryCount: 0,
            conflictArtifactCount: 0,
            baselineEntryCount: 0
        )
    }

    private static func classifyInspectionFailure(
        _ error: Error,
        stage: JournalProductionInspectionStage
    ) -> JournalProductionAccessError {
        if let access = error as? JournalProductionAccessError {
            return access
        }
        if let canonical = error as? JournalCanonicalAccessFailure {
            switch canonical.reason {
            case .temporarilyUnavailable, .cancelled:
                return .blocked(.inspectionTemporarilyUnavailable(stage))
            case .permissionDenied:
                return .blocked(.registry(.permissionDenied))
            case .staleRoot:
                return .blocked(.rootChanged)
            }
        }
        if error is JournalEntryBranchLogError {
            return .blocked(.branchOperationIncomplete)
        }
        // Branch-history validation failures used to fall through to the
        // "iCloud is still downloading" default below, so a check failing on
        // every reader looked like a download that never finished.
        if let fence = error as? JournalWriterCapabilityFenceError {
            switch fence {
            case .writerNoLongerAuthorized:
                return .blocked(.branchHistoryUnverified)
            case .rollbackDetected:
                return .blocked(.registry(.rollbackDetected))
            case .registryUnavailable, .lineageChanged, .invalidExpectation:
                // A registry with no sole head yet (still arriving) stays a
                // retryable materialization state.
                return .blocked(.inspectionTemporarilyUnavailable(stage))
            }
        }
        if error is JournalVersionedWriterActivationRegistry.RegistryStorageError {
            return .blocked(.registry(
                JournalVersionedWriterActivationRegistry.readOnlyReason(for: error)
            ))
        }
        if let fileSystem = error as? JournalFileSystemError {
            switch fileSystem {
            case .rootUnavailable:
                return .blocked(.inspectionTemporarilyUnavailable(stage))
            case .rootIdentityChanged:
                return .blocked(.rootChanged)
            case .posix(_, _, let code)
                where [EAGAIN, EBUSY, EINTR, ENOENT, ENODATA, ETIMEDOUT]
                    .contains(code):
                return .blocked(.inspectionTemporarilyUnavailable(stage))
            case .invalidPath,
                 .pathEscapesRoot,
                 .unsafeAncestor,
                 .crossVolume,
                 .unsafeLinkCount,
                 .posix,
                 .unexpectedItem:
                return .blocked(.canonicalDiagnostics)
            }
        }
        // Foundation/File Provider can surface provider-specific Cocoa errors
        // that Core cannot safely retain. Keep writes fail-closed, but present
        // this first as a retryable materialization state instead of claiming
        // the app-local activation record is corrupt.
        return .blocked(.inspectionTemporarilyUnavailable(stage))
    }

    private static func readOnlyReason(
        _ resolution: JournalVersionedWriterPolicyResolution
    ) -> JournalVersionedWriterReadOnlyReason {
        if case .readOnly(let reason) = resolution { return reason }
        return .temporarilyUnavailable
    }
}

private extension JournalProductionAccessController {
    struct InventoryItem: Codable {
        var entryID: EntryID
        var revision: Revision
        var isTrash: Bool
    }

    struct ScanMaterial: Codable {
        var inventory: [InventoryItem]
        var diagnosticKinds: [String]
        var conflictGeneration: String
    }

    struct BranchMaterial: Codable {
        var eventHashes: [String]
        var receiptHashes: [String]
        var incompleteOperationIDs: [String]
        var conflicts: [String]
    }

    static func scanGeneration(
        canonical: JournalSnapshot,
        conflicts: JournalConflictInboxSnapshot
    ) throws -> JournalProductionScanGeneration {
        var inventory = canonical.active.map {
            InventoryItem(entryID: $0.id, revision: $0.revision, isTrash: false)
        }
        inventory.append(contentsOf: canonical.trash.map {
            InventoryItem(entryID: $0.id, revision: $0.revision, isTrash: true)
        })
        inventory.sort { lhs, rhs in
            if lhs.entryID.description != rhs.entryID.description {
                return lhs.entryID.description < rhs.entryID.description
            }
            return !lhs.isTrash && rhs.isTrash
        }
        let issues = canonical.issues.map {
            "\($0.kind.rawValue):\($0.component.rawValue):\($0.entryID?.description ?? "root")"
        }.sorted()
        return JournalProductionScanGeneration(
            rawValue: JournalProductionCrypto.digest(
                domain: "LocalJournal.ProductionScan.v1\0",
                data: try JournalProductionCrypto.encode(
                    ScanMaterial(
                        inventory: inventory,
                        diagnosticKinds: issues,
                        conflictGeneration: conflicts.generation.rawValue
                    )
                )
            )
        )
    }

    static func branchGeneration(
        _ branches: JournalEntryBranchSnapshot
    ) throws -> JournalProductionBranchGeneration {
        let conflicts = branches.conflicts.map { conflict in
            "\(conflict.entryID.description):\(conflict.heads.map(\.eventHash).sorted().joined(separator: ","))"
        }.sorted()
        return JournalProductionBranchGeneration(
            rawValue: JournalProductionCrypto.digest(
                domain: "LocalJournal.ProductionBranch.v1\0",
                data: try JournalProductionCrypto.encode(
                    BranchMaterial(
                        eventHashes: branches.events.map(\.selfHash).sorted(),
                        receiptHashes: branches.projectionReceipts
                            .map(\.selfHash).sorted(),
                        incompleteOperationIDs: branches.incompleteOperationIDs
                            .map { $0.uuidString.lowercased() }.sorted(),
                        conflicts: conflicts
                    )
                )
            )
        )
    }

    static func baselineCount(_ branches: JournalEntryBranchSnapshot) -> Int {
        branches.events.filter { $0.projection == nil }.count
    }

    /// `ignoring` leaves held entries out: their own hold already keeps them
    /// closed, so they must not make every other entry look uncovered.
    static func hasCompleteBaselineCoverage(
        canonical: JournalSnapshot,
        branches: JournalEntryBranchSnapshot,
        ignoring held: Set<EntryID> = []
    ) throws -> Bool {
        if held.isEmpty {
            guard branches.incompleteOperationIDs.isEmpty,
                  branches.canonicalDivergences.isEmpty,
                  try !canonicalBranchDiverges(
                      canonical: canonical,
                      branches: branches
                  ) else { return false }
        } else {
            let entriesByOperation = Self.operationEntryIDs(branches)
            guard branches.incompleteOperationIDs.allSatisfy({
                (entriesByOperation[$0] ?? []).isSubset(of: held)
            }),
                  Set(branches.canonicalDivergences.map(\.entryID))
                    .isSubset(of: held),
                  try canonicalDivergentEntryIDs(
                      canonical: canonical,
                      branches: branches
                  ).isSubset(of: held) else { return false }
        }
        let canonicalByID = Dictionary(
            uniqueKeysWithValues: (canonical.active + canonical.trash).map {
                ($0.id, $0)
            }
        )
        for entry in canonicalByID.values where !held.contains(entry.id) {
            let heads = branches.heads(for: entry.id)
            guard !heads.isEmpty else { return false }
        }
        for (entryID, heads) in Dictionary(grouping: branches.heads, by: \.entryID)
            where canonicalByID[entryID] == nil && !held.contains(entryID) {
            guard heads.contains(where: \.isTombstone) else { return false }
        }
        return true
    }

    static func canonicalBranchDiverges(
        canonical: JournalSnapshot,
        branches: JournalEntryBranchSnapshot
    ) throws -> Bool {
        try !canonicalDivergentEntryIDs(
            canonical: canonical,
            branches: branches
        ).isEmpty
    }

    /// Entries whose canonical pair matches none of their branch heads, or
    /// whose authoritative entry has no pair and was not deleted.
    static func canonicalDivergentEntryIDs(
        canonical: JournalSnapshot,
        branches: JournalEntryBranchSnapshot
    ) throws -> Set<EntryID> {
        var divergent = Set(branches.canonicalDivergences.map(\.entryID))
        let canonicalByID = Dictionary(
            uniqueKeysWithValues: (canonical.active + canonical.trash).map {
                ($0.id, $0)
            }
        )
        for entry in canonicalByID.values {
            let heads = branches.heads(for: entry.id)
            guard !heads.isEmpty else { continue }
            let matchesHead = try heads.contains { head in
                guard case .snapshot(let content) = head.event.payload else {
                    return false
                }
                let authoritative = try content.reconstructedVersionedEntry(
                    entryID: entry.id
                )
                return try entry.isLegacyBaselineEquivalent(to: authoritative)
            }
            if !matchesHead {
                divergent.insert(entry.id)
            }
        }
        for (entryID, heads) in Dictionary(grouping: branches.heads, by: \.entryID)
            where canonicalByID[entryID] == nil {
            if !heads.contains(where: \.isTombstone) {
                divergent.insert(entryID)
            }
        }
        return divergent
    }

    private static func operationEntryIDs(
        _ branches: JournalEntryBranchSnapshot
    ) -> [UUID: Set<EntryID>] {
        var result: [UUID: Set<EntryID>] = [:]
        for event in branches.events {
            result[event.operationID, default: []].insert(event.entryID)
            result[event.operationID, default: []].formUnion(
                event.operationEntryIDs ?? []
            )
        }
        return result
    }

    /// Canonical problems that belong to one entry's pair. Root, index and
    /// transaction problems, unknown top-level data and access failures stay
    /// whole-journal.
    static func isEntryScoped(_ issue: JournalIssue) -> Bool {
        guard issue.entryID != nil else { return false }
        switch issue.component {
        case .root, .index, .transaction:
            return false
        case .markdown, .sidecar, .identity, .revision:
            break
        }
        switch issue.kind {
        case .conflictCopyDetected, .corruptIndex, .unrecognizedJournalData,
             .transactionRecoveryRequired, .permissionDenied,
             .rootIdentityChanged:
            return false
        default:
            return true
        }
    }

    /// One hold per entry, keeping the reason that most needs the user:
    /// a fork, then a mismatch, then a delivery that is still arriving.
    static func entryHolds(
        canonical: JournalSnapshot,
        branches: JournalEntryBranchSnapshot,
        divergentEntryIDs: Set<EntryID>
    ) -> [JournalProductionEntryHold] {
        typealias Reason = JournalProductionEntryHold.Reason
        func rank(_ reason: Reason) -> Int {
            switch reason {
            case .arriving: return 0
            case .divergence: return 1
            case .branchConflict: return 2
            }
        }
        var reasons: [EntryID: Reason] = [:]
        func hold(_ entryID: EntryID, _ reason: Reason) {
            if let existing = reasons[entryID], rank(existing) >= rank(reason) {
                return
            }
            reasons[entryID] = reason
        }

        // An operation whose event arrived without its pair or receipt, a
        // crash-partial batch, or an event file that is not readable yet.
        let receiptOperationIDs = Set(
            branches.projectionReceipts.map(\.operationID)
        )
        var unfinished = Set(branches.incompleteOperationIDs)
        for head in branches.heads where head.event.projection != nil
            && !receiptOperationIDs.contains(head.event.operationID) {
            unfinished.insert(head.event.operationID)
        }
        let entriesByOperation = operationEntryIDs(branches)
        var arriving = Set(branches.pendingDeliveryEntryIDs)
        for operationID in unfinished {
            arriving.formUnion(entriesByOperation[operationID] ?? [])
        }

        // A pair problem is reported under the pair's storage identity; when
        // a branch-managed entry lives at that locator, that entry is held.
        var managedByStorageID: [EntryID: EntryID] = [:]
        if canonical.issues.contains(where: isEntryScoped) {
            for event in branches.events {
                let locators: [StorageLocator]
                switch event.payload {
                case .snapshot(let content): locators = [content.locator]
                case .tombstone(let tombstone): locators = tombstone.deletedLocators
                }
                for locator in locators {
                    if let storageID = try? EntryID.deterministicLegacy(
                        storageBasename: locator.storageBasename
                    ) {
                        managedByStorageID[storageID] = event.entryID
                    }
                }
            }
        }
        for issue in canonical.issues where isEntryScoped(issue) {
            guard let issueID = issue.entryID else { continue }
            let entryID = managedByStorageID[issueID] ?? issueID
            switch issue.kind {
            case .missingMarkdown, .missingSidecar, .temporarilyUnavailable,
                 .revisionMismatch:
                // Half a pair, or the halves from two different saves.
                arriving.insert(entryID)
            default:
                hold(entryID, .divergence)
            }
        }
        for entryID in arriving {
            hold(entryID, .arriving)
        }
        // A mismatch on an entry with an unfinished operation is that
        // operation still landing, not an external change.
        for entryID in divergentEntryIDs {
            hold(entryID, arriving.contains(entryID) ? .arriving : .divergence)
        }
        for conflict in branches.conflicts {
            hold(conflict.entryID, .branchConflict)
        }
        return reasons.map {
            JournalProductionEntryHold(entryID: $0.key, reason: $0.value)
        }.sorted { $0.entryID.description < $1.entryID.description }
    }

    /// The whole-journal blocker a hold maps to wherever holds must still
    /// close everything (registration, approval, baseline bootstrap).
    static func legacyBlocker(
        for hold: JournalProductionEntryHold
    ) -> JournalProductionAccessBlocker {
        switch hold.reason {
        case .arriving: return .canonicalDiagnostics
        case .branchConflict: return .branchConflict
        case .divergence: return .canonicalDivergence
        }
    }

    static func validatedBackup(
        _ readiness: JournalProductionBackupReadiness,
        requirement: JournalProductionBackupRequirement
    ) -> JournalProductionBackupReadiness {
        guard case .ready(let evidence) = readiness else { return readiness }
        guard evidence.rootID == requirement.rootID else {
            return .blocked(.wrongRoot)
        }
        guard evidence.scanGeneration == requirement.scanGeneration else {
            return .blocked(.staleGeneration)
        }
        return readiness
    }

    static func safetyBlockers(
        registry: JournalVersionedWriterRegistryReadOnlyInspection,
        canonical: JournalSnapshot,
        conflicts: JournalConflictInboxSnapshot,
        branches: JournalEntryBranchSnapshot,
        outboxCount: Int,
        canonicalDiverges: Bool,
        baselineComplete: Bool,
        backup: JournalProductionBackupReadiness,
        entryScoped: Bool = false
    ) -> [JournalProductionAccessBlocker] {
        var blockers = registryBlockers(registry)
        // In the steady state a problem with one entry's pair or history is
        // that entry's hold (the writer refuses only that entry); anything
        // that cannot be pinned to one entry still closes the journal.
        let blockingDiagnostics = canonical.issues.filter {
            $0.kind != .conflictCopyDetected && $0.kind != .corruptIndex
                && !(entryScoped && isEntryScoped($0))
        }
        if !blockingDiagnostics.isEmpty { blockers.append(.canonicalDiagnostics) }
        if !conflicts.coverage.isComplete || !conflicts.issues.isEmpty {
            blockers.append(.conflictScanIncomplete)
        }
        if !conflicts.artifacts.isEmpty { blockers.append(.conflictsPresent) }
        if !entryScoped, !branches.conflicts.isEmpty {
            blockers.append(.branchConflict)
        }
        if !entryScoped, !branches.incompleteOperationIDs.isEmpty
            || !branches.pendingDeliveryEntryIDs.isEmpty {
            blockers.append(.branchOperationIncomplete)
        }
        if outboxCount > 0 { blockers.append(.branchOutboxPending) }
        if !entryScoped, canonicalDiverges {
            blockers.append(.canonicalDivergence)
        }
        if !baselineComplete { blockers.append(.baselineIncomplete) }
        if requiresBackup(registry: registry, baselineComplete: baselineComplete),
           case .blocked(let reason) = backup {
            blockers.append(.backup(reason))
        }
        return blockers
    }

    static func registryBlockers(
        _ registry: JournalVersionedWriterRegistryReadOnlyInspection
    ) -> [JournalProductionAccessBlocker] {
        var blockers: [JournalProductionAccessBlocker] = []
        let unavailableReason: JournalVersionedWriterReadOnlyReason?
        if case .unavailable(let reason) = registry.inspection.status {
            unavailableReason = reason
        } else {
            unavailableReason = nil
        }
        // Every registry read failure leaves no generation. Only a failure
        // that can clear on its own (iCloud still delivering) may say "the
        // snapshot is unavailable": next to a fork, a rollback or a malformed
        // file that wait-like blocker made the app present "Syncing" forever.
        let mayClearOnItsOwn: Bool
        switch unavailableReason {
        case nil, .temporarilyUnavailable?, .cancelled?, .lineageIncomplete?:
            mayClearOnItsOwn = true
        default:
            mayClearOnItsOwn = false
        }
        if registry.generation == nil, mayClearOnItsOwn {
            blockers.append(.registrySnapshotUnavailable)
        }
        if let unavailableReason {
            blockers.append(.registry(unavailableReason))
        }
        return blockers
    }

    /// Backup is an activation/bootstrap rollback gate, not a perpetual
    /// per-mutation mirror. Once a v4 shared approval is active and every
    /// healthy canonical entry has authoritative branch coverage, normal
    /// writes changing the scan generation do not require a new external
    /// backup on every device. A late untracked canonical entry makes
    /// coverage incomplete and therefore requires fresh exact evidence
    /// before baseline expansion.
    static func requiresBackup(
        registry: JournalVersionedWriterRegistryReadOnlyInspection,
        baselineComplete: Bool
    ) -> Bool {
        if case .activated = registry.inspection.resolution, baselineComplete {
            return false
        }
        return true
    }

    static func phase(
        registry: JournalVersionedWriterRegistryInspection,
        canonical: JournalSnapshot,
        conflicts: JournalConflictInboxSnapshot,
        baselineComplete: Bool,
        blockers: [JournalProductionAccessBlocker],
        currentWriter: JournalWriterDeviceAcknowledgement,
        intent: JournalProductionIntentRecord?
    ) -> JournalProductionAccessPhase {
        _ = canonical
        if intent?.stage == .approvalPending { return .approvalPending }
        if intent?.stage == .bootstrapPending { return .baselineBootstrap }
        if blockers.contains(where: { blocker in
            switch blocker {
            case .backup, .baselineIncomplete, .conflictsPresent:
                return false
            default:
                return true
            }
        }) { return .blocked }

        if case .available(let snapshot) = registry.status {
            let registration = snapshot.registrations.first {
                $0.deviceIdentityDigest == currentWriter.deviceIdentityDigest
            }
            if registration == nil
                || registration?.protocolVersion != .branchSnapshotV4 {
                return .prepareDevices
            }
        }
        guard case .activated = registry.resolution else {
            return .approvalRequired
        }
        guard baselineComplete else { return .baselineBootstrap }
        guard conflicts.artifacts.isEmpty else { return .conflictRemediation }
        guard !blockers.contains(where: {
            if case .backup = $0 { return true }
            return false
        }) else { return .blocked }
        return .writable
    }
}

struct JournalProductionRepositoryInspection: Sendable {
    var canonical: JournalSnapshot
    var branches: JournalEntryBranchSnapshot
    var outboxCount: Int
}

extension JournalRepositoryComposition {
    func makeProductionWriterRegistry() throws
        -> JournalVersionedWriterActivationRegistry
    {
        try JournalVersionedWriterActivationRegistry(
            journalRootURL: journalRootURL,
            fileSystem: canonicalFileSystem,
            canonicalAccessCoordinator: canonicalAccessCoordinator,
            witnessStore: branchHistoryValidator.witnessStore
        )
    }

    func makeProductionReadOnlyRepository() -> FileJournalRepository {
        FileJournalRepository(
            rootURL: journalRootURL,
            fileSystem: canonicalFileSystem,
            writerPolicy: .readOnlyCompatibility,
            writerContext: nil,
            writerCapabilityBinding: nil,
            transactionCoordinator: nil,
            exclusiveLock: nil,
            eventStore: branchLog,
            branchOutbox: nil,
            branchHistoryValidator: JournalWriterCapabilityHistoryValidator(
                rootURL: journalRootURL,
                localRootIdentityDigest: supportLocation.rootID.opaqueValue,
                fileSystem: canonicalFileSystem,
                witnessStore: branchHistoryValidator.witnessStore,
                advancesWitness: false
            ),
            canonicalAccessCoordinator: canonicalAccessCoordinator
        )
    }

    func productionInspection() async throws
        -> JournalProductionRepositoryInspection
    {
        let intent = JournalCanonicalAccessIntent(url: journalRootURL, access: .read)
        return try await canonicalAccessCoordinator.coordinate(
            intents: [intent]
        ) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: [intent],
                updated: updated,
                rootURL: journalRootURL,
                fileSystem: canonicalFileSystem
            )
            let canonical = try JournalPersistence(
                rootURL: journalRootURL,
                fileSystem: canonicalFileSystem
            ).snapshot()
            let branches = try branchLog.load()
            try JournalWriterCapabilityHistoryValidator(
                rootURL: journalRootURL,
                localRootIdentityDigest: supportLocation.rootID.opaqueValue,
                fileSystem: canonicalFileSystem,
                witnessStore: branchHistoryValidator.witnessStore,
                advancesWitness: false
            ).validateMutationEvents(branches.events)
            return JournalProductionRepositoryInspection(
                canonical: canonical,
                branches: branches,
                outboxCount: try branchOutbox.load().count
            )
        }
    }

    /// Revalidates the complete receipt input and persists its content-free
    /// high-water without releasing canonical coordination or the root lock.
    /// The callback must remain synchronous: no account, registry, root, or
    /// branch state may interleave between the final checks and ledger commit.
    func withLegacyAuthorityReceiptCriticalSection<Value: Sendable>(
        _ operation: @escaping @Sendable (
            JournalProductionRepositoryInspection
        ) throws -> Value
    ) async throws -> Value {
        let intent = JournalCanonicalAccessIntent(
            url: journalRootURL,
            access: .read
        )
        return try await canonicalAccessCoordinator.coordinate(
            intents: [intent]
        ) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: [intent],
                updated: updated,
                rootURL: journalRootURL,
                fileSystem: canonicalFileSystem
            )
            return try repositoryLock.withLock {
                let canonical = try JournalPersistence(
                    rootURL: journalRootURL,
                    fileSystem: canonicalFileSystem
                ).snapshot()
                let branches = try branchLog.load()
                try JournalWriterCapabilityHistoryValidator(
                    rootURL: journalRootURL,
                    localRootIdentityDigest:
                        supportLocation.rootID.opaqueValue,
                    fileSystem: canonicalFileSystem,
                    witnessStore: branchHistoryValidator.witnessStore,
                    advancesWitness: false
                ).validateMutationEvents(branches.events)
                return try operation(
                    JournalProductionRepositoryInspection(
                        canonical: canonical,
                        branches: branches,
                        outboxCount: try branchOutbox.load().count
                    )
                )
            }
        }
    }

    func bootstrapProductionBaselines(
        expectedCanonical: JournalSnapshot,
        faultInjector: JournalProductionAccessFaultInjector?
    ) async throws {
        let intent = JournalCanonicalAccessIntent(
            url: journalRootURL,
            access: .write(.namespace)
        )
        try await canonicalAccessCoordinator.coordinate(
            intents: [intent]
        ) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: [intent],
                updated: updated,
                rootURL: journalRootURL,
                fileSystem: canonicalFileSystem
            )
            try repositoryLock.withLock {
                do {
                    try transactionEngine.prepareForRead()
                } catch {
                    throw JournalProductionAccessError.recoveryRequired
                }
                try faultInjector?(.afterTransactionRecovery)
                guard try branchOutbox.load().isEmpty else {
                    throw JournalProductionAccessError.blocked(
                        .branchOutboxPending
                    )
                }
                let canonical = try JournalPersistence(
                    rootURL: journalRootURL,
                    fileSystem: canonicalFileSystem
                ).snapshot()
                guard canonical == expectedCanonical else {
                    throw JournalProductionAccessError.staleTicket
                }
                let blockingDiagnostics = canonical.issues.filter {
                    $0.kind != .conflictCopyDetected
                        && $0.kind != .corruptIndex
                }
                guard blockingDiagnostics.isEmpty else {
                    throw JournalProductionAccessError.blocked(
                        .canonicalDiagnostics
                    )
                }
                var branches = try branchLog.load()
                try branchHistoryValidator.validateMutationEvents(
                    branches.events
                )
                guard branches.conflicts.isEmpty else {
                    throw JournalProductionAccessError.blocked(.branchConflict)
                }
                guard branches.incompleteOperationIDs.isEmpty else {
                    throw JournalProductionAccessError.blocked(
                        .branchOperationIncomplete
                    )
                }

                let entries = (canonical.active + canonical.trash).sorted {
                    $0.id.description < $1.id.description
                }
                for (index, entry) in entries.enumerated() {
                    let heads = branches.heads(for: entry.id)
                    if heads.isEmpty {
                        let sidecarData = try canonicalFileSystem.readRegularFile(
                            at: canonicalSidecarURL(for: entry.locator)
                        )
                        let baseline = try JournalEntryBranchEvent
                            .deterministicBaseline(
                                for: entry,
                                canonicalSidecarJSON: sidecarData
                            )
                        branches = try branchLog.appendBatch(
                            [baseline],
                            validatedAgainst: branches
                        )
                        try faultInjector?(.afterBaselineAppend(index + 1))
                    } else {
                        guard heads.count == 1,
                              let authoritative = try branches
                                .reconstructedVersionedEntry(for: entry.id),
                              try entry.isLegacyBaselineEquivalent(
                                to: authoritative
                              ) else {
                            throw JournalProductionAccessError.blocked(
                                .canonicalDivergence
                            )
                        }
                    }
                }
                branches = try branchLog.load()
                try branchHistoryValidator.validateMutationEvents(
                    branches.events
                )
                guard try JournalProductionAccessController
                    .hasCompleteBaselineCoverage(
                        canonical: canonical,
                        branches: branches
                    ) else {
                    throw JournalProductionAccessError.blocked(
                        .baselineIncomplete
                    )
                }
            }
        }
    }

    private func canonicalSidecarURL(for locator: StorageLocator) -> URL {
        let parts = locator.dateString.split(separator: "-")
        return journalRootURL
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("json")
    }
}
