import CryptoKit
import Darwin
import Foundation

public struct JournalWriterDeviceRegistration: Equatable, Sendable {
    public var acknowledgement: JournalWriterDeviceAcknowledgement
    public var registrationID: UUID
    public var registeredAt: Date
    /// Fresh explicit intent allowing a non-downgrading replacement when the
    /// local descriptor binding changed or the wall clock moved backwards.
    public var explicitReplacementID: UUID?

    public init(
        acknowledgement: JournalWriterDeviceAcknowledgement,
        registrationID: UUID,
        registeredAt: Date,
        explicitReplacementID: UUID? = nil
    ) {
        self.acknowledgement = acknowledgement
        self.registrationID = registrationID
        self.registeredAt = registeredAt
        self.explicitReplacementID = explicitReplacementID
    }
}

public struct JournalVersionedWriterApproval: Equatable, Sendable {
    public var approvingDeviceIdentityDigest: String
    public var requiredDeviceIdentityDigests: [String]
    public var minimumCompatibleBuild: Int
    public var minimumProtocolVersion: JournalWriterProtocolVersion
    public var explicitApprovalID: UUID
    public var approvedAt: Date

    public init(
        approvingDeviceIdentityDigest: String,
        requiredDeviceIdentityDigests: [String],
        minimumCompatibleBuild: Int,
        minimumProtocolVersion: JournalWriterProtocolVersion = .branchSnapshotV4,
        explicitApprovalID: UUID,
        approvedAt: Date
    ) {
        self.approvingDeviceIdentityDigest = approvingDeviceIdentityDigest.lowercased()
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests.map {
            $0.lowercased()
        }
        self.minimumCompatibleBuild = minimumCompatibleBuild
        self.minimumProtocolVersion = minimumProtocolVersion
        self.explicitApprovalID = explicitApprovalID
        self.approvedAt = approvedAt
    }
}

public struct JournalVersionedWriterRevocation: Equatable, Sendable {
    public var revokingDeviceIdentityDigest: String
    public var explicitRevocationID: UUID
    public var revokedAt: Date

    public init(
        revokingDeviceIdentityDigest: String,
        explicitRevocationID: UUID,
        revokedAt: Date
    ) {
        self.revokingDeviceIdentityDigest = revokingDeviceIdentityDigest.lowercased()
        self.explicitRevocationID = explicitRevocationID
        self.revokedAt = revokedAt
    }
}

public enum JournalVersionedWriterReadOnlyReason: String, Codable, Equatable, Sendable {
    case activationRequired
    case activationRevoked
    case invalidCurrentWriter
    case currentDeviceNotRequired
    case missingDeviceAcknowledgement
    case incompatibleDeviceAcknowledgement
    case acknowledgementChanged
    case rootBindingMismatch
    case malformedRegistry
    case unsafeRegistry
    case lineageIncomplete
    case divergentLineage
    case rollbackDetected
    case rootIdentityChanged
    case temporarilyUnavailable
    case permissionDenied
    case cancelled
}

public enum JournalVersionedWriterPolicyResolution: Equatable, Sendable {
    case readOnly(JournalVersionedWriterReadOnlyReason)
    case activated(JournalVersionedWriterActivation)

    var repositoryPolicy: JournalRepositoryWriterPolicy {
        switch self {
        case .readOnly:
            return .readOnlyCompatibility
        case .activated(let activation):
            return .activated(activation)
        }
    }
}

public struct JournalWriterDeviceRegistrationStatus: Equatable, Sendable {
    public var deviceIdentityDigest: String
    public var appBuild: Int
    public var protocolVersion: JournalWriterProtocolVersion
    public var registeredAt: Date

    public init(
        deviceIdentityDigest: String,
        appBuild: Int,
        protocolVersion: JournalWriterProtocolVersion,
        registeredAt: Date
    ) {
        self.deviceIdentityDigest = deviceIdentityDigest
        self.appBuild = appBuild
        self.protocolVersion = protocolVersion
        self.registeredAt = registeredAt
    }
}

public struct JournalVersionedWriterActivationStatus: Equatable, Sendable {
    public var approvingDeviceIdentityDigest: String
    public var requiredDeviceIdentityDigests: [String]
    public var minimumCompatibleBuild: Int
    public var minimumProtocolVersion: JournalWriterProtocolVersion
    public var explicitApprovalID: UUID
    public var approvedAt: Date
    public var capabilityLineage: JournalWriterCapabilityLineage?

    public init(
        approvingDeviceIdentityDigest: String,
        requiredDeviceIdentityDigests: [String],
        minimumCompatibleBuild: Int,
        minimumProtocolVersion: JournalWriterProtocolVersion,
        explicitApprovalID: UUID,
        approvedAt: Date,
        capabilityLineage: JournalWriterCapabilityLineage? = nil
    ) {
        self.approvingDeviceIdentityDigest = approvingDeviceIdentityDigest
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests
        self.minimumCompatibleBuild = minimumCompatibleBuild
        self.minimumProtocolVersion = minimumProtocolVersion
        self.explicitApprovalID = explicitApprovalID
        self.approvedAt = approvedAt
        self.capabilityLineage = capabilityLineage
    }
}

public struct JournalVersionedWriterRevocationStatus: Equatable, Sendable {
    public var activation: JournalVersionedWriterActivationStatus
    public var revokingDeviceIdentityDigest: String
    public var explicitRevocationID: UUID
    public var revokedAt: Date

    public init(
        activation: JournalVersionedWriterActivationStatus,
        revokingDeviceIdentityDigest: String,
        explicitRevocationID: UUID,
        revokedAt: Date
    ) {
        self.activation = activation
        self.revokingDeviceIdentityDigest = revokingDeviceIdentityDigest
        self.explicitRevocationID = explicitRevocationID
        self.revokedAt = revokedAt
    }
}

public enum JournalVersionedWriterActivationRegistryState: Equatable, Sendable {
    case notActivated
    case activated(JournalVersionedWriterActivationStatus)
    case revoked(JournalVersionedWriterRevocationStatus)
}

public struct JournalVersionedWriterRegistrySnapshot: Equatable, Sendable {
    public var registrations: [JournalWriterDeviceRegistrationStatus]
    public var activationState: JournalVersionedWriterActivationRegistryState

    public init(
        registrations: [JournalWriterDeviceRegistrationStatus],
        activationState: JournalVersionedWriterActivationRegistryState
    ) {
        self.registrations = registrations
        self.activationState = activationState
    }
}

public enum JournalVersionedWriterRegistryStatus: Equatable, Sendable {
    case available(JournalVersionedWriterRegistrySnapshot)
    case unavailable(JournalVersionedWriterReadOnlyReason)
}

/// Status and policy derived from one coordinated shared snapshot. Callers
/// should prefer this over separate `status` and `resolvePolicy` calls when the
/// two values will be applied together.
public struct JournalVersionedWriterRegistryInspection: Equatable, Sendable {
    public var status: JournalVersionedWriterRegistryStatus
    public var resolution: JournalVersionedWriterPolicyResolution
    public var rollbackProtection: JournalWriterCapabilityRollbackProtection

    public init(
        status: JournalVersionedWriterRegistryStatus,
        resolution: JournalVersionedWriterPolicyResolution,
        rollbackProtection: JournalWriterCapabilityRollbackProtection
    ) {
        self.status = status
        self.resolution = resolution
        self.rollbackProtection = rollbackProtection
    }
}

/// Opaque digest of the exact coordinated registry snapshot, including
/// descriptor-bound registrations and the immutable capability event graph.
/// It is safe to persist in an approval ticket and reveals no device label,
/// journal path, or registration payload.
public struct JournalWriterRegistrySnapshotGeneration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }

    public var description: String { "<writer-registry-generation>" }
    public var debugDescription: String { description }
}

/// Read-only inspection used while production access is still gated. Unlike
/// `inspect(for:)`, this never advances or creates the app-local rollback
/// witness. A later mutation-capable transition must perform the ordinary
/// advancing validation before exposing a writer.
public struct JournalVersionedWriterRegistryReadOnlyInspection: Equatable, Sendable {
    public var inspection: JournalVersionedWriterRegistryInspection
    public var generation: JournalWriterRegistrySnapshotGeneration?
    /// True only when the current installation's shared acknowledgement is
    /// bound to this exact retained descriptor root. File Provider may replace
    /// a newly materialized directory between registration and approval; that
    /// must require an explicit replacement registration, not fail later in
    /// the approval commit.
    public var currentRegistrationMatchesLocalRoot: Bool

    public init(
        inspection: JournalVersionedWriterRegistryInspection,
        generation: JournalWriterRegistrySnapshotGeneration?,
        currentRegistrationMatchesLocalRoot: Bool
    ) {
        self.inspection = inspection
        self.generation = generation
        self.currentRegistrationMatchesLocalRoot =
            currentRegistrationMatchesLocalRoot
    }
}

public enum JournalVersionedWriterRegistryError: Error, LocalizedError, Equatable, Sendable {
    case invalidRequest
    case requirementsNotMet
    case staleRegistration
    case stalePrecondition
    case activationDowngradeRejected
    case activationUnavailable
    case lineageNeedsMerge
    case unsafeOrMalformedRegistry
    case rollbackDetected
    /// An immutable control-plane event may already be authoritative. Retry
    /// the exact request (including its explicit ID) to reconcile durability,
    /// app-local witness state, and optional caches.
    case operationOutcomePending
    case rootIdentityChanged
    case temporarilyUnavailable
    case permissionDenied
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidRequest:
            return "The writer capability request is invalid."
        case .requirementsNotMet:
            return "Every required writer must register a compatible capability first."
        case .staleRegistration:
            return "A newer writer registration is already present."
        case .stalePrecondition:
            return "The writer capability snapshot changed before approval."
        case .activationDowngradeRejected:
            return "Writer activation cannot lower an approved safety requirement."
        case .activationUnavailable:
            return "There is no active writer approval to revoke."
        case .lineageNeedsMerge:
            return "Writer capability history needs an explicit merge approval."
        case .unsafeOrMalformedRegistry:
            return "The shared writer capability registry is not safe to use."
        case .rollbackDetected:
            return "Writer capability history moved backwards and writing is disabled."
        case .operationOutcomePending:
            return "The writer capability change is still being reconciled. Retry the same request."
        case .rootIdentityChanged:
            return "The selected journal root changed and must be reopened."
        case .temporarilyUnavailable:
            return "The shared writer capability registry is temporarily unavailable."
        case .permissionDenied:
            return "Access to the shared writer capability registry was denied."
        case .cancelled:
            return "The writer capability operation was cancelled before it began."
        }
    }
}

enum JournalVersionedWriterRegistryFaultPoint: Hashable, Sendable {
    case beforeImmutableEventWrite
    case afterImmutableEventWriteBeforeDirectorySync
    case afterImmutableEventAppendBeforeReconciliation
    case beforeMatchingEventDurabilityConfirmation
    case beforeHeadCacheWrite
}

typealias JournalVersionedWriterRegistryFaultInjector =
    @Sendable (JournalVersionedWriterRegistryFaultPoint) throws -> Void

