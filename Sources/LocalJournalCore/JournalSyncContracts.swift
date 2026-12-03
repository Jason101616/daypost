import Foundation

public enum JournalSyncContractError: Error, Equatable, Sendable {
    case invalidAccountGeneration
    case invalidDigest
    case invalidOpaqueRecordName
    case emptyRequiredComponentSet
    case duplicateRequiredComponent
    case incompleteRecordBindings
    case duplicateRecordName
    case conflictingRecordBinding
    case operationSemanticMismatch
    case operationBindingMismatch
}

/// Monotonic fence carried through fetch, send, callback, ACK, and apply. It is
/// intentionally unrelated to an account name or other identifying content.
public struct SyncAccountGeneration: Hashable, Codable, Sendable, Comparable {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) throws {
        guard rawValue > 0 else {
            throw JournalSyncContractError.invalidAccountGeneration
        }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode(UInt64.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SyncComponentKind: String, Codable, CaseIterable, Sendable {
    case namespace
    case operationRoot
    case operationPage
    case eventEnvelope
    case eventChunk
    case ancestorStub
    case purgeRoot
    case purgePage
    case textManifest
    case mediaManifest
    case mediaBlob
}

/// Logical ACK identity. It contains only a record kind and a digest, never a
/// title, entry body, path, filename, Apple identity, or CloudKit value.
public struct SyncComponentID: Hashable, Codable, Sendable, Comparable {
    public let kind: SyncComponentKind
    public let logicalDigest: String

    public init(kind: SyncComponentKind, logicalDigest: String) throws {
        let normalized = logicalDigest.lowercased()
        guard Self.isSHA256(normalized) else {
            throw JournalSyncContractError.invalidDigest
        }
        self.kind = kind
        self.logicalDigest = normalized
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.kind.rawValue != rhs.kind.rawValue {
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
        return lhs.logicalDigest < rhs.logicalDigest
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case logicalDigest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: container.decode(SyncComponentKind.self, forKey: .kind),
            logicalDigest: container.decode(String.self, forKey: .logicalDigest)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(logicalDigest, forKey: .logicalDigest)
    }

    static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

/// Durable cloud_record_map value. A success callback must match this complete
/// value; matching only the logical digest and record type is insufficient.
public struct SyncRecordBinding: Hashable, Codable, Sendable, Comparable {
    public let component: SyncComponentID
    public let opaqueRecordName: String
    public let accountGeneration: SyncAccountGeneration

    public init(
        component: SyncComponentID,
        opaqueRecordName: String,
        accountGeneration: SyncAccountGeneration
    ) throws {
        guard Self.isOpaqueRecordName(opaqueRecordName) else {
            throw JournalSyncContractError.invalidOpaqueRecordName
        }
        self.component = component
        self.opaqueRecordName = opaqueRecordName
        self.accountGeneration = accountGeneration
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.component != rhs.component {
            return lhs.component < rhs.component
        }
        return lhs.opaqueRecordName < rhs.opaqueRecordName
    }

    private enum CodingKeys: String, CodingKey {
        case component
        case opaqueRecordName
        case accountGeneration
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            component: container.decode(SyncComponentID.self, forKey: .component),
            opaqueRecordName: container.decode(String.self, forKey: .opaqueRecordName),
            accountGeneration: container.decode(
                SyncAccountGeneration.self,
                forKey: .accountGeneration
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(component, forKey: .component)
        try container.encode(opaqueRecordName, forKey: .opaqueRecordName)
        try container.encode(accountGeneration, forKey: .accountGeneration)
    }

    private static func isOpaqueRecordName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
                || $0 == "-"
                || $0 == "_"
        }
    }
}

/// Content-free, restartable operation membership manifest. The actual event
/// or media bytes are owned by their local stores and future transport codecs.
public struct SyncOperationEnvelope: Hashable, Codable, Sendable {
    public let operationID: UUID
    public let namespaceDigest: String
    public let semanticDigest: String
    public let accountGeneration: SyncAccountGeneration
    public let requiredComponents: [SyncComponentID]

    public init(
        operationID: UUID,
        namespaceDigest: String,
        semanticDigest: String,
        accountGeneration: SyncAccountGeneration,
        requiredComponents: [SyncComponentID]
    ) throws {
        let normalizedNamespace = namespaceDigest.lowercased()
        let normalizedSemantic = semanticDigest.lowercased()
        guard SyncComponentID.isSHA256(normalizedNamespace),
              SyncComponentID.isSHA256(normalizedSemantic) else {
            throw JournalSyncContractError.invalidDigest
        }
        guard !requiredComponents.isEmpty else {
            throw JournalSyncContractError.emptyRequiredComponentSet
        }
        guard Set(requiredComponents).count == requiredComponents.count else {
            throw JournalSyncContractError.duplicateRequiredComponent
        }
        self.operationID = operationID
        self.namespaceDigest = normalizedNamespace
        self.semanticDigest = normalizedSemantic
        self.accountGeneration = accountGeneration
        self.requiredComponents = requiredComponents.sorted()
    }

    private enum CodingKeys: String, CodingKey {
        case operationID
        case namespaceDigest
        case semanticDigest
        case accountGeneration
        case requiredComponents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            operationID: container.decode(UUID.self, forKey: .operationID),
            namespaceDigest: container.decode(String.self, forKey: .namespaceDigest),
            semanticDigest: container.decode(String.self, forKey: .semanticDigest),
            accountGeneration: container.decode(
                SyncAccountGeneration.self,
                forKey: .accountGeneration
            ),
            requiredComponents: container.decode(
                [SyncComponentID].self,
                forKey: .requiredComponents
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(operationID, forKey: .operationID)
        try container.encode(namespaceDigest, forKey: .namespaceDigest)
        try container.encode(semanticDigest, forKey: .semanticDigest)
        try container.encode(accountGeneration, forKey: .accountGeneration)
        try container.encode(requiredComponents, forKey: .requiredComponents)
    }
}

public struct PendingRemoteChange: Hashable, Codable, Sendable {
    public let operationID: UUID
    public let semanticDigest: String
    public let binding: SyncRecordBinding
    public let attempt: UInt32
    public let leaseToken: SyncAttemptLeaseToken

    public init(
        operationID: UUID,
        semanticDigest: String,
        binding: SyncRecordBinding,
        attempt: UInt32,
        leaseToken: SyncAttemptLeaseToken
    ) {
        self.operationID = operationID
        self.semanticDigest = semanticDigest
        self.binding = binding
        self.attempt = attempt
        self.leaseToken = leaseToken
    }
}

/// Opaque, content-free capability proving that one exact send attempt was
/// prepared by this outbox. A callback must echo it before it can change state.
public struct SyncAttemptLeaseToken: Hashable, Codable, Sendable {
    public let rawValue: UUID

    public init(_ rawValue: UUID) {
        self.rawValue = rawValue
    }
}

public struct SyncSendAttemptIdentity: Hashable, Codable, Sendable {
    public let attempt: UInt32
    public let leaseToken: SyncAttemptLeaseToken

    public init(attempt: UInt32, leaseToken: SyncAttemptLeaseToken) {
        self.attempt = attempt
        self.leaseToken = leaseToken
    }
}

public enum SyncTransportFailure: Hashable, Codable, Sendable {
    case networkUnavailable
    case networkFailure
    case serviceUnavailable
    case requestRateLimited(retryAfterTicks: UInt64)
    case zoneBusy
    case partialFailure
    case changeTokenExpired
    case serverRecordChanged
    case quotaExceeded
    case notAuthenticated
    case accountTemporarilyUnavailable
    case restricted
    case zoneNotFound
    case userDeletedZone
    case limitExceeded
    case assetNotAvailable
    case missingStagedFile
    case unknown(code: String)
}

public enum RemoteRecordOutcome: Hashable, Codable, Sendable {
    case success
    case failure(SyncTransportFailure)
}

public struct RemoteRecordResult: Hashable, Codable, Sendable {
    public let binding: SyncRecordBinding
    public let callbackAccountGeneration: SyncAccountGeneration
    public let attempt: UInt32
    public let leaseToken: SyncAttemptLeaseToken
    public let outcome: RemoteRecordOutcome

    public init(
        binding: SyncRecordBinding,
        callbackAccountGeneration: SyncAccountGeneration,
        attempt: UInt32,
        leaseToken: SyncAttemptLeaseToken,
        outcome: RemoteRecordOutcome
    ) {
        self.binding = binding
        self.callbackAccountGeneration = callbackAccountGeneration
        self.attempt = attempt
        self.leaseToken = leaseToken
        self.outcome = outcome
    }
}

public enum SyncRetryDisposition: Hashable, Codable, Sendable {
    case retryScheduled(notBeforeTick: UInt64)
    case tokenRefetchRequired(notBeforeTick: UInt64)
    case accountActionRequired
    case quotaBlocked
    case remoteResetRequired
    case quarantined
}

public enum JournalRemoteDurabilityStatus: String, Codable, Sendable {
    case queued
    case sending
    case acknowledged
    case retryScheduled
    case accountActionRequired
    case quotaBlocked
    case remoteResetRequired
    case quarantined
}

public enum JournalSyncResultApplication: Equatable, Sendable {
    case acknowledged(SyncComponentID)
    case duplicateAcknowledgement(SyncComponentID)
    case retryScheduled(SyncComponentID, notBeforeTick: UInt64)
    case terminal(SyncComponentID, disposition: SyncRetryDisposition)
    case rejectedRecordBinding(recordName: String)
    case rejectedUnknownRecord(recordName: String)
    case rejectedStaleGeneration(recordName: String)
    case rejectedStaleAttempt(recordName: String)
}

public enum SyncComponentDeliveryState: Hashable, Codable, Sendable {
    case queued
    case inFlight(
        leaseExpiresAtTick: UInt64,
        attempt: UInt32,
        leaseToken: SyncAttemptLeaseToken
    )
    case retryScheduled(failure: SyncTransportFailure, notBeforeTick: UInt64)
    case acknowledged
    case terminal(failure: SyncTransportFailure, disposition: SyncRetryDisposition)
}

public struct JournalSyncComponentProgress: Hashable, Codable, Sendable {
    public let binding: SyncRecordBinding
    public fileprivate(set) var state: SyncComponentDeliveryState
    public fileprivate(set) var attemptCount: UInt32
    public fileprivate(set) var acceptedAcknowledgement: SyncSendAttemptIdentity?

    public var retainedAttemptIdentityCount: Int {
        switch state {
        case .inFlight:
            return 1
        default:
            return acceptedAcknowledgement == nil ? 0 : 1
        }
    }
}

public struct JournalSyncOutboxOperation: Hashable, Codable, Sendable {
    public let envelope: SyncOperationEnvelope
    public fileprivate(set) var components: [JournalSyncComponentProgress]

    public var status: JournalRemoteDurabilityStatus {
        if components.allSatisfy({ $0.state == .acknowledged }) {
            return .acknowledged
        }
        let terminalDispositions = components.compactMap { progress -> SyncRetryDisposition? in
            guard case .terminal(_, let disposition) = progress.state else {
                return nil
            }
            return disposition
        }
        if terminalDispositions.contains(.remoteResetRequired) {
            return .remoteResetRequired
        }
        if terminalDispositions.contains(.accountActionRequired) {
            return .accountActionRequired
        }
        if terminalDispositions.contains(.quotaBlocked) {
            return .quotaBlocked
        }
        if terminalDispositions.contains(.quarantined) {
            return .quarantined
        }
        if components.contains(where: {
            if case .inFlight = $0.state { return true }
            return false
        }) {
            return .sending
        }
        if components.contains(where: {
            switch $0.state {
            case .retryScheduled:
                return true
            case .terminal(_, .tokenRefetchRequired):
                return true
            default:
                return false
            }
        }) {
            return .retryScheduled
        }
        return .queued
    }
}

/// Restart-persistable, transport-neutral outbox state machine. It deliberately
/// owns no payload bytes and performs no network or CloudKit work.
public struct JournalSyncOutbox: Hashable, Codable, Sendable {
    public private(set) var operations: [JournalSyncOutboxOperation]

    public init() {
        operations = []
    }

    private enum CodingKeys: String, CodingKey {
        case operations
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        operations = try container.decode(
            [JournalSyncOutboxOperation].self,
            forKey: .operations
        )
        do {
            try validatePersistedState()
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .operations,
                in: container,
                debugDescription: "Persisted sync outbox violates record binding invariants."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(operations, forKey: .operations)
    }

    @discardableResult
    public mutating func enqueue(
        envelope: SyncOperationEnvelope,
        bindings: [SyncRecordBinding]
    ) throws -> Bool {
        let normalizedBindings = bindings.sorted()
        guard Set(normalizedBindings.map(\.component))
            == Set(envelope.requiredComponents),
            normalizedBindings.count == envelope.requiredComponents.count,
            normalizedBindings.allSatisfy({
                $0.accountGeneration == envelope.accountGeneration
            }) else {
            throw JournalSyncContractError.incompleteRecordBindings
        }
        guard Set(normalizedBindings.map(\.opaqueRecordName)).count
            == normalizedBindings.count else {
            throw JournalSyncContractError.duplicateRecordName
        }
        try validateGlobalBindings(normalizedBindings)

        if let existing = operations.first(where: {
            $0.envelope.operationID == envelope.operationID
        }) {
            guard existing.envelope == envelope else {
                throw JournalSyncContractError.operationSemanticMismatch
            }
            guard existing.components.map(\.binding) == normalizedBindings else {
                throw JournalSyncContractError.operationBindingMismatch
            }
            return false
        }

        operations.append(
            JournalSyncOutboxOperation(
                envelope: envelope,
                components: normalizedBindings.map {
                    JournalSyncComponentProgress(
                        binding: $0,
                        state: .queued,
                        attemptCount: 0,
                        acceptedAcknowledgement: nil
                    )
                }
            )
        )
        return true
    }

    public mutating func prepareBatch(
        currentTick: UInt64,
        accountGeneration: SyncAccountGeneration,
        limit: Int
    ) -> [PendingRemoteChange] {
        guard limit > 0 else { return [] }
        var batch: [PendingRemoteChange] = []

        for operationIndex in operations.indices {
            guard operations[operationIndex].envelope.accountGeneration
                    == accountGeneration else {
                continue
            }
            for componentIndex in operations[operationIndex].components.indices {
                guard batch.count < limit else { return batch }
                let state = operations[operationIndex].components[componentIndex].state
                guard Self.isDue(state, at: currentTick) else { continue }

                let nextAttempt = Self.increment(
                    operations[operationIndex].components[componentIndex].attemptCount
                )
                let leaseToken = SyncAttemptLeaseToken(UUID())
                operations[operationIndex].components[componentIndex].attemptCount = nextAttempt
                operations[operationIndex].components[componentIndex]
                    .acceptedAcknowledgement = nil
                operations[operationIndex].components[componentIndex].state = .inFlight(
                    leaseExpiresAtTick: Self.adding(1, to: currentTick),
                    attempt: nextAttempt,
                    leaseToken: leaseToken
                )
                let envelope = operations[operationIndex].envelope
                let binding = operations[operationIndex].components[componentIndex].binding
                batch.append(
                    PendingRemoteChange(
                        operationID: envelope.operationID,
                        semanticDigest: envelope.semanticDigest,
                        binding: binding,
                        attempt: nextAttempt,
                        leaseToken: leaseToken
                    )
                )
            }
        }
        return batch
    }

    @discardableResult
    public mutating func apply(
        results: [RemoteRecordResult],
        currentTick: UInt64,
        accountGeneration: SyncAccountGeneration
    ) -> [JournalSyncResultApplication] {
        results.map { result in
            apply(
                result: result,
                currentTick: currentTick,
                accountGeneration: accountGeneration
            )
        }
    }

    public func status(operationID: UUID) -> JournalRemoteDurabilityStatus? {
        operations.first(where: { $0.envelope.operationID == operationID })?.status
    }

    public func acknowledgedComponents(operationID: UUID) -> Set<SyncComponentID> {
        guard let operation = operations.first(where: {
            $0.envelope.operationID == operationID
        }) else { return [] }
        return Set(
            operation.components.compactMap {
                $0.state == .acknowledged ? $0.binding.component : nil
            }
        )
    }

    private mutating func apply(
        result: RemoteRecordResult,
        currentTick: UInt64,
        accountGeneration: SyncAccountGeneration
    ) -> JournalSyncResultApplication {
        guard result.callbackAccountGeneration == accountGeneration,
              result.binding.accountGeneration == accountGeneration else {
            return .rejectedStaleGeneration(
                recordName: result.binding.opaqueRecordName
            )
        }

        var matches: [(operation: Int, component: Int)] = []
        for operationIndex in operations.indices where
            operations[operationIndex].envelope.accountGeneration == accountGeneration
        {
            for componentIndex in operations[operationIndex].components.indices where
                operations[operationIndex].components[componentIndex]
                    .binding.component == result.binding.component
            {
                matches.append((operationIndex, componentIndex))
            }
        }
        guard !matches.isEmpty else {
            let recordNameExists = operations.contains { operation in
                operation.components.contains {
                    $0.binding.opaqueRecordName == result.binding.opaqueRecordName
                }
            }
            return recordNameExists
                ? .rejectedRecordBinding(recordName: result.binding.opaqueRecordName)
                : .rejectedUnknownRecord(recordName: result.binding.opaqueRecordName)
        }
        guard matches.allSatisfy({ match in
            operations[match.operation].components[match.component].binding
                == result.binding
        }) else {
            return .rejectedRecordBinding(recordName: result.binding.opaqueRecordName)
        }

        let resultIdentity = SyncSendAttemptIdentity(
            attempt: result.attempt,
            leaseToken: result.leaseToken
        )
        let acknowledgedMatches = matches.filter { match in
            let progress = operations[match.operation].components[match.component]
            return progress.state == .acknowledged
                && progress.acceptedAcknowledgement == resultIdentity
        }
        if case .success = result.outcome, acknowledgedMatches.count == 1 {
            return .duplicateAcknowledgement(result.binding.component)
        }

        let currentMatches = matches.filter { match in
            guard case .inFlight(_, let attempt, let leaseToken) =
                operations[match.operation].components[match.component].state else {
                return false
            }
            return attempt == result.attempt && leaseToken == result.leaseToken
        }
        guard currentMatches.count == 1 else {
            return .rejectedStaleAttempt(
                recordName: result.binding.opaqueRecordName
            )
        }

        switch result.outcome {
        case .success:
            for match in currentMatches {
                operations[match.operation].components[match.component]
                    .acceptedAcknowledgement = resultIdentity
                operations[match.operation].components[match.component].state
                    = .acknowledged
            }
            return .acknowledged(result.binding.component)

        case .failure(let failure):
            let disposition = Self.disposition(
                for: failure,
                attempt: result.attempt,
                currentTick: currentTick
            )
            for match in currentMatches where
                operations[match.operation].components[match.component].state
                    != .acknowledged
            {
                operations[match.operation].components[match.component]
                    .acceptedAcknowledgement = nil
                switch disposition {
                case .retryScheduled(let notBeforeTick),
                     .tokenRefetchRequired(let notBeforeTick):
                    operations[match.operation].components[match.component].state
                        = .retryScheduled(
                            failure: failure,
                            notBeforeTick: notBeforeTick
                        )
                default:
                    operations[match.operation].components[match.component].state
                        = .terminal(failure: failure, disposition: disposition)
                }
            }
            switch disposition {
            case .retryScheduled(let notBeforeTick),
                 .tokenRefetchRequired(let notBeforeTick):
                return .retryScheduled(
                    result.binding.component,
                    notBeforeTick: notBeforeTick
                )
            default:
                return .terminal(
                    result.binding.component,
                    disposition: disposition
                )
            }
        }
    }

    private func validateGlobalBindings(_ proposed: [SyncRecordBinding]) throws {
        for binding in proposed {
            for operation in operations {
                for existing in operation.components.map(\.binding) {
                    if existing.component == binding.component,
                       existing != binding {
                        throw JournalSyncContractError.conflictingRecordBinding
                    }
                    if existing.opaqueRecordName == binding.opaqueRecordName,
                       existing.component != binding.component {
                        throw JournalSyncContractError.duplicateRecordName
                    }
                }
            }
        }
    }

    private func validatePersistedState() throws {
        guard Set(operations.map(\.envelope.operationID)).count
            == operations.count else {
            throw JournalSyncContractError.operationSemanticMismatch
        }
        var componentBindings: [SyncComponentID: SyncRecordBinding] = [:]
        var recordComponents: [String: SyncComponentID] = [:]
        var leaseTokens: Set<SyncAttemptLeaseToken> = []
        for operation in operations {
            let bindings = operation.components.map(\.binding)
            guard Set(bindings.map(\.component))
                    == Set(operation.envelope.requiredComponents),
                  bindings.count == operation.envelope.requiredComponents.count,
                  bindings.allSatisfy({
                      $0.accountGeneration == operation.envelope.accountGeneration
                  }) else {
                throw JournalSyncContractError.incompleteRecordBindings
            }
            for progress in operation.components {
                if progress.state == .queued,
                   (progress.attemptCount != 0
                        || progress.acceptedAcknowledgement != nil) {
                    throw JournalSyncContractError.operationBindingMismatch
                }
                if progress.state != .queued,
                   progress.attemptCount == 0 {
                    throw JournalSyncContractError.operationBindingMismatch
                }
                if case .inFlight(_, let attempt, let leaseToken) = progress.state {
                    guard progress.acceptedAcknowledgement == nil,
                          attempt > 0,
                          attempt <= progress.attemptCount,
                          leaseTokens.insert(leaseToken).inserted else {
                        throw JournalSyncContractError.operationBindingMismatch
                    }
                }
                if progress.state == .acknowledged {
                    guard let acknowledgement = progress.acceptedAcknowledgement,
                          acknowledgement.attempt > 0,
                          acknowledgement.attempt <= progress.attemptCount,
                          leaseTokens.insert(
                              acknowledgement.leaseToken
                          ).inserted else {
                        throw JournalSyncContractError.operationBindingMismatch
                    }
                } else if progress.acceptedAcknowledgement != nil {
                    throw JournalSyncContractError.operationBindingMismatch
                }
                if let existing = componentBindings[progress.binding.component],
                   existing != progress.binding {
                    throw JournalSyncContractError.conflictingRecordBinding
                }
                if let existing = recordComponents[
                    progress.binding.opaqueRecordName
                ], existing != progress.binding.component {
                    throw JournalSyncContractError.duplicateRecordName
                }
                componentBindings[progress.binding.component] = progress.binding
                recordComponents[progress.binding.opaqueRecordName]
                    = progress.binding.component
            }
        }
    }

    private static func isDue(
        _ state: SyncComponentDeliveryState,
        at tick: UInt64
    ) -> Bool {
        switch state {
        case .queued:
            return true
        case .inFlight(let leaseExpiresAtTick, _, _):
            return leaseExpiresAtTick != UInt64.max
                && tick >= leaseExpiresAtTick
        case .retryScheduled(_, let notBeforeTick):
            return notBeforeTick != UInt64.max
                && tick >= notBeforeTick
        case .acknowledged, .terminal:
            return false
        }
    }

    private static func disposition(
        for failure: SyncTransportFailure,
        attempt: UInt32,
        currentTick: UInt64
    ) -> SyncRetryDisposition {
        switch failure {
        case .requestRateLimited(let retryAfterTicks):
            return .retryScheduled(
                notBeforeTick: adding(max(retryAfterTicks, 1), to: currentTick)
            )
        case .networkUnavailable,
             .networkFailure,
             .serviceUnavailable,
             .zoneBusy,
             .partialFailure:
            let shift = min(Int(attempt.saturatingSubtract(1)), 6)
            let delay = UInt64(1) << UInt64(shift)
            return .retryScheduled(
                notBeforeTick: adding(delay, to: currentTick)
            )
        case .changeTokenExpired:
            return .tokenRefetchRequired(
                notBeforeTick: adding(1, to: currentTick)
            )
        case .quotaExceeded:
            return .quotaBlocked
        case .notAuthenticated,
             .accountTemporarilyUnavailable,
             .restricted:
            return .accountActionRequired
        case .zoneNotFound, .userDeletedZone:
            return .remoteResetRequired
        case .serverRecordChanged,
             .limitExceeded,
             .assetNotAvailable,
             .missingStagedFile,
             .unknown:
            return .quarantined
        }
    }

    private static func adding(_ delta: UInt64, to value: UInt64) -> UInt64 {
        let (result, overflow) = value.addingReportingOverflow(delta)
        return overflow ? UInt64.max : result
    }

    private static func increment(_ value: UInt32) -> UInt32 {
        value == UInt32.max ? UInt32.max : value + 1
    }
}

private extension UInt32 {
    func saturatingSubtract(_ amount: UInt32) -> UInt32 {
        self >= amount ? self - amount : 0
    }
}
