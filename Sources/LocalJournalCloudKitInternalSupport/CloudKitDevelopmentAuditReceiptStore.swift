import LocalJournalCloudKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation

public enum CloudKitDevelopmentAuditReceiptStoreError: Error, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case unsafeRoot
    case rootNotTaskOwned
    case invalidPermissions
    case corruptEnvelope
    case unknownVersion
    case scopeMismatch
    case duplicateReceipt
    case missingReceipt
    case invalidRecordIdentity
    case invalidTransition
    case writeFailedBeforeRename
    case durabilityUnknownAfterRename
    case poisoned

    public var description: String {
        let category: String
        switch self {
        case .unsafeRoot: category = "unsafe-root"
        case .rootNotTaskOwned: category = "root-not-task-owned"
        case .invalidPermissions: category = "invalid-permissions"
        case .corruptEnvelope: category = "corrupt-envelope"
        case .unknownVersion: category = "unknown-version"
        case .scopeMismatch: category = "scope-mismatch"
        case .duplicateReceipt: category = "duplicate-receipt"
        case .missingReceipt: category = "missing-receipt"
        case .invalidRecordIdentity: category = "invalid-record-identity"
        case .invalidTransition: category = "invalid-transition"
        case .writeFailedBeforeRename: category = "write-before-rename"
        case .durabilityUnknownAfterRename:
            category = "durability-unknown-after-rename"
        case .poisoned: category = "poisoned"
        }
        return "CloudKitDevelopmentAuditReceiptStoreError(\(category))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditReceiptMutationKind: String, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case temporaryZoneCreate
    case fixedRunRecordSave

    public var description: String {
        "CloudKitDevelopmentAuditReceiptMutationKind(verified)"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditReceiptRecoveryState: String, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case mutationIntentPersisted
    case mutationServerConfirmed
    case cleanupIntentPersisted
    case cleanupCompleted
    case cleanupIndependentlyVerified

    public var description: String {
        "CloudKitDevelopmentAuditReceiptRecoveryState(verified)"
    }

    public var debugDescription: String { description }
}

/// Content-free durable recovery inventory for one exact Phase 6 run. It is
/// intentionally bound to all external authority coordinates and to the
/// caller's immutable fixture manifest; it contains no journal payload.
public struct CloudKitDevelopmentAuditRecoveryInventory: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let teamIdentifier: String
    public let deviceIdentifier: String
    public let runID: UUID
    public let zoneName: String
    public let taskOwnershipMarker: String
    public let fixtureManifestDigest: String
    public let mutationKind: CloudKitDevelopmentAuditReceiptMutationKind
    public let recordNames: [String]
    public let state: CloudKitDevelopmentAuditReceiptRecoveryState
    public let serverConfirmation: CloudKitDevelopmentAuditServerConfirmation?

    public var description: String {
        "CloudKitDevelopmentAuditRecoveryInventory(state: \(state.rawValue), recordCount: \(recordNames.count))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitDevelopmentAuditReceiptStoreFaultPoint: Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case afterTemporaryFileSyncBeforeRename
    case afterRenameBeforeParentDirectorySync

    public var description: String {
        switch self {
        case .afterTemporaryFileSyncBeforeRename:
            return "CloudKitDevelopmentAuditReceiptStoreFaultPoint.beforeRename"
        case .afterRenameBeforeParentDirectorySync:
            return "CloudKitDevelopmentAuditReceiptStoreFaultPoint.afterRename"
        }
    }

    public var debugDescription: String { description }
}

public typealias CloudKitDevelopmentAuditReceiptStoreFaultInjector = @Sendable (
    CloudKitDevelopmentAuditReceiptStoreFaultPoint
) throws -> Void

/// Task-owned, local-only durable receipt storage for the Phase 6 Development
/// audit. There is deliberately no default root: callers must provide a fresh
/// explicit directory or reopen a directory bearing the exact scoped envelope.
public actor CloudKitDevelopmentAuditFileReceiptStore:
    CloudKitDevelopmentAuditReceiptStore,
    CustomStringConvertible,
    CustomDebugStringConvertible {
    public static let receiptFileName =
        "localjournal-cloudkit-audit-receipts-v1.json"

    private static let temporaryFileName =
        ".localjournal-cloudkit-audit-receipts-v1.tmp"
    private static let envelopeVersion = 1
    private static let maximumEnvelopeByteCount = 8 * 1_024 * 1_024
    private static let fileMode: mode_t = 0o600
    private static let directoryMode: mode_t = 0o700

    private let rootURL: URL
    private let authorization: CloudKitDevelopmentAuditAuthorization
    private let faultInjector:
        CloudKitDevelopmentAuditReceiptStoreFaultInjector?
    private var envelope: DiskEnvelope
    private var isPoisoned = false

    public nonisolated var description: String {
        "CloudKitDevelopmentAuditFileReceiptStore(redacted)"
    }

    public nonisolated var debugDescription: String { description }

    public init(
        rootURL: URL,
        authorization: CloudKitDevelopmentAuditAuthorization,
        faultInjector: CloudKitDevelopmentAuditReceiptStoreFaultInjector? = nil
    ) throws {
        try Self.validateAuthorization(authorization)
        try Self.validateRootURL(rootURL, authorization: authorization)
        self.rootURL = rootURL
        self.authorization = authorization
        self.faultInjector = faultInjector
        self.envelope = try Self.openOrCreateEnvelope(
            rootURL: rootURL,
            authorization: authorization,
            faultInjector: faultInjector
        )
    }

    /// Persists the external mutation intent before a caller constructs or
    /// invokes a live CloudKit mutation. Replaying the exact pending intent is
    /// idempotent; any changed manifest or record set fails closed.
    @discardableResult
    public func persistPreMutationIntent(
        fixtureManifestDigest: String,
        recordNames: [String]
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        try requireUsable()
        let binding = try normalizedBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: recordNames
        )
        if let existing = envelope.runLedger {
            try Self.require(
                existing,
                matches: binding,
                state: .mutationIntentPersisted
            )
            return try recoveryInventoryValue(existing)
        }

        var candidate = envelope
        candidate.runLedger = DiskRunLedger(
            fixtureManifestDigest: binding.fixtureManifestDigest,
            mutationKind: binding.mutationKind,
            recordNames: binding.recordNames,
            state: .mutationIntentPersisted,
            serverConfirmation: nil
        )
        try commit(candidate)
        return try recoveryInventoryValue(candidate.runLedger!)
    }

    /// Advances only after the exact server-owned fixture has been refetched
    /// and its ownership receipt is already durable in this same envelope.
    @discardableResult
    public func markMutationServerConfirmed(
        fixtureManifestDigest: String,
        recordNames: [String],
        serverConfirmation: CloudKitDevelopmentAuditServerConfirmation
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        try requireUsable()
        let binding = try normalizedBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: recordNames
        )
        guard let ledger = envelope.runLedger else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        if ledger.state
            == CloudKitDevelopmentAuditReceiptRecoveryState
                .mutationServerConfirmed.rawValue {
            try Self.require(
                ledger,
                matches: binding,
                state: .mutationServerConfirmed
            )
            try requireOwnershipReceipts(
                for: binding,
                deletionConfirmed: false
            )
            guard Self.isMutationConfirmation(
                serverConfirmation,
                for: binding.mutationKind
            ), try Self.serverConfirmationValue(ledger.serverConfirmation)
                == serverConfirmation else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            return try recoveryInventoryValue(ledger)
        }
        try Self.require(
            ledger,
            matches: binding,
            state: .mutationIntentPersisted
        )
        try requireOwnershipReceipts(
            for: binding,
            deletionConfirmed: false
        )
        guard Self.isMutationConfirmation(
            serverConfirmation,
            for: binding.mutationKind
        ) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }

        var candidate = envelope
        candidate.runLedger?.state =
            CloudKitDevelopmentAuditReceiptRecoveryState
                .mutationServerConfirmed.rawValue
        candidate.runLedger?.serverConfirmation =
            DiskServerConfirmation(serverConfirmation).rawValue
        try commit(candidate)
        return try recoveryInventoryValue(candidate.runLedger!)
    }

    /// Makes cleanup restartable before any delete request is issued. An exact
    /// replay of a previously persisted cleanup intent is idempotent.
    @discardableResult
    public func persistCleanupIntent(
        fixtureManifestDigest: String,
        recordNames: [String]
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        try requireUsable()
        let binding = try normalizedBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: recordNames
        )
        guard let ledger = envelope.runLedger else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        if ledger.state
            == CloudKitDevelopmentAuditReceiptRecoveryState
                .cleanupIntentPersisted.rawValue {
            try Self.require(
                ledger,
                matches: binding,
                state: .cleanupIntentPersisted
            )
            return try recoveryInventoryValue(ledger)
        }
        try Self.require(
            ledger,
            matches: binding,
            state: .mutationServerConfirmed
        )
        try requireOwnershipReceipts(
            for: binding,
            deletionConfirmed: false
        )

        var candidate = envelope
        candidate.runLedger?.state =
            CloudKitDevelopmentAuditReceiptRecoveryState
                .cleanupIntentPersisted.rawValue
        try commit(candidate)
        return try recoveryInventoryValue(candidate.runLedger!)
    }

    /// Records server-refetched absence as the completion of a durable cleanup
    /// intent. This is the crash-recovery path for an unknown delete response:
    /// exact absence is sufficient, but only for the already-owned inventory.
    @discardableResult
    public func markCleanupAbsentCompleted(
        fixtureManifestDigest: String,
        recordNames: [String],
        serverConfirmation: CloudKitDevelopmentAuditServerConfirmation
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        try requireUsable()
        let binding = try normalizedBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: recordNames
        )
        guard let ledger = envelope.runLedger else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        if ledger.state
            == CloudKitDevelopmentAuditReceiptRecoveryState
                .cleanupCompleted.rawValue {
            try Self.require(
                ledger,
                matches: binding,
                state: .cleanupCompleted
            )
            guard try Self.serverConfirmationValue(
                ledger.serverConfirmation
            ) == serverConfirmation else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            return try recoveryInventoryValue(ledger)
        }
        try Self.require(
            ledger,
            matches: binding,
            state: .cleanupIntentPersisted
        )
        try requireOwnershipReceipts(
            for: binding,
            deletionConfirmed: false
        )
        guard Self.isCleanupAbsenceConfirmation(
            serverConfirmation,
            for: binding.mutationKind
        ) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }

        var candidate = envelope
        switch binding.mutationKind {
        case .temporaryZoneCreate:
            candidate.zoneReceipts[0].deletionConfirmed = true
        case .fixedRunRecordSave:
            let names = Set(binding.recordNames)
            for index in candidate.recordReceipts.indices
            where names.contains(
                candidate.recordReceipts[index].receipt.recordName
            ) {
                candidate.recordReceipts[index].deletionConfirmed = true
            }
        }
        candidate.runLedger?.state =
            CloudKitDevelopmentAuditReceiptRecoveryState.cleanupCompleted.rawValue
        candidate.runLedger?.serverConfirmation =
            DiskServerConfirmation(serverConfirmation).rawValue
        try commit(candidate)
        return try recoveryInventoryValue(candidate.runLedger!)
    }

    /// Persists the independent post-cleanup refetch without erasing the owned
    /// record/zone tombstones needed to audit or recover the run later.
    @discardableResult
    public func markCleanupAbsentIndependentlyVerified(
        fixtureManifestDigest: String,
        recordNames: [String],
        serverConfirmation: CloudKitDevelopmentAuditServerConfirmation
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        try requireUsable()
        let binding = try normalizedBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            recordNames: recordNames
        )
        guard let ledger = envelope.runLedger else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        if ledger.state
            == CloudKitDevelopmentAuditReceiptRecoveryState
                .cleanupIndependentlyVerified.rawValue {
            try Self.require(
                ledger,
                matches: binding,
                state: .cleanupIndependentlyVerified
            )
            guard Self.isCleanupAbsenceConfirmation(
                serverConfirmation,
                for: binding.mutationKind
            ), try Self.serverConfirmationValue(ledger.serverConfirmation)
                == serverConfirmation else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            return try recoveryInventoryValue(ledger)
        }
        try Self.require(
            ledger,
            matches: binding,
            state: .cleanupCompleted
        )
        try requireOwnershipReceipts(
            for: binding,
            deletionConfirmed: true
        )
        guard Self.isCleanupAbsenceConfirmation(
            serverConfirmation,
            for: binding.mutationKind
        ), try Self.serverConfirmationValue(ledger.serverConfirmation)
            == serverConfirmation else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }

        var candidate = envelope
        candidate.runLedger?.state =
            CloudKitDevelopmentAuditReceiptRecoveryState
                .cleanupIndependentlyVerified.rawValue
        try commit(candidate)
        return try recoveryInventoryValue(candidate.runLedger!)
    }

    public func recoveryInventory()
        throws -> CloudKitDevelopmentAuditRecoveryInventory? {
        try requireUsable()
        guard let ledger = envelope.runLedger else { return nil }
        return try recoveryInventoryValue(ledger)
    }

    private func normalizedBinding(
        fixtureManifestDigest: String,
        recordNames: [String]
    ) throws -> RunBinding {
        guard Self.isLowercaseSHA256(fixtureManifestDigest) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        try Self.validateRecordNames(recordNames)
        let sortedNames = recordNames.sorted()
        let mutationKind: CloudKitDevelopmentAuditReceiptMutationKind
        if authorization.isPerRunZone {
            guard sortedNames.isEmpty else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            mutationKind = .temporaryZoneCreate
        } else {
            guard !sortedNames.isEmpty,
                  !sortedNames.contains(
                    CloudKitDevelopmentAuditZoneCoordinator
                        .fixedNamespaceRecordName
                  ) else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            mutationKind = .fixedRunRecordSave
        }
        return RunBinding(
            fixtureManifestDigest: fixtureManifestDigest,
            mutationKind: mutationKind,
            recordNames: sortedNames
        )
    }

    private func requireOwnershipReceipts(
        for binding: RunBinding,
        deletionConfirmed: Bool
    ) throws {
        switch binding.mutationKind {
        case .temporaryZoneCreate:
            guard envelope.zoneReceipts.count == 1,
                  envelope.recordReceipts.isEmpty,
                  envelope.zoneReceipts[0].deletionConfirmed
                    == deletionConfirmed else {
                throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
            }
            try Self.validate(
                envelope.zoneReceipts[0].receipt.value(),
                matches: authorization
            )
        case .fixedRunRecordSave:
            guard envelope.zoneReceipts.isEmpty else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            let entries = envelope.recordReceipts
            guard entries.count == binding.recordNames.count,
                  entries.map({ $0.receipt.recordName })
                    == binding.recordNames,
                  entries.allSatisfy({
                    $0.deletionConfirmed == deletionConfirmed
                  }) else {
                throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
            }
            for entry in entries {
                try Self.validate(
                    entry.receipt.value(),
                    matches: authorization
                )
            }
        }
    }

    private func recoveryInventoryValue(
        _ ledger: DiskRunLedger
    ) throws -> CloudKitDevelopmentAuditRecoveryInventory {
        let binding = try Self.bindingValue(ledger)
        guard let state = CloudKitDevelopmentAuditReceiptRecoveryState(
            rawValue: ledger.state
        ) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        let confirmation = try Self.serverConfirmationValue(
            ledger.serverConfirmation
        )
        return CloudKitDevelopmentAuditRecoveryInventory(
            containerIdentifier: authorization.containerIdentifier,
            environment: .development,
            databaseScope: .privateDatabase,
            accountAlias: authorization.accountAlias,
            teamIdentifier: authorization.teamIdentifier,
            deviceIdentifier: authorization.deviceIdentifier,
            runID: authorization.runID,
            zoneName: authorization.zoneName,
            taskOwnershipMarker: authorization.taskOwnershipMarker,
            fixtureManifestDigest: binding.fixtureManifestDigest,
            mutationKind: binding.mutationKind,
            recordNames: binding.recordNames,
            state: state,
            serverConfirmation: confirmation
        )
    }

    private static func require(
        _ ledger: DiskRunLedger,
        matches binding: RunBinding,
        state: CloudKitDevelopmentAuditReceiptRecoveryState
    ) throws {
        guard try bindingValue(ledger) == binding else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        guard ledger.state == state.rawValue else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
    }

    private static func bindingValue(
        _ ledger: DiskRunLedger
    ) throws -> RunBinding {
        guard isLowercaseSHA256(ledger.fixtureManifestDigest),
              let mutationKind = CloudKitDevelopmentAuditReceiptMutationKind(
                rawValue: ledger.mutationKind
              ) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        try validateRecordNames(ledger.recordNames)
        guard ledger.recordNames == ledger.recordNames.sorted() else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        return RunBinding(
            fixtureManifestDigest: ledger.fixtureManifestDigest,
            mutationKind: mutationKind,
            recordNames: ledger.recordNames
        )
    }

    private static func serverConfirmationValue(
        _ rawValue: String?
    ) throws -> CloudKitDevelopmentAuditServerConfirmation? {
        guard let rawValue else { return nil }
        guard let disk = DiskServerConfirmation(rawValue: rawValue) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        return disk.value()
    }

    private static func isMutationConfirmation(
        _ confirmation: CloudKitDevelopmentAuditServerConfirmation,
        for mutationKind: CloudKitDevelopmentAuditReceiptMutationKind
    ) -> Bool {
        switch (mutationKind, confirmation) {
        case (.temporaryZoneCreate, .temporaryZoneOwnershipMarkerRefetched),
             (.fixedRunRecordSave, .fixedRunRecordSetRefetched):
            return true
        default:
            return false
        }
    }

    private static func isCleanupAbsenceConfirmation(
        _ confirmation: CloudKitDevelopmentAuditServerConfirmation,
        for mutationKind: CloudKitDevelopmentAuditReceiptMutationKind
    ) -> Bool {
        switch (mutationKind, confirmation) {
        case (.temporaryZoneCreate, .temporaryZoneAbsenceRefetched),
             (
                .fixedRunRecordSave,
                .fixedRunRecordsAbsentNamespacePreserved
             ):
            return true
        default:
            return false
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (97...102).contains(byte)
            }
    }

    public func zoneOwnershipReceipts(
        zoneName: String
    ) throws -> [CloudKitDevelopmentAuditZoneOwnershipReceipt] {
        try requireUsable()
        guard zoneName == authorization.zoneName else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        return try envelope.zoneReceipts
            .filter { !$0.deletionConfirmed }
            .map { try $0.receipt.value() }
    }

    public func persistZoneOwnershipReceipt(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) throws {
        try requireUsable()
        guard authorization.isPerRunZone else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        try Self.validate(receipt, matches: authorization)
        guard envelope.zoneReceipts.isEmpty else {
            throw CloudKitDevelopmentAuditReceiptStoreError.duplicateReceipt
        }
        if let ledger = envelope.runLedger {
            let binding = try Self.bindingValue(ledger)
            guard binding.mutationKind == .temporaryZoneCreate,
                  ledger.state
                    == CloudKitDevelopmentAuditReceiptRecoveryState
                        .mutationIntentPersisted.rawValue else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .invalidTransition
            }
        }

        var candidate = envelope
        candidate.zoneReceipts = [
            DiskZoneEntry(receipt: DiskZoneReceipt(receipt), deletionConfirmed: false)
        ]
        try commit(candidate)
    }

    public func markZoneDeletionConfirmed(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt
    ) throws {
        try requireUsable()
        guard envelope.runLedger == nil else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        try Self.validate(receipt, matches: authorization)
        guard envelope.zoneReceipts.count == 1 else {
            throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
        }
        guard try envelope.zoneReceipts[0].receipt.value() == receipt,
              !envelope.zoneReceipts[0].deletionConfirmed else {
            throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
        }

        var candidate = envelope
        candidate.zoneReceipts[0].deletionConfirmed = true
        try commit(candidate)
    }

    public func recordOwnershipReceipts(
        zoneName: String,
        recordNames: [String]
    ) throws -> [CloudKitDevelopmentAuditRecordOwnershipReceipt] {
        try requireUsable()
        guard zoneName == authorization.zoneName,
              !authorization.isPerRunZone else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        try Self.validateRecordNames(recordNames)
        let requested = Set(recordNames)
        return try envelope.recordReceipts
            .filter {
                !$0.deletionConfirmed
                    && requested.contains($0.receipt.recordName)
            }
            .sorted { $0.receipt.recordName < $1.receipt.recordName }
            .map { try $0.receipt.value() }
    }

    public func persistRecordOwnershipReceipts(
        _ receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
    ) throws {
        try requireUsable()
        guard !authorization.isPerRunZone, !receipts.isEmpty else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        for receipt in receipts {
            try Self.validate(receipt, matches: authorization)
        }
        let names = receipts.map(\.recordName)
        try Self.validateRecordNames(names)
        let existing = Set(envelope.recordReceipts.map { $0.receipt.recordName })
        guard existing.isDisjoint(with: names) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.duplicateReceipt
        }
        if let ledger = envelope.runLedger {
            let binding = try Self.bindingValue(ledger)
            guard binding.mutationKind == .fixedRunRecordSave,
                  ledger.state
                    == CloudKitDevelopmentAuditReceiptRecoveryState
                        .mutationIntentPersisted.rawValue,
                  Set(names).isSubset(of: Set(binding.recordNames)) else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .invalidTransition
            }
        }

        var candidate = envelope
        candidate.recordReceipts.append(
            contentsOf: receipts.map {
                DiskRecordEntry(
                    receipt: DiskRecordReceipt($0),
                    deletionConfirmed: false
                )
            }
        )
        candidate.recordReceipts.sort {
            $0.receipt.recordName < $1.receipt.recordName
        }
        try commit(candidate)
    }

    public func markRecordDeletionsConfirmed(
        _ receipts: [CloudKitDevelopmentAuditRecordOwnershipReceipt]
    ) throws {
        try requireUsable()
        guard envelope.runLedger == nil else {
            throw CloudKitDevelopmentAuditReceiptStoreError.invalidTransition
        }
        guard !authorization.isPerRunZone, !receipts.isEmpty else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        for receipt in receipts {
            try Self.validate(receipt, matches: authorization)
        }
        let names = receipts.map(\.recordName)
        try Self.validateRecordNames(names)
        let expected = Dictionary(uniqueKeysWithValues: receipts.map {
            ($0.recordName, $0)
        })

        var candidate = envelope
        for index in candidate.recordReceipts.indices {
            let entry = candidate.recordReceipts[index]
            guard let expectedReceipt = expected[entry.receipt.recordName] else {
                continue
            }
            guard !entry.deletionConfirmed,
                  try entry.receipt.value() == expectedReceipt else {
                throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
            }
            candidate.recordReceipts[index].deletionConfirmed = true
        }
        let matched = Set(
            candidate.recordReceipts.filter { entry in
                expected.keys.contains(entry.receipt.recordName)
            }.map { $0.receipt.recordName }
        )
        guard matched == Set(names) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.missingReceipt
        }
        try commit(candidate)
    }

    private func requireUsable() throws {
        guard !isPoisoned else {
            throw CloudKitDevelopmentAuditReceiptStoreError.poisoned
        }
    }

    private func commit(_ candidate: DiskEnvelope) throws {
        do {
            try Self.writeEnvelope(
                candidate,
                rootURL: rootURL,
                faultInjector: faultInjector
            )
            envelope = candidate
        } catch let error as CloudKitDevelopmentAuditReceiptStoreError {
            if error == .durabilityUnknownAfterRename {
                isPoisoned = true
            }
            throw error
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }
    }

    private static func openOrCreateEnvelope(
        rootURL: URL,
        authorization: CloudKitDevelopmentAuditAuthorization,
        faultInjector: CloudKitDevelopmentAuditReceiptStoreFaultInjector?
    ) throws -> DiskEnvelope {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(
            atPath: rootURL.path,
            isDirectory: &isDirectory
        )

        if !exists {
            do {
                try fileManager.createDirectory(
                    at: rootURL,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: NSNumber(value: directoryMode)]
                )
            } catch {
                throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
            }
            guard chmod(rootURL.path, directoryMode) == 0 else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .invalidPermissions
            }
        } else if !isDirectory.boolValue {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        try validateOwnedRootDirectory(rootURL)

        let canonicalURL = rootURL.appendingPathComponent(receiptFileName)
        let temporaryURL = rootURL.appendingPathComponent(temporaryFileName)
        let entries: [String]
        do {
            entries = try fileManager.contentsOfDirectory(atPath: rootURL.path)
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }

        if fileManager.fileExists(atPath: canonicalURL.path) {
            guard Set(entries).isSubset(of: [receiptFileName, temporaryFileName]) else {
                throw CloudKitDevelopmentAuditReceiptStoreError.rootNotTaskOwned
            }
            let envelope = try loadEnvelope(
                canonicalURL,
                authorization: authorization
            )
            if fileManager.fileExists(atPath: temporaryURL.path) {
                try removeOwnedTemporaryFile(temporaryURL)
            }
            return envelope
        }

        guard entries.isEmpty else {
            throw CloudKitDevelopmentAuditReceiptStoreError.rootNotTaskOwned
        }
        let envelope = DiskEnvelope(
            version: envelopeVersion,
            scope: DiskScope(authorization),
            zoneReceipts: [],
            recordReceipts: [],
            runLedger: nil
        )
        try writeEnvelope(
            envelope,
            rootURL: rootURL,
            faultInjector: faultInjector
        )
        return envelope
    }

    private static func loadEnvelope(
        _ fileURL: URL,
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> DiskEnvelope {
        try validateOwnedFile(fileURL)
        let data: Data
        do {
            let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize,
                  size > 0,
                  size <= maximumEnvelopeByteCount else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .corruptEnvelope
            }
            data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        } catch let error as CloudKitDevelopmentAuditReceiptStoreError {
            throw error
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }

        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: data)
                    as? [String: Any] else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .corruptEnvelope
            }
            object = decoded
        } catch let error as CloudKitDevelopmentAuditReceiptStoreError {
            throw error
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        guard let version = object["version"] as? Int else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        guard version == envelopeVersion else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unknownVersion
        }

        let envelope: DiskEnvelope
        do {
            envelope = try JSONDecoder().decode(DiskEnvelope.self, from: data)
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        try validateEnvelope(envelope, authorization: authorization)
        guard try encode(envelope) == data else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        return envelope
    }

    private static func validateEnvelope(
        _ envelope: DiskEnvelope,
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard envelope.version == envelopeVersion else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unknownVersion
        }
        guard envelope.scope == DiskScope(authorization) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        guard envelope.zoneReceipts.count <= 1 else {
            throw CloudKitDevelopmentAuditReceiptStoreError.duplicateReceipt
        }
        for entry in envelope.zoneReceipts {
            try validate(entry.receipt.value(), matches: authorization)
        }
        let names = envelope.recordReceipts.map { $0.receipt.recordName }
        guard Set(names).count == names.count else {
            throw CloudKitDevelopmentAuditReceiptStoreError.duplicateReceipt
        }
        guard names == names.sorted() else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        for entry in envelope.recordReceipts {
            try validate(entry.receipt.value(), matches: authorization)
        }
        if let ledger = envelope.runLedger {
            try validateRunLedger(
                ledger,
                envelope: envelope,
                authorization: authorization
            )
        }
    }

    private static func validateRunLedger(
        _ ledger: DiskRunLedger,
        envelope: DiskEnvelope,
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        let binding = try bindingValue(ledger)
        guard let state = CloudKitDevelopmentAuditReceiptRecoveryState(
            rawValue: ledger.state
        ) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        let confirmation = try serverConfirmationValue(
            ledger.serverConfirmation
        )
        guard (authorization.isPerRunZone
                && binding.mutationKind == .temporaryZoneCreate
                && binding.recordNames.isEmpty)
                || (!authorization.isPerRunZone
                    && binding.mutationKind == .fixedRunRecordSave
                    && !binding.recordNames.isEmpty
                    && !binding.recordNames.contains(
                        CloudKitDevelopmentAuditZoneCoordinator
                            .fixedNamespaceRecordName
                    )) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }

        switch state {
        case .mutationIntentPersisted:
            guard confirmation == nil else {
                throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
            }
        case .mutationServerConfirmed, .cleanupIntentPersisted:
            guard let confirmation,
                  isMutationConfirmation(
                    confirmation,
                    for: binding.mutationKind
                  ) else {
                throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
            }
        case .cleanupCompleted, .cleanupIndependentlyVerified:
            guard let confirmation,
                  isCleanupAbsenceConfirmation(
                    confirmation,
                    for: binding.mutationKind
                  ) else {
                throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
            }
        }

        let expectsDeleted = state == .cleanupCompleted
            || state == .cleanupIndependentlyVerified
        switch binding.mutationKind {
        case .temporaryZoneCreate:
            guard envelope.recordReceipts.isEmpty,
                  envelope.zoneReceipts.count <= 1 else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            if state == .mutationIntentPersisted {
                guard envelope.zoneReceipts.allSatisfy({
                    !$0.deletionConfirmed
                }) else {
                    throw CloudKitDevelopmentAuditReceiptStoreError
                        .corruptEnvelope
                }
            } else {
                guard envelope.zoneReceipts.count == 1,
                      envelope.zoneReceipts[0].deletionConfirmed
                        == expectsDeleted else {
                    throw CloudKitDevelopmentAuditReceiptStoreError
                        .missingReceipt
                }
            }
        case .fixedRunRecordSave:
            guard envelope.zoneReceipts.isEmpty else {
                throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
            }
            let entries = envelope.recordReceipts
            if state == .mutationIntentPersisted {
                guard entries.count <= binding.recordNames.count,
                      entries.allSatisfy({ entry in
                        binding.recordNames.contains(entry.receipt.recordName)
                            && !entry.deletionConfirmed
                      }) else {
                    throw CloudKitDevelopmentAuditReceiptStoreError
                        .corruptEnvelope
                }
            } else {
                guard entries.count == binding.recordNames.count,
                      entries.map({ $0.receipt.recordName })
                        == binding.recordNames,
                      entries.allSatisfy({
                        $0.deletionConfirmed == expectsDeleted
                      }) else {
                    throw CloudKitDevelopmentAuditReceiptStoreError
                        .missingReceipt
                }
            }
        }
    }

    private static func validate(
        _ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt,
        matches authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard authorization.isPerRunZone,
              receipt.containerIdentifier == authorization.containerIdentifier,
              receipt.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue,
              receipt.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
              receipt.accountAlias == authorization.accountAlias,
              receipt.teamIdentifier == authorization.teamIdentifier,
              receipt.deviceIdentifier == authorization.deviceIdentifier,
              receipt.runID == authorization.runID,
              receipt.zoneName == authorization.zoneName,
              receipt.taskOwnershipMarker
                == authorization.taskOwnershipMarker,
              receipt.createdAt < receipt.expiresAt,
              isExactIdentity(receipt.serverCreationIdentifier) else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
    }

    private static func validate(
        _ receipt: CloudKitDevelopmentAuditRecordOwnershipReceipt,
        matches authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard !authorization.isPerRunZone,
              authorization.zoneName
                == CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName,
              receipt.containerIdentifier == authorization.containerIdentifier,
              receipt.environment.rawValue
                == CloudKitAuditEnvironment.development.rawValue,
              receipt.databaseScope.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
              receipt.accountAlias == authorization.accountAlias,
              receipt.teamIdentifier == authorization.teamIdentifier,
              receipt.deviceIdentifier == authorization.deviceIdentifier,
              receipt.runID == authorization.runID,
              receipt.zoneName == authorization.zoneName,
              receipt.taskOwnershipMarker
                == authorization.taskOwnershipMarker,
              receipt.createdAt < receipt.expiresAt else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
        try validateRecordNames([receipt.recordName])
        let allowed = try CloudKitDevelopmentAuditZoneCoordinator
            .currentCodecCleanupRecordTypes()
        guard allowed.contains(receipt.recordType) else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .invalidRecordIdentity
        }
    }

    private static func validateAuthorization(
        _ authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        let exactTemporaryZone =
            "LocalJournalAuditV1-\(authorization.runID.uuidString)"
        let exactOwner =
            "localjournal.task-owned.\(authorization.runID.uuidString)"
        let zoneMatches = authorization.isPerRunZone
            ? authorization.zoneName == exactTemporaryZone
            : authorization.zoneName
                == CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName
        guard authorization.containerIdentifier
                == CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
              isExactIdentity(authorization.accountAlias),
              isExactIdentity(authorization.teamIdentifier),
              isExactIdentity(authorization.deviceIdentifier),
              authorization.taskOwnershipMarker == exactOwner,
              zoneMatches else {
            throw CloudKitDevelopmentAuditReceiptStoreError.scopeMismatch
        }
    }

    private static func validateRecordNames(_ names: [String]) throws {
        guard Set(names).count == names.count else {
            throw CloudKitDevelopmentAuditReceiptStoreError.duplicateReceipt
        }
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_")
        )
        guard names.allSatisfy({ name in
            !name.isEmpty
                && name.utf8.count <= 255
                && name != "."
                && name != ".."
                && name.unicodeScalars.allSatisfy { allowed.contains($0) }
        }) else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .invalidRecordIdentity
        }
    }

    private static func validateRootURL(
        _ rootURL: URL,
        authorization: CloudKitDevelopmentAuditAuthorization
    ) throws {
        guard rootURL.isFileURL,
              rootURL.path.hasPrefix("/"),
              !rootURL.pathComponents.contains("..") else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        let strategy = authorization.isPerRunZone ? "temporary" : "fixed"
        let expectedComponent =
            "LocalJournalCloudKitAudit-\(authorization.runID.uuidString)-\(strategy)"
        guard rootURL.lastPathComponent == expectedComponent else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        let rootPath = rootURL.path
        #if os(macOS)
        let homePath = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.path
        #else
        let homePath = URL(
            fileURLWithPath: NSHomeDirectory(),
            isDirectory: true
        ).standardizedFileURL.path
        #endif
        let temporaryPath = FileManager.default.temporaryDirectory
            .standardizedFileURL.path
        guard rootPath != "/",
              rootPath != homePath,
              rootPath != temporaryPath,
              !homePath.hasPrefix(rootPath + "/"),
              rootURL.deletingLastPathComponent().path != "/" else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        try validateNoSymlinkAncestorOrResolutionDrift(rootURL)
    }

    private static func validateNoSymlinkAncestorOrResolutionDrift(
        _ rootURL: URL
    ) throws {
        let components = rootURL.pathComponents
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for (offset, component) in components.dropFirst().enumerated() {
            current.appendPathComponent(component)
            var status = stat()
            if lstat(current.path, &status) == 0 {
                guard (status.st_mode & S_IFMT) != S_IFLNK else {
                    throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
                }
                let isLast = offset == components.count - 2
                guard isLast || (status.st_mode & S_IFMT) == S_IFDIR else {
                    throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
                }
            } else {
                let isLast = offset == components.count - 2
                guard errno == ENOENT, isLast else {
                    throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
                }
            }
        }
        let parent = rootURL.deletingLastPathComponent()
        var resolvedParent = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(parent.path, &resolvedParent) != nil else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        let terminator = resolvedParent.firstIndex(of: 0)
            ?? resolvedParent.endIndex
        let resolvedParentPath = String(
            decoding: resolvedParent[..<terminator].map {
                UInt8(bitPattern: $0)
            },
            as: UTF8.self
        )
        guard resolvedParentPath == parent.path else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
    }

    private static func isExactIdentity(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 512
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validateOwnedRootDirectory(_ url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR else {
            throw CloudKitDevelopmentAuditReceiptStoreError.unsafeRoot
        }
        guard status.st_uid == geteuid() else {
            throw CloudKitDevelopmentAuditReceiptStoreError.rootNotTaskOwned
        }
        guard (status.st_mode & 0o777) == directoryMode else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .invalidPermissions
        }
    }

    private static func validateOwnedFile(_ url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid() else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .rootNotTaskOwned
        }
        guard (status.st_mode & 0o777) == fileMode else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .invalidPermissions
        }
    }

    private static func removeOwnedTemporaryFile(_ url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid() else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .rootNotTaskOwned
        }
        guard unlink(url.path) == 0 else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .rootNotTaskOwned
        }
    }

    private static func writeEnvelope(
        _ envelope: DiskEnvelope,
        rootURL: URL,
        faultInjector: CloudKitDevelopmentAuditReceiptStoreFaultInjector?
    ) throws {
        let data = try encode(envelope)
        guard data.count <= maximumEnvelopeByteCount else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }
        let temporaryURL = rootURL.appendingPathComponent(temporaryFileName)
        let canonicalURL = rootURL.appendingPathComponent(receiptFileName)
        _ = unlink(temporaryURL.path)

        let descriptor = open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            fileMode
        )
        guard descriptor >= 0 else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen { _ = close(descriptor) }
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = write(
                        descriptor,
                        base.advanced(by: offset),
                        rawBuffer.count - offset
                    )
                    guard written > 0 else {
                        throw CloudKitDevelopmentAuditReceiptStoreError
                            .writeFailedBeforeRename
                    }
                    offset += written
                }
            }
            guard fchmod(descriptor, fileMode) == 0,
                  fsync(descriptor) == 0,
                  close(descriptor) == 0 else {
                throw CloudKitDevelopmentAuditReceiptStoreError
                    .writeFailedBeforeRename
            }
            descriptorIsOpen = false
        } catch let error as CloudKitDevelopmentAuditReceiptStoreError {
            _ = unlink(temporaryURL.path)
            throw error
        } catch {
            _ = unlink(temporaryURL.path)
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }

        do {
            try faultInjector?(.afterTemporaryFileSyncBeforeRename)
        } catch {
            _ = unlink(temporaryURL.path)
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }
        guard rename(temporaryURL.path, canonicalURL.path) == 0 else {
            _ = unlink(temporaryURL.path)
            throw CloudKitDevelopmentAuditReceiptStoreError
                .writeFailedBeforeRename
        }
        do {
            try faultInjector?(.afterRenameBeforeParentDirectorySync)
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .durabilityUnknownAfterRename
        }
        guard fsyncDirectory(rootURL) else {
            throw CloudKitDevelopmentAuditReceiptStoreError
                .durabilityUnknownAfterRename
        }
    }

    private static func fsyncDirectory(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        return fsync(descriptor) == 0
    }

    private static func encode(_ envelope: DiskEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(envelope)
        } catch {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
    }
}

