import CryptoKit
import Foundation
import LocalJournalCore

enum JournalManagedRemoteAuthorityEnvironment:
    String,
    Codable,
    Equatable,
    Sendable
{
    case development
    case production
}

enum JournalManagedRemoteAuthorityDatabaseScope:
    String,
    Codable,
    Equatable,
    Sendable
{
    case publicDatabase
    case privateDatabase
    case sharedDatabase
}

enum JournalManagedRemoteAuthorityFenceError: Error, Equatable, Sendable {
    case invalidBinding
    case invalidLegacyReceipt
}

/// A content-free, exact binding for the one production namespace that can
/// witness a managed-authority transition. This value performs no I/O and
/// grants no writer capability.
struct JournalManagedRemoteAuthorityBinding:
    Codable,
    Equatable,
    Sendable
{
    static let productionContainerIdentifier =
        DaypostIdentity.iCloudContainer
    static let fixedZoneName = "LocalJournalManagedV1"
    static let fixedNamespaceRecordName = "LJNamespaceV1"

    let containerIdentifier: String
    let environment: JournalManagedRemoteAuthorityEnvironment
    let databaseScope: JournalManagedRemoteAuthorityDatabaseScope
    let zoneName: String
    let recordName: String
    let accountScopeDigest: String
    let accountGeneration: SyncAccountGeneration
    let namespaceDigest: String
    let manifestDigest: String
    let lineageDigest: String
    let parityDigest: String
    let baselineClosureDigest: String

    init(
        containerIdentifier: String,
        environment: JournalManagedRemoteAuthorityEnvironment,
        databaseScope: JournalManagedRemoteAuthorityDatabaseScope,
        zoneName: String,
        recordName: String,
        accountScopeDigest: String,
        accountGeneration: SyncAccountGeneration,
        namespaceDigest: String,
        manifestDigest: String,
        lineageDigest: String,
        parityDigest: String,
        baselineClosureDigest: String
    ) throws {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.databaseScope = databaseScope
        self.zoneName = zoneName
        self.recordName = recordName
        self.accountScopeDigest = accountScopeDigest.lowercased()
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest.lowercased()
        self.manifestDigest = manifestDigest.lowercased()
        self.lineageDigest = lineageDigest.lowercased()
        self.parityDigest = parityDigest.lowercased()
        self.baselineClosureDigest = baselineClosureDigest.lowercased()
        guard isValid else {
            throw JournalManagedRemoteAuthorityFenceError.invalidBinding
        }
    }

    fileprivate var isValid: Bool {
        containerIdentifier == Self.productionContainerIdentifier
            && environment == .production
            && databaseScope == .privateDatabase
            && zoneName == Self.fixedZoneName
            && recordName == Self.fixedNamespaceRecordName
            && [
                accountScopeDigest,
                namespaceDigest,
                manifestDigest,
                lineageDigest,
                parityDigest,
                baselineClosureDigest,
            ].allSatisfy(JournalManagedRemoteAuthorityFenceCodec.isDigest)
    }
}

enum JournalManagedRemoteAuthorityFencePhase:
    String,
    Codable,
    Equatable,
    Sendable
{
    case bindingPrepared = "binding-prepared"
    case awaitingServerRefetch = "awaiting-server-refetch"
    case namespaceAcknowledged = "namespace-acknowledged"
    case localManagedCommitted = "local-managed-committed"
    case externalWitnessReleased = "external-witness-released"
    case syncPausedAfterLocalCommit = "sync-paused-after-local-commit"
    case syncPausedAfterWitnessRelease = "sync-paused-after-witness-release"
    case unwoundToExactLegacy = "unwound-to-exact-legacy"
    case recoveryRequired = "recovery-required"
}

enum JournalManagedRemoteAuthorityDisposition:
    String,
    Codable,
    Equatable,
    Sendable
{
    case noWriter
    case exactLegacyWriter
    case managedSQLite
}

enum JournalManagedRemoteAuthorityFailureReason:
    String,
    Codable,
    Equatable,
    Sendable
{
    case invalidEvidence
    case bindingMismatch
    case accountMismatch
    case staleAccountGeneration
    case legacyReceiptMismatch
    case managedEventsAlreadyExist
    case namespaceNotAcknowledged
    case localManagedCommitMissing
    case externalWitnessMismatch
    case authorityIsMonotonic
    case invalidTransition
    case corruptEvidence
}

