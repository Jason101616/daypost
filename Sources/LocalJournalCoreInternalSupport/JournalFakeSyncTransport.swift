import Foundation
import LocalJournalCore

public enum JournalFakeDeliveryOrder: String, Codable, Sendable {
    case input
    case reversed
}

public enum JournalFakeRecordOutcome: Hashable, Codable, Sendable {
    case success
    case failure(SyncTransportFailure)
    case dropCallback
}

/// One deterministic fake-transport send. Per-record outcomes permit partial
/// success while order and generation overrides exercise callback fencing.
public struct JournalFakeSyncStep: Hashable, Codable, Sendable {
    public let order: JournalFakeDeliveryOrder
    public let outcomesByRecordName: [String: JournalFakeRecordOutcome]
    public let defaultOutcome: JournalFakeRecordOutcome
    public let callbackAccountGenerationOverride: SyncAccountGeneration?

    public init(
        order: JournalFakeDeliveryOrder = .input,
        outcomesByRecordName: [String: JournalFakeRecordOutcome] = [:],
        defaultOutcome: JournalFakeRecordOutcome = .success,
        callbackAccountGenerationOverride: SyncAccountGeneration? = nil
    ) {
        self.order = order
        self.outcomesByRecordName = outcomesByRecordName
        self.defaultOutcome = defaultOutcome
        self.callbackAccountGenerationOverride = callbackAccountGenerationOverride
    }
}

/// One opaque inbound record emitted by the deterministic fake transport.
/// The fake owns no journal payload semantics; the byte buffer stands in for
/// already-encoded transport data and is used only by task-owned tests.
public struct JournalFakeInboundRecord: Hashable, Codable, Sendable {
    public let opaqueRecordName: String
    public let logicalDigest: String
    public let encodedTransport: Data

    public init(
        opaqueRecordName: String,
        logicalDigest: String,
        encodedTransport: Data
    ) {
        self.opaqueRecordName = opaqueRecordName
        self.logicalDigest = logicalDigest.lowercased()
        self.encodedTransport = encodedTransport
    }
}

/// A transport-neutral fetch page. `requestToken` binds the page to the exact
/// position requested by the reducer; `nextToken` is present exactly when the
/// page reports more work.
public struct JournalFakeInboundPage: Hashable, Codable, Sendable {
    public let pageID: String
    public let requestToken: String?
    public let nextToken: String?
    public let moreComing: Bool
    public let records: [JournalFakeInboundRecord]
    public let engineStateSerialization: Data

    public init(
        pageID: String,
        requestToken: String?,
        nextToken: String?,
        moreComing: Bool,
        records: [JournalFakeInboundRecord],
        engineStateSerialization: Data
    ) {
        self.pageID = pageID
        self.requestToken = requestToken
        self.nextToken = nextToken
        self.moreComing = moreComing
        self.records = records
        self.engineStateSerialization = engineStateSerialization
    }
}

public enum JournalFakeInboundFetchOutcome: Hashable, Codable, Sendable {
    case page(JournalFakeInboundPage)
    case failure(SyncTransportFailure)
    case dropCallback
}

/// One deterministic inbound callback. Overrides let tests prove that account,
/// attempt, and lease fences reject stale or misbound callbacks.
public struct JournalFakeInboundFetchStep: Hashable, Codable, Sendable {
    public let outcome: JournalFakeInboundFetchOutcome
    public let callbackAccountGenerationOverride: SyncAccountGeneration?
    public let callbackAttemptOverride: UInt32?
    public let callbackLeaseTokenOverride: SyncAttemptLeaseToken?

    public init(
        outcome: JournalFakeInboundFetchOutcome,
        callbackAccountGenerationOverride: SyncAccountGeneration? = nil,
        callbackAttemptOverride: UInt32? = nil,
        callbackLeaseTokenOverride: SyncAttemptLeaseToken? = nil
    ) {
        self.outcome = outcome
        self.callbackAccountGenerationOverride = callbackAccountGenerationOverride
        self.callbackAttemptOverride = callbackAttemptOverride
        self.callbackLeaseTokenOverride = callbackLeaseTokenOverride
    }
}