private struct DiskEnvelope: Codable {
    let version: Int
    let scope: DiskScope
    var zoneReceipts: [DiskZoneEntry]
    var recordReceipts: [DiskRecordEntry]
    var runLedger: DiskRunLedger?
}

private struct DiskScope: Codable, Equatable {
    let containerIdentifier: String
    let environment: String
    let databaseScope: String
    let accountAlias: String
    let teamIdentifier: String
    let deviceIdentifier: String
    let runID: String
    let zoneName: String
    let taskOwnershipMarker: String
    let isPerRunZone: Bool

    init(_ authorization: CloudKitDevelopmentAuditAuthorization) {
        containerIdentifier = authorization.containerIdentifier
        environment = CloudKitAuditEnvironment.development.rawValue
        databaseScope = CloudKitAuditDatabaseScope.privateDatabase.rawValue
        accountAlias = authorization.accountAlias
        teamIdentifier = authorization.teamIdentifier
        deviceIdentifier = authorization.deviceIdentifier
        runID = authorization.runID.uuidString
        zoneName = authorization.zoneName
        taskOwnershipMarker = authorization.taskOwnershipMarker
        isPerRunZone = authorization.isPerRunZone
    }
}

private struct DiskZoneEntry: Codable {
    let receipt: DiskZoneReceipt
    var deletionConfirmed: Bool
}