public enum JournalWriterCapabilityFenceError: Error, LocalizedError, Equatable, Sendable {
    case invalidExpectation
    case lineageChanged
    case writerNoLongerAuthorized
    case rollbackDetected
    case registryUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidExpectation:
            return "The writer capability fence expectation is invalid."
        case .lineageChanged:
            return "The writer capability lineage changed before the mutation began."
        case .writerNoLongerAuthorized:
            return "This writer is no longer authorized to mutate the journal."
        case .rollbackDetected:
            return "Writer capability rollback was detected."
        case .registryUnavailable:
            return "Writer capability state is unavailable."
        }
    }
}

public struct JournalWriterCapabilityFenceExpectation: Equatable, Sendable {
    public var lineage: JournalWriterCapabilityLineage
    public var currentWriter: JournalWriterDeviceAcknowledgement

    public init(
        lineage: JournalWriterCapabilityLineage,
        currentWriter: JournalWriterDeviceAcknowledgement
    ) {
        self.lineage = lineage
        self.currentWriter = currentWriter
    }
}

/// Synchronous validation seam for the repository writer. The writer must call
/// `validate` inside the same root-lock and canonical-coordination accessor as
/// the entry mutation, before creating WAL or touching shared entry files.
/// Implementations perform no shared writes; advancing the app-local witness is
/// the only permitted side effect.
public protocol JournalWriterCapabilityFencing: Sendable {
    var canonicalReadIntents: [JournalCanonicalAccessIntent] { get }
    func validate(_ expectation: JournalWriterCapabilityFenceExpectation) throws
}