public struct JournalFakeInboundFetchRequest: Hashable, Codable, Sendable {
    public let requestToken: String?
    public let accountGeneration: SyncAccountGeneration
    public let attempt: UInt32
    public let leaseToken: SyncAttemptLeaseToken

    public init(
        requestToken: String?,
        accountGeneration: SyncAccountGeneration,
        attempt: UInt32,
        leaseToken: SyncAttemptLeaseToken
    ) {
        self.requestToken = requestToken
        self.accountGeneration = accountGeneration
        self.attempt = attempt
        self.leaseToken = leaseToken
    }
}

public struct JournalFakeInboundFetchResult: Hashable, Codable, Sendable {
    public let requestToken: String?
    public let callbackAccountGeneration: SyncAccountGeneration
    public let attempt: UInt32
    public let leaseToken: SyncAttemptLeaseToken
    public let outcome: JournalFakeInboundFetchOutcome

    public init(
        requestToken: String?,
        callbackAccountGeneration: SyncAccountGeneration,
        attempt: UInt32,
        leaseToken: SyncAttemptLeaseToken,
        outcome: JournalFakeInboundFetchOutcome
    ) {
        self.requestToken = requestToken
        self.callbackAccountGeneration = callbackAccountGeneration
        self.attempt = attempt
        self.leaseToken = leaseToken
        self.outcome = outcome
    }
}

public enum JournalFakeInboundStatus: String, Codable, Sendable {
    case idle
    case fetching
    case moreComing
    case retryScheduled
    case complete
    case terminal
}

public enum JournalFakeInboundCommitPoint: String, Codable, Sendable {
    case durableInbox
    case localApply
    case engineState
}

public enum JournalFakeInboundTerminalReason: Hashable, Codable, Sendable {
    case tokenRewind
    case malformedPage
    case recordConflict
    case accountActionRequired
    case quotaBlocked
    case remoteResetRequired
    case quarantined
    case clockExhausted
}

public enum JournalFakeInboundDisposition: Hashable, Codable, Sendable {
    case pageCommitted(moreComing: Bool)
    case duplicatePage
    case rejectedStalePage
    case rejectedStaleGeneration
    case rejectedRequestBinding
    case retryScheduled(notBeforeTick: UInt64)
    case terminal(JournalFakeInboundTerminalReason)
    case noActiveFetch
}

private struct JournalFakeCommittedInboundFetch: Hashable, Codable, Sendable {
    let request: JournalFakeInboundFetchRequest
    let page: JournalFakeInboundPage
}

/// Restart-persistable inbound reducer used before any real service access.
/// Each accepted page is reduced on a copy and assigned only after the final
/// generation fence, modeling one atomic inbox/apply/engine-state transaction.
public struct JournalFakeInboundFetchReducer: Hashable, Codable, Sendable {
    public let accountGeneration: SyncAccountGeneration
    public let localCommitWitness: String
    public private(set) var status: JournalFakeInboundStatus
    public private(set) var committedEngineState: Data?
    public private(set) var lastCommitOrder: [JournalFakeInboundCommitPoint]

    private var nextRequestToken: String?
    private var nextAttempt: UInt32
    private var activeRequest: JournalFakeInboundFetchRequest?
    private var retryNotBeforeTick: UInt64?
    private var terminalReason: JournalFakeInboundTerminalReason?
    private var durableInbox: [String: JournalFakeInboundRecord]
    private var appliedRecords: [String: JournalFakeInboundRecord]
    private var committedFetches: [JournalFakeCommittedInboundFetch]

    public init(
        accountGeneration: SyncAccountGeneration,
        localCommitWitness: String
    ) {
        self.accountGeneration = accountGeneration
        self.localCommitWitness = localCommitWitness
        status = .idle
        committedEngineState = nil
        lastCommitOrder = []
        nextRequestToken = nil
        nextAttempt = 0
        activeRequest = nil
        retryNotBeforeTick = nil
        terminalReason = nil
        durableInbox = [:]
        appliedRecords = [:]
        committedFetches = []
    }

    public var durableInboxRecordNames: [String] {
        durableInbox.keys.sorted()
    }