private struct DiskRecordEntry: Codable {
    let receipt: DiskRecordReceipt
    var deletionConfirmed: Bool
}

private struct RunBinding: Equatable {
    let fixtureManifestDigest: String
    let mutationKind: CloudKitDevelopmentAuditReceiptMutationKind
    let recordNames: [String]
}

private struct DiskRunLedger: Codable {
    let fixtureManifestDigest: String
    let mutationKind: String
    let recordNames: [String]
    var state: String
    var serverConfirmation: String?

    init(
        fixtureManifestDigest: String,
        mutationKind: CloudKitDevelopmentAuditReceiptMutationKind,
        recordNames: [String],
        state: CloudKitDevelopmentAuditReceiptRecoveryState,
        serverConfirmation: DiskServerConfirmation?
    ) {
        self.fixtureManifestDigest = fixtureManifestDigest
        self.mutationKind = mutationKind.rawValue
        self.recordNames = recordNames
        self.state = state.rawValue
        self.serverConfirmation = serverConfirmation?.rawValue
    }
}

private enum DiskServerConfirmation: String, Codable {
    case temporaryZoneOwnershipMarkerRefetched
    case temporaryZoneAbsenceRefetched
    case fixedRunRecordSetRefetched
    case fixedRunRecordsAbsentNamespacePreserved