enum JournalManagedRemoteAuthorityFenceAction: Equatable, Sendable {
    case noChange
    case requireServerRefetch
    case persistNamespaceAcknowledged(serverRecordDigest: String)
    case unwindToExactLegacy
    case persistLocalManagedCommitted(commitDigest: String)
    case persistExternalWitnessAndRelease(witnessDigest: String)
    case pauseRemoteKeepSQLiteAuthority
    case failClosed(JournalManagedRemoteAuthorityFailureReason)
}

enum JournalManagedRemoteAuthorityObservation: Equatable, Sendable {
    case saveCallbackSucceeded
    case saveOutcomeUnknown
    case serverRefetchedNamespace(
        binding: JournalManagedRemoteAuthorityBinding,
        serverRecordDigest: String
    )
    case serverRefetchedAbsence(
        binding: JournalManagedRemoteAuthorityBinding,
        absenceProofDigest: String,
        managedCanonicalEventCount: Int,
        legacyReceipt: JournalLegacyAuthorityReceipt
    )
    case localSQLiteManagedCommitted(
        binding: JournalManagedRemoteAuthorityBinding,
        commitDigest: String
    )
    case externalWitnessReleaseRequested(
        binding: JournalManagedRemoteAuthorityBinding,
        localCommitDigest: String,
        witnessDigest: String,
        highWaterState: JournalManagedAuthorityHighWaterState
    )
    case pauseFetchAndPublish
    case accountContextChanged(
        accountScopeDigest: String,
        accountGeneration: SyncAccountGeneration
    )
    case corruptEvidence
}

struct JournalManagedRemoteAuthorityFenceTransition:
    Equatable,
    Sendable
{
    let fence: JournalManagedRemoteAuthorityFence
    let action: JournalManagedRemoteAuthorityFenceAction
}

enum JournalManagedRemoteAuthorityFenceRecovery: Equatable, Sendable {
    case recovered(JournalManagedRemoteAuthorityFence)
    case failClosed(JournalManagedRemoteAuthorityFailureReason)
}

/// A pure Core policy model. It consumes content-free observations and emits
/// required persistence/recovery actions; it does not call remote services,
/// mutate a repository, release a lock, or activate a writer.
struct JournalManagedRemoteAuthorityFence: Codable, Equatable, Sendable {
    let binding: JournalManagedRemoteAuthorityBinding
    let rootIdentityDigest: String
    let legacyReceipt: JournalLegacyAuthorityReceipt
    let phase: JournalManagedRemoteAuthorityFencePhase
    let namespaceAcknowledgementDigest: String?
    let localManagedCommitDigest: String?
    let externalWitnessDigest: String?

    static func prepare(
        binding: JournalManagedRemoteAuthorityBinding,
        rootID: JournalRootID,
        legacyReceipt: JournalLegacyAuthorityReceipt
    ) throws -> Self {
        guard binding.isValid else {
            throw JournalManagedRemoteAuthorityFenceError.invalidBinding
        }
        let receipt: JournalLegacyAuthorityReceipt
        do {
            receipt = try legacyReceipt.validated(for: rootID)
        } catch {
            throw JournalManagedRemoteAuthorityFenceError.invalidLegacyReceipt
        }
        guard receipt.accountScopeDigest == binding.accountScopeDigest else {
            throw JournalManagedRemoteAuthorityFenceError.invalidLegacyReceipt
        }
        return Self(
            binding: binding,
            rootIdentityDigest: rootID.opaqueValue,
            legacyReceipt: receipt,
            phase: .bindingPrepared,
            namespaceAcknowledgementDigest: nil,
            localManagedCommitDigest: nil,
            externalWitnessDigest: nil
        )
    }

    var authorityDisposition: JournalManagedRemoteAuthorityDisposition {
        switch phase {
        case .unwoundToExactLegacy:
            return .exactLegacyWriter
        case .localManagedCommitted,
             .externalWitnessReleased,
             .syncPausedAfterLocalCommit,
             .syncPausedAfterWitnessRelease:
            return .managedSQLite
        case .recoveryRequired:
            return localManagedCommitDigest == nil ? .noWriter : .managedSQLite
        case .bindingPrepared,
             .awaitingServerRefetch,
             .namespaceAcknowledged:
            return .noWriter
        }
    }