/// Shared, root-scoped capability registry for explicit activation of v3
/// writes. Registrations are per-installation mutable acknowledgements, while
/// authorization is exclusively an append-only v2 event graph below
/// `.localjournal/writer-capabilities/v2/events`. The v1 mutable
/// `activation.json` is never read as authorization. `head.json` is a cache and
/// is also never read as authority.
public actor JournalVersionedWriterActivationRegistry {
    fileprivate static let maximumWriterCount = 256
    fileprivate static let maximumEventCount = 512
    fileprivate static let maximumParentCount = 256
    fileprivate static let maximumRegistrationBytes = 128 * 1024
    fileprivate static let maximumEventBytes = 512 * 1024
    fileprivate static let maximumPointerBytes = 128 * 1024
    fileprivate static let maximumSeenRegistrationDigestsPerWriter = 64

    public nonisolated let journalRootURL: URL
    public nonisolated let descriptorRootIdentityDigest: String
    public nonisolated let rollbackProtection: JournalWriterCapabilityRollbackProtection

    fileprivate let fileSystem: POSIXJournalFileSystem
    private let canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating
    fileprivate let witnessStore: any JournalWriterCapabilityWitnessStore
    fileprivate let faultInjector: JournalVersionedWriterRegistryFaultInjector?

    public static func production(
        journalRootURL: URL
    ) throws -> JournalVersionedWriterActivationRegistry {
        do {
            let root = journalRootURL.standardizedFileURL
            let fileSystem = try POSIXJournalFileSystem(rootURL: root)
            guard let rootIdentity = fileSystem.rootIdentity else {
                throw JournalVersionedWriterRegistryError.rootIdentityChanged
            }
            let rootID = JournalRootID(fileSystemRootIdentity: rootIdentity)
            let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
                rootURL: root,
                fileSystem: fileSystem
            )
            let witness = try FileJournalWriterCapabilityWitnessStore(rootID: rootID)
            return try JournalVersionedWriterActivationRegistry(
                journalRootURL: root,
                fileSystem: fileSystem,
                canonicalAccessCoordinator: coordinator,
                witnessStore: witness
            )
        } catch {
            throw Self.publicError(for: error)
        }
    }

    init(
        journalRootURL: URL,
        fileSystem: POSIXJournalFileSystem,
        canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating,
        witnessStore: any JournalWriterCapabilityWitnessStore =
            UnavailableJournalWriterCapabilityWitnessStore(),
        faultInjector: JournalVersionedWriterRegistryFaultInjector? = nil
    ) throws {
        let root = journalRootURL.standardizedFileURL
        guard try fileSystem.itemType(at: root) == .directory,
              let rootIdentity = fileSystem.rootIdentity else {
            throw JournalVersionedWriterRegistryError.rootIdentityChanged
        }
        self.journalRootURL = root
        self.descriptorRootIdentityDigest = JournalRootID(
            fileSystemRootIdentity: rootIdentity
        ).opaqueValue
        self.fileSystem = fileSystem
        self.canonicalAccessCoordinator = canonicalAccessCoordinator
        self.witnessStore = witnessStore
        self.faultInjector = faultInjector
        self.rollbackProtection = witnessStore.rollbackProtection
    }

    public func makeLiveFence() -> any JournalWriterCapabilityFencing {
        JournalWriterCapabilityLiveFence(
            rootURL: journalRootURL,
            localRootIdentityDigest: descriptorRootIdentityDigest,
            fileSystem: fileSystem,
            witnessStore: witnessStore
        )
    }

    func makeExactSnapshotFence() -> JournalWriterCapabilityExactSnapshotFence {
        JournalWriterCapabilityExactSnapshotFence(
            rootURL: journalRootURL,
            localRootIdentityDigest: descriptorRootIdentityDigest,
            fileSystem: fileSystem,
            witnessStore: witnessStore
        )
    }

    public func register(_ registration: JournalWriterDeviceRegistration) async throws {
        try await register(registration, requiring: nil)
    }

    func register(
        _ registration: JournalWriterDeviceRegistration,
        requiring expectedGeneration: JournalWriterRegistrySnapshotGeneration
    ) async throws {
        try await register(registration, requiring: Optional(expectedGeneration))
    }

    private func register(
        _ registration: JournalWriterDeviceRegistration,
        requiring expectedGeneration: JournalWriterRegistrySnapshotGeneration?
    ) async throws {
        guard let persisted = Self.persistedRegistration(
            registration,
            rootIdentityDigest: descriptorRootIdentityDigest
        ) else {
            throw JournalVersionedWriterRegistryError.invalidRequest
        }
        let paths = RegistryPaths(rootURL: journalRootURL)
        let destination = paths.acknowledgementURL(
            deviceIdentityDigest: persisted.deviceIdentityDigest
        )
        let intents = Self.writeIntents(rootURL: journalRootURL, destination: destination)
        do {
            let rootURL = journalRootURL
            let fileSystem = self.fileSystem
            let witnessStore = self.witnessStore
            let coordinator = canonicalAccessCoordinator
            try await coordinator.coordinate(intents: intents) { updated in
                try validateCoordinatedCanonicalAccess(
                    requested: intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                let paths = RegistryPaths(rootURL: rootURL)
                var snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)
                if let existing = snapshot.registrations[persisted.deviceIdentityDigest],
                   existing.registrationID == persisted.registrationID {
                    guard existing == persisted else {
                        throw JournalVersionedWriterRegistryError.invalidRequest
                    }
                    try Self.confirmDurable(destination, fileSystem: fileSystem)
                    try Self.validateWitness(
                        snapshot: snapshot,
                        witnessStore: witnessStore,
                        requireSingleHead: false
                    )
                    return
                }
                if let expectedGeneration {
                    guard try Self.registryGeneration(snapshot) == expectedGeneration else {
                        throw JournalVersionedWriterRegistryError.stalePrecondition
                    }
                }
                try Self.prepareNamespace(paths: paths, fileSystem: fileSystem)
                snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)
                if let expectedGeneration {
                    guard try Self.registryGeneration(snapshot) == expectedGeneration else {
                        throw JournalVersionedWriterRegistryError.stalePrecondition
                    }
                }
                try Self.validateWitness(
                    snapshot: snapshot,
                    witnessStore: witnessStore,
                    requireSingleHead: false
                )
                if let existing = snapshot.registrations[persisted.deviceIdentityDigest] {
                    let changesRoot = existing.descriptorRootIdentityDigest
                        != persisted.descriptorRootIdentityDigest
                    let movesForward = Self.registrationOrder(persisted)
                        > Self.registrationOrder(existing)
                    if changesRoot || !movesForward {
                        guard persisted.explicitReplacementID != nil,
                              persisted.appBuild >= existing.appBuild,
                              persisted.protocolVersion >= existing.protocolVersion else {
                            throw JournalVersionedWriterRegistryError.staleRegistration
                        }
                    }
                }
                try Self.atomicWrite(
                    Self.encode(persisted),
                    to: destination,
                    maximumBytes: Self.maximumRegistrationBytes,
                    fileSystem: fileSystem
                )
                // Registration replacement is mutable shared metadata. Record
                // its content-free high-water immediately so deleting/replaying
                // the acknowledgement cannot make an old embedded approval
                // authoritative again before explicit reapproval.
                try Self.validateWitness(
                    snapshot: Self.loadRegistry(paths: paths, fileSystem: fileSystem),
                    witnessStore: witnessStore,
                    requireSingleHead: false
                )
            }
        } catch {
            throw Self.publicError(for: error)
        }
    }

    /// Appends or reconciles an explicit approval operation. A successful
    /// return proves that this exact operation is durably present and its
    /// witness is reconciled; it does not promise that the approval remains the
    /// current head. Call `inspect(for:)` before constructing a live writer.
    public func approve(_ approval: JournalVersionedWriterApproval) async throws {
        try await approve(approval, requiring: nil)
    }

    /// Approval with an atomic, exact shared-snapshot precondition. An exact
    /// retry of an already appended approval is reconciled even though the
    /// registry generation necessarily advanced; a not-yet-appended request
    /// must still match the ticket's original generation inside coordination.
    func approve(
        _ approval: JournalVersionedWriterApproval,
        requiring expectedGeneration: JournalWriterRegistrySnapshotGeneration
    ) async throws {
        try await approve(approval, requiring: Optional(expectedGeneration))
    }

    private func approve(
        _ approval: JournalVersionedWriterApproval,
        requiring expectedGeneration: JournalWriterRegistrySnapshotGeneration?
    ) async throws {
        guard let normalized = Self.normalizedApproval(approval) else {
            throw JournalVersionedWriterRegistryError.invalidRequest
        }
        let paths = RegistryPaths(rootURL: journalRootURL)
        let intents = Self.writeIntents(rootURL: journalRootURL, destination: paths.headURL)
        let reconciliation = RegistryControlPlaneReconciliationTracker()
        do {
            let rootURL = journalRootURL
            let rootDigest = descriptorRootIdentityDigest
            let fileSystem = self.fileSystem
            let witnessStore = self.witnessStore
            let faultInjector = self.faultInjector
            let coordinator = canonicalAccessCoordinator
            try await coordinator.coordinate(intents: intents) { updated in
                try validateCoordinatedCanonicalAccess(
                    requested: intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                let paths = RegistryPaths(rootURL: rootURL)
                var snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)

                if let matching = snapshot.graph.events.values.first(where: {
                    $0.state == .active
                        && $0.explicitApprovalID == normalized.explicitApprovalID
                }) {
                    guard matching.state == .active,
                          Self.matchesApprovalRequest(matching, normalized) else {
                        throw JournalVersionedWriterRegistryError.invalidRequest
                    }
                    reconciliation.markAuthoritativeEventPossible()
                    guard let currentHead = snapshot.graph.soleHead,
                          snapshot.graph.isAncestor(
                            matching.eventHash,
                            of: currentHead.eventHash
                          ) else {
                        throw RegistryStorageError.divergent
                    }
                    try faultInjector?(.beforeMatchingEventDurabilityConfirmation)
                    try Self.confirmDurable(
                        paths.eventURL(hash: matching.eventHash),
                        fileSystem: fileSystem
                    )
                    try fileSystem.synchronizeDirectory(at: paths.eventsURL)
                    try Self.validateWitness(
                        snapshot: snapshot,
                        witnessStore: witnessStore,
                        requireSingleHead: true
                    )
                    Self.refreshHeadCacheBestEffort(
                        graph: snapshot.graph,
                        paths: paths,
                        fileSystem: fileSystem,
                        faultInjector: faultInjector
                    )
                    return
                }
                if let expectedGeneration {
                    guard try Self.registryGeneration(snapshot) == expectedGeneration else {
                        throw JournalVersionedWriterRegistryError.stalePrecondition
                    }
                }
                try Self.prepareNamespace(paths: paths, fileSystem: fileSystem)
                // Namespace preparation must not alter authority, but reload
                // and compare again so unexpected coordinated-provider side
                // effects fail closed before event construction.
                snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)
                if let expectedGeneration {
                    guard try Self.registryGeneration(snapshot) == expectedGeneration else {
                        throw JournalVersionedWriterRegistryError.stalePrecondition
                    }
                }
                try Self.validateWitness(
                    snapshot: snapshot,
                    witnessStore: witnessStore,
                    requireSingleHead: false
                )

                let acknowledgements = try normalized.requiredDeviceIdentityDigests.map {
                    deviceDigest -> PersistedWriterAcknowledgement in
                    guard let acknowledgement = snapshot.registrations[deviceDigest],
                          acknowledgement.appBuild >= normalized.minimumCompatibleBuild,
                          acknowledgement.protocolVersion >= normalized.minimumProtocolVersion else {
                        throw JournalVersionedWriterRegistryError.requirementsNotMet
                    }
                    return acknowledgement
                }
                guard let approvingAcknowledgement = snapshot.registrations[
                    normalized.approvingDeviceIdentityDigest
                ], approvingAcknowledgement.descriptorRootIdentityDigest == rootDigest else {
                    throw JournalVersionedWriterRegistryError.requirementsNotMet
                }
                let parents = snapshot.graph.headEvents
                for parent in parents {
                    try Self.validateNoActivationDowngrade(
                        existing: parent,
                        replacement: normalized,
                        acknowledgements: acknowledgements
                    )
                }
                guard snapshot.graph.events.count < Self.maximumEventCount else {
                    throw RegistryStorageError.malformed
                }

                let event = try PersistedCapabilityEvent.active(
                    approval: normalized,
                    acknowledgements: acknowledgements,
                    parents: parents
                )
                reconciliation.markAuthoritativeEventPossible()
                try Self.appendImmutableEvent(
                    event,
                    paths: paths,
                    fileSystem: fileSystem,
                    faultInjector: faultInjector
                )
                try faultInjector?(.afterImmutableEventAppendBeforeReconciliation)
                snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)
                guard snapshot.graph.headHashes == [event.eventHash] else {
                    throw JournalVersionedWriterRegistryError.lineageNeedsMerge
                }
                try Self.validateWitness(
                    snapshot: snapshot,
                    witnessStore: witnessStore,
                    requireSingleHead: true
                )
                Self.refreshHeadCacheBestEffort(
                    graph: snapshot.graph,
                    paths: paths,
                    fileSystem: fileSystem,
                    faultInjector: faultInjector
                )
            }
        } catch {
            if reconciliation.authoritativeEventPossible {
                throw JournalVersionedWriterRegistryError.operationOutcomePending
            }
            throw Self.publicError(for: error)
        }
    }

    /// Appends or reconciles an explicit revocation operation. Success proves
    /// historical durable application of this exact request, not that it is
    /// still the current head; callers must inspect the current policy.
    public func revoke(_ revocation: JournalVersionedWriterRevocation) async throws {
        guard Self.isSHA256(revocation.revokingDeviceIdentityDigest),
              let revokedAt = Self.canonicalDate(revocation.revokedAt) else {
            throw JournalVersionedWriterRegistryError.invalidRequest
        }
        let normalized = JournalVersionedWriterRevocation(
            revokingDeviceIdentityDigest: revocation.revokingDeviceIdentityDigest,
            explicitRevocationID: revocation.explicitRevocationID,
            revokedAt: revokedAt
        )
        let paths = RegistryPaths(rootURL: journalRootURL)
        let intents = Self.writeIntents(rootURL: journalRootURL, destination: paths.headURL)
        let reconciliation = RegistryControlPlaneReconciliationTracker()
        do {
            let rootURL = journalRootURL
            let rootDigest = descriptorRootIdentityDigest
            let fileSystem = self.fileSystem
            let witnessStore = self.witnessStore
            let faultInjector = self.faultInjector
            let coordinator = canonicalAccessCoordinator
            try await coordinator.coordinate(intents: intents) { updated in
                try validateCoordinatedCanonicalAccess(
                    requested: intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                let paths = RegistryPaths(rootURL: rootURL)
                try Self.prepareNamespace(paths: paths, fileSystem: fileSystem)
                var snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)

                if let existing = snapshot.graph.events.values.first(where: {
                    $0.explicitRevocationID == normalized.explicitRevocationID
                }) {
                    guard existing.state == .revoked,
                          existing.revokingDeviceIdentityDigest
                            == normalized.revokingDeviceIdentityDigest,
                          existing.revokedAt == normalized.revokedAt else {
                        throw JournalVersionedWriterRegistryError.invalidRequest
                    }
                    reconciliation.markAuthoritativeEventPossible()
                    guard let currentHead = snapshot.graph.soleHead,
                          snapshot.graph.isAncestor(
                            existing.eventHash,
                            of: currentHead.eventHash
                          ) else {
                        throw RegistryStorageError.divergent
                    }
                    try faultInjector?(.beforeMatchingEventDurabilityConfirmation)
                    try Self.confirmDurable(
                        paths.eventURL(hash: existing.eventHash),
                        fileSystem: fileSystem
                    )
                    try fileSystem.synchronizeDirectory(at: paths.eventsURL)
                    try Self.validateWitness(
                        snapshot: snapshot,
                        witnessStore: witnessStore,
                        requireSingleHead: true
                    )
                    Self.refreshHeadCacheBestEffort(
                        graph: snapshot.graph,
                        paths: paths,
                        fileSystem: fileSystem,
                        faultInjector: faultInjector
                    )
                    return
                }
                try Self.validateWitness(
                    snapshot: snapshot,
                    witnessStore: witnessStore,
                    requireSingleHead: false
                )

                guard snapshot.graph.headHashes.count == 1,
                      let active = snapshot.graph.soleHead,
                      active.state == .active else {
                    if snapshot.graph.headHashes.count > 1 {
                        throw JournalVersionedWriterRegistryError.lineageNeedsMerge
                    }
                    throw JournalVersionedWriterRegistryError.activationUnavailable
                }
                guard active.requiredDeviceIdentityDigests.contains(
                    normalized.revokingDeviceIdentityDigest
                ), let approved = active.acknowledgements.first(where: {
                    $0.deviceIdentityDigest == normalized.revokingDeviceIdentityDigest
                }), approved.descriptorRootIdentityDigest == rootDigest,
                   normalized.revokedAt >= active.eventTimestamp else {
                    throw JournalVersionedWriterRegistryError.requirementsNotMet
                }
                guard snapshot.graph.events.count < Self.maximumEventCount else {
                    throw RegistryStorageError.malformed
                }

                let event = try PersistedCapabilityEvent.revoked(
                    activation: active,
                    revocation: normalized
                )
                reconciliation.markAuthoritativeEventPossible()
                try Self.appendImmutableEvent(
                    event,
                    paths: paths,
                    fileSystem: fileSystem,
                    faultInjector: faultInjector
                )
                try faultInjector?(.afterImmutableEventAppendBeforeReconciliation)
                snapshot = try Self.loadRegistry(paths: paths, fileSystem: fileSystem)
                guard snapshot.graph.headHashes == [event.eventHash] else {
                    throw JournalVersionedWriterRegistryError.lineageNeedsMerge
                }
                try Self.validateWitness(
                    snapshot: snapshot,
                    witnessStore: witnessStore,
                    requireSingleHead: true
                )
                Self.refreshHeadCacheBestEffort(
                    graph: snapshot.graph,
                    paths: paths,
                    fileSystem: fileSystem,
                    faultInjector: faultInjector
                )
            }
        } catch {
            if reconciliation.authoritativeEventPossible {
                throw JournalVersionedWriterRegistryError.operationOutcomePending
            }
            throw Self.publicError(for: error)
        }
    }

    public func status() async -> JournalVersionedWriterRegistryStatus {
        do {
            let snapshot = try await coordinatedSnapshot()
            return try Self.publicStatus(snapshot)
        } catch {
            return .unavailable(Self.readOnlyReason(for: error))
        }
    }

    public func snapshot() async -> JournalVersionedWriterRegistryStatus {
        await status()
    }

    public func resolvePolicy(
        for currentWriter: JournalWriterDeviceAcknowledgement
    ) async -> JournalVersionedWriterPolicyResolution {
        await inspect(for: currentWriter).resolution
    }

    public func inspect(
        for currentWriter: JournalWriterDeviceAcknowledgement
    ) async -> JournalVersionedWriterRegistryInspection {
        let current = Self.normalizedAcknowledgement(currentWriter)
        do {
            let snapshot = try await coordinatedSnapshot()
            let status = try Self.publicStatus(snapshot)
            let resolution = current.map {
                Self.resolve(
                    snapshot: snapshot,
                    currentWriter: $0,
                    localRootIdentityDigest: descriptorRootIdentityDigest
                )
            } ?? .readOnly(.invalidCurrentWriter)
            return JournalVersionedWriterRegistryInspection(
                status: status,
                resolution: resolution,
                rollbackProtection: rollbackProtection
            )
        } catch {
            let reason = Self.readOnlyReason(for: error)
            return JournalVersionedWriterRegistryInspection(
                status: .unavailable(reason),
                resolution: .readOnly(reason),
                rollbackProtection: rollbackProtection
            )
        }
    }

    /// Inspects the exact shared capability snapshot without creating or
    /// advancing app-local rollback state. This is the only registry read that
    /// may be used by the production-access preflight before the user has
    /// explicitly authorized a state transition.
    public func inspectReadOnly(
        for currentWriter: JournalWriterDeviceAcknowledgement
    ) async -> JournalVersionedWriterRegistryReadOnlyInspection {
        let current = Self.normalizedAcknowledgement(currentWriter)
        do {
            let snapshot = try await coordinatedSnapshot(advancingWitness: false)
            let status = try Self.publicStatus(snapshot)
            let resolution = current.map {
                Self.resolve(
                    snapshot: snapshot,
                    currentWriter: $0,
                    localRootIdentityDigest: descriptorRootIdentityDigest
                )
            } ?? .readOnly(.invalidCurrentWriter)
            return JournalVersionedWriterRegistryReadOnlyInspection(
                inspection: JournalVersionedWriterRegistryInspection(
                    status: status,
                    resolution: resolution,
                    rollbackProtection: rollbackProtection
                ),
                generation: try Self.registryGeneration(snapshot),
                currentRegistrationMatchesLocalRoot: current.flatMap {
                    snapshot.registrations[$0.deviceIdentityDigest]
                }?.descriptorRootIdentityDigest == descriptorRootIdentityDigest
            )
        } catch {
            let reason = Self.readOnlyReason(for: error)
            return JournalVersionedWriterRegistryReadOnlyInspection(
                inspection: JournalVersionedWriterRegistryInspection(
                    status: .unavailable(reason),
                    resolution: .readOnly(reason),
                    rollbackProtection: rollbackProtection
                ),
                generation: nil,
                currentRegistrationMatchesLocalRoot: false
            )
        }
    }

    private func coordinatedSnapshot(
        advancingWitness: Bool = true
    ) async throws -> PersistedRegistrySnapshot {
        let rootURL = journalRootURL
        let fileSystem = self.fileSystem
        let witnessStore = self.witnessStore
        let coordinator = canonicalAccessCoordinator
        let intents = [JournalCanonicalAccessIntent(url: rootURL, access: .read)]
        return try await coordinator.coordinate(intents: intents) { updated in
            try validateCoordinatedCanonicalAccess(
                requested: intents,
                updated: updated,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            let snapshot = try Self.loadRegistry(
                paths: RegistryPaths(rootURL: rootURL),
                fileSystem: fileSystem
            )
            try Self.validateWitness(
                snapshot: snapshot,
                witnessStore: witnessStore,
                requireSingleHead: true,
                advancing: advancingWitness
            )
            return snapshot
        }
    }
}