    init(_ confirmation: CloudKitDevelopmentAuditServerConfirmation) {
        switch confirmation {
        case .temporaryZoneOwnershipMarkerRefetched:
            self = .temporaryZoneOwnershipMarkerRefetched
        case .temporaryZoneAbsenceRefetched:
            self = .temporaryZoneAbsenceRefetched
        case .fixedRunRecordSetRefetched:
            self = .fixedRunRecordSetRefetched
        case .fixedRunRecordsAbsentNamespacePreserved:
            self = .fixedRunRecordsAbsentNamespacePreserved
        }
    }

    func value() -> CloudKitDevelopmentAuditServerConfirmation {
        switch self {
        case .temporaryZoneOwnershipMarkerRefetched:
            return .temporaryZoneOwnershipMarkerRefetched
        case .temporaryZoneAbsenceRefetched:
            return .temporaryZoneAbsenceRefetched
        case .fixedRunRecordSetRefetched:
            return .fixedRunRecordSetRefetched
        case .fixedRunRecordsAbsentNamespacePreserved:
            return .fixedRunRecordsAbsentNamespacePreserved
        }
    }
}

private struct DiskZoneReceipt: Codable {
    let containerIdentifier: String
    let environment: String
    let databaseScope: String
    let accountAlias: String
    let teamIdentifier: String
    let deviceIdentifier: String
    let runID: String
    let zoneName: String
    let taskOwnershipMarker: String
    let serverCreationIdentifier: String
    let createdAt: Double
    let expiresAt: Double