    var legacyWriterMayWrite: Bool {
        phase == .unwoundToExactLegacy
    }

    var diagnosticSummary: String {
        "remote-authority-fence:\(phase.rawValue)"
    }

    func applying(
        _ observation: JournalManagedRemoteAuthorityObservation
    ) -> JournalManagedRemoteAuthorityFenceTransition {
        switch observation {
        case .saveCallbackSucceeded, .saveOutcomeUnknown:
            return requireServerRefetch()

        case .serverRefetchedNamespace(
            let observedBinding,
            let serverRecordDigest
        ):
            guard observedBinding == binding, observedBinding.isValid else {
                return failClosed(.bindingMismatch)
            }
            guard JournalManagedRemoteAuthorityFenceCodec.isDigest(
                serverRecordDigest
            ) else {
                return failClosed(.invalidEvidence)
            }
            switch phase {
            case .bindingPrepared, .awaitingServerRefetch:
                return transition(
                    phase: .namespaceAcknowledged,
                    acknowledgement: serverRecordDigest,
                    action: .persistNamespaceAcknowledged(
                        serverRecordDigest: serverRecordDigest
                    )
                )
            case .namespaceAcknowledged,
                 .localManagedCommitted,
                 .externalWitnessReleased,
                 .syncPausedAfterLocalCommit,
                 .syncPausedAfterWitnessRelease:
                guard namespaceAcknowledgementDigest == serverRecordDigest else {
                    return failClosed(.bindingMismatch)
                }
                return JournalManagedRemoteAuthorityFenceTransition(
                    fence: self,
                    action: .noChange
                )
            case .unwoundToExactLegacy, .recoveryRequired:
                return failClosed(.invalidTransition)
            }

        case .serverRefetchedAbsence(
            let observedBinding,
            let absenceProofDigest,
            let managedCanonicalEventCount,
            let observedReceipt
        ):
            guard observedBinding == binding, observedBinding.isValid else {
                return failClosed(.bindingMismatch)
            }
            guard JournalManagedRemoteAuthorityFenceCodec.isDigest(
                absenceProofDigest
            ), managedCanonicalEventCount >= 0 else {
                return failClosed(.invalidEvidence)
            }
            switch phase {
            case .bindingPrepared, .awaitingServerRefetch:
                guard managedCanonicalEventCount == 0 else {
                    return failClosed(.managedEventsAlreadyExist)
                }
                guard observedReceipt == legacyReceipt else {
                    return failClosed(.legacyReceiptMismatch)
                }
                return transition(
                    phase: .unwoundToExactLegacy,
                    action: .unwindToExactLegacy
                )
            case .namespaceAcknowledged,
                 .localManagedCommitted,
                 .externalWitnessReleased,
                 .syncPausedAfterLocalCommit,
                 .syncPausedAfterWitnessRelease:
                return failClosed(.authorityIsMonotonic)
            case .unwoundToExactLegacy:
                return JournalManagedRemoteAuthorityFenceTransition(
                    fence: self,
                    action: .noChange
                )
            case .recoveryRequired:
                return failClosed(.invalidTransition)
            }

        case .localSQLiteManagedCommitted(
            let observedBinding,
            let commitDigest
        ):
            guard observedBinding == binding, observedBinding.isValid else {
                return failClosed(.bindingMismatch)
            }
            guard JournalManagedRemoteAuthorityFenceCodec.isDigest(
                commitDigest
            ) else {
                return failClosed(.invalidEvidence)
            }
            guard phase == .namespaceAcknowledged,
                  namespaceAcknowledgementDigest != nil else {
                return failClosed(.namespaceNotAcknowledged)
            }
            return transition(
                phase: .localManagedCommitted,
                localCommit: commitDigest,
                action: .persistLocalManagedCommitted(
                    commitDigest: commitDigest
                )
            )

        case .externalWitnessReleaseRequested(
            let observedBinding,
            let observedLocalCommitDigest,
            let witnessDigest,
            let highWaterState
        ):
            guard observedBinding == binding, observedBinding.isValid else {
                return failClosed(.bindingMismatch)
            }
            guard phase == .localManagedCommitted,
                  let localManagedCommitDigest else {
                return failClosed(.localManagedCommitMissing)
            }
            guard observedLocalCommitDigest == localManagedCommitDigest,
                  highWaterState == .managedCommitted,
                  JournalManagedRemoteAuthorityFenceCodec.isDigest(
                      witnessDigest
                  ) else {
                return failClosed(.externalWitnessMismatch)
            }
            return transition(
                phase: .externalWitnessReleased,
                externalWitness: witnessDigest,
                action: .persistExternalWitnessAndRelease(
                    witnessDigest: witnessDigest
                )
            )

        case .pauseFetchAndPublish:
            switch phase {
            case .localManagedCommitted, .syncPausedAfterLocalCommit:
                return transition(
                    phase: .syncPausedAfterLocalCommit,
                    action: .pauseRemoteKeepSQLiteAuthority
                )
            case .externalWitnessReleased, .syncPausedAfterWitnessRelease:
                return transition(
                    phase: .syncPausedAfterWitnessRelease,
                    action: .pauseRemoteKeepSQLiteAuthority
                )
            case .bindingPrepared,
                 .awaitingServerRefetch,
                 .namespaceAcknowledged,
                 .unwoundToExactLegacy,
                 .recoveryRequired:
                return failClosed(.invalidTransition)
            }

        case .accountContextChanged(
            let accountScopeDigest,
            let accountGeneration
        ):
            let normalized = accountScopeDigest.lowercased()
            guard JournalManagedRemoteAuthorityFenceCodec.isDigest(normalized)
            else {
                return failClosed(.invalidEvidence)
            }
            guard normalized == binding.accountScopeDigest else {
                return failClosed(.accountMismatch)
            }
            if accountGeneration < binding.accountGeneration {
                return failClosed(.staleAccountGeneration)
            }
            guard accountGeneration == binding.accountGeneration else {
                return failClosed(.accountMismatch)
            }
            return JournalManagedRemoteAuthorityFenceTransition(
                fence: self,
                action: .noChange
            )

        case .corruptEvidence:
            return failClosed(.corruptEvidence)
        }
    }