private struct JournalWriterCapabilityLiveFence:
    JournalWriterCapabilityFencing,
    Sendable
{
    let rootURL: URL
    let localRootIdentityDigest: String
    let fileSystem: POSIXJournalFileSystem
    let witnessStore: any JournalWriterCapabilityWitnessStore

    var canonicalReadIntents: [JournalCanonicalAccessIntent] {
        [JournalCanonicalAccessIntent(url: rootURL, access: .read)]
    }

    func validate(_ expectation: JournalWriterCapabilityFenceExpectation) throws {
        guard JournalVersionedWriterActivationRegistry.isSHA256(
            expectation.lineage.lineageID
        ), JournalVersionedWriterActivationRegistry.isSHA256(
            expectation.lineage.headEventHash
        ), expectation.lineage.generation > 0,
           let current = JournalVersionedWriterActivationRegistry
            .normalizedAcknowledgement(expectation.currentWriter) else {
            throw JournalWriterCapabilityFenceError.invalidExpectation
        }
        do {
            let snapshot = try JournalVersionedWriterActivationRegistry.loadRegistry(
                paths: .init(rootURL: rootURL),
                fileSystem: fileSystem
            )
            try JournalVersionedWriterActivationRegistry.validateWitness(
                snapshot: snapshot,
                witnessStore: witnessStore,
                requireSingleHead: true
            )
            guard let head = snapshot.graph.soleHead,
                  snapshot.graph.headHashes.count == 1,
                  head.eventHash == expectation.lineage.headEventHash,
                  head.lineageID == expectation.lineage.lineageID,
                  head.generation == expectation.lineage.generation else {
                throw JournalWriterCapabilityFenceError.lineageChanged
            }
            guard let approvedCurrent = head.acknowledgements.first(where: {
                $0.deviceIdentityDigest == current.deviceIdentityDigest
            }) else {
                throw JournalWriterCapabilityFenceError.writerNoLongerAuthorized
            }
            // A same-protocol, same-root, monotonic app-build update is the
            // same installed writer running newer signed code. Requiring a
            // fresh shared approval for every App Store update makes ordinary
            // launches read-only until a full backup/approval cycle completes.
            // Descriptor changes, protocol changes, same-build replacements,
            // and clock rollback still require explicit reapproval.
            let effectiveCurrent = snapshot.registrations[current.deviceIdentityDigest]
                ?? approvedCurrent
            guard effectiveCurrent.isBuildUpgradeCompatible(with: approvedCurrent),
                  effectiveCurrent.authorizes(current) else {
                throw JournalWriterCapabilityFenceError.writerNoLongerAuthorized
            }
            guard case .activated = JournalVersionedWriterActivationRegistry.resolve(
                snapshot: snapshot,
                currentWriter: current,
                localRootIdentityDigest: localRootIdentityDigest
            ) else {
                throw JournalWriterCapabilityFenceError.writerNoLongerAuthorized
            }
        } catch let error as JournalWriterCapabilityFenceError {
            throw error
        } catch let error as JournalVersionedWriterRegistryError
            where error == .rollbackDetected {
            throw JournalWriterCapabilityFenceError.rollbackDetected
        } catch let error as JournalVersionedWriterActivationRegistry.RegistryStorageError
            where error == .rollback {
            throw JournalWriterCapabilityFenceError.rollbackDetected
        } catch {
            throw JournalWriterCapabilityFenceError.registryUnavailable
        }
    }
}

struct JournalWriterCapabilityExactSnapshotFence: Sendable {
    let rootURL: URL
    let localRootIdentityDigest: String
    let fileSystem: POSIXJournalFileSystem
    let witnessStore: any JournalWriterCapabilityWitnessStore

    func validate(
        _ expectation: JournalWriterCapabilityFenceExpectation,
        exactGeneration: JournalWriterRegistrySnapshotGeneration
    ) throws {
        let liveFence = JournalWriterCapabilityLiveFence(
            rootURL: rootURL,
            localRootIdentityDigest: localRootIdentityDigest,
            fileSystem: fileSystem,
            witnessStore: witnessStore
        )
        try liveFence.validate(expectation)
        let snapshot = try JournalVersionedWriterActivationRegistry.loadRegistry(
            paths: .init(rootURL: rootURL),
            fileSystem: fileSystem
        )
        guard try JournalVersionedWriterActivationRegistry.registryGeneration(
            snapshot
        ) == exactGeneration else {
            throw JournalWriterCapabilityFenceError.lineageChanged
        }
    }
}

protocol JournalWriterCapabilityHistoryValidating: Sendable {
    func validateMutationEvents(
        _ events: [JournalEntryBranchEvent]
    ) throws
}

/// Validates historical branch authorization against the append-only
/// capability graph. Events remain valid across reapproval because their
/// authorization head need only be an authenticated ancestor of the current
/// sole head; it is never required to equal the latest head.
struct JournalWriterCapabilityHistoryValidator:
    JournalWriterCapabilityHistoryValidating,
    Sendable
{
    let rootURL: URL
    let fileSystem: POSIXJournalFileSystem
    let witnessStore: any JournalWriterCapabilityWitnessStore
    let advancesWitness: Bool

    init(
        rootURL: URL,
        localRootIdentityDigest: String,
        fileSystem: POSIXJournalFileSystem,
        witnessStore: any JournalWriterCapabilityWitnessStore,
        advancesWitness: Bool = true
    ) {
        self.rootURL = rootURL
        // Root identity is deliberately device-local (descriptor/inode based).
        // The production composition validates this observer's root before it
        // constructs the validator, and the live mutation fence validates the
        // writer's local root before an event can be appended. Historical
        // readers must validate a remote event against that remote writer's
        // acknowledgement in the authenticated approval, never against the
        // observing device's unrelated descriptor identity.
        _ = localRootIdentityDigest
        self.fileSystem = fileSystem
        self.witnessStore = witnessStore
        self.advancesWitness = advancesWitness
    }

    func validateMutationEvents(
        _ events: [JournalEntryBranchEvent]
    ) throws {
        let mutationEvents = events.filter { $0.projection != nil }
        guard !mutationEvents.isEmpty else { return }
        let snapshot = try JournalVersionedWriterActivationRegistry.loadRegistry(
            paths: .init(rootURL: rootURL),
            fileSystem: fileSystem
        )
        try JournalVersionedWriterActivationRegistry.validateWitness(
            snapshot: snapshot,
            witnessStore: witnessStore,
            requireSingleHead: true,
            advancing: advancesWitness
        )
        guard let currentHead = snapshot.graph.soleHead,
              snapshot.graph.headHashes.count == 1 else {
            throw JournalWriterCapabilityFenceError.registryUnavailable
        }

        for event in mutationEvents {
            guard event.writerAcknowledgement.protocolVersion
                    >= .branchSnapshotV4,
                  let authorization = snapshot.graph.events[
                      event.authorizationLineage.headEventHash
                  ],
                  authorization.state == .active,
                  authorization.lineageID
                    == event.authorizationLineage.lineageID,
                  authorization.generation
                    == event.authorizationLineage.generation,
                  snapshot.graph.isAncestor(
                      authorization.eventHash,
                      of: currentHead.eventHash
                  ),
                  authorization.minimumProtocolVersion
                    >= .branchSnapshotV4,
                  authorization.requiredDeviceIdentityDigests.contains(
                      event.writerAcknowledgement.deviceIdentityDigest
                  ),
                  let approved = authorization.acknowledgements.first(where: {
                      $0.deviceIdentityDigest
                        == event.writerAcknowledgement.deviceIdentityDigest
                  }),
                  // The live fence lets an approved writer keep writing after
                  // a same-protocol app update; its events carry the newer
                  // build. Requiring the approved build exactly here made the
                  // first post-update write fail every reader closed.
                  approved.authorizes(event.writerAcknowledgement),
                  event.writerAcknowledgement.appBuild
                    >= authorization.minimumCompatibleBuild else {
                throw JournalWriterCapabilityFenceError.writerNoLongerAuthorized
            }
        }
    }
}

/// Crosses the synchronous NSFileCoordinator accessor boundary without
/// exposing request data. Once an immutable event was observed or an append was
/// attempted, an outer coordination/post-validation failure can no longer
/// prove non-application and must be surfaced as pending.
private final class RegistryControlPlaneReconciliationTracker:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage = false

    var authoritativeEventPossible: Bool { lock.withLock { storage } }

    func markAuthoritativeEventPossible() {
        lock.withLock { storage = true }
    }
}

extension JournalVersionedWriterActivationRegistry {
    struct RegistryPaths: Sendable {
        var rootURL: URL
        var appNamespaceURL: URL {
            rootURL.appendingPathComponent(".localjournal", isDirectory: true)
        }
        var capabilitiesURL: URL {
            appNamespaceURL.appendingPathComponent("writer-capabilities", isDirectory: true)
        }
        var legacyV1URL: URL {
            capabilitiesURL.appendingPathComponent("v1", isDirectory: true)
        }
        var versionURL: URL {
            capabilitiesURL.appendingPathComponent("v2", isDirectory: true)
        }
        var acknowledgementsURL: URL {
            versionURL.appendingPathComponent("acknowledgements", isDirectory: true)
        }
        var eventsURL: URL {
            versionURL.appendingPathComponent("events", isDirectory: true)
        }
        var headURL: URL {
            versionURL.appendingPathComponent("head.json", isDirectory: false)
        }
        var legacyActivationURL: URL {
            legacyV1URL.appendingPathComponent("activation.json", isDirectory: false)
        }

        func acknowledgementURL(deviceIdentityDigest: String) -> URL {
            acknowledgementsURL.appendingPathComponent(
                "\(deviceIdentityDigest).json",
                isDirectory: false
            )
        }

