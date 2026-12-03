import CloudKit
import CryptoKit
import Foundation

import LocalJournalCloudKit
public enum CloudKitDevelopmentAuditCommandServiceCompositionError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    case authorizationMismatch
    case invocationMismatch
    case invalidFixtureManifest
    case invalidRecoveryState
    case receiptStoreFailure
    case receiptPersistenceNotConfirmed
    case transportOperationFailed
    case unexpectedTransportEvidence
    case partialOrUnknownDeletion

    public var description: String {
        let category: String
        switch self {
        case .authorizationMismatch:
            category = "authorization-mismatch"
        case .invocationMismatch:
            category = "invocation-mismatch"
        case .invalidFixtureManifest:
            category = "invalid-fixture-manifest"
        case .invalidRecoveryState:
            category = "invalid-recovery-state"
        case .receiptStoreFailure:
            category = "receipt-store-failure"
        case .receiptPersistenceNotConfirmed:
            category = "receipt-persistence-unconfirmed"
        case .transportOperationFailed:
            category = "transport-operation-failed"
        case .unexpectedTransportEvidence:
            category = "unexpected-transport-evidence"
        case .partialOrUnknownDeletion:
            category = "partial-or-unknown-deletion"
        }
        return "CloudKitDevelopmentAuditCommandServiceCompositionError(\(category))"
    }

    public var debugDescription: String { description }
}

/// Content-free, deterministic metadata for one fresh audit-only record.
/// The SDK transport creates a new CKRecord and injects the synthetic owner
/// field itself; no journal payload is accepted at this boundary.
public struct CloudKitDevelopmentAuditFixedRunFixture:
    Equatable,
    Comparable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public let recordName: String
    public let recordType: String
    public let syntheticOwnerMarker: String

    public init(
        recordName: String,
        recordType: String,
        syntheticOwnerMarker: String
    ) {
        self.recordName = recordName
        self.recordType = recordType
        self.syntheticOwnerMarker = syntheticOwnerMarker
    }

    public static func < (
        lhs: CloudKitDevelopmentAuditFixedRunFixture,
        rhs: CloudKitDevelopmentAuditFixedRunFixture
    ) -> Bool {
        if lhs.recordName != rhs.recordName {
            return lhs.recordName < rhs.recordName
        }
        if lhs.recordType != rhs.recordType {
            return lhs.recordType < rhs.recordType
        }
        return lhs.syntheticOwnerMarker < rhs.syntheticOwnerMarker
    }

    public var description: String {
        "CloudKitDevelopmentAuditFixedRunFixture(redacted)"
    }

    public var debugDescription: String { description }
}

/// Exact-scope dependency seam for command orchestration. It deliberately has
/// no query, zone enumeration, broad delete, container, or database API.
public protocol CloudKitDevelopmentAuditCommandTransport: Sendable {
    func createTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence

    func observeTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation

    func deleteTemporaryZone(named zoneName: String) async throws

    func saveFixedRunOwnedRecord(
        _ fixture: CloudKitDevelopmentAuditFixedRunFixture,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordObservation

    func observeFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation]

    func deleteFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome
}