    public var appliedRecordNames: [String] {
        appliedRecords.keys.sorted()
    }

    public var acceptedPageCount: Int {
        committedFetches.count
    }

    public mutating func prepareFetch(
        currentTick: UInt64,
        currentAccountGeneration: SyncAccountGeneration
    ) -> JournalFakeInboundFetchRequest? {
        guard currentAccountGeneration == accountGeneration,
              status != .complete,
              status != .terminal,
              activeRequest == nil else {
            return nil
        }
        if let retryNotBeforeTick, currentTick < retryNotBeforeTick {
            return nil
        }
        guard nextAttempt < UInt32.max else {
            enterTerminal(.clockExhausted)
            return nil
        }
        nextAttempt += 1
        let request = JournalFakeInboundFetchRequest(
            requestToken: nextRequestToken,
            accountGeneration: accountGeneration,
            attempt: nextAttempt,
            leaseToken: SyncAttemptLeaseToken(UUID())
        )
        activeRequest = request
        retryNotBeforeTick = nil
        status = .fetching
        return request
    }

    @discardableResult
    public mutating func expireFetch(
        currentTick: UInt64,
        currentAccountGeneration: SyncAccountGeneration
    ) -> JournalFakeInboundDisposition {
        if let terminalReason {
            return .terminal(terminalReason)
        }
        guard currentAccountGeneration == accountGeneration else {
            return .rejectedStaleGeneration
        }
        guard activeRequest != nil else {
            return .noActiveFetch
        }
        guard currentTick < UInt64.max else {
            enterTerminal(.clockExhausted)
            return .terminal(.clockExhausted)
        }
        activeRequest = nil
        let notBefore = currentTick + 1
        retryNotBeforeTick = notBefore
        status = .retryScheduled
        return .retryScheduled(notBeforeTick: notBefore)
    }

    @discardableResult
    public mutating func handle(
        _ result: JournalFakeInboundFetchResult,
        currentTick: UInt64,
        currentAccountGeneration: SyncAccountGeneration,
        generationBeforeStateCommit: SyncAccountGeneration? = nil
    ) -> JournalFakeInboundDisposition {
        if let terminalReason {
            return .terminal(terminalReason)
        }
        guard currentAccountGeneration == accountGeneration,
              result.callbackAccountGeneration == accountGeneration else {
            return .rejectedStaleGeneration
        }

        if case .page(let page) = result.outcome {
            if committedFetches.contains(where: {
                $0.page == page && Self.matches(result, request: $0.request)
            }) {
                return .duplicatePage
            }
            if committedFetches.contains(where: {
                $0.page.pageID == page.pageID
                    || $0.request.requestToken == page.requestToken
            }) {
                return .rejectedStalePage
            }
        }

        guard let activeRequest,
              Self.matches(result, request: activeRequest) else {
            return .rejectedRequestBinding
        }

        switch result.outcome {
        case .dropCallback:
            return .rejectedRequestBinding
        case .failure(let failure):
            return apply(
                failure: failure,
                currentTick: currentTick,
                currentAccountGeneration: currentAccountGeneration
            )
        case .page(let page):
            guard page.requestToken == activeRequest.requestToken else {
                return .rejectedRequestBinding
            }
            let generationAtCommit = generationBeforeStateCommit
                ?? currentAccountGeneration
            guard generationAtCommit == accountGeneration else {
                return .rejectedStaleGeneration
            }
            if let reason = pageTerminalReason(page) {
                enterTerminal(reason)
                return .terminal(reason)
            }

            // Build the complete post-state on local copies. None of these
            // values become visible until every fence and invariant passes.
            var proposedInbox = durableInbox
            var proposedApplied = appliedRecords
            for record in page.records {
                proposedInbox[record.opaqueRecordName] = record
            }
            for record in page.records {
                proposedApplied[record.opaqueRecordName] = record
            }

            durableInbox = proposedInbox
            appliedRecords = proposedApplied
            committedEngineState = page.engineStateSerialization
            lastCommitOrder = [.durableInbox, .localApply, .engineState]
            committedFetches.append(
                JournalFakeCommittedInboundFetch(
                    request: activeRequest,
                    page: page
                )
            )
            self.activeRequest = nil
            nextRequestToken = page.nextToken
            retryNotBeforeTick = nil
            status = page.moreComing ? .moreComing : .complete
            return .pageCommitted(moreComing: page.moreComing)
        }
    }