    init(_ receipt: CloudKitDevelopmentAuditZoneOwnershipReceipt) {
        containerIdentifier = receipt.containerIdentifier
        environment = receipt.environment.rawValue
        databaseScope = receipt.databaseScope.rawValue
        accountAlias = receipt.accountAlias
        teamIdentifier = receipt.teamIdentifier
        deviceIdentifier = receipt.deviceIdentifier
        runID = receipt.runID.uuidString
        zoneName = receipt.zoneName
        taskOwnershipMarker = receipt.taskOwnershipMarker
        serverCreationIdentifier = receipt.serverCreationIdentifier
        createdAt = receipt.createdAt.timeIntervalSince1970
        expiresAt = receipt.expiresAt.timeIntervalSince1970
    }

    func value() throws -> CloudKitDevelopmentAuditZoneOwnershipReceipt {
        guard let environment = CloudKitAuditEnvironment(rawValue: environment),
              let databaseScope = CloudKitAuditDatabaseScope(
                rawValue: databaseScope
              ),
              let runID = UUID(uuidString: runID),
              createdAt.isFinite,
              expiresAt.isFinite else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        return CloudKitDevelopmentAuditZoneOwnershipReceipt(
            containerIdentifier: containerIdentifier,
            environment: environment,
            databaseScope: databaseScope,
            accountAlias: accountAlias,
            teamIdentifier: teamIdentifier,
            deviceIdentifier: deviceIdentifier,
            runID: runID,
            zoneName: zoneName,
            taskOwnershipMarker: taskOwnershipMarker,
            serverCreationIdentifier: serverCreationIdentifier,
            createdAt: Date(timeIntervalSince1970: createdAt),
            expiresAt: Date(timeIntervalSince1970: expiresAt)
        )
    }
}