/// Makes the already-guarded SDK exact-ID implementation the live transport.
/// Its backend owns the only CKDatabase; this extension constructs no
/// container and exposes no additional CloudKit operation.
extension CloudKitDevelopmentAuditSDKZoneService:
    CloudKitDevelopmentAuditCommandTransport
{
    public func createTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditCreatedZoneEvidence {
        try await createZone(named: zoneName)
    }

    public func observeTemporaryZone(
        named zoneName: String
    ) async throws -> CloudKitDevelopmentAuditZoneObservation {
        try await fetchZone(named: zoneName)
    }

    public func deleteTemporaryZone(named zoneName: String) async throws {
        try await deleteZone(named: zoneName)
    }

    public func saveFixedRunOwnedRecord(
        _ fixture: CloudKitDevelopmentAuditFixedRunFixture,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordObservation {
        let zoneID = CKRecordZone.ID(
            zoneName: zoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let record = CKRecord(
            recordType: fixture.recordType,
            recordID: CKRecord.ID(
                recordName: fixture.recordName,
                zoneID: zoneID
            )
        )
        return try await saveRunOwnedFixedRecord(record, inZone: zoneName)
    }

    public func observeFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        try await fetchRecords(named: recordNames, inZone: zoneName)
    }

    public func deleteFixedRunRecords(
        named recordNames: [String],
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditRecordDeletionOutcome {
        try await deleteRecords(named: recordNames, inZone: zoneName)
    }
}

/// Concrete Phase 6 command service. Every external mutation is preceded by a
/// durable intent in the supplied device-local FileReceiptStore, and every
/// state advance follows an exact read-back plus durable ownership evidence.
public struct CloudKitDevelopmentAuditCommandServiceComposition:
    CloudKitDevelopmentAuditCommandService,
    Sendable
{
    private static let receiptLifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let maximumIdentityByteCount = 512

    private let authorization: CloudKitDevelopmentAuditAuthorization
    private let receiptStore: CloudKitDevelopmentAuditFileReceiptStore
    private let transport: any CloudKitDevelopmentAuditCommandTransport
    private let now: Date

    public init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        receiptStore: CloudKitDevelopmentAuditFileReceiptStore,
        transport: any CloudKitDevelopmentAuditCommandTransport,
        now: Date
    ) {
        self.authorization = authorization
        self.receiptStore = receiptStore
        self.transport = transport
        self.now = now
    }

    public static func fixedRunFixtures(
        authorization: CloudKitDevelopmentAuditAuthorization,
        fixtureManifestDigest: String
    ) throws -> [CloudKitDevelopmentAuditFixedRunFixture] {
        try validateAuthorization(authorization, requiresFixedLane: true)
        guard isLowercaseSHA256(fixtureManifestDigest) else {
            throw CloudKitDevelopmentAuditCommandServiceCompositionError
                .invalidFixtureManifest
        }

        let recordTypes: [String]
        do {
            recordTypes = [
                try CloudKitRecordCodec.recordType(for: .operationRoot),
                try CloudKitRecordCodec.recordType(for: .eventEnvelope),
            ]
        } catch {
            throw CloudKitDevelopmentAuditCommandServiceCompositionError
                .unexpectedTransportEvidence
        }
        let fixtures = recordTypes.map { recordType in
            CloudKitDevelopmentAuditFixedRunFixture(
                recordName: fixedRecordName(
                    authorization: authorization,
                    fixtureManifestDigest: fixtureManifestDigest,
                    recordType: recordType
                ),
                recordType: recordType,
                syntheticOwnerMarker: authorization.taskOwnershipMarker
            )
        }.sorted()
        guard !fixtures.isEmpty,
              Set(fixtures.map(\.recordName)).count == fixtures.count,
              fixtures.allSatisfy({
                  $0.recordName
                    != CloudKitDevelopmentAuditZoneCoordinator
                        .fixedNamespaceRecordName
                      && $0.recordType
                        != CloudKitDevelopmentAuditZoneCoordinator
                            .fixedNamespaceRecordName
              }) else {
            throw CloudKitDevelopmentAuditCommandServiceCompositionError
                .unexpectedTransportEvidence
        }
        return fixtures
    }

    public func perform(
        invocation: CloudKitDevelopmentAuditCommandInvocation
    ) async throws -> CloudKitDevelopmentAuditCommandCompletion {
        try Self.validateInvocation(
            invocation,
            expectedAuthorization: authorization
        )
        let fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
        if authorization.isPerRunZone {
            fixtures = []
        } else {
            fixtures = try Self.fixedRunFixtures(
                authorization: authorization,
                fixtureManifestDigest: invocation.fixtureManifestDigest
            )
        }
        let recordNames = fixtures.map(\.recordName)
        let inventory = try await loadAndValidateInventory(
            invocation: invocation,
            recordNames: recordNames
        )

        if authorization.isPerRunZone {
            switch invocation.action {
            case .macLaunch:
                try await performTemporaryLaunch(
                    invocation: invocation,
                    inventory: inventory,
                    createsIfAbsent: true
                )
            case .iPhoneLaunch:
                try await performTemporaryLaunch(
                    invocation: invocation,
                    inventory: inventory,
                    createsIfAbsent: false
                )
            case .cleanup:
                try await performTemporaryCleanup(
                    invocation: invocation,
                    inventory: inventory
                )
            case .postCleanup:
                try await performTemporaryIndependentVerification(
                    invocation: invocation,
                    inventory: inventory
                )
            }
        } else {
            switch invocation.action {
            case .macLaunch:
                try await performFixedLaunch(
                    invocation: invocation,
                    inventory: inventory,
                    fixtures: fixtures,
                    createsIfAbsent: true
                )
            case .iPhoneLaunch:
                try await performFixedLaunch(
                    invocation: invocation,
                    inventory: inventory,
                    fixtures: fixtures,
                    createsIfAbsent: false
                )
            case .cleanup:
                try await performFixedCleanup(
                    invocation: invocation,
                    inventory: inventory,
                    fixtures: fixtures
                )
            case .postCleanup:
                try await performFixedIndependentVerification(
                    invocation: invocation,
                    inventory: inventory,
                    fixtures: fixtures
                )
            }
        }
        return Self.expectedCompletion(for: invocation)
    }

    private func performTemporaryLaunch(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?,
        createsIfAbsent: Bool
    ) async throws {
        let current = try await prepareMutationIntentIfNeeded(
            inventory: inventory,
            invocation: invocation,
            recordNames: []
        )
        if current.state == .mutationServerConfirmed {
            let observation = try await observeTemporaryZone()
            let marker = try requireTemporaryPresent(observation)
            try await requireDurableZoneReceipt(serverIdentifier: marker)
            return
        }
        guard current.state == .mutationIntentPersisted else {
            throw CompositionError.invalidRecoveryState
        }

        let first = try await observeTemporaryZone()
        let marker: String
        switch first {
        case .present:
            marker = try requireTemporaryPresent(first)
        case .absent(let zoneName):
            guard zoneName == authorization.zoneName, createsIfAbsent else {
                throw CompositionError.unexpectedTransportEvidence
            }
            let created: CloudKitDevelopmentAuditCreatedZoneEvidence
            do {
                created = try await transport.createTemporaryZone(
                    named: authorization.zoneName
                )
            } catch {
                throw CompositionError.transportOperationFailed
            }
            let expectedMarker = Self.expectedTemporaryMarker(
                authorization: authorization
            )
            guard created.zoneName == authorization.zoneName,
                  created.serverCreationIdentifier == expectedMarker else {
                throw CompositionError.unexpectedTransportEvidence
            }
            marker = try requireTemporaryPresent(
                try await observeTemporaryZone()
            )
        }
        try await persistZoneReceipt(serverIdentifier: marker)
        try await markMutationConfirmed(
            invocation: invocation,
            recordNames: [],
            confirmation: .temporaryZoneOwnershipMarkerRefetched
        )
    }

    private func performTemporaryCleanup(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?
    ) async throws {
        var current = try requireExistingInventory(inventory)
        if current.state == .mutationServerConfirmed {
            current = try await persistCleanupIntent(
                invocation: invocation,
                recordNames: []
            )
        }
        if current.state == .cleanupCompleted {
            try requireTemporaryAbsent(try await observeTemporaryZone())
            return
        }
        guard current.state == .cleanupIntentPersisted else {
            throw CompositionError.invalidRecoveryState
        }

        let before = try await observeTemporaryZone()
        switch before {
        case .present:
            let marker = try requireTemporaryPresent(before)
            try await requireDurableZoneReceipt(serverIdentifier: marker)
            do {
                try await transport.deleteTemporaryZone(
                    named: authorization.zoneName
                )
            } catch {
                let recovery = try await observeTemporaryZone()
                guard case .absent = recovery else {
                    throw CompositionError.transportOperationFailed
                }
            }
        case .absent:
            try requireTemporaryAbsent(before)
        }
        try requireTemporaryAbsent(try await observeTemporaryZone())
        try await markCleanupCompleted(
            invocation: invocation,
            recordNames: [],
            confirmation: .temporaryZoneAbsenceRefetched
        )
    }

    private func performTemporaryIndependentVerification(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?
    ) async throws {
        var current = try requireExistingInventory(inventory)
        if current.state == .mutationServerConfirmed {
            current = try await persistCleanupIntent(
                invocation: invocation,
                recordNames: []
            )
        }
        if current.state == .cleanupIntentPersisted {
            try requireTemporaryAbsent(try await observeTemporaryZone())
            current = try await markCleanupCompleted(
                invocation: invocation,
                recordNames: [],
                confirmation: .temporaryZoneAbsenceRefetched
            )
        }
        if current.state == .cleanupCompleted {
            try requireTemporaryAbsent(try await observeTemporaryZone())
            _ = try await markCleanupIndependentlyVerified(
                invocation: invocation,
                recordNames: [],
                confirmation: .temporaryZoneAbsenceRefetched
            )
            return
        }
        if current.state == .cleanupIndependentlyVerified {
            try requireTemporaryAbsent(try await observeTemporaryZone())
            return
        }
        throw CompositionError.invalidRecoveryState
    }

    private func performFixedLaunch(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?,
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture],
        createsIfAbsent: Bool
    ) async throws {
        let names = fixtures.map(\.recordName)
        let current = try await prepareMutationIntentIfNeeded(
            inventory: inventory,
            invocation: invocation,
            recordNames: names
        )
        if current.state == .mutationServerConfirmed {
            let observations = try await observeFixedRecords(names)
            try requireFixedPresence(observations, fixtures: fixtures)
            try await requireDurableRecordReceipts(fixtures: fixtures)
            return
        }
        guard current.state == .mutationIntentPersisted else {
            throw CompositionError.invalidRecoveryState
        }

        let initial = try await observeFixedRecords(names)
        let initialInventory = try classifyFixedObservations(
            initial,
            fixtures: fixtures
        )
        guard createsIfAbsent || initialInventory.absentFixtures.isEmpty else {
            throw CompositionError.unexpectedTransportEvidence
        }
        for fixture in initialInventory.presentFixtures {
            try await persistRecordReceipts(fixtures: [fixture])
        }
        for fixture in initialInventory.absentFixtures {
            let saved: CloudKitDevelopmentAuditRecordObservation
            do {
                saved = try await transport.saveFixedRunOwnedRecord(
                    fixture,
                    inZone: authorization.zoneName
                )
            } catch {
                let recovery = try await observeFixedRecords([
                    fixture.recordName
                ])
                let recoveredInventory = try classifyFixedObservations(
                    recovery,
                    fixtures: [fixture]
                )
                guard recoveredInventory.absentFixtures.isEmpty else {
                    throw CompositionError.transportOperationFailed
                }
                try await persistRecordReceipts(fixtures: [fixture])
                continue
            }
            try requireExactPresentObservation(
                saved,
                fixture: fixture
            )
            try requireFixedPresence(
                try await observeFixedRecords([fixture.recordName]),
                fixtures: [fixture]
            )
            try await persistRecordReceipts(fixtures: [fixture])
        }
        let refetched = try await observeFixedRecords(names)
        try requireFixedPresence(refetched, fixtures: fixtures)
        try await persistRecordReceipts(fixtures: fixtures)
        try await markMutationConfirmed(
            invocation: invocation,
            recordNames: names,
            confirmation: .fixedRunRecordSetRefetched
        )
    }

    private func performFixedCleanup(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?,
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) async throws {
        let names = fixtures.map(\.recordName)
        var current = try requireExistingInventory(inventory)
        if current.state == .mutationServerConfirmed {
            current = try await persistCleanupIntent(
                invocation: invocation,
                recordNames: names
            )
        }
        if current.state == .cleanupCompleted {
            try requireFixedAbsence(
                try await observeFixedRecords(names),
                fixtures: fixtures
            )
            return
        }
        guard current.state == .cleanupIntentPersisted else {
            throw CompositionError.invalidRecoveryState
        }

        let before = try await observeFixedRecords(names)
        let beforeInventory = try classifyFixedObservations(
            before,
            fixtures: fixtures
        )
        let presentFixtures = beforeInventory.presentFixtures
        if !presentFixtures.isEmpty {
            let requestedNames = presentFixtures.map(\.recordName)
            try await requireDurableRecordReceipts(
                fixtures: presentFixtures
            )
            let outcome: CloudKitDevelopmentAuditRecordDeletionOutcome
            do {
                outcome = try await transport.deleteFixedRunRecords(
                    named: requestedNames,
                    inZone: authorization.zoneName
                )
            } catch {
                let recovery = try await observeFixedRecords(requestedNames)
                let recoveryInventory = try classifyFixedObservations(
                    recovery,
                    fixtures: presentFixtures
                )
                guard recoveryInventory.presentFixtures.isEmpty else {
                    throw CompositionError.transportOperationFailed
                }
                try requireFixedAbsence(
                    try await observeFixedRecords(names),
                    fixtures: fixtures
                )
                try await markFixedCleanupCompleted(
                    invocation: invocation,
                    names: names
                )
                return
            }
            let after = try await observeFixedRecords(requestedNames)
            let afterInventory = try classifyFixedObservations(
                after,
                fixtures: presentFixtures
            )
            let exactOutcome = outcome.zoneName == authorization.zoneName
                && outcome.requestedRecordNames == requestedNames
                && outcome.deletedRecordNames == requestedNames
                && outcome.failedRecordNames.isEmpty
                && outcome.unknownRecordNames.isEmpty
            guard afterInventory.presentFixtures.isEmpty else {
                throw CompositionError.partialOrUnknownDeletion
            }
            guard exactOutcome else {
                throw CompositionError.partialOrUnknownDeletion
            }
        }
        try requireFixedAbsence(
            try await observeFixedRecords(names),
            fixtures: fixtures
        )
        try await markFixedCleanupCompleted(
            invocation: invocation,
            names: names
        )
    }

    private func performFixedIndependentVerification(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        inventory: CloudKitDevelopmentAuditRecoveryInventory?,
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) async throws {
        let names = fixtures.map(\.recordName)
        var current = try requireExistingInventory(inventory)
        if current.state == .mutationServerConfirmed {
            current = try await persistCleanupIntent(
                invocation: invocation,
                recordNames: names
            )
        }
        if current.state == .cleanupIntentPersisted {
            try requireFixedAbsence(
                try await observeFixedRecords(names),
                fixtures: fixtures
            )
            current = try await markCleanupCompleted(
                invocation: invocation,
                recordNames: names,
                confirmation:
                    .fixedRunRecordsAbsentNamespacePreserved
            )
        }
        if current.state == .cleanupCompleted {
            try requireFixedAbsence(
                try await observeFixedRecords(names),
                fixtures: fixtures
            )
            _ = try await markCleanupIndependentlyVerified(
                invocation: invocation,
                recordNames: names,
                confirmation:
                    .fixedRunRecordsAbsentNamespacePreserved
            )
            return
        }
        if current.state == .cleanupIndependentlyVerified {
            try requireFixedAbsence(
                try await observeFixedRecords(names),
                fixtures: fixtures
            )
            return
        }
        throw CompositionError.invalidRecoveryState
    }

    private func prepareMutationIntentIfNeeded(
        inventory: CloudKitDevelopmentAuditRecoveryInventory?,
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String]
    ) async throws -> CloudKitDevelopmentAuditRecoveryInventory {
        if let inventory {
            guard inventory.state == .mutationIntentPersisted
                    || inventory.state == .mutationServerConfirmed else {
                throw CompositionError.invalidRecoveryState
            }
            return inventory
        }
        do {
            return try await receiptStore.persistPreMutationIntent(
                fixtureManifestDigest: invocation.fixtureManifestDigest,
                recordNames: recordNames
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
    }

    private func persistCleanupIntent(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String]
    ) async throws -> CloudKitDevelopmentAuditRecoveryInventory {
        do {
            return try await receiptStore.persistCleanupIntent(
                fixtureManifestDigest: invocation.fixtureManifestDigest,
                recordNames: recordNames
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
    }

    private func markMutationConfirmed(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String],
        confirmation: CloudKitDevelopmentAuditServerConfirmation
    ) async throws {
        do {
            _ = try await receiptStore.markMutationServerConfirmed(
                fixtureManifestDigest: invocation.fixtureManifestDigest,
                recordNames: recordNames,
                serverConfirmation: confirmation
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
    }

    @discardableResult
    private func markCleanupCompleted(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String],
        confirmation: CloudKitDevelopmentAuditServerConfirmation
    ) async throws -> CloudKitDevelopmentAuditRecoveryInventory {
        do {
            return try await receiptStore.markCleanupAbsentCompleted(
                fixtureManifestDigest: invocation.fixtureManifestDigest,
                recordNames: recordNames,
                serverConfirmation: confirmation
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
    }

    @discardableResult
    private func markCleanupIndependentlyVerified(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String],
        confirmation: CloudKitDevelopmentAuditServerConfirmation
    ) async throws -> CloudKitDevelopmentAuditRecoveryInventory {
        do {
            return try await receiptStore
                .markCleanupAbsentIndependentlyVerified(
                    fixtureManifestDigest:
                        invocation.fixtureManifestDigest,
                    recordNames: recordNames,
                    serverConfirmation: confirmation
                )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
    }

    private func markFixedCleanupCompleted(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        names: [String]
    ) async throws {
        _ = try await markCleanupCompleted(
            invocation: invocation,
            recordNames: names,
            confirmation: .fixedRunRecordsAbsentNamespacePreserved
        )
    }

    private func persistZoneReceipt(serverIdentifier: String) async throws {
        let receipt = zoneReceipt(serverIdentifier: serverIdentifier)
        let existing: [CloudKitDevelopmentAuditZoneOwnershipReceipt]
        do {
            existing = try await receiptStore.zoneOwnershipReceipts(
                zoneName: authorization.zoneName
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
        if existing.isEmpty {
            do {
                try await receiptStore.persistZoneOwnershipReceipt(receipt)
            } catch {
                throw CompositionError.receiptStoreFailure
            }
        } else {
            guard existing.count == 1,
                  validateZoneReceipt(
                    existing[0],
                    serverIdentifier: serverIdentifier
                  ) else {
                throw CompositionError.receiptPersistenceNotConfirmed
            }
        }
        try await requireDurableZoneReceipt(serverIdentifier: serverIdentifier)
    }

    private func requireDurableZoneReceipt(
        serverIdentifier: String
    ) async throws {
        let receipts: [CloudKitDevelopmentAuditZoneOwnershipReceipt]
        do {
            receipts = try await receiptStore.zoneOwnershipReceipts(
                zoneName: authorization.zoneName
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
        guard receipts.count == 1,
              validateZoneReceipt(
                receipts[0],
                serverIdentifier: serverIdentifier
              ) else {
            throw CompositionError.receiptPersistenceNotConfirmed
        }
    }

    private func persistRecordReceipts(
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) async throws {
        let receipts = fixtures.map {
            recordReceipt(fixture: $0)
        }
        let names = fixtures.map(\.recordName)
        let existing: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
        do {
            existing = try await receiptStore.recordOwnershipReceipts(
                zoneName: authorization.zoneName,
                recordNames: names
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
        let expected = Dictionary(
            uniqueKeysWithValues: fixtures.map {
                ($0.recordName, $0)
            }
        )
        guard Set(existing.map(\.recordName)).count == existing.count,
              existing.allSatisfy({ receipt in
                  guard let fixture = expected[receipt.recordName] else {
                      return false
                  }
                  return validateRecordReceipt(
                      receipt,
                      fixture: fixture
                  )
              }) else {
            throw CompositionError.receiptPersistenceNotConfirmed
        }
        let existingNames = Set(existing.map(\.recordName))
        let missingReceipts = receipts.filter {
            !existingNames.contains($0.recordName)
        }
        if !missingReceipts.isEmpty {
            do {
                try await receiptStore.persistRecordOwnershipReceipts(
                    missingReceipts
                )
            } catch {
                throw CompositionError.receiptStoreFailure
            }
        }
        try await requireDurableRecordReceipts(fixtures: fixtures)
    }

    private func requireDurableRecordReceipts(
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) async throws {
        let names = fixtures.map(\.recordName)
        let receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
        do {
            receipts = try await receiptStore.recordOwnershipReceipts(
                zoneName: authorization.zoneName,
                recordNames: names
            )
        } catch {
            throw CompositionError.receiptStoreFailure
        }
        let expected = Dictionary(uniqueKeysWithValues: fixtures.map {
            ($0.recordName, $0)
        })
        guard receipts.count == fixtures.count,
              Set(receipts.map(\.recordName)) == Set(names),
              receipts.allSatisfy({ receipt in
                  guard let fixture = expected[receipt.recordName] else {
                      return false
                  }
                  return validateRecordReceipt(receipt, fixture: fixture)
              }) else {
            throw CompositionError.receiptPersistenceNotConfirmed
        }
    }

    private func observeTemporaryZone()
        async throws -> CloudKitDevelopmentAuditZoneObservation
    {
        do {
            return try await transport.observeTemporaryZone(
                named: authorization.zoneName
            )
        } catch {
            throw CompositionError.transportOperationFailed
        }
    }

    private func observeFixedRecords(
        _ names: [String]
    ) async throws -> [CloudKitDevelopmentAuditRecordObservation] {
        do {
            return try await transport.observeFixedRunRecords(
                named: names,
                inZone: authorization.zoneName
            )
        } catch {
            throw CompositionError.transportOperationFailed
        }
    }

    private func requireTemporaryPresent(
        _ observation: CloudKitDevelopmentAuditZoneObservation
    ) throws -> String {
        guard case .present(
            let zoneName,
            let serverIdentifier
        ) = observation,
              zoneName == authorization.zoneName,
              serverIdentifier == Self.expectedTemporaryMarker(
                authorization: authorization
              ) else {
            throw CompositionError.unexpectedTransportEvidence
        }
        return serverIdentifier
    }

    private func requireTemporaryAbsent(
        _ observation: CloudKitDevelopmentAuditZoneObservation
    ) throws {
        guard case .absent(let zoneName) = observation,
              zoneName == authorization.zoneName else {
            throw CompositionError.unexpectedTransportEvidence
        }
    }

    private func requireFixedPresence(
        _ observations: [CloudKitDevelopmentAuditRecordObservation],
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) throws {
        let inventory = try classifyFixedObservations(
            observations,
            fixtures: fixtures
        )
        guard inventory.presentFixtures.count == fixtures.count,
              inventory.absentFixtures.isEmpty else {
            throw CompositionError.unexpectedTransportEvidence
        }
    }

    private func requireFixedAbsence(
        _ observations: [CloudKitDevelopmentAuditRecordObservation],
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) throws {
        let inventory = try classifyFixedObservations(
            observations,
            fixtures: fixtures
        )
        guard inventory.presentFixtures.isEmpty,
              inventory.absentFixtures.count == fixtures.count else {
            throw CompositionError.unexpectedTransportEvidence
        }
    }

    private func classifyFixedObservations(
        _ observations: [CloudKitDevelopmentAuditRecordObservation],
        fixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    ) throws -> FixedObservationInventory {
        guard observations.count == fixtures.count else {
            throw CompositionError.unexpectedTransportEvidence
        }
        let expected = Dictionary(uniqueKeysWithValues: fixtures.map {
            ($0.recordName, $0)
        })
        var names = Set<String>()
        var presentNames = Set<String>()
        var absentNames = Set<String>()
        for observation in observations {
            switch observation {
            case .present(let fetched):
                guard let fixture = expected[fetched.recordName],
                      names.insert(fetched.recordName).inserted else {
                    throw CompositionError.unexpectedTransportEvidence
                }
                try requireExactPresentObservation(
                    observation,
                    fixture: fixture
                )
                presentNames.insert(fetched.recordName)
            case .absent(let zoneName, let recordName):
                guard zoneName == authorization.zoneName,
                      expected[recordName] != nil,
                      recordName
                        != CloudKitDevelopmentAuditZoneCoordinator
                            .fixedNamespaceRecordName,
                      names.insert(recordName).inserted else {
                    throw CompositionError.unexpectedTransportEvidence
                }
                absentNames.insert(recordName)
            }
        }
        guard names == Set(expected.keys) else {
            throw CompositionError.unexpectedTransportEvidence
        }
        return FixedObservationInventory(
            presentFixtures: fixtures.filter {
                presentNames.contains($0.recordName)
            },
            absentFixtures: fixtures.filter {
                absentNames.contains($0.recordName)
            }
        )
    }

    private func requireExactPresentObservation(
        _ observation: CloudKitDevelopmentAuditRecordObservation,
        fixture: CloudKitDevelopmentAuditFixedRunFixture
    ) throws {
        guard case .present(let fetched) = observation,
              fetched.zoneName == authorization.zoneName,
              fetched.recordName == fixture.recordName,
              fetched.recordType == fixture.recordType,
              fetched.syntheticOwnerMarker == fixture.syntheticOwnerMarker,
              fetched.syntheticOwnerMarker
                == authorization.taskOwnershipMarker,
              fetched.recordName
                != CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName,
              fetched.recordType
                != CloudKitDevelopmentAuditZoneCoordinator
                    .fixedNamespaceRecordName else {
            throw CompositionError.unexpectedTransportEvidence
        }
    }

    private func loadAndValidateInventory(
        invocation: CloudKitDevelopmentAuditCommandInvocation,
        recordNames: [String]
    ) async throws -> CloudKitDevelopmentAuditRecoveryInventory? {
        let inventory: CloudKitDevelopmentAuditRecoveryInventory?
        do {
            inventory = try await receiptStore.recoveryInventory()
        } catch {
            throw CompositionError.receiptStoreFailure
        }
        guard let inventory else { return nil }
        let expectedKind: CloudKitDevelopmentAuditReceiptMutationKind =
            authorization.isPerRunZone
                ? .temporaryZoneCreate
                : .fixedRunRecordSave
        guard inventory.containerIdentifier
                == authorization.containerIdentifier,
              inventory.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue,
              inventory.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
              inventory.accountAlias == authorization.accountAlias,
              inventory.teamIdentifier == authorization.teamIdentifier,
              inventory.deviceIdentifier == authorization.deviceIdentifier,
              inventory.runID == authorization.runID,
              inventory.zoneName == authorization.zoneName,
              inventory.taskOwnershipMarker
                == authorization.taskOwnershipMarker,
              inventory.fixtureManifestDigest
                == invocation.fixtureManifestDigest,
              inventory.mutationKind == expectedKind,
              inventory.recordNames == recordNames.sorted() else {
            throw CompositionError.invalidRecoveryState
        }
        return inventory
    }

    private func requireExistingInventory(
        _ inventory: CloudKitDevelopmentAuditRecoveryInventory?
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        guard let inventory else {
            throw CompositionError.invalidRecoveryState
        }
        return inventory
    }

    private func zoneReceipt(
        serverIdentifier: String
    ) -> CloudKitDevelopmentAuditZoneOwnershipReceipt {
        .init(
            containerIdentifier: authorization.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            taskOwnershipMarker: authorization.taskOwnershipMarker,
            serverCreationIdentifier: serverIdentifier,
            createdAt: now,
            expiresAt: now.addingTimeInterval(Self.receiptLifetime)
        )
    }

    private func recordReceipt(
        fixture: CloudKitDevelopmentAuditFixedRunFixture
    ) -> CloudKitDevelopmentAuditRecordOwnershipReceipt {
        .init(
            containerIdentifier: authorization.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            taskOwnershipMarker: authorization.taskOwnershipMarker,
            recordName: fixture.recordName,
            recordType: fixture.recordType,
            createdAt: now,
            expiresAt: now.addingTimeInterval(Self.receiptLifetime)
        )
    }

    private func validateZoneReceipt(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt,
        serverIdentifier: String
    ) -> Bool {
        receipt.containerIdentifier == authorization.containerIdentifier
            && receipt.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue
            && receipt.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue
            && receipt.accountAlias == authorization.accountAlias
            && receipt.teamIdentifier == authorization.teamIdentifier
            && receipt.deviceIdentifier == authorization.deviceIdentifier
            && receipt.runID == authorization.runID
            && receipt.zoneName == authorization.zoneName
            && receipt.taskOwnershipMarker
                == authorization.taskOwnershipMarker
            && receipt.serverCreationIdentifier == serverIdentifier
            && receipt.createdAt <= now
            && now < receipt.expiresAt
    }

    private func validateRecordReceipt(
        _ receipt: CloudKitDevelopmentAuditRecordOwnershipReceipt,
        fixture: CloudKitDevelopmentAuditFixedRunFixture
    ) -> Bool {
        receipt.containerIdentifier == authorization.containerIdentifier
            && receipt.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue
            && receipt.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue
            && receipt.accountAlias == authorization.accountAlias
            && receipt.teamIdentifier == authorization.teamIdentifier
            && receipt.deviceIdentifier == authorization.deviceIdentifier
            && receipt.runID == authorization.runID
            && receipt.zoneName == authorization.zoneName
            && receipt.taskOwnershipMarker
                == authorization.taskOwnershipMarker
            && receipt.recordName == fixture.recordName
            && receipt.recordType == fixture.recordType
            && receipt.createdAt <= now
            && now < receipt.expiresAt
    }

    private static func validateInvocation(
        _ invocation: CloudKitDevelopmentAuditCommandInvocation,
        expectedAuthorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard invocation.authorization == expectedAuthorization else {
            throw CompositionError.authorizationMismatch
        }
        try validateAuthorization(
            expectedAuthorization,
            requiresFixedLane: nil
        )
        let expectedPlatform: CloudKitDevelopmentAuditPlatform
        switch invocation.action {
        case .macLaunch, .cleanup:
            expectedPlatform = .macOS
        case .iPhoneLaunch, .postCleanup:
            expectedPlatform = .iPhone
        }
        let expectedCleanup: CloudKitDevelopmentAuditCleanupMode =
            expectedAuthorization.isPerRunZone
                ? .deleteZone
                : .deleteRecords
        guard invocation.platform == expectedPlatform,
              invocation.cleanupMode == expectedCleanup else {
            throw CompositionError.invocationMismatch
        }
        guard isLowercaseSHA256(invocation.fixtureManifestDigest) else {
            throw CompositionError.invalidFixtureManifest
        }
    }

    private static func validateAuthorization(
        _ authorization: CloudKitDevelopmentAuditAuthorization,
        requiresFixedLane: Bool?
    ) throws {
        if let requiresFixedLane,
           authorization.isPerRunZone == requiresFixedLane {
            throw CompositionError.authorizationMismatch
        }
        let expectedOwner =
            "localjournal.task-owned.\(authorization.runID.uuidString)"
        let expectedZone = authorization.isPerRunZone
            ? "LocalJournalAuditV1-\(authorization.runID.uuidString)"
            : CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName
        guard authorization.containerIdentifier
                == CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
              authorization.taskOwnershipMarker == expectedOwner,
              authorization.zoneName == expectedZone,
              isExactIdentity(authorization.accountAlias),
              isExactIdentity(authorization.teamIdentifier),
              isExactIdentity(authorization.deviceIdentifier) else {
            throw CompositionError.authorizationMismatch
        }
    }

    private static func expectedTemporaryMarker(
        authorization: CloudKitDevelopmentAuditAuthorization
    ) -> String {
        CloudKitDevelopmentAuditSDKZoneService.markerRecordName(
            for: authorization
        )
    }

    private static func fixedRecordName(
        authorization: CloudKitDevelopmentAuditAuthorization,
        fixtureManifestDigest: String,
        recordType: String
    ) -> String {
        let components = [
            authorization.containerIdentifier,
            authorization.accountAlias,
            authorization.teamIdentifier,
            authorization.runID.uuidString,
            authorization.zoneName,
            authorization.taskOwnershipMarker,
            fixtureManifestDigest,
            recordType,
        ]
        var hasher = SHA256()
        for component in components {
            let bytes = Data(component.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) {
                hasher.update(data: Data($0))
            }
            hasher.update(data: bytes)
        }
        let digest = hasher.finalize().map {
            String(format: "%02x", $0)
        }.joined()
        return "LJDAFixed1-\(digest)"
    }

    private static func expectedCompletion(
        for invocation: CloudKitDevelopmentAuditCommandInvocation
    ) -> CloudKitDevelopmentAuditCommandCompletion {
        let confirmation: CloudKitDevelopmentAuditServerConfirmation
        let transition: CloudKitDevelopmentAuditReceiptTransition
        let cleanup: CloudKitDevelopmentAuditCleanupState
        switch (invocation.authorization.isPerRunZone, invocation.action) {
        case (true, .macLaunch):
            confirmation = .temporaryZoneOwnershipMarkerRefetched
            transition = .temporaryZoneOwnershipPersisted
            cleanup = .required
        case (true, .iPhoneLaunch):
            confirmation = .temporaryZoneOwnershipMarkerRefetched
            transition = .temporaryZoneOwnershipObserved
            cleanup = .required
        case (true, .cleanup):
            confirmation = .temporaryZoneAbsenceRefetched
            transition = .temporaryZoneDeletionConfirmed
            cleanup = .confirmed
        case (true, .postCleanup):
            confirmation = .temporaryZoneAbsenceRefetched
            transition = .temporaryZoneDeletionObserved
            cleanup = .independentlyVerified
        case (false, .macLaunch), (false, .iPhoneLaunch):
            confirmation = .fixedRunRecordSetRefetched
            transition = .fixedRecordOwnershipPersisted
            cleanup = .required
        case (false, .cleanup):
            confirmation = .fixedRunRecordsAbsentNamespacePreserved
            transition = .fixedRecordDeletionsConfirmed
            cleanup = .confirmed
        case (false, .postCleanup):
            confirmation = .fixedRunRecordsAbsentNamespacePreserved
            transition = .fixedRecordDeletionsObserved
            cleanup = .independentlyVerified
        }
        return .init(
            invocation: invocation,
            serverConfirmation: confirmation,
            receiptTransition: transition,
            cleanupState: cleanup
        )
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (97...102).contains(byte)
            }
    }

    private static func isExactIdentity(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumIdentityByteCount
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private typealias CompositionError =
    CloudKitDevelopmentAuditCommandServiceCompositionError

private struct FixedObservationInventory {
    let presentFixtures: [CloudKitDevelopmentAuditFixedRunFixture]
    let absentFixtures: [CloudKitDevelopmentAuditFixedRunFixture]
}