    func encodedSnapshot() throws -> Data {
        guard isValidSnapshot else {
            throw JournalManagedRemoteAuthorityFenceError.invalidBinding
        }
        let digest = try JournalManagedRemoteAuthorityFenceCodec.digest(
            domain: "LocalJournal.ManagedRemoteAuthorityFence.v1\0",
            value: self
        )
        return try JournalManagedRemoteAuthorityFenceCodec.encode(
            SnapshotEnvelope(fence: self, selfDigest: digest)
        )
    }

    static func recover(
        from data: Data
    ) -> JournalManagedRemoteAuthorityFenceRecovery {
        guard !data.isEmpty, data.count <= 128 * 1_024 else {
            return .failClosed(.corruptEvidence)
        }
        do {
            let envelope: SnapshotEnvelope =
                try JournalManagedRemoteAuthorityFenceCodec.decode(data)
            guard try JournalManagedRemoteAuthorityFenceCodec.encode(envelope)
                    == data,
                  envelope.fence.isValidSnapshot,
                  JournalManagedRemoteAuthorityFenceCodec.isDigest(
                      envelope.selfDigest
                  ),
                  envelope.selfDigest
                    == (try JournalManagedRemoteAuthorityFenceCodec.digest(
                        domain:
                            "LocalJournal.ManagedRemoteAuthorityFence.v1\0",
                        value: envelope.fence
                    )) else {
                return .failClosed(.corruptEvidence)
            }
            return .recovered(envelope.fence)
        } catch {
            return .failClosed(.corruptEvidence)
        }
    }