private struct DiskRecordReceipt: Codable {
    let containerIdentifier: String
    let environment: String
    let databaseScope: String
    let accountAlias: String
    let teamIdentifier: String
    let deviceIdentifier: String
    let runID: String
    let zoneName: String
    let taskOwnershipMarker: String
    let recordName: String
    let recordType: String
    let createdAt: Double
    let expiresAt: Double

    init(_ receipt: CloudKitDevelopmentAuditRecordOwnershipReceipt) {
        containerIdentifier = receipt.containerIdentifier
        environment = receipt.environment.rawValue
        databaseScope = receipt.databaseScope.rawValue
        accountAlias = receipt.accountAlias
        teamIdentifier = receipt.teamIdentifier
        deviceIdentifier = receipt.deviceIdentifier
        runID = receipt.runID.uuidString
        zoneName = receipt.zoneName
        taskOwnershipMarker = receipt.taskOwnershipMarker
        recordName = receipt.recordName
        recordType = receipt.recordType
        createdAt = receipt.createdAt.timeIntervalSince1970
        expiresAt = receipt.expiresAt.timeIntervalSince1970
    }

    func value() throws -> CloudKitDevelopmentAuditRecordOwnershipReceipt {
        guard let environment = CloudKitAuditEnvironment(rawValue: environment),
              let databaseScope = CloudKitAuditDatabaseScope(
                rawValue: databaseScope
              ),
              let runID = UUID(uuidString: runID),
              createdAt.isFinite,
              expiresAt.isFinite else {
            throw CloudKitDevelopmentAuditReceiptStoreError.corruptEnvelope
        }
        return CloudKitDevelopmentAuditRecordOwnershipReceipt(
            containerIdentifier: containerIdentifier,
            environment: environment,
            databaseScope: databaseScope,
            accountAlias: accountAlias,
            teamIdentifier: teamIdentifier,
            deviceIdentifier: deviceIdentifier,
            runID: runID,
            zoneName: zoneName,
            taskOwnershipMarker: taskOwnershipMarker,
            recordName: recordName,
            recordType: recordType,
            createdAt: Date(timeIntervalSince1970: createdAt),
            expiresAt: Date(timeIntervalSince1970: expiresAt)
        )
    }
}