        func eventURL(hash: String) -> URL {
            eventsURL.appendingPathComponent("\(hash).json", isDirectory: false)
        }
    }

    enum PersistedEventState: String, Codable, Sendable {
        case active
        case revoked
    }

    struct PersistedWriterAcknowledgement: Codable, Equatable, Sendable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var deviceIdentityDigest: String
        var descriptorRootIdentityDigest: String
        var appBuild: Int
        var protocolVersion: JournalWriterProtocolVersion
        var registrationID: UUID
        var registeredAt: Date
        var explicitReplacementID: UUID?

        var publicStatus: JournalWriterDeviceRegistrationStatus {
            JournalWriterDeviceRegistrationStatus(
                deviceIdentityDigest: deviceIdentityDigest,
                appBuild: appBuild,
                protocolVersion: protocolVersion,
                registeredAt: registeredAt
            )
        }

        var policyAcknowledgement: JournalWriterDeviceAcknowledgement {
            JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: deviceIdentityDigest,
                appBuild: appBuild,
                protocolVersion: protocolVersion
            )
        }

        func isBuildUpgradeCompatible(
            with approved: PersistedWriterAcknowledgement
        ) -> Bool {
            if self == approved { return true }
            return schemaVersion == approved.schemaVersion
                && deviceIdentityDigest == approved.deviceIdentityDigest
                && descriptorRootIdentityDigest
                    == approved.descriptorRootIdentityDigest
                && protocolVersion == approved.protocolVersion
                && appBuild > approved.appBuild
                && registeredAt >= approved.registeredAt
        }

        func authorizes(
            _ writer: JournalWriterDeviceAcknowledgement
        ) -> Bool {
            deviceIdentityDigest == writer.deviceIdentityDigest
                && protocolVersion == writer.protocolVersion
                && writer.appBuild >= appBuild
        }
    }

    struct PersistedCapabilityEvent: Codable, Equatable, Sendable {
        static let currentSchemaVersion = 2

        var schemaVersion: Int
        var lineageID: String
        var parentEventHashes: [String]
        var generation: UInt64
        var state: PersistedEventState
        var approvingDeviceIdentityDigest: String
        var minimumCompatibleBuild: Int
        var minimumProtocolVersion: JournalWriterProtocolVersion
        var requiredDeviceIdentityDigests: [String]
        var acknowledgements: [PersistedWriterAcknowledgement]
        var explicitApprovalID: UUID
        var approvedAt: Date
        var revokingDeviceIdentityDigest: String?
        var explicitRevocationID: UUID?
        var revokedAt: Date?
        var eventHash: String

        var eventTimestamp: Date {
            revokedAt ?? approvedAt
        }

        var lineage: JournalWriterCapabilityLineage {
            JournalWriterCapabilityLineage(
                lineageID: lineageID,
                headEventHash: eventHash,
                generation: generation
            )
        }

        var publicActivationStatus: JournalVersionedWriterActivationStatus {
            JournalVersionedWriterActivationStatus(
                approvingDeviceIdentityDigest: approvingDeviceIdentityDigest,
                requiredDeviceIdentityDigests: requiredDeviceIdentityDigests,
                minimumCompatibleBuild: minimumCompatibleBuild,
                minimumProtocolVersion: minimumProtocolVersion,
                explicitApprovalID: explicitApprovalID,
                approvedAt: approvedAt,
                capabilityLineage: lineage
            )
        }

        static func active(
            approval: JournalVersionedWriterApproval,
            acknowledgements: [PersistedWriterAcknowledgement],
            parents: [PersistedCapabilityEvent]
        ) throws -> PersistedCapabilityEvent {
            let parentHashes = parents.map(\.eventHash).sorted()
            let generation = (parents.map(\.generation).max() ?? 0) + 1
            let lineageID = JournalVersionedWriterActivationRegistry.lineageID(
                parents: parents
            )
            var event = PersistedCapabilityEvent(
                schemaVersion: currentSchemaVersion,
                lineageID: lineageID,
                parentEventHashes: parentHashes,
                generation: generation,
                state: .active,
                approvingDeviceIdentityDigest: approval.approvingDeviceIdentityDigest,
                minimumCompatibleBuild: approval.minimumCompatibleBuild,
                minimumProtocolVersion: approval.minimumProtocolVersion,
                requiredDeviceIdentityDigests: approval.requiredDeviceIdentityDigests.sorted(),
                acknowledgements: acknowledgements.sorted {
                    $0.deviceIdentityDigest < $1.deviceIdentityDigest
                },
                explicitApprovalID: approval.explicitApprovalID,
                approvedAt: approval.approvedAt,
                revokingDeviceIdentityDigest: nil,
                explicitRevocationID: nil,
                revokedAt: nil,
                eventHash: ""
            )
            event.eventHash = try JournalVersionedWriterActivationRegistry.eventHash(event)
            return event
        }

        static func revoked(
            activation: PersistedCapabilityEvent,
            revocation: JournalVersionedWriterRevocation
        ) throws -> PersistedCapabilityEvent {
            var event = PersistedCapabilityEvent(
                schemaVersion: currentSchemaVersion,
                lineageID: activation.lineageID,
                parentEventHashes: [activation.eventHash],
                generation: activation.generation + 1,
                state: .revoked,
                approvingDeviceIdentityDigest: activation.approvingDeviceIdentityDigest,
                minimumCompatibleBuild: activation.minimumCompatibleBuild,
                minimumProtocolVersion: activation.minimumProtocolVersion,
                requiredDeviceIdentityDigests: activation.requiredDeviceIdentityDigests,
                acknowledgements: activation.acknowledgements,
                explicitApprovalID: activation.explicitApprovalID,
                approvedAt: activation.approvedAt,
                revokingDeviceIdentityDigest: revocation.revokingDeviceIdentityDigest,
                explicitRevocationID: revocation.explicitRevocationID,
                revokedAt: revocation.revokedAt,
                eventHash: ""
            )
            event.eventHash = try JournalVersionedWriterActivationRegistry.eventHash(event)
            return event
        }
    }

    struct PersistedEventHashMaterial: Codable, Sendable {
        var schemaVersion: Int
        var lineageID: String
        var parentEventHashes: [String]
        var generation: UInt64
        var state: PersistedEventState
        var approvingDeviceIdentityDigest: String
        var minimumCompatibleBuild: Int
        var minimumProtocolVersion: JournalWriterProtocolVersion
        var requiredDeviceIdentityDigests: [String]
        var acknowledgements: [PersistedWriterAcknowledgement]
        var explicitApprovalID: UUID
        var approvedAt: Date
        var revokingDeviceIdentityDigest: String?
        var explicitRevocationID: UUID?
        var revokedAt: Date?

        init(_ event: PersistedCapabilityEvent) {
            schemaVersion = event.schemaVersion
            lineageID = event.lineageID
            parentEventHashes = event.parentEventHashes
            generation = event.generation
            state = event.state
            approvingDeviceIdentityDigest = event.approvingDeviceIdentityDigest
            minimumCompatibleBuild = event.minimumCompatibleBuild
            minimumProtocolVersion = event.minimumProtocolVersion
            requiredDeviceIdentityDigests = event.requiredDeviceIdentityDigests
            acknowledgements = event.acknowledgements
            explicitApprovalID = event.explicitApprovalID
            approvedAt = event.approvedAt
            revokingDeviceIdentityDigest = event.revokingDeviceIdentityDigest
            explicitRevocationID = event.explicitRevocationID
            revokedAt = event.revokedAt
        }
    }

    struct PersistedHeadCache: Codable, Equatable, Sendable {
        static let currentSchemaVersion = 1
        var schemaVersion: Int
        var headEventHashes: [String]
    }

    struct ValidatedEventGraph: Sendable {
        var events: [String: PersistedCapabilityEvent]
        var headHashes: [String]

        var soleHead: PersistedCapabilityEvent? {
            guard headHashes.count == 1 else { return nil }
            return events[headHashes[0]]
        }

        var headEvents: [PersistedCapabilityEvent] {
            headHashes.compactMap { events[$0] }
        }

        func isAncestor(_ ancestor: String, of descendant: String) -> Bool {
            guard events[ancestor] != nil, events[descendant] != nil else { return false }
            if ancestor == descendant { return true }
            var pending = events[descendant]?.parentEventHashes ?? []
            var visited: Set<String> = []
            while let next = pending.popLast() {
                if next == ancestor { return true }
                guard visited.insert(next).inserted, let event = events[next] else { continue }
                pending.append(contentsOf: event.parentEventHashes)
            }
            return false
        }
    }

    struct PersistedRegistrySnapshot: Sendable {
        var registrations: [String: PersistedWriterAcknowledgement]
        var graph: ValidatedEventGraph
    }

    private struct RegistryGenerationMaterial: Codable {
        var registrations: [PersistedWriterAcknowledgement]
        var eventHashes: [String]
        var headHashes: [String]
    }

    enum RegistryStorageError: Error, Equatable {
        case malformed
        case unsafe
        case incomplete
        case divergent
        case rollback
    }

    static func writeIntents(
        rootURL: URL,
        destination: URL
    ) -> [JournalCanonicalAccessIntent] {
        [
            JournalCanonicalAccessIntent(url: rootURL, access: .write(.namespace)),
            JournalCanonicalAccessIntent(
                url: destination,
                access: .write(.createOrReplace)
            ),
        ]
    }

    static func prepareNamespace(
        paths: RegistryPaths,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        try ensureDirectory(paths.appNamespaceURL, parent: paths.rootURL, fileSystem: fileSystem)
        try ensureDirectory(
            paths.capabilitiesURL,
            parent: paths.appNamespaceURL,
            fileSystem: fileSystem
        )
        try ensureDirectory(paths.versionURL, parent: paths.capabilitiesURL, fileSystem: fileSystem)
        try ensureDirectory(
            paths.acknowledgementsURL,
            parent: paths.versionURL,
            fileSystem: fileSystem
        )
        try ensureDirectory(paths.eventsURL, parent: paths.versionURL, fileSystem: fileSystem)
        try cleanOwnedTemporaries(in: paths.versionURL, fileSystem: fileSystem)
        try cleanOwnedTemporaries(in: paths.acknowledgementsURL, fileSystem: fileSystem)
        try cleanOwnedTemporaries(in: paths.eventsURL, fileSystem: fileSystem)
    }

    static func ensureDirectory(
        _ directory: URL,
        parent: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        guard directory.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL else {
            throw RegistryStorageError.unsafe
        }
        switch try fileSystem.itemType(at: parent) {
        case .directory:
            break
        default:
            throw RegistryStorageError.unsafe
        }
        switch try fileSystem.itemType(at: directory) {
        case .missing:
            try fileSystem.createDirectory(at: directory)
            try fileSystem.synchronizeDirectory(at: parent)
        case .directory:
            break
        default:
            throw RegistryStorageError.unsafe
        }
    }

    static func loadRegistry(
        paths: RegistryPaths,
        fileSystem: POSIXJournalFileSystem
    ) throws -> PersistedRegistrySnapshot {
        guard try fileSystem.itemType(at: paths.rootURL) == .directory else {
            throw JournalVersionedWriterRegistryError.rootIdentityChanged
        }
        let empty = PersistedRegistrySnapshot(
            registrations: [:],
            graph: ValidatedEventGraph(events: [:], headHashes: [])
        )
        guard try optionalDirectory(paths.appNamespaceURL, fileSystem: fileSystem) else {
            return empty
        }
        guard try optionalDirectory(paths.capabilitiesURL, fileSystem: fileSystem) else {
            return empty
        }
        // Mutable v1 metadata may remain beside v2 for diagnostics/migration,
        // but a missing v2 namespace always means "not activated". Nothing in
        // v1 is consulted below.
        guard try optionalDirectory(paths.versionURL, fileSystem: fileSystem) else {
            return empty
        }
        var registrations: [String: PersistedWriterAcknowledgement] = [:]
        if try optionalDirectory(paths.acknowledgementsURL, fileSystem: fileSystem) {
            for child in try fileSystem.contentsOfDirectory(at: paths.acknowledgementsURL) {
                let name = child.lastPathComponent
                if isOwnedTemporaryName(name) {
                    guard try fileSystem.itemType(at: child) == .regularFile else {
                        throw RegistryStorageError.unsafe
                    }
                    continue
                }
                guard let digest = digestJSONFilename(name),
                      try fileSystem.itemType(at: child) == .regularFile,
                      registrations.count < maximumWriterCount else {
                    throw RegistryStorageError.unsafe
                }
                let data = try fileSystem.readRegularFile(at: child)
                let acknowledgement: PersistedWriterAcknowledgement = try decode(
                    data,
                    maximumBytes: maximumRegistrationBytes
                )
                guard valid(acknowledgement),
                      acknowledgement.deviceIdentityDigest == digest,
                      registrations[digest] == nil else {
                    throw RegistryStorageError.malformed
                }
                registrations[digest] = acknowledgement
            }
        }

        var events: [String: PersistedCapabilityEvent] = [:]
        if try optionalDirectory(paths.eventsURL, fileSystem: fileSystem) {
            for child in try fileSystem.contentsOfDirectory(at: paths.eventsURL) {
                let name = child.lastPathComponent
                if isOwnedTemporaryName(name) {
                    guard try fileSystem.itemType(at: child) == .regularFile else {
                        throw RegistryStorageError.unsafe
                    }
                    continue
                }
                guard let filenameHash = digestJSONFilename(name),
                      try fileSystem.itemType(at: child) == .regularFile,
                      events.count < maximumEventCount else {
                    throw RegistryStorageError.unsafe
                }
                let data = try fileSystem.readRegularFile(at: child)
                let event: PersistedCapabilityEvent = try decode(
                    data,
                    maximumBytes: maximumEventBytes
                )
                guard event.eventHash == filenameHash,
                      try eventHash(event) == filenameHash,
                      events[filenameHash] == nil else {
                    throw RegistryStorageError.malformed
                }
                events[filenameHash] = event
            }
        }

        switch try fileSystem.itemType(at: paths.headURL) {
        case .missing:
            break
        case .regularFile:
            let pointer = try fileSystem.readRegularFile(at: paths.headURL)
            guard pointer.count <= maximumPointerBytes else {
                throw RegistryStorageError.malformed
            }
            // Intentionally do not decode or trust this cache. Replayed or
            // malformed regular-file bytes cannot select an authorization.
        default:
            throw RegistryStorageError.unsafe
        }

        let graph = try validateGraph(events)
        return PersistedRegistrySnapshot(registrations: registrations, graph: graph)
    }

    static func validateGraph(
        _ events: [String: PersistedCapabilityEvent]
    ) throws -> ValidatedEventGraph {
        guard events.count <= maximumEventCount else {
            throw RegistryStorageError.malformed
        }
        let referencedParents = Set(events.values.flatMap(\.parentEventHashes))
        guard referencedParents.allSatisfy({ events[$0] != nil }) else {
            throw RegistryStorageError.incomplete
        }

        enum Visit { case visiting, visited }
        var visits: [String: Visit] = [:]
        func visit(_ hash: String) throws {
            if visits[hash] == .visiting { throw RegistryStorageError.malformed }
            if visits[hash] == .visited { return }
            visits[hash] = .visiting
            guard let event = events[hash] else { throw RegistryStorageError.incomplete }
            for parent in event.parentEventHashes { try visit(parent) }
            visits[hash] = .visited
        }
        for hash in events.keys { try visit(hash) }

        for event in events.values.sorted(by: {
            ($0.generation, $0.eventHash) < ($1.generation, $1.eventHash)
        }) {
            let parents = event.parentEventHashes.compactMap { events[$0] }
            guard valid(event),
                  event.parentEventHashes.count <= maximumParentCount,
                  event.parentEventHashes == event.parentEventHashes.sorted(),
                  Set(event.parentEventHashes).count == event.parentEventHashes.count else {
                throw RegistryStorageError.malformed
            }
            if parents.isEmpty {
                guard event.generation == 1 else { throw RegistryStorageError.malformed }
            } else {
                guard event.generation == (parents.map(\.generation).max() ?? 0) + 1,
                      event.lineageID == lineageID(parents: parents),
                      parents.allSatisfy({ parent in
                          event.eventTimestamp >= parent.eventTimestamp
                              && event.minimumCompatibleBuild >= parent.minimumCompatibleBuild
                              && event.minimumProtocolVersion >= parent.minimumProtocolVersion
                              && Set(event.requiredDeviceIdentityDigests)
                                  .isSuperset(of: parent.requiredDeviceIdentityDigests)
                              && acknowledgementRequirementsDoNotDowngrade(
                                  parent: parent,
                                  child: event
                              )
                      }) else {
                    throw RegistryStorageError.malformed
                }
            }
            if event.state == .revoked {
                guard parents.count == 1,
                      let parent = parents.first,
                      parent.state == .active,
                      sameActivationPayload(event, parent) else {
                    throw RegistryStorageError.malformed
                }
            }
        }

        let heads = Set(events.keys).subtracting(referencedParents).sorted()
        guard events.isEmpty || !heads.isEmpty else {
            throw RegistryStorageError.malformed
        }
        return ValidatedEventGraph(events: events, headHashes: heads)
    }

    static func optionalDirectory(
        _ url: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws -> Bool {
        switch try fileSystem.itemType(at: url) {
        case .missing: return false
        case .directory: return true
        default: throw RegistryStorageError.unsafe
        }
    }

    static func cleanOwnedTemporaries(
        in directory: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        var removed = false
        for child in try fileSystem.contentsOfDirectory(at: directory) {
            guard isOwnedTemporaryName(child.lastPathComponent) else { continue }
            guard try fileSystem.itemType(at: child) == .regularFile else {
                throw RegistryStorageError.unsafe
            }
            try fileSystem.removeRegularFile(at: child)
            removed = true
        }
        if removed { try fileSystem.synchronizeDirectory(at: directory) }
    }

    static func appendImmutableEvent(
        _ event: PersistedCapabilityEvent,
        paths: RegistryPaths,
        fileSystem: POSIXJournalFileSystem,
        faultInjector: JournalVersionedWriterRegistryFaultInjector?
    ) throws {
        let data = try encode(event)
        guard data.count <= maximumEventBytes else { throw RegistryStorageError.malformed }
        let destination = paths.eventURL(hash: event.eventHash)
        try faultInjector?(.beforeImmutableEventWrite)
        switch try fileSystem.itemType(at: destination) {
        case .missing:
            try fileSystem.writeNewRegularFile(data, to: destination)
            try faultInjector?(.afterImmutableEventWriteBeforeDirectorySync)
            try fileSystem.synchronizeDirectory(at: paths.eventsURL)
        case .regularFile:
            guard try fileSystem.readRegularFile(at: destination) == data else {
                throw RegistryStorageError.malformed
            }
            try confirmDurable(destination, fileSystem: fileSystem)
            try fileSystem.synchronizeDirectory(at: paths.eventsURL)
        default:
            throw RegistryStorageError.unsafe
        }
    }

    /// `head.json` is only a performance hint. Authorization always enumerates
    /// and validates immutable events, so cache refresh failure cannot turn an
    /// already-durable control-plane operation into a terminal failure.
    static func refreshHeadCacheBestEffort(
        graph: ValidatedEventGraph,
        paths: RegistryPaths,
        fileSystem: POSIXJournalFileSystem,
        faultInjector: JournalVersionedWriterRegistryFaultInjector?
    ) {
        do {
            try faultInjector?(.beforeHeadCacheWrite)
            try writeHeadCache(graph: graph, paths: paths, fileSystem: fileSystem)
        } catch {
            // Deliberately ignored: the graph is authoritative and the next
            // successful control-plane operation may refresh this cache.
        }
    }

    static func writeHeadCache(
        graph: ValidatedEventGraph,
        paths: RegistryPaths,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        let cache = PersistedHeadCache(
            schemaVersion: PersistedHeadCache.currentSchemaVersion,
            headEventHashes: graph.headHashes.sorted()
        )
        try atomicWrite(
            encode(cache),
            to: paths.headURL,
            maximumBytes: maximumPointerBytes,
            fileSystem: fileSystem
        )
    }

    static func atomicWrite(
        _ data: Data,
        to destination: URL,
        maximumBytes: Int,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw RegistryStorageError.malformed
        }
        switch try fileSystem.itemType(at: destination) {
        case .missing, .regularFile:
            break
        default:
            throw RegistryStorageError.unsafe
        }
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(
            ".ljcap-write-\(UUID().uuidString.lowercased()).tmp"
        )
        try fileSystem.writeNewRegularFile(data, to: temporary)
        do {
            try fileSystem.moveReplacingRegularFile(at: temporary, to: destination)
            try fileSystem.synchronizeDirectory(at: parent)
        } catch {
            if (try? fileSystem.itemType(at: temporary)) == .regularFile {
                try? fileSystem.removeRegularFile(at: temporary)
                try? fileSystem.synchronizeDirectory(at: parent)
            }
            throw error
        }
    }

    static func confirmDurable(
        _ file: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        guard try fileSystem.itemType(at: file) == .regularFile else {
            throw RegistryStorageError.unsafe
        }
        try fileSystem.synchronizeRegularFile(at: file)
        try fileSystem.synchronizeDirectory(at: file.deletingLastPathComponent())
    }

    static func isOwnedTemporaryName(_ name: String) -> Bool {
        let prefix = ".ljcap-write-"
        let suffix = ".tmp"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        let value = String(name[start..<end])
        return value == value.lowercased() && UUID(uuidString: value) != nil
    }

    static func digestJSONFilename(_ filename: String) -> String? {
        guard filename.hasSuffix(".json") else { return nil }
        let digest = String(filename.dropLast(5))
        return isSHA256(digest) ? digest : nil
    }

    static func persistedRegistration(
        _ registration: JournalWriterDeviceRegistration,
        rootIdentityDigest: String
    ) -> PersistedWriterAcknowledgement? {
        guard let acknowledgement = normalizedAcknowledgement(registration.acknowledgement),
              isSHA256(rootIdentityDigest),
              let registeredAt = canonicalDate(registration.registeredAt) else {
            return nil
        }
        return PersistedWriterAcknowledgement(
            schemaVersion: PersistedWriterAcknowledgement.currentSchemaVersion,
            deviceIdentityDigest: acknowledgement.deviceIdentityDigest,
            descriptorRootIdentityDigest: rootIdentityDigest,
            appBuild: acknowledgement.appBuild,
            protocolVersion: acknowledgement.protocolVersion,
            registrationID: registration.registrationID,
            registeredAt: registeredAt,
            explicitReplacementID: registration.explicitReplacementID
        )
    }

    static func normalizedAcknowledgement(
        _ acknowledgement: JournalWriterDeviceAcknowledgement
    ) -> JournalWriterDeviceAcknowledgement? {
        let digest = acknowledgement.deviceIdentityDigest.lowercased()
        guard isSHA256(digest), acknowledgement.appBuild > 0 else { return nil }
        return JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: digest,
            appBuild: acknowledgement.appBuild,
            protocolVersion: acknowledgement.protocolVersion
        )
    }

    static func normalizedApproval(
        _ approval: JournalVersionedWriterApproval
    ) -> JournalVersionedWriterApproval? {
        let approving = approval.approvingDeviceIdentityDigest.lowercased()
        let required = approval.requiredDeviceIdentityDigests.map { $0.lowercased() }
        guard isSHA256(approving),
              approval.minimumCompatibleBuild > 0,
              approval.minimumProtocolVersion >= .branchSnapshotV4,
              !required.isEmpty,
              required.count <= maximumWriterCount,
              Set(required).count == required.count,
              required.allSatisfy(isSHA256),
              required.contains(approving),
              let approvedAt = canonicalDate(approval.approvedAt) else {
            return nil
        }
        return JournalVersionedWriterApproval(
            approvingDeviceIdentityDigest: approving,
            requiredDeviceIdentityDigests: required.sorted(),
            minimumCompatibleBuild: approval.minimumCompatibleBuild,
            minimumProtocolVersion: approval.minimumProtocolVersion,
            explicitApprovalID: approval.explicitApprovalID,
            approvedAt: approvedAt
        )
    }

    static func valid(_ acknowledgement: PersistedWriterAcknowledgement) -> Bool {
        acknowledgement.schemaVersion == PersistedWriterAcknowledgement.currentSchemaVersion
            && isSHA256(acknowledgement.deviceIdentityDigest)
            && isSHA256(acknowledgement.descriptorRootIdentityDigest)
            && acknowledgement.appBuild > 0
            && isCanonicalDate(acknowledgement.registeredAt)
    }

    static func valid(_ event: PersistedCapabilityEvent) -> Bool {
        let required = event.requiredDeviceIdentityDigests
        let acknowledgementIDs = event.acknowledgements.map(\.deviceIdentityDigest)
        guard event.schemaVersion == PersistedCapabilityEvent.currentSchemaVersion,
              isSHA256(event.lineageID),
              isSHA256(event.eventHash),
              event.generation > 0,
              event.parentEventHashes.allSatisfy(isSHA256),
              isSHA256(event.approvingDeviceIdentityDigest),
              event.minimumCompatibleBuild > 0,
              event.minimumProtocolVersion >= .revisionedPairV3,
              !required.isEmpty,
              required.count <= maximumWriterCount,
              required == required.sorted(),
              Set(required).count == required.count,
              required.allSatisfy(isSHA256),
              required.contains(event.approvingDeviceIdentityDigest),
              acknowledgementIDs == acknowledgementIDs.sorted(),
              acknowledgementIDs == required,
              event.acknowledgements.allSatisfy(valid),
              event.acknowledgements.allSatisfy({
                  $0.appBuild >= event.minimumCompatibleBuild
                      && $0.protocolVersion >= event.minimumProtocolVersion
              }),
              isCanonicalDate(event.approvedAt) else {
            return false
        }
        switch event.state {
        case .active:
            return event.revokingDeviceIdentityDigest == nil
                && event.explicitRevocationID == nil
                && event.revokedAt == nil
        case .revoked:
            guard let revoker = event.revokingDeviceIdentityDigest,
                  isSHA256(revoker),
                  required.contains(revoker),
                  event.explicitRevocationID != nil,
                  let revokedAt = event.revokedAt,
                  isCanonicalDate(revokedAt),
                  revokedAt >= event.approvedAt else {
                return false
            }
            return true
        }
    }

    static func acknowledgementRequirementsDoNotDowngrade(
        parent: PersistedCapabilityEvent,
        child: PersistedCapabilityEvent
    ) -> Bool {
        let parentByID = Dictionary(
            uniqueKeysWithValues: parent.acknowledgements.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        let childByID = Dictionary(
            uniqueKeysWithValues: child.acknowledgements.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        return parentByID.allSatisfy { deviceID, old in
            guard let new = childByID[deviceID] else { return false }
            return new.appBuild >= old.appBuild
                && new.protocolVersion >= old.protocolVersion
        }
    }

    static func sameActivationPayload(
        _ revoked: PersistedCapabilityEvent,
        _ active: PersistedCapabilityEvent
    ) -> Bool {
        revoked.lineageID == active.lineageID
            && revoked.approvingDeviceIdentityDigest == active.approvingDeviceIdentityDigest
            && revoked.minimumCompatibleBuild == active.minimumCompatibleBuild
            && revoked.minimumProtocolVersion == active.minimumProtocolVersion
            && revoked.requiredDeviceIdentityDigests == active.requiredDeviceIdentityDigests
            && revoked.acknowledgements == active.acknowledgements
            && revoked.explicitApprovalID == active.explicitApprovalID
            && revoked.approvedAt == active.approvedAt
    }

    static func validateNoActivationDowngrade(
        existing: PersistedCapabilityEvent,
        replacement: JournalVersionedWriterApproval,
        acknowledgements: [PersistedWriterAcknowledgement]
    ) throws {
        let replacementRequired = Set(replacement.requiredDeviceIdentityDigests)
        guard replacement.minimumCompatibleBuild >= existing.minimumCompatibleBuild,
              replacement.minimumProtocolVersion >= existing.minimumProtocolVersion,
              replacementRequired.isSuperset(of: existing.requiredDeviceIdentityDigests),
              replacement.approvedAt >= existing.eventTimestamp else {
            throw JournalVersionedWriterRegistryError.activationDowngradeRejected
        }
        let replacementEvent = try PersistedCapabilityEvent.active(
            approval: replacement,
            acknowledgements: acknowledgements,
            parents: [existing]
        )
        guard acknowledgementRequirementsDoNotDowngrade(
            parent: existing,
            child: replacementEvent
        ) else {
            throw JournalVersionedWriterRegistryError.activationDowngradeRejected
        }
    }

    static func matchesApprovalRequest(
        _ event: PersistedCapabilityEvent,
        _ approval: JournalVersionedWriterApproval
    ) -> Bool {
        event.approvingDeviceIdentityDigest == approval.approvingDeviceIdentityDigest
            && event.requiredDeviceIdentityDigests == approval.requiredDeviceIdentityDigests
            && event.minimumCompatibleBuild == approval.minimumCompatibleBuild
            && event.minimumProtocolVersion == approval.minimumProtocolVersion
            && event.explicitApprovalID == approval.explicitApprovalID
            && event.approvedAt == approval.approvedAt
    }

    static func registrationOrder(
        _ acknowledgement: PersistedWriterAcknowledgement
    ) -> (Date, String) {
        (acknowledgement.registeredAt, acknowledgement.registrationID.uuidString)
    }

    static func lineageID(parents: [PersistedCapabilityEvent]) -> String {
        guard !parents.isEmpty else {
            return digest(
                domain: "LocalJournalWriterLineageGenesisV2\0",
                material: Data(UUID().uuidString.lowercased().utf8)
            )
        }
        let lineages = Set(parents.map(\.lineageID)).sorted()
        if lineages.count == 1 { return lineages[0] }
        let material = Data(lineages.joined(separator: "\0").utf8)
        return digest(domain: "LocalJournalWriterLineageMergeV2\0", material: material)
    }

    static func eventHash(_ event: PersistedCapabilityEvent) throws -> String {
        digest(
            domain: "LocalJournalWriterCapabilityEventV2\0",
            material: try encode(PersistedEventHashMaterial(event))
        )
    }

    static func digest(domain: String, material: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(material)
        return SHA256.hash(data: scoped).map { String(format: "%02x", $0) }.joined()
    }

    static func registryGeneration(
        _ snapshot: PersistedRegistrySnapshot
    ) throws -> JournalWriterRegistrySnapshotGeneration {
        // Immutable event hashes authenticate the complete event payload. The
        // mutable registrations must be included as canonical full values so
        // replacement under the same device identity always stales a ticket.
        let material = RegistryGenerationMaterial(
            registrations: snapshot.registrations.values.sorted {
                $0.deviceIdentityDigest < $1.deviceIdentityDigest
            },
            eventHashes: snapshot.graph.events.keys.sorted(),
            headHashes: snapshot.graph.headHashes.sorted()
        )
        return JournalWriterRegistrySnapshotGeneration(
            rawValue: digest(
                domain: "LocalJournal.WriterRegistry.Generation.v1\0",
                material: try encode(material)
            )
        )
    }

    static func publicStatus(
        _ snapshot: PersistedRegistrySnapshot
    ) throws -> JournalVersionedWriterRegistryStatus {
        guard snapshot.graph.headHashes.count <= 1 else {
            throw RegistryStorageError.divergent
        }
        let registrationStatuses = snapshot.registrations.values
            .map(\.publicStatus)
            .sorted { $0.deviceIdentityDigest < $1.deviceIdentityDigest }
        let state: JournalVersionedWriterActivationRegistryState
        guard let head = snapshot.graph.soleHead else {
            state = .notActivated
            return .available(
                JournalVersionedWriterRegistrySnapshot(
                    registrations: registrationStatuses,
                    activationState: state
                )
            )
        }
        switch head.state {
        case .active:
            state = .activated(head.publicActivationStatus)
        case .revoked:
            guard let revoker = head.revokingDeviceIdentityDigest,
                  let revocationID = head.explicitRevocationID,
                  let revokedAt = head.revokedAt else {
                throw RegistryStorageError.malformed
            }
            state = .revoked(
                JournalVersionedWriterRevocationStatus(
                    activation: head.publicActivationStatus,
                    revokingDeviceIdentityDigest: revoker,
                    explicitRevocationID: revocationID,
                    revokedAt: revokedAt
                )
            )
        }
        return .available(
            JournalVersionedWriterRegistrySnapshot(
                registrations: registrationStatuses,
                activationState: state
            )
        )
    }

    static func resolve(
        snapshot: PersistedRegistrySnapshot,
        currentWriter: JournalWriterDeviceAcknowledgement,
        localRootIdentityDigest: String
    ) -> JournalVersionedWriterPolicyResolution {
        guard snapshot.graph.headHashes.count == 1 else {
            return snapshot.graph.headHashes.isEmpty
                ? .readOnly(.activationRequired)
                : .readOnly(.divergentLineage)
        }
        guard let head = snapshot.graph.soleHead else {
            return .readOnly(.activationRequired)
        }
        guard head.state == .active else {
            return .readOnly(.activationRevoked)
        }
        guard head.minimumProtocolVersion >= .branchSnapshotV4 else {
            // A v3 activation has no authoritative cross-device entry branch
            // history. It remains readable but can never authorize production
            // mutation after the v4 binary is installed.
            return .readOnly(.incompatibleDeviceAcknowledgement)
        }
        let deviceID = currentWriter.deviceIdentityDigest
        guard head.requiredDeviceIdentityDigests.contains(deviceID) else {
            return .readOnly(.currentDeviceNotRequired)
        }
        let approvedByID = Dictionary(
            uniqueKeysWithValues: head.acknowledgements.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        guard let approvedCurrent = approvedByID[deviceID] else {
            return .readOnly(.missingDeviceAcknowledgement)
        }
        if let currentRegistration = snapshot.registrations[deviceID],
           currentRegistration.descriptorRootIdentityDigest == localRootIdentityDigest,
           currentRegistration.descriptorRootIdentityDigest
                != approvedCurrent.descriptorRootIdentityDigest {
            return .readOnly(.acknowledgementChanged)
        }
        guard approvedCurrent.descriptorRootIdentityDigest == localRootIdentityDigest else {
            return .readOnly(.rootBindingMismatch)
        }
        guard currentWriter.appBuild >= head.minimumCompatibleBuild,
              currentWriter.protocolVersion >= head.minimumProtocolVersion else {
            return .readOnly(.incompatibleDeviceAcknowledgement)
        }

        var effectiveAcknowledgements: [JournalWriterDeviceAcknowledgement] = []
        for approved in head.acknowledgements {
            let effective: PersistedWriterAcknowledgement
            if let current = snapshot.registrations[approved.deviceIdentityDigest] {
                guard current.isBuildUpgradeCompatible(with: approved) else {
                    return .readOnly(.acknowledgementChanged)
                }
                effective = current
            } else {
                effective = approved
            }
            effectiveAcknowledgements.append(effective.policyAcknowledgement)
        }

        let activation = JournalVersionedWriterActivation(
            rootIdentityDigest: localRootIdentityDigest,
            minimumCompatibleBuild: head.minimumCompatibleBuild,
            requiredDeviceIdentityDigests: head.requiredDeviceIdentityDigests,
            acknowledgements: effectiveAcknowledgements,
            explicitApprovalID: head.explicitApprovalID,
            approvedAt: head.approvedAt,
            capabilityLineage: head.lineage
        )
        let policy = JournalRepositoryWriterPolicy.activated(activation)
        guard policy.decision(
            expectedRootIdentityDigest: localRootIdentityDigest,
            currentDeviceIdentityDigest: deviceID,
            currentBuild: currentWriter.appBuild
        ) == .enabled else {
            return .readOnly(.incompatibleDeviceAcknowledgement)
        }
        return .activated(activation)
    }

    static func validateWitness(
        snapshot: PersistedRegistrySnapshot,
        witnessStore: any JournalWriterCapabilityWitnessStore,
        requireSingleHead: Bool,
        advancing: Bool = true
    ) throws {
        let previous = try witnessStore.load()
        if let previous {
            guard valid(previous),
                  snapshot.graph.events[previous.headEventHash] != nil else {
                throw RegistryStorageError.rollback
            }
        }
        if snapshot.graph.headHashes.count > 1 {
            if requireSingleHead { throw RegistryStorageError.divergent }
            return
        }
        guard let head = snapshot.graph.soleHead else {
            if previous != nil { throw RegistryStorageError.rollback }
            return
        }
        if let previous {
            guard snapshot.graph.isAncestor(previous.headEventHash, of: head.eventHash),
                  head.generation >= previous.generation,
                  head.minimumCompatibleBuild >= previous.minimumCompatibleBuild,
                  head.minimumProtocolVersion >= previous.minimumProtocolVersion,
                  Set(head.requiredDeviceIdentityDigests)
                    .isSuperset(of: previous.requiredDeviceIdentityDigests) else {
                throw RegistryStorageError.rollback
            }
        }
        let updated = try witness(
            for: head,
            snapshot: snapshot,
            advancing: previous
        )
        if advancing, updated != previous {
            try witnessStore.persist(updated)
        }
    }

    static func witness(
        for event: PersistedCapabilityEvent,
        snapshot: PersistedRegistrySnapshot,
        advancing previous: JournalWriterCapabilityWitness?
    ) throws -> JournalWriterCapabilityWitness {
        let previousByID = Dictionary(
            uniqueKeysWithValues: (previous?.acknowledgementHighWater ?? []).map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        let approvedByID = Dictionary(
            uniqueKeysWithValues: event.acknowledgements.map {
                ($0.deviceIdentityDigest, $0)
            }
        )
        let highWater = try event.requiredDeviceIdentityDigests.map { deviceID in
            guard let acknowledgement = snapshot.registrations[deviceID]
                    ?? approvedByID[deviceID] else {
                throw RegistryStorageError.rollback
            }
            let registrationDigest = try digest(
                domain: "LocalJournalWriterRegistrationWitnessV1\0",
                material: encode(acknowledgement)
            )
            guard let old = previousByID[deviceID] else {
                return JournalWriterCapabilityWitnessAcknowledgement(
                    deviceIdentityDigest: deviceID,
                    appBuild: acknowledgement.appBuild,
                    protocolVersion: acknowledgement.protocolVersion,
                    currentRegistrationDigest: registrationDigest,
                    seenRegistrationDigests: [registrationDigest]
                )
            }
            guard acknowledgement.appBuild >= old.appBuild,
                  acknowledgement.protocolVersion >= old.protocolVersion else {
                throw RegistryStorageError.rollback
            }
            if registrationDigest == old.currentRegistrationDigest {
                return old
            }
            // Returning to any previously observed non-current registration is
            // a replay. An unseen, non-downgrading replacement advances the
            // local high-water and remains unauthorized until reapproval.
            guard !old.seenRegistrationDigests.contains(registrationDigest) else {
                throw RegistryStorageError.rollback
            }
            // Every build or re-registration adds one digest. Running out of
            // room used to fail with `rollback` for good, which left a
            // healthy device read-only until reinstall. The build and
            // protocol high-water above still reject real downgrades, so at
            // the cap keep only the current digest as replay history.
            let history = old.seenRegistrationDigests.count
                < maximumSeenRegistrationDigestsPerWriter
                ? old.seenRegistrationDigests
                : [old.currentRegistrationDigest]
            return JournalWriterCapabilityWitnessAcknowledgement(
                deviceIdentityDigest: deviceID,
                appBuild: acknowledgement.appBuild,
                protocolVersion: acknowledgement.protocolVersion,
                currentRegistrationDigest: registrationDigest,
                seenRegistrationDigests: (history + [registrationDigest]).sorted()
            )
        }
        return JournalWriterCapabilityWitness(
            lineageID: event.lineageID,
            headEventHash: event.eventHash,
            generation: event.generation,
            minimumCompatibleBuild: event.minimumCompatibleBuild,
            minimumProtocolVersion: event.minimumProtocolVersion,
            requiredDeviceIdentityDigests: event.requiredDeviceIdentityDigests,
            acknowledgementHighWater: highWater,
            state: event.state == .active ? .active : .revoked
        )
    }

    static func valid(_ witness: JournalWriterCapabilityWitness) -> Bool {
        witness.schemaVersion == JournalWriterCapabilityWitness.currentSchemaVersion
            && isSHA256(witness.lineageID)
            && isSHA256(witness.headEventHash)
            && witness.generation > 0
            && witness.minimumCompatibleBuild > 0
            && witness.minimumProtocolVersion >= .revisionedPairV3
            && !witness.requiredDeviceIdentityDigests.isEmpty
            && witness.requiredDeviceIdentityDigests
                == witness.requiredDeviceIdentityDigests.sorted()
            && Set(witness.requiredDeviceIdentityDigests).count
                == witness.requiredDeviceIdentityDigests.count
            && witness.requiredDeviceIdentityDigests.allSatisfy(isSHA256)
            && witness.acknowledgementHighWater.map(\.deviceIdentityDigest)
                == witness.requiredDeviceIdentityDigests
            && witness.acknowledgementHighWater.allSatisfy { acknowledgement in
                acknowledgement.appBuild > 0
                    && acknowledgement.protocolVersion >= .revisionedPairV3
                    && isSHA256(acknowledgement.deviceIdentityDigest)
                    && isSHA256(acknowledgement.currentRegistrationDigest)
                    && !acknowledgement.seenRegistrationDigests.isEmpty
                    && acknowledgement.seenRegistrationDigests.count
                        <= maximumSeenRegistrationDigestsPerWriter
                    && acknowledgement.seenRegistrationDigests
                        == acknowledgement.seenRegistrationDigests.sorted()
                    && Set(acknowledgement.seenRegistrationDigests).count
                        == acknowledgement.seenRegistrationDigests.count
                    && acknowledgement.seenRegistrationDigests.allSatisfy(isSHA256)
                    && acknowledgement.seenRegistrationDigests.contains(
                        acknowledgement.currentRegistrationDigest
                    )
            }
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<Value: Decodable>(
        _ data: Data,
        maximumBytes: Int
    ) throws -> Value {
        do {
            guard !data.isEmpty, data.count <= maximumBytes else {
                throw RegistryStorageError.malformed
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Value.self, from: data)
        } catch let error as RegistryStorageError {
            throw error
        } catch {
            throw RegistryStorageError.malformed
        }
    }

    static func isSHA256(_ value: String) -> Bool {
        value.count == 64
            && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }

    static func canonicalDate(_ date: Date) -> Date? {
        guard isFinite(date) else { return nil }
        return Date(
            timeIntervalSince1970: date.timeIntervalSince1970.rounded(.towardZero)
        )
    }

    static func isCanonicalDate(_ date: Date) -> Bool {
        canonicalDate(date) == date
    }

    static func readOnlyReason(for error: Error) -> JournalVersionedWriterReadOnlyReason {
        if let failure = error as? JournalCanonicalAccessFailure {
            switch failure.reason {
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .permissionDenied: return .permissionDenied
            case .cancelled: return .cancelled
            case .staleRoot: return .rootIdentityChanged
            }
        }
        if let failure = error as? RegistryStorageError {
            switch failure {
            case .malformed: return .malformedRegistry
            case .unsafe: return .unsafeRegistry
            case .incomplete: return .lineageIncomplete
            case .divergent: return .divergentLineage
            case .rollback: return .rollbackDetected
            }
        }
        if let failure = error as? JournalVersionedWriterRegistryError,
           failure == .rollbackDetected {
            return .rollbackDetected
        }
        if let failure = error as? JournalFileSystemError {
            switch failure {
            case .rootUnavailable, .rootIdentityChanged:
                return .rootIdentityChanged
            case .unsafeAncestor, .unsafeLinkCount, .unexpectedItem:
                return .unsafeRegistry
            case .posix(_, _, let code) where code == EACCES || code == EPERM:
                return .permissionDenied
            default:
                return .temporarilyUnavailable
            }
        }
        if error is CancellationError { return .cancelled }
        return .temporarilyUnavailable
    }

    static func publicError(for error: Error) -> JournalVersionedWriterRegistryError {
        if let error = error as? JournalVersionedWriterRegistryError { return error }
        switch readOnlyReason(for: error) {
        case .rootIdentityChanged: return .rootIdentityChanged
        case .permissionDenied: return .permissionDenied
        case .cancelled: return .cancelled
        case .rollbackDetected: return .rollbackDetected
        case .divergentLineage: return .lineageNeedsMerge
        case .malformedRegistry, .unsafeRegistry, .lineageIncomplete:
            return .unsafeOrMalformedRegistry
        default:
            return .temporarilyUnavailable
        }
    }
}