    private func pageTerminalReason(
        _ page: JournalFakeInboundPage
    ) -> JournalFakeInboundTerminalReason? {
        guard !page.pageID.isEmpty,
              !page.engineStateSerialization.isEmpty,
              page.moreComing == (page.nextToken != nil),
              page.nextToken.map({ $0 != page.requestToken }) ?? true else {
            return page.nextToken != nil && page.nextToken == page.requestToken
                ? .tokenRewind
                : .malformedPage
        }
        if let nextToken = page.nextToken,
           committedFetches.contains(where: {
               $0.request.requestToken == nextToken
           }) {
            return .tokenRewind
        }

        var recordsByName: [String: JournalFakeInboundRecord] = [:]
        for record in page.records {
            guard !record.opaqueRecordName.isEmpty,
                  Self.isSHA256(record.logicalDigest),
                  !record.encodedTransport.isEmpty else {
                return .malformedPage
            }
            if let pageRecord = recordsByName[record.opaqueRecordName],
               pageRecord != record {
                return .recordConflict
            }
            if let durableRecord = durableInbox[record.opaqueRecordName],
               durableRecord != record {
                return .recordConflict
            }
            recordsByName[record.opaqueRecordName] = record
        }
        return nil
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private mutating func apply(
        failure: SyncTransportFailure,
        currentTick: UInt64,
        currentAccountGeneration: SyncAccountGeneration
    ) -> JournalFakeInboundDisposition {
        guard currentAccountGeneration == accountGeneration else {
            return .rejectedStaleGeneration
        }
        switch failure {
        case .networkUnavailable, .networkFailure, .partialFailure,
             .assetNotAvailable, .missingStagedFile:
            return scheduleRetry(delay: 1, currentTick: currentTick)
        case .serviceUnavailable, .zoneBusy:
            return scheduleRetry(delay: 2, currentTick: currentTick)
        case .requestRateLimited(let retryAfterTicks):
            return scheduleRetry(
                delay: max(1, retryAfterTicks),
                currentTick: currentTick
            )
        case .changeTokenExpired:
            nextRequestToken = nil
            return scheduleRetry(delay: 1, currentTick: currentTick)
        case .notAuthenticated, .accountTemporarilyUnavailable, .restricted:
            enterTerminal(.accountActionRequired)
            return .terminal(.accountActionRequired)
        case .quotaExceeded:
            enterTerminal(.quotaBlocked)
            return .terminal(.quotaBlocked)
        case .zoneNotFound, .userDeletedZone:
            enterTerminal(.remoteResetRequired)
            return .terminal(.remoteResetRequired)
        case .serverRecordChanged, .limitExceeded, .unknown:
            enterTerminal(.quarantined)
            return .terminal(.quarantined)
        }
    }

    private mutating func scheduleRetry(
        delay: UInt64,
        currentTick: UInt64
    ) -> JournalFakeInboundDisposition {
        guard currentTick <= UInt64.max - delay else {
            enterTerminal(.clockExhausted)
            return .terminal(.clockExhausted)
        }
        activeRequest = nil
        let notBefore = currentTick + delay
        retryNotBeforeTick = notBefore
        status = .retryScheduled
        return .retryScheduled(notBeforeTick: notBefore)
    }

    private mutating func enterTerminal(
        _ reason: JournalFakeInboundTerminalReason
    ) {
        activeRequest = nil
        retryNotBeforeTick = nil
        terminalReason = reason
        status = .terminal
    }

    private static func matches(
        _ result: JournalFakeInboundFetchResult,
        request: JournalFakeInboundFetchRequest
    ) -> Bool {
        result.requestToken == request.requestToken
            && result.callbackAccountGeneration == request.accountGeneration
            && result.attempt == request.attempt
            && result.leaseToken == request.leaseToken
    }
}

/// Content-free scripted transport. Its cursor is Codable so terminating and
/// restoring a worker cannot replay a different fault script by accident.
public struct JournalFakeSyncTransport: Hashable, Codable, Sendable {
    public let steps: [JournalFakeSyncStep]
    public let inboundSteps: [JournalFakeInboundFetchStep]
    public private(set) var consumedStepCount: Int
    public private(set) var consumedInboundStepCount: Int