    private var isValidSnapshot: Bool {
        guard binding.isValid,
              JournalManagedRemoteAuthorityFenceCodec.isDigest(
                  rootIdentityDigest
              ),
              legacyReceipt.accountScopeDigest == binding.accountScopeDigest,
              let rootID = try? JournalRootID(
                  opaqueValue: rootIdentityDigest
              ),
              (try? legacyReceipt.validated(for: rootID)) == legacyReceipt,
              [
                  namespaceAcknowledgementDigest,
                  localManagedCommitDigest,
                  externalWitnessDigest,
              ].compactMap({ $0 }).allSatisfy(
                  JournalManagedRemoteAuthorityFenceCodec.isDigest
              ) else {
            return false
        }
        switch phase {
        case .bindingPrepared, .awaitingServerRefetch, .unwoundToExactLegacy:
            return namespaceAcknowledgementDigest == nil
                && localManagedCommitDigest == nil
                && externalWitnessDigest == nil
        case .namespaceAcknowledged:
            return namespaceAcknowledgementDigest != nil
                && localManagedCommitDigest == nil
                && externalWitnessDigest == nil
        case .localManagedCommitted, .syncPausedAfterLocalCommit:
            return namespaceAcknowledgementDigest != nil
                && localManagedCommitDigest != nil
                && externalWitnessDigest == nil
        case .externalWitnessReleased, .syncPausedAfterWitnessRelease:
            return namespaceAcknowledgementDigest != nil
                && localManagedCommitDigest != nil
                && externalWitnessDigest != nil
        case .recoveryRequired:
            if externalWitnessDigest != nil, localManagedCommitDigest == nil {
                return false
            }
            if localManagedCommitDigest != nil,
               namespaceAcknowledgementDigest == nil {
                return false
            }
            return true
        }
    }

    private func requireServerRefetch()
        -> JournalManagedRemoteAuthorityFenceTransition
    {
        switch phase {
        case .bindingPrepared, .awaitingServerRefetch:
            return transition(
                phase: .awaitingServerRefetch,
                action: .requireServerRefetch
            )
        case .namespaceAcknowledged,
             .localManagedCommitted,
             .externalWitnessReleased,
             .syncPausedAfterLocalCommit,
             .syncPausedAfterWitnessRelease:
            return JournalManagedRemoteAuthorityFenceTransition(
                fence: self,
                action: .requireServerRefetch
            )
        case .unwoundToExactLegacy, .recoveryRequired:
            return failClosed(.invalidTransition)
        }
    }

    private func transition(
        phase: JournalManagedRemoteAuthorityFencePhase,
        acknowledgement: String? = nil,
        localCommit: String? = nil,
        externalWitness: String? = nil,
        action: JournalManagedRemoteAuthorityFenceAction
    ) -> JournalManagedRemoteAuthorityFenceTransition {
        JournalManagedRemoteAuthorityFenceTransition(
            fence: Self(
                binding: binding,
                rootIdentityDigest: rootIdentityDigest,
                legacyReceipt: legacyReceipt,
                phase: phase,
                namespaceAcknowledgementDigest:
                    acknowledgement ?? namespaceAcknowledgementDigest,
                localManagedCommitDigest:
                    localCommit ?? localManagedCommitDigest,
                externalWitnessDigest:
                    externalWitness ?? externalWitnessDigest
            ),
            action: action
        )
    }

    private func failClosed(
        _ reason: JournalManagedRemoteAuthorityFailureReason
    ) -> JournalManagedRemoteAuthorityFenceTransition {
        JournalManagedRemoteAuthorityFenceTransition(
            fence: Self(
                binding: binding,
                rootIdentityDigest: rootIdentityDigest,
                legacyReceipt: legacyReceipt,
                phase: .recoveryRequired,
                namespaceAcknowledgementDigest:
                    namespaceAcknowledgementDigest,
                localManagedCommitDigest: localManagedCommitDigest,
                externalWitnessDigest: externalWitnessDigest
            ),
            action: .failClosed(reason)
        )
    }

    private struct SnapshotEnvelope: Codable {
        let fence: JournalManagedRemoteAuthorityFence
        let selfDigest: String
    }
}

private enum JournalManagedRemoteAuthorityFenceCodec {
    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    static func digest<Value: Encodable>(
        domain: String,
        value: Value
    ) throws -> String {
        var material = Data(domain.utf8)
        material.append(try encode(value))
        return SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<Value: Decodable>(_ data: Data) throws -> Value {
        try JSONDecoder().decode(Value.self, from: data)
    }
}