    public init(
        steps: [JournalFakeSyncStep],
        inboundSteps: [JournalFakeInboundFetchStep] = []
    ) {
        self.steps = steps
        self.inboundSteps = inboundSteps
        consumedStepCount = 0
        consumedInboundStepCount = 0
    }

    private enum CodingKeys: String, CodingKey {
        case steps
        case inboundSteps
        case consumedStepCount
        case consumedInboundStepCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        steps = try container.decode([JournalFakeSyncStep].self, forKey: .steps)
        inboundSteps = try container.decodeIfPresent(
            [JournalFakeInboundFetchStep].self,
            forKey: .inboundSteps
        ) ?? []
        consumedStepCount = try container.decode(
            Int.self,
            forKey: .consumedStepCount
        )
        consumedInboundStepCount = try container.decodeIfPresent(
            Int.self,
            forKey: .consumedInboundStepCount
        ) ?? 0
        guard consumedStepCount >= 0,
              consumedStepCount <= steps.count,
              consumedInboundStepCount >= 0,
              consumedInboundStepCount <= inboundSteps.count else {
            throw DecodingError.dataCorruptedError(
                forKey: .consumedStepCount,
                in: container,
                debugDescription: "Fake transport cursor is outside its persisted script."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(steps, forKey: .steps)
        try container.encode(inboundSteps, forKey: .inboundSteps)
        try container.encode(consumedStepCount, forKey: .consumedStepCount)
        try container.encode(
            consumedInboundStepCount,
            forKey: .consumedInboundStepCount
        )
    }

    public mutating func send(
        _ changes: [PendingRemoteChange]
    ) -> [RemoteRecordResult] {
        let step: JournalFakeSyncStep
        if consumedStepCount < steps.count {
            step = steps[consumedStepCount]
            consumedStepCount += 1
        } else {
            // Exhaustion is a deterministic offline condition, not an implicit
            // success that could create false remote-durability evidence.
            step = JournalFakeSyncStep(
                defaultOutcome: .failure(.networkUnavailable)
            )
        }

        let ordered: [PendingRemoteChange]
        switch step.order {
        case .input:
            ordered = changes
        case .reversed:
            ordered = Array(changes.reversed())
        }

        return ordered.compactMap { change in
            let scripted = step.outcomesByRecordName[
                change.binding.opaqueRecordName
            ] ?? step.defaultOutcome
            let outcome: RemoteRecordOutcome
            switch scripted {
            case .success:
                outcome = .success
            case .failure(let failure):
                outcome = .failure(failure)
            case .dropCallback:
                return nil
            }
            return RemoteRecordResult(
                binding: change.binding,
                callbackAccountGeneration: step
                    .callbackAccountGenerationOverride
                    ?? change.binding.accountGeneration,
                attempt: change.attempt,
                leaseToken: change.leaseToken,
                outcome: outcome
            )
        }
    }

    public mutating func fetch(
        _ request: JournalFakeInboundFetchRequest
    ) -> JournalFakeInboundFetchResult? {
        let step: JournalFakeInboundFetchStep
        if consumedInboundStepCount < inboundSteps.count {
            step = inboundSteps[consumedInboundStepCount]
            consumedInboundStepCount += 1
        } else {
            step = JournalFakeInboundFetchStep(
                outcome: .failure(.networkUnavailable)
            )
        }
        guard step.outcome != .dropCallback else { return nil }
        return JournalFakeInboundFetchResult(
            requestToken: request.requestToken,
            callbackAccountGeneration: step
                .callbackAccountGenerationOverride
                ?? request.accountGeneration,
            attempt: step.callbackAttemptOverride ?? request.attempt,
            leaseToken: step.callbackLeaseTokenOverride ?? request.leaseToken,
            outcome: step.outcome
        )
    }
}
