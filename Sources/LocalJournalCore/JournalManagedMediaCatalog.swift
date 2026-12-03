import Darwin
import Foundation
import SQLite3

public enum JournalManagedMediaCatalogError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible
{
    case invalidFence
    case invalidNamespace
    case nonAdvancingFence
    case invalidComponent
    case emptyComponentSet
    case duplicateComponent
    case unknownBlob
    case portableReferenceConflict
    case accountFenceMismatch
    case accountAdoptionRequired
    case accountAdoptionEvidenceMismatch
    case accountAdoptionCapabilityMismatch
    case accountAdoptionCapabilityConsumed
    case manifestComponentRequired
    case requiredComponentClosureMismatch
    case attemptMismatch
    case componentMismatch
    case invalidEvidence
    case garbageCollectionEvidenceMismatch
    case invalidState
    case nonCanonicalState
    case oversizedState

    public var description: String {
        switch self {
        case .invalidFence:
            return "invalid-fence"
        case .invalidNamespace:
            return "invalid-namespace"
        case .nonAdvancingFence:
            return "non-advancing-fence"
        case .invalidComponent:
            return "invalid-component"
        case .emptyComponentSet:
            return "empty-component-set"
        case .duplicateComponent:
            return "duplicate-component"
        case .unknownBlob:
            return "unknown-blob"
        case .portableReferenceConflict:
            return "portable-reference-conflict"
        case .accountFenceMismatch:
            return "account-fence-mismatch"
        case .accountAdoptionRequired:
            return "account-adoption-required"
        case .accountAdoptionEvidenceMismatch:
            return "account-adoption-evidence-mismatch"
        case .accountAdoptionCapabilityMismatch:
            return "account-adoption-capability-mismatch"
        case .accountAdoptionCapabilityConsumed:
            return "account-adoption-capability-consumed"
        case .manifestComponentRequired:
            return "manifest-component-required"
        case .requiredComponentClosureMismatch:
            return "required-component-closure-mismatch"
        case .attemptMismatch:
            return "attempt-mismatch"
        case .componentMismatch:
            return "component-mismatch"
        case .invalidEvidence:
            return "invalid-evidence"
        case .garbageCollectionEvidenceMismatch:
            return "garbage-collection-evidence-mismatch"
        case .invalidState:
            return "invalid-state"
        case .nonCanonicalState:
            return "non-canonical-state"
        case .oversizedState:
            return "oversized-state"
        }
    }
}

public struct JournalManagedMediaAccountFence:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let accountScopeDigest: String
    public let generation: UInt64

    public init(
        accountScopeDigest: String,
        generation: UInt64
    ) throws {
        let normalized = accountScopeDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalized),
              generation > 0 else {
            throw JournalManagedMediaCatalogError.invalidFence
        }
        self.accountScopeDigest = normalized
        self.generation = generation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(
            keyedBy: JournalManagedMediaAccountFenceCodingKeys.self
        )
        try self.init(
            accountScopeDigest: container.decode(
                String.self,
                forKey: .accountScopeDigest
            ),
            generation: container.decode(UInt64.self, forKey: .generation)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(
            keyedBy: JournalManagedMediaAccountFenceCodingKeys.self
        )
        try container.encode(
            accountScopeDigest,
            forKey: .accountScopeDigest
        )
        try container.encode(generation, forKey: .generation)
    }
}

private enum JournalManagedMediaAccountFenceCodingKeys: String, CodingKey {
    case accountScopeDigest
    case generation
}

struct JournalManagedMediaAccountAdoptionEvidence:
    Equatable,
    Sendable
{
    let namespaceDigest: String
    let oldFence: JournalManagedMediaAccountFence
    let newFence: JournalManagedMediaAccountFence
    let blobIdentity: JournalManagedMediaBlobIdentity
    let manifestComponent: JournalManagedMediaComponentID

    init(
        namespaceDigest: String,
        oldFence: JournalManagedMediaAccountFence,
        newFence: JournalManagedMediaAccountFence,
        blobIdentity: JournalManagedMediaBlobIdentity,
        manifestComponent: JournalManagedMediaComponentID
    ) throws {
        let normalizedNamespace = namespaceDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalizedNamespace)
        else {
            throw JournalManagedMediaCatalogError.invalidNamespace
        }
        guard oldFence != newFence,
              manifestComponent.kind == .manifest else {
            throw JournalManagedMediaCatalogError
                .accountAdoptionEvidenceMismatch
        }
        self.namespaceDigest = normalizedNamespace
        self.oldFence = oldFence
        self.newFence = newFence
        self.blobIdentity = blobIdentity
        self.manifestComponent = manifestComponent
    }
}

struct JournalManagedMediaAccountAdoptionChallenge:
    Equatable,
    Sendable
{
    fileprivate let binding: JournalManagedMediaAccountAdoptionBinding
}

private struct JournalManagedMediaAccountAdoptionBinding:
    Equatable,
    Sendable
{
    let namespaceDigest: String
    let oldFence: JournalManagedMediaAccountFence
    let newFence: JournalManagedMediaAccountFence
    let blobIdentity: JournalManagedMediaBlobIdentity
    let manifestComponent: JournalManagedMediaComponentID

    init(_ evidence: JournalManagedMediaAccountAdoptionEvidence) {
        namespaceDigest = evidence.namespaceDigest
        oldFence = evidence.oldFence
        newFence = evidence.newFence
        blobIdentity = evidence.blobIdentity
        manifestComponent = evidence.manifestComponent
    }
}

private final class JournalManagedMediaAccountAdoptionCapabilityState:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var consumed = false

    func consume() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else {
            throw JournalManagedMediaCatalogError
                .accountAdoptionCapabilityConsumed
        }
        consumed = true
    }
}

/// Non-Codable, copy-safe single-use authority to re-adopt one detached blob.
///
/// The fixture verifier below is intentionally internal to Core. A future
/// production composition must replace its task-owned evidence with verified
/// account/namespace/blob observations before exposing an issuer.
struct JournalManagedMediaAccountAdoptionCapability: Sendable {
    fileprivate let binding: JournalManagedMediaAccountAdoptionBinding
    private let state: JournalManagedMediaAccountAdoptionCapabilityState

    fileprivate init(
        binding: JournalManagedMediaAccountAdoptionBinding
    ) {
        self.binding = binding
        self.state = JournalManagedMediaAccountAdoptionCapabilityState()
    }

    fileprivate func consume() throws {
        try state.consume()
    }
}

enum JournalManagedMediaAccountAdoptionVerifier {
    static func issueFixtureCapability(
        challenge: JournalManagedMediaAccountAdoptionChallenge,
        evidence: JournalManagedMediaAccountAdoptionEvidence
    ) throws -> JournalManagedMediaAccountAdoptionCapability {
        let binding = JournalManagedMediaAccountAdoptionBinding(evidence)
        guard challenge.binding == binding else {
            throw JournalManagedMediaCatalogError
                .accountAdoptionEvidenceMismatch
        }
        return JournalManagedMediaAccountAdoptionCapability(binding: binding)
    }
}

public struct JournalManagedMediaComponentID:
    Codable,
    Equatable,
    Hashable,
    Sendable,
    Comparable,
    CustomStringConvertible
{
    public enum Kind: String, Codable, Equatable, Sendable {
        case manifest
        case asset
    }

    public let kind: Kind
    public let digest: String

    public init(kind: Kind, digest: String) throws {
        let normalized = digest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalized) else {
            throw JournalManagedMediaCatalogError.invalidComponent
        }
        self.kind = kind
        self.digest = normalized
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(
            keyedBy: JournalManagedMediaComponentCodingKeys.self
        )
        try self.init(
            kind: container.decode(Kind.self, forKey: .kind),
            digest: container.decode(String.self, forKey: .digest)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(
            keyedBy: JournalManagedMediaComponentCodingKeys.self
        )
        try container.encode(kind, forKey: .kind)
        try container.encode(digest, forKey: .digest)
    }

    public static func < (
        lhs: JournalManagedMediaComponentID,
        rhs: JournalManagedMediaComponentID
    ) -> Bool {
        if lhs.kind.rawValue != rhs.kind.rawValue {
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
        return lhs.digest < rhs.digest
    }

    public var description: String {
        switch kind {
        case .manifest:
            return "manifest-component"
        case .asset:
            return "asset-component"
        }
    }
}

private enum JournalManagedMediaComponentCodingKeys: String, CodingKey {
    case kind
    case digest
}

public enum JournalManagedTextRecoverability:
    String,
    Codable,
    Equatable,
    Sendable
{
    case localOnly
    case pending
    case acknowledged
    case blocked
}

public enum JournalManagedMediaTransferBlock:
    String,
    Codable,
    Equatable,
    Sendable,
    CustomStringConvertible
{
    case quotaExceeded
    case backpressure
    case accountFenceChanged

    public var description: String {
        switch self {
        case .quotaExceeded:
            return "quota-exceeded"
        case .backpressure:
            return "backpressure"
        case .accountFenceChanged:
            return "account-fence-changed"
        }
    }
}

public enum JournalManagedMediaRecoverability:
    Equatable,
    Sendable
{
    case notScheduled
    case pending(
        acknowledgedComponentCount: Int,
        requiredComponentCount: Int
    )
    case acknowledged(componentCount: Int)
    case blocked(
        reason: JournalManagedMediaTransferBlock,
        acknowledgedComponentCount: Int,
        requiredComponentCount: Int
    )
}

public struct JournalManagedMediaRecoverabilityStatus:
    Equatable,
    Sendable
{
    public let text: JournalManagedTextRecoverability
    public let media: JournalManagedMediaRecoverability

    public init(
        text: JournalManagedTextRecoverability,
        media: JournalManagedMediaRecoverability
    ) {
        self.text = text
        self.media = media
    }
}

public enum JournalManagedMediaBindingOutcome: Equatable, Sendable {
    case inserted
    case alreadyBound
}

public enum JournalManagedMediaUnbindOutcome: Equatable, Sendable {
    case removed
    case notFound
}

public enum JournalManagedMediaTransferStartOutcome: Equatable, Sendable {
    case started
    case resumed
}

public enum JournalManagedMediaAcknowledgementOutcome:
    Equatable,
    Sendable
{
    case recorded
    case alreadyRecorded
    case complete
}

public enum JournalManagedMediaRemoteDispositionEvidence:
    Equatable,
    Sendable
{
    case completeReplicaVerified(receiptDigest: String)
    case purgeFenceAcknowledged(receiptDigest: String)
}

public enum JournalManagedMediaLocalDispositionEvidence:
    Equatable,
    Sendable
{
    case verifiedOwnedBlob(
        receiptDigest: String,
        stagingCopiesAbsent: Bool
    )
}

public struct JournalManagedMediaRetentionEvidence:
    Equatable,
    Sendable
{
    public let policyDigest: String
    public let notBeforeMilliseconds: Int64
    public let observedAtMilliseconds: Int64

    public init(
        policyDigest: String,
        notBeforeMilliseconds: Int64,
        observedAtMilliseconds: Int64
    ) throws {
        let normalized = policyDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalized),
              notBeforeMilliseconds >= 0,
              observedAtMilliseconds >= 0 else {
            throw JournalManagedMediaCatalogError.invalidEvidence
        }
        self.policyDigest = normalized
        self.notBeforeMilliseconds = notBeforeMilliseconds
        self.observedAtMilliseconds = observedAtMilliseconds
    }
}

public enum JournalManagedMediaRollbackEvidence:
    Equatable,
    Sendable
{
    case replacementReplicaVerified(receiptDigest: String)
    case rollbackWindowClosed(receiptDigest: String)
}

public struct JournalManagedMediaGarbageCollectionEvidence:
    Equatable,
    Sendable
{
    public let blobIdentity: JournalManagedMediaBlobIdentity
    public let fence: JournalManagedMediaAccountFence
    public var remoteDisposition:
        JournalManagedMediaRemoteDispositionEvidence?
    public var localDisposition:
        JournalManagedMediaLocalDispositionEvidence?
    public var retentionEvidence: JournalManagedMediaRetentionEvidence?
    public var rollbackEvidence: JournalManagedMediaRollbackEvidence?

    public init(
        blobIdentity: JournalManagedMediaBlobIdentity,
        fence: JournalManagedMediaAccountFence,
        remoteDisposition:
            JournalManagedMediaRemoteDispositionEvidence?,
        localDisposition:
            JournalManagedMediaLocalDispositionEvidence?,
        retentionEvidence: JournalManagedMediaRetentionEvidence?,
        rollbackEvidence: JournalManagedMediaRollbackEvidence?
    ) throws {
        self.blobIdentity = blobIdentity
        self.fence = fence
        self.remoteDisposition = remoteDisposition
        self.localDisposition = localDisposition
        self.retentionEvidence = retentionEvidence
        self.rollbackEvidence = rollbackEvidence
        try validate()
    }

    fileprivate func validate() throws {
        if let remoteDisposition {
            let receipt: String
            switch remoteDisposition {
            case .completeReplicaVerified(let value),
                 .purgeFenceAcknowledged(let value):
                receipt = value
            }
            guard JournalManagedMediaCatalogCodec.isDigest(
                receipt.lowercased()
            ) else {
                throw JournalManagedMediaCatalogError.invalidEvidence
            }
        }
        if let localDisposition {
            let receipt: String
            switch localDisposition {
            case .verifiedOwnedBlob(let value, _):
                receipt = value
            }
            guard JournalManagedMediaCatalogCodec.isDigest(
                receipt.lowercased()
            ) else {
                throw JournalManagedMediaCatalogError.invalidEvidence
            }
        }
        if let rollbackEvidence {
            let receipt: String
            switch rollbackEvidence {
            case .replacementReplicaVerified(let value),
                 .rollbackWindowClosed(let value):
                receipt = value
            }
            guard JournalManagedMediaCatalogCodec.isDigest(
                receipt.lowercased()
            ) else {
                throw JournalManagedMediaCatalogError.invalidEvidence
            }
        }
        if let retentionEvidence {
            _ = try JournalManagedMediaRetentionEvidence(
                policyDigest: retentionEvidence.policyDigest,
                notBeforeMilliseconds:
                    retentionEvidence.notBeforeMilliseconds,
                observedAtMilliseconds:
                    retentionEvidence.observedAtMilliseconds
            )
        }
    }
}

public enum JournalManagedMediaGarbageCollectionIneligibility:
    String,
    Equatable,
    Sendable
{
    case referenced
    case componentAcknowledgementIncomplete
    case transferBlocked
    case remoteDispositionUnproven
    case localDispositionUnproven
    case retentionNotElapsed
    case rollbackUnproven
}

public enum JournalManagedMediaGarbageCollectionDecision:
    Equatable,
    Sendable
{
    case eligible
    case ineligible(
        [JournalManagedMediaGarbageCollectionIneligibility]
    )
}

/// Durable, local-only media ownership and recoverability state.
///
/// This value records references, exact component acknowledgements, and
/// evidence-only release eligibility. It intentionally exposes no operation
/// that can remove bytes or contact an external service.
public struct JournalManagedMediaCatalog: Sendable {
    private static let schemaVersion = 2
    private static let maximumStateByteCount = 8 * 1024 * 1024

    private var state: JournalManagedMediaCatalogState

    public init(
        namespaceDigest: String,
        fence: JournalManagedMediaAccountFence
    ) throws {
        let normalizedNamespace = namespaceDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalizedNamespace)
        else {
            throw JournalManagedMediaCatalogError.invalidNamespace
        }
        _ = try JournalManagedMediaAccountFence(
            accountScopeDigest: fence.accountScopeDigest,
            generation: fence.generation
        )
        state = JournalManagedMediaCatalogState(
            schemaVersion: Self.schemaVersion,
            namespaceDigest: normalizedNamespace,
            fence: fence,
            textRecoverability: .localOnly,
            blobs: [],
            bindings: []
        )
    }

    public init(canonicalStateData data: Data) throws {
        guard !data.isEmpty,
              data.count <= Self.maximumStateByteCount else {
            throw JournalManagedMediaCatalogError.oversizedState
        }
        let decoded: JournalManagedMediaCatalogState
        do {
            decoded = try JSONDecoder().decode(
                JournalManagedMediaCatalogState.self,
                from: data
            )
        } catch let error as JournalManagedMediaCatalogError {
            throw error
        } catch {
            throw JournalManagedMediaCatalogError.invalidState
        }
        try Self.validate(decoded)
        let normalized = Self.normalized(decoded)
        let canonical = try Self.encode(normalized)
        guard canonical == data else {
            throw JournalManagedMediaCatalogError.nonCanonicalState
        }
        state = normalized
    }

    public var currentFence: JournalManagedMediaAccountFence {
        state.fence
    }

    public var blobCount: Int {
        state.blobs.count
    }

    public mutating func bind(
        entryID: EntryID,
        portableMediaID: JournalPortableMediaID,
        to identity: JournalManagedMediaBlobIdentity
    ) throws -> JournalManagedMediaBindingOutcome {
        let identityRecord = JournalManagedMediaCatalogIdentity(identity)
        if let existing = state.bindings.first(where: {
            $0.entryID == entryID.description
                && $0.portableMediaID == portableMediaID.rawValue
        }) {
            guard existing.identity == identityRecord else {
                throw JournalManagedMediaCatalogError
                    .portableReferenceConflict
            }
            return .alreadyBound
        }
        if state.bindings.contains(where: {
            $0.portableMediaID == portableMediaID.rawValue
                && $0.identity != identityRecord
        }) {
            throw JournalManagedMediaCatalogError.portableReferenceConflict
        }
        if !state.blobs.contains(where: { $0.identity == identityRecord }) {
            state.blobs.append(
                JournalManagedMediaCatalogBlob(
                    identity: identityRecord,
                    requiredComponents: [],
                    acknowledgedComponents: [],
                    attemptDigest: nil,
                    transferBlock: nil,
                    detachedFromFence: nil
                )
            )
        }
        state.bindings.append(
            JournalManagedMediaCatalogBinding(
                entryID: entryID.description,
                portableMediaID: portableMediaID.rawValue,
                identity: identityRecord
            )
        )
        state = Self.normalized(state)
        return .inserted
    }

    public mutating func unbind(
        entryID: EntryID,
        portableMediaID: JournalPortableMediaID
    ) -> JournalManagedMediaUnbindOutcome {
        guard let index = state.bindings.firstIndex(where: {
            $0.entryID == entryID.description
                && $0.portableMediaID == portableMediaID.rawValue
        }) else {
            return .notFound
        }
        state.bindings.remove(at: index)
        return .removed
    }

    public func referenceCount(
        for identity: JournalManagedMediaBlobIdentity
    ) throws -> Int {
        let record = JournalManagedMediaCatalogIdentity(identity)
        guard state.blobs.contains(where: { $0.identity == record }) else {
            throw JournalManagedMediaCatalogError.unknownBlob
        }
        return state.bindings.lazy.filter { $0.identity == record }.count
    }

    public mutating func setTextRecoverability(
        _ recoverability: JournalManagedTextRecoverability,
        fence: JournalManagedMediaAccountFence
    ) throws {
        try requireCurrent(fence)
        state.textRecoverability = recoverability
    }

    @discardableResult
    public mutating func beginTransfer(
        of identity: JournalManagedMediaBlobIdentity,
        requiredComponents: [JournalManagedMediaComponentID],
        attemptDigest: String,
        fence: JournalManagedMediaAccountFence
    ) throws -> JournalManagedMediaTransferStartOutcome {
        try requireCurrent(fence)
        guard !requiredComponents.isEmpty else {
            throw JournalManagedMediaCatalogError.emptyComponentSet
        }
        guard Set(requiredComponents).count == requiredComponents.count else {
            throw JournalManagedMediaCatalogError.duplicateComponent
        }
        let normalizedAttempt = attemptDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalizedAttempt) else {
            throw JournalManagedMediaCatalogError.attemptMismatch
        }
        let index = try blobIndex(identity)
        guard state.blobs[index].transferBlock != .accountFenceChanged,
              state.blobs[index].detachedFromFence == nil else {
            throw JournalManagedMediaCatalogError.accountAdoptionRequired
        }
        let normalizedComponents = requiredComponents.sorted()
        guard state.blobs[index].requiredComponents.isEmpty
                || state.blobs[index].requiredComponents
                    == normalizedComponents else {
            throw JournalManagedMediaCatalogError
                .requiredComponentClosureMismatch
        }
        let isResume = state.blobs[index].requiredComponents
            == normalizedComponents
            && state.blobs[index].attemptDigest == normalizedAttempt
        if !isResume {
            state.blobs[index].requiredComponents = normalizedComponents
            state.blobs[index].acknowledgedComponents = []
            state.blobs[index].attemptDigest = normalizedAttempt
        }
        return isResume ? .resumed : .started
    }

    public mutating func setTransferBlock(
        _ block: JournalManagedMediaTransferBlock?,
        for identity: JournalManagedMediaBlobIdentity,
        fence: JournalManagedMediaAccountFence
    ) throws {
        try requireCurrent(fence)
        guard block != .accountFenceChanged else {
            throw JournalManagedMediaCatalogError.accountAdoptionRequired
        }
        let index = try blobIndex(identity)
        state.blobs[index].transferBlock = block
    }

    @discardableResult
    public mutating func acknowledge(
        _ component: JournalManagedMediaComponentID,
        of identity: JournalManagedMediaBlobIdentity,
        attemptDigest: String,
        fence: JournalManagedMediaAccountFence
    ) throws -> JournalManagedMediaAcknowledgementOutcome {
        try requireCurrent(fence)
        let index = try blobIndex(identity)
        let normalizedAttempt = attemptDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalizedAttempt),
              state.blobs[index].attemptDigest == normalizedAttempt else {
            throw JournalManagedMediaCatalogError.attemptMismatch
        }
        guard state.blobs[index].requiredComponents.contains(component) else {
            throw JournalManagedMediaCatalogError.componentMismatch
        }
        if state.blobs[index].acknowledgedComponents.contains(component) {
            return .alreadyRecorded
        }
        state.blobs[index].acknowledgedComponents.append(component)
        state.blobs[index].acknowledgedComponents.sort()
        if state.blobs[index].acknowledgedComponents
            == state.blobs[index].requiredComponents {
            return .complete
        }
        return .recorded
    }

    public func recoverability(
        for identity: JournalManagedMediaBlobIdentity
    ) throws -> JournalManagedMediaRecoverabilityStatus {
        let index = try blobIndex(identity)
        let blob = state.blobs[index]
        let requiredCount = blob.requiredComponents.count
        let acknowledgedCount = blob.acknowledgedComponents.count
        let media: JournalManagedMediaRecoverability
        if let block = blob.transferBlock {
            media = .blocked(
                reason: block,
                acknowledgedComponentCount: acknowledgedCount,
                requiredComponentCount: requiredCount
            )
        } else if requiredCount == 0 {
            media = .notScheduled
        } else if acknowledgedCount == requiredCount {
            media = .acknowledged(componentCount: requiredCount)
        } else {
            media = .pending(
                acknowledgedComponentCount: acknowledgedCount,
                requiredComponentCount: requiredCount
            )
        }
        return JournalManagedMediaRecoverabilityStatus(
            text: state.textRecoverability,
            media: media
        )
    }

    public mutating func advanceFence(
        to next: JournalManagedMediaAccountFence
    ) throws {
        _ = try JournalManagedMediaAccountFence(
            accountScopeDigest: next.accountScopeDigest,
            generation: next.generation
        )
        if next.accountScopeDigest == state.fence.accountScopeDigest {
            guard next.generation > state.fence.generation else {
                throw JournalManagedMediaCatalogError.nonAdvancingFence
            }
        }
        guard next != state.fence else {
            throw JournalManagedMediaCatalogError.nonAdvancingFence
        }
        let priorFence = state.fence
        state.fence = next
        state.textRecoverability = .localOnly
        for index in state.blobs.indices {
            state.blobs[index].acknowledgedComponents = []
            state.blobs[index].attemptDigest = nil
            if !state.blobs[index].requiredComponents.isEmpty {
                state.blobs[index].transferBlock = .accountFenceChanged
                if state.blobs[index].detachedFromFence == nil {
                    state.blobs[index].detachedFromFence = priorFence
                }
            } else {
                state.blobs[index].transferBlock = nil
                state.blobs[index].detachedFromFence = nil
            }
        }
    }

    func accountAdoptionChallenge(
        for identity: JournalManagedMediaBlobIdentity
    ) throws -> JournalManagedMediaAccountAdoptionChallenge {
        let index = try blobIndex(identity)
        let blob = state.blobs[index]
        guard blob.transferBlock == .accountFenceChanged,
              let oldFence = blob.detachedFromFence else {
            throw JournalManagedMediaCatalogError.accountAdoptionRequired
        }
        let manifestComponents = blob.requiredComponents.filter {
            $0.kind == .manifest
        }
        guard manifestComponents.count == 1 else {
            throw JournalManagedMediaCatalogError.manifestComponentRequired
        }
        let evidence = try JournalManagedMediaAccountAdoptionEvidence(
            namespaceDigest: state.namespaceDigest,
            oldFence: oldFence,
            newFence: state.fence,
            blobIdentity: identity,
            manifestComponent: manifestComponents[0]
        )
        return JournalManagedMediaAccountAdoptionChallenge(
            binding: JournalManagedMediaAccountAdoptionBinding(evidence)
        )
    }

    mutating func adoptAccountScope(
        for identity: JournalManagedMediaBlobIdentity,
        using capability: JournalManagedMediaAccountAdoptionCapability
    ) throws {
        try capability.consume()
        let index = try blobIndex(identity)
        let blob = state.blobs[index]
        let manifestComponents = blob.requiredComponents.filter {
            $0.kind == .manifest
        }
        guard blob.transferBlock == .accountFenceChanged,
              let oldFence = blob.detachedFromFence,
              manifestComponents.count == 1,
              capability.binding.namespaceDigest == state.namespaceDigest,
              capability.binding.oldFence == oldFence,
              capability.binding.newFence == state.fence,
              capability.binding.blobIdentity == identity,
              capability.binding.manifestComponent == manifestComponents[0]
        else {
            throw JournalManagedMediaCatalogError
                .accountAdoptionCapabilityMismatch
        }
        state.blobs[index].transferBlock = nil
        state.blobs[index].detachedFromFence = nil
    }

    public func evaluateGarbageCollection(
        of identity: JournalManagedMediaBlobIdentity,
        evidence: JournalManagedMediaGarbageCollectionEvidence
    ) throws -> JournalManagedMediaGarbageCollectionDecision {
        try evidence.validate()
        guard evidence.blobIdentity == identity,
              evidence.fence == state.fence else {
            throw JournalManagedMediaCatalogError
                .garbageCollectionEvidenceMismatch
        }
        let index = try blobIndex(identity)
        let blob = state.blobs[index]
        var reasons:
            [JournalManagedMediaGarbageCollectionIneligibility] = []
        if try referenceCount(for: identity) != 0 {
            reasons.append(.referenced)
        }
        if blob.requiredComponents.isEmpty
            || blob.acknowledgedComponents != blob.requiredComponents {
            reasons.append(.componentAcknowledgementIncomplete)
        }
        if blob.transferBlock != nil {
            reasons.append(.transferBlocked)
        }
        if evidence.remoteDisposition == nil {
            reasons.append(.remoteDispositionUnproven)
        }
        switch evidence.localDisposition {
        case .verifiedOwnedBlob(_, let stagingCopiesAbsent)
            where stagingCopiesAbsent:
            break
        case .none, .verifiedOwnedBlob:
            reasons.append(.localDispositionUnproven)
        }
        if let retention = evidence.retentionEvidence {
            if retention.observedAtMilliseconds
                < retention.notBeforeMilliseconds {
                reasons.append(.retentionNotElapsed)
            }
        } else {
            reasons.append(.retentionNotElapsed)
        }
        if evidence.rollbackEvidence == nil {
            reasons.append(.rollbackUnproven)
        }
        return reasons.isEmpty ? .eligible : .ineligible(reasons)
    }

    public func canonicalStateData() throws -> Data {
        try Self.validate(state)
        let data = try Self.encode(Self.normalized(state))
        guard data.count <= Self.maximumStateByteCount else {
            throw JournalManagedMediaCatalogError.oversizedState
        }
        return data
    }

    private func requireCurrent(
        _ fence: JournalManagedMediaAccountFence
    ) throws {
        guard fence == state.fence else {
            throw JournalManagedMediaCatalogError.accountFenceMismatch
        }
    }

    private func blobIndex(
        _ identity: JournalManagedMediaBlobIdentity
    ) throws -> Int {
        let record = JournalManagedMediaCatalogIdentity(identity)
        guard let index = state.blobs.firstIndex(where: {
            $0.identity == record
        }) else {
            throw JournalManagedMediaCatalogError.unknownBlob
        }
        return index
    }

    private static func encode(
        _ state: JournalManagedMediaCatalogState
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(state)
        } catch {
            throw JournalManagedMediaCatalogError.invalidState
        }
    }

    private static func normalized(
        _ input: JournalManagedMediaCatalogState
    ) -> JournalManagedMediaCatalogState {
        var value = input
        for index in value.blobs.indices {
            value.blobs[index].requiredComponents.sort()
            value.blobs[index].acknowledgedComponents.sort()
        }
        value.blobs.sort { $0.identity < $1.identity }
        value.bindings.sort {
            if $0.entryID != $1.entryID {
                return $0.entryID < $1.entryID
            }
            if $0.portableMediaID != $1.portableMediaID {
                return $0.portableMediaID < $1.portableMediaID
            }
            return $0.identity < $1.identity
        }
        return value
    }

    private static func validate(
        _ state: JournalManagedMediaCatalogState
    ) throws {
        guard state.schemaVersion == schemaVersion,
              JournalManagedMediaCatalogCodec.isDigest(
                state.namespaceDigest
              ) else {
            throw JournalManagedMediaCatalogError.invalidState
        }
        _ = try JournalManagedMediaAccountFence(
            accountScopeDigest: state.fence.accountScopeDigest,
            generation: state.fence.generation
        )
        var identities = Set<JournalManagedMediaCatalogIdentity>()
        for blob in state.blobs {
            try blob.identity.validate()
            let attemptDigestIsValid = blob.attemptDigest.map {
                JournalManagedMediaCatalogCodec.isDigest($0)
            } ?? true
            if let detachedFromFence = blob.detachedFromFence {
                _ = try JournalManagedMediaAccountFence(
                    accountScopeDigest:
                        detachedFromFence.accountScopeDigest,
                    generation: detachedFromFence.generation
                )
            }
            let hasDetachedBarrier =
                blob.transferBlock == .accountFenceChanged
                    && blob.detachedFromFence != nil
                    && blob.detachedFromFence != state.fence
                    && !blob.requiredComponents.isEmpty
                    && blob.acknowledgedComponents.isEmpty
                    && blob.attemptDigest == nil
            let hasNoDetachedBarrier =
                blob.transferBlock != .accountFenceChanged
                    && blob.detachedFromFence == nil
            guard identities.insert(blob.identity).inserted,
                  !blob.requiredComponents.isEmpty
                    || blob.acknowledgedComponents.isEmpty,
                  Set(blob.requiredComponents).count
                    == blob.requiredComponents.count,
                  Set(blob.acknowledgedComponents).count
                    == blob.acknowledgedComponents.count,
                  Set(blob.acknowledgedComponents)
                    .isSubset(of: Set(blob.requiredComponents)),
                  attemptDigestIsValid,
                  hasDetachedBarrier || hasNoDetachedBarrier else {
                throw JournalManagedMediaCatalogError.invalidState
            }
            for component in blob.requiredComponents
                + blob.acknowledgedComponents {
                _ = try JournalManagedMediaComponentID(
                    kind: component.kind,
                    digest: component.digest
                )
            }
        }

        var bindingKeys = Set<String>()
        var portableIdentities:
            [String: JournalManagedMediaCatalogIdentity] = [:]
        for binding in state.bindings {
            guard identities.contains(binding.identity) else {
                throw JournalManagedMediaCatalogError.invalidState
            }
            do {
                _ = try EntryID(binding.entryID)
                _ = try JournalPortableMediaID(
                    rawValue: binding.portableMediaID
                )
            } catch {
                throw JournalManagedMediaCatalogError.invalidState
            }
            let key = "\(binding.entryID)|\(binding.portableMediaID)"
            guard bindingKeys.insert(key).inserted else {
                throw JournalManagedMediaCatalogError.invalidState
            }
            if let existing = portableIdentities[binding.portableMediaID],
               existing != binding.identity {
                throw JournalManagedMediaCatalogError.invalidState
            }
            portableIdentities[binding.portableMediaID] = binding.identity
        }
    }
}

private struct JournalManagedMediaCatalogState: Codable, Sendable {
    var schemaVersion: Int
    var namespaceDigest: String
    var fence: JournalManagedMediaAccountFence
    var textRecoverability: JournalManagedTextRecoverability
    var blobs: [JournalManagedMediaCatalogBlob]
    var bindings: [JournalManagedMediaCatalogBinding]
}

private struct JournalManagedMediaCatalogIdentity:
    Codable,
    Equatable,
    Hashable,
    Sendable,
    Comparable
{
    let sha256: String
    let byteCount: Int64

    init(_ identity: JournalManagedMediaBlobIdentity) {
        sha256 = identity.sha256
        byteCount = identity.byteCount
    }

    func validate() throws {
        do {
            _ = try JournalManagedMediaBlobIdentity(
                sha256: sha256,
                byteCount: byteCount
            )
        } catch {
            throw JournalManagedMediaCatalogError.invalidState
        }
    }

    static func < (
        lhs: JournalManagedMediaCatalogIdentity,
        rhs: JournalManagedMediaCatalogIdentity
    ) -> Bool {
        if lhs.sha256 != rhs.sha256 {
            return lhs.sha256 < rhs.sha256
        }
        return lhs.byteCount < rhs.byteCount
    }
}

private struct JournalManagedMediaCatalogBlob: Codable, Sendable {
    let identity: JournalManagedMediaCatalogIdentity
    var requiredComponents: [JournalManagedMediaComponentID]
    var acknowledgedComponents: [JournalManagedMediaComponentID]
    var attemptDigest: String?
    var transferBlock: JournalManagedMediaTransferBlock?
    var detachedFromFence: JournalManagedMediaAccountFence?
}

private struct JournalManagedMediaCatalogBinding: Codable, Sendable {
    let entryID: String
    let portableMediaID: String
    let identity: JournalManagedMediaCatalogIdentity
}

private enum JournalManagedMediaCatalogCodec {
    static func isDigest(_ value: String) -> Bool {
        value.count == 64
            && value.utf8.allSatisfy { byte in
                (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
            }
    }
}

extension JournalManagedMediaCatalogError:
    CustomDebugStringConvertible
{
    public var debugDescription: String { description }
}

extension JournalManagedMediaAccountFence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaAccountFence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaAccountAdoptionEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    var description: String {
        "JournalManagedMediaAccountAdoptionEvidence"
    }

    var debugDescription: String { description }
}

extension JournalManagedMediaAccountAdoptionChallenge:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    var description: String {
        "JournalManagedMediaAccountAdoptionChallenge"
    }

    var debugDescription: String { description }
}

extension JournalManagedMediaAccountAdoptionCapability:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    var description: String {
        "JournalManagedMediaAccountAdoptionCapability"
    }

    var debugDescription: String { description }
}

extension JournalManagedMediaComponentID:
    CustomDebugStringConvertible
{
    public var debugDescription: String { description }
}

extension JournalManagedMediaTransferBlock:
    CustomDebugStringConvertible
{
    public var debugDescription: String { description }
}

extension JournalManagedMediaRemoteDispositionEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaRemoteDispositionEvidence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaLocalDispositionEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaLocalDispositionEvidence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaRetentionEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaRetentionEvidence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaRollbackEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaRollbackEvidence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaGarbageCollectionEvidence:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaGarbageCollectionEvidence"
    }

    public var debugDescription: String { description }
}

extension JournalManagedMediaCatalog:
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var description: String {
        "JournalManagedMediaCatalog"
    }

    public var debugDescription: String { description }
}

public enum JournalManagedMediaReferenceCatalogError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible
{
    case invalidNamespace
    case invalidPageLimit
    case oversizedMutationBatch
    case invalidSchema
    case cursorScopeMismatch
    case poisoned
    case closed
    case sqlite(Int32)

    public var description: String {
        switch self {
        case .invalidNamespace:
            return "invalid-namespace"
        case .invalidPageLimit:
            return "invalid-page-limit"
        case .oversizedMutationBatch:
            return "oversized-mutation-batch"
        case .invalidSchema:
            return "invalid-schema"
        case .cursorScopeMismatch:
            return "cursor-scope-mismatch"
        case .poisoned:
            return "poisoned"
        case .closed:
            return "closed"
        case .sqlite:
            return "sqlite-failure"
        }
    }
}

public struct JournalManagedMediaReference: Equatable, Sendable {
    public let entryID: EntryID
    public let portableMediaID: JournalPortableMediaID
    public let blobIdentity: JournalManagedMediaBlobIdentity

    public init(
        entryID: EntryID,
        portableMediaID: JournalPortableMediaID,
        blobIdentity: JournalManagedMediaBlobIdentity
    ) throws {
        self.entryID = entryID
        self.portableMediaID = portableMediaID
        self.blobIdentity = blobIdentity
    }
}

public struct JournalManagedMediaReferenceCursor: Equatable, Sendable {
    fileprivate let entryID: String
    fileprivate let portableMediaID: String
    fileprivate let namespaceDigest: String
    fileprivate let catalogID: String

    fileprivate init(
        entryID: String,
        portableMediaID: String,
        namespaceDigest: String,
        catalogID: String
    ) {
        self.entryID = entryID
        self.portableMediaID = portableMediaID
        self.namespaceDigest = namespaceDigest
        self.catalogID = catalogID
    }
}

enum JournalManagedMediaReferenceCatalogFailureInjection:
    Equatable,
    Sendable
{
    case rollbackFailure
}

public struct JournalManagedMediaReferencePage: Equatable, Sendable {
    public let references: [JournalManagedMediaReference]
    public let nextCursor: JournalManagedMediaReferenceCursor?
}

public struct JournalManagedMediaReferenceCatalogMetrics:
    Equatable,
    Sendable
{
    /// Reference-count proxies for bounded materialization. These are not RSS
    /// measurements; SQLite's separate 2 MiB page-cache setting is a target.
    public let maximumPageSize: Int
    public let peakMaterializedReferenceCount: Int
    public let cachedReferenceCount: Int
    public let maximumCachedReferenceCount: Int
}

/// Inactive managed-mode foundation for a durable, bounded media-reference
/// index. This type has no shipping composition and conveys no journal or
/// remote authority. It stores only portable identifiers and blob identities;
/// it never opens, decodes, or retains media bytes or thumbnails.
public final class JournalManagedMediaReferenceCatalog: @unchecked Sendable {
    private static let schemaVersion: Int64 = 1
    private static let maximumPageSize = 256
    private static let maximumMutationBatchSize = 512
    private static let sqlitePageCacheKiB = 2_048
    private static let scopeTableSQL = """
        CREATE TABLE managed_media_reference_scope (
            singleton_key INTEGER PRIMARY KEY CHECK(singleton_key = 1),
            schema_version INTEGER NOT NULL,
            namespace_digest TEXT NOT NULL,
            catalog_id TEXT NOT NULL
        ) STRICT
        """
    private static let referencesTableSQL = """
        CREATE TABLE managed_media_references (
            entry_id TEXT NOT NULL,
            portable_media_id TEXT NOT NULL,
            blob_digest TEXT NOT NULL,
            blob_byte_count INTEGER NOT NULL CHECK(blob_byte_count >= 0),
            PRIMARY KEY(entry_id, portable_media_id)
        ) WITHOUT ROWID, STRICT
        """
    private static let blobIndexSQL = """
        CREATE INDEX managed_media_references_blob
        ON managed_media_references(blob_digest, blob_byte_count)
        """

    private let lock = NSLock()
    private let namespaceDigest: String
    private let failureInjection:
        JournalManagedMediaReferenceCatalogFailureInjection?
    private var database: OpaquePointer?
    private var catalogID = ""
    private var isPoisoned = false
    private var peakMaterializedReferenceCount = 0

    public convenience init(databaseURL: URL, namespaceDigest: String) throws {
        try self.init(
            databaseURL: databaseURL,
            namespaceDigest: namespaceDigest,
            failureInjection: nil
        )
    }

    init(
        databaseURL: URL,
        namespaceDigest: String,
        failureInjection:
            JournalManagedMediaReferenceCatalogFailureInjection?
    ) throws {
        let normalizedNamespace = namespaceDigest.lowercased()
        guard JournalManagedMediaCatalogCodec.isDigest(normalizedNamespace)
        else {
            throw JournalManagedMediaReferenceCatalogError.invalidNamespace
        }
        self.namespaceDigest = normalizedNamespace
        self.failureInjection = failureInjection

        let databaseExistedBeforeOpen = try Self.existingRegularFile(
            at: databaseURL.path
        )

        var opened: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &opened,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_EXRESCODE,
            nil
        )
        guard result == SQLITE_OK, let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw JournalManagedMediaReferenceCatalogError.sqlite(result)
        }
        database = opened

        do {
            sqlite3_extended_result_codes(opened, 1)
            sqlite3_busy_timeout(opened, 5_000)
            if try schemaObjectCount() == 0 {
                guard !databaseExistedBeforeOpen else {
                    throw JournalManagedMediaReferenceCatalogError
                        .invalidSchema
                }
                try bootstrapEmptyDatabase()
            } else {
                try validateExistingDatabase()
            }
            try configureAndVerifyConnection()
            try validateQuickCheck()
        } catch {
            sqlite3_close_v2(opened)
            database = nil
            throw error
        }
    }

    deinit {
        if let database {
            sqlite3_close_v2(database)
        }
    }

    public var metrics: JournalManagedMediaReferenceCatalogMetrics {
        locked {
            JournalManagedMediaReferenceCatalogMetrics(
                maximumPageSize: Self.maximumPageSize,
                peakMaterializedReferenceCount: peakMaterializedReferenceCount,
                cachedReferenceCount: 0,
                maximumCachedReferenceCount: 0
            )
        }
    }

    public func insert(
        _ references: [JournalManagedMediaReference]
    ) throws {
        guard references.count <= Self.maximumMutationBatchSize else {
            throw JournalManagedMediaReferenceCatalogError
                .oversizedMutationBatch
        }
        guard !references.isEmpty else { return }
        try locked {
            try execute("BEGIN IMMEDIATE")
            do {
                let statement = try prepare(
                    """
                    INSERT OR IGNORE INTO managed_media_references(
                        entry_id, portable_media_id,
                        blob_digest, blob_byte_count
                    ) VALUES(?, ?, ?, ?)
                    """
                )
                defer { sqlite3_finalize(statement) }
                for reference in references {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    try bind(reference.entryID.description, to: statement, at: 1)
                    try bind(
                        reference.portableMediaID.rawValue,
                        to: statement,
                        at: 2
                    )
                    try bind(reference.blobIdentity.sha256, to: statement, at: 3)
                    try bind(reference.blobIdentity.byteCount, to: statement, at: 4)
                    try stepDone(statement)
                    if sqlite3_changes(try requireDatabase()) == 0 {
                        try requireExistingBinding(toEqual: reference)
                    }
                }
                try execute("COMMIT")
            } catch {
                let mutationError = error
                if failureInjection == .rollbackFailure {
                    poisonConnection()
                    throw JournalManagedMediaReferenceCatalogError.poisoned
                }
                do {
                    try execute("ROLLBACK")
                } catch {
                    poisonConnection()
                    throw JournalManagedMediaReferenceCatalogError.poisoned
                }
                throw mutationError
            }
        }
    }

    public func totalReferenceCount() throws -> Int {
        try locked {
            let statement = try prepare(
                "SELECT COUNT(*) FROM managed_media_references"
            )
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw currentSQLiteError()
            }
            guard let count = Int(
                exactly: sqlite3_column_int64(statement, 0)
            ), count >= 0 else {
                throw JournalManagedMediaReferenceCatalogError.invalidSchema
            }
            return count
        }
    }

    public func referenceCount(
        for identity: JournalManagedMediaBlobIdentity
    ) throws -> Int {
        try locked {
            let statement = try prepare(
                """
                SELECT COUNT(*) FROM managed_media_references
                WHERE blob_digest = ? AND blob_byte_count = ?
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(identity.sha256, to: statement, at: 1)
            try bind(identity.byteCount, to: statement, at: 2)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw currentSQLiteError()
            }
            guard let count = Int(
                exactly: sqlite3_column_int64(statement, 0)
            ), count >= 0 else {
                throw JournalManagedMediaReferenceCatalogError.invalidSchema
            }
            return count
        }
    }

    public func reference(
        entryID: EntryID,
        portableMediaID: JournalPortableMediaID
    ) throws -> JournalManagedMediaReference? {
        try locked {
            let statement = try prepare(
                """
                SELECT blob_digest, blob_byte_count
                FROM managed_media_references
                WHERE entry_id = ? AND portable_media_id = ?
                """
            )
            defer { sqlite3_finalize(statement) }
            try bind(entryID.description, to: statement, at: 1)
            try bind(portableMediaID.rawValue, to: statement, at: 2)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else { throw currentSQLiteError() }
            return try JournalManagedMediaReference(
                entryID: entryID,
                portableMediaID: portableMediaID,
                blobIdentity: JournalManagedMediaBlobIdentity(
                    sha256: try columnText(statement, at: 0),
                    byteCount: sqlite3_column_int64(statement, 1)
                )
            )
        }
    }

    public func page(
        after cursor: JournalManagedMediaReferenceCursor?,
        limit: Int
    ) throws -> JournalManagedMediaReferencePage {
        guard (1...Self.maximumPageSize).contains(limit) else {
            throw JournalManagedMediaReferenceCatalogError.invalidPageLimit
        }
        return try locked {
            if let cursor {
                guard cursor.namespaceDigest == namespaceDigest,
                      cursor.catalogID == catalogID else {
                    throw JournalManagedMediaReferenceCatalogError
                        .cursorScopeMismatch
                }
            }
            let statement: OpaquePointer
            if let cursor {
                statement = try prepare(
                    """
                    SELECT entry_id, portable_media_id,
                           blob_digest, blob_byte_count
                    FROM managed_media_references
                    WHERE entry_id > ?
                       OR (entry_id = ? AND portable_media_id > ?)
                    ORDER BY entry_id, portable_media_id
                    LIMIT ?
                    """
                )
                try bind(cursor.entryID, to: statement, at: 1)
                try bind(cursor.entryID, to: statement, at: 2)
                try bind(cursor.portableMediaID, to: statement, at: 3)
                try bind(Int64(limit), to: statement, at: 4)
            } else {
                statement = try prepare(
                    """
                    SELECT entry_id, portable_media_id,
                           blob_digest, blob_byte_count
                    FROM managed_media_references
                    ORDER BY entry_id, portable_media_id
                    LIMIT ?
                    """
                )
                try bind(Int64(limit), to: statement, at: 1)
            }
            defer { sqlite3_finalize(statement) }

            var references: [JournalManagedMediaReference] = []
            references.reserveCapacity(limit)
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw currentSQLiteError() }
                references.append(
                    try decodeReference(statement)
                )
            }
            peakMaterializedReferenceCount = max(
                peakMaterializedReferenceCount,
                references.count
            )

            let nextCursor: JournalManagedMediaReferenceCursor?
            if references.count == limit, let last = references.last {
                let candidate = JournalManagedMediaReferenceCursor(
                    entryID: last.entryID.description,
                    portableMediaID: last.portableMediaID.rawValue,
                    namespaceDigest: namespaceDigest,
                    catalogID: catalogID
                )
                nextCursor = try hasReference(after: candidate)
                    ? candidate
                    : nil
            } else {
                nextCursor = nil
            }
            return JournalManagedMediaReferencePage(
                references: references,
                nextCursor: nextCursor
            )
        }
    }

    private func hasReference(
        after cursor: JournalManagedMediaReferenceCursor
    ) throws -> Bool {
        let statement = try prepare(
            """
            SELECT 1 FROM managed_media_references
            WHERE entry_id > ?
               OR (entry_id = ? AND portable_media_id > ?)
            LIMIT 1
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(cursor.entryID, to: statement, at: 1)
        try bind(cursor.entryID, to: statement, at: 2)
        try bind(cursor.portableMediaID, to: statement, at: 3)
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        throw currentSQLiteError()
    }

    private func requireExistingBinding(
        toEqual reference: JournalManagedMediaReference
    ) throws {
        let statement = try prepare(
            """
            SELECT blob_digest, blob_byte_count
            FROM managed_media_references
            WHERE entry_id = ? AND portable_media_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        try bind(reference.entryID.description, to: statement, at: 1)
        try bind(reference.portableMediaID.rawValue, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW,
              try columnText(statement, at: 0)
                == reference.blobIdentity.sha256,
              sqlite3_column_int64(statement, 1)
                == reference.blobIdentity.byteCount else {
            throw JournalManagedMediaCatalogError.portableReferenceConflict
        }
    }

    private func decodeReference(
        _ statement: OpaquePointer
    ) throws -> JournalManagedMediaReference {
        try JournalManagedMediaReference(
            entryID: EntryID(try columnText(statement, at: 0)),
            portableMediaID: JournalPortableMediaID(
                rawValue: try columnText(statement, at: 1)
            ),
            blobIdentity: JournalManagedMediaBlobIdentity(
                sha256: try columnText(statement, at: 2),
                byteCount: sqlite3_column_int64(statement, 3)
            )
        )
    }

    private func bootstrapEmptyDatabase() throws {
        let newCatalogID = UUID().uuidString.lowercased()
        try execute("PRAGMA synchronous = FULL")
        try execute("BEGIN EXCLUSIVE")
        do {
            try execute(Self.scopeTableSQL)
            try execute(Self.referencesTableSQL)
            try execute(Self.blobIndexSQL)
            let insertScope = try prepare(
                """
                INSERT INTO managed_media_reference_scope(
                    singleton_key, schema_version,
                    namespace_digest, catalog_id
                ) VALUES(1, ?, ?, ?)
                """
            )
            defer { sqlite3_finalize(insertScope) }
            try bind(Self.schemaVersion, to: insertScope, at: 1)
            try bind(namespaceDigest, to: insertScope, at: 2)
            try bind(newCatalogID, to: insertScope, at: 3)
            try stepDone(insertScope)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try validateExistingDatabase()
    }

    private func validateExistingDatabase() throws {
        let scope: (version: Int64, namespace: String, catalogID: String)
        do {
            scope = try readExactScope()
        } catch {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        guard scope.version == Self.schemaVersion else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        guard scope.namespace == namespaceDigest else {
            throw JournalManagedMediaReferenceCatalogError.invalidNamespace
        }
        guard let catalogUUID = UUID(uuidString: scope.catalogID),
              catalogUUID.uuidString.lowercased() == scope.catalogID else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        catalogID = scope.catalogID
        try validateQuickCheck()
        try validateSchemaManifest()
    }

    private func readExactScope() throws
        -> (version: Int64, namespace: String, catalogID: String)
    {
        let statement = try prepare(
            """
            SELECT singleton_key, schema_version,
                   namespace_digest, catalog_id
            FROM managed_media_reference_scope
            ORDER BY singleton_key
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_int64(statement, 0) == 1 else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        let scope = (
            version: sqlite3_column_int64(statement, 1),
            namespace: try columnText(statement, at: 2),
            catalogID: try columnText(statement, at: 3)
        )
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        return scope
    }

    private func schemaObjectCount() throws -> Int {
        let statement = try prepare(
            """
            SELECT COUNT(*)
            FROM sqlite_master
            WHERE name NOT LIKE 'sqlite_%'
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let count = Int(exactly: sqlite3_column_int64(statement, 0)),
              count >= 0 else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        return count
    }

    private func validateQuickCheck() throws {
        do {
            let statement = try prepare("PRAGMA quick_check")
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW,
                  try columnText(statement, at: 0).lowercased() == "ok",
                  sqlite3_step(statement) == SQLITE_DONE else {
                throw JournalManagedMediaReferenceCatalogError.invalidSchema
            }
        } catch let error as JournalManagedMediaReferenceCatalogError {
            if error == .poisoned || error == .closed { throw error }
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        } catch {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
    }

    private func validateSchemaManifest() throws {
        do {
            let statement = try prepare(
                """
                SELECT type, name, tbl_name, sql
                FROM sqlite_master
                WHERE name NOT LIKE 'sqlite_%'
                ORDER BY type, name
                """
            )
            defer { sqlite3_finalize(statement) }
            var actual: [String] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    throw JournalManagedMediaReferenceCatalogError.invalidSchema
                }
                actual.append(
                    [
                        try columnText(statement, at: 0),
                        try columnText(statement, at: 1),
                        try columnText(statement, at: 2),
                        Self.normalizedSchemaSQL(
                            try columnText(statement, at: 3)
                        ),
                    ].joined(separator: "|")
                )
            }
            let expected = [
                [
                    "index",
                    "managed_media_references_blob",
                    "managed_media_references",
                    Self.normalizedSchemaSQL(Self.blobIndexSQL),
                ].joined(separator: "|"),
                [
                    "table",
                    "managed_media_reference_scope",
                    "managed_media_reference_scope",
                    Self.normalizedSchemaSQL(Self.scopeTableSQL),
                ].joined(separator: "|"),
                [
                    "table",
                    "managed_media_references",
                    "managed_media_references",
                    Self.normalizedSchemaSQL(Self.referencesTableSQL),
                ].joined(separator: "|"),
            ]
            guard actual == expected else {
                throw JournalManagedMediaReferenceCatalogError.invalidSchema
            }
        } catch let error as JournalManagedMediaReferenceCatalogError {
            if error == .poisoned || error == .closed { throw error }
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        } catch {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
    }

    private static func normalizedSchemaSQL(_ sql: String) -> String {
        sql.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func existingRegularFile(at path: String) throws -> Bool {
        var information = stat()
        let result = path.withCString { Darwin.lstat($0, &information) }
        if result == 0 {
            guard (information.st_mode & S_IFMT) == S_IFREG else {
                throw JournalManagedMediaReferenceCatalogError.invalidSchema
            }
            return true
        }
        guard errno == ENOENT else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
        return false
    }

    private func configureAndVerifyConnection() throws {
        try requireTextPragma(
            assignment: "PRAGMA journal_mode = WAL",
            expected: "wal"
        )
        try execute("PRAGMA synchronous = FULL")
        try requireIntegerPragma("PRAGMA synchronous", expected: 2)
        try execute("PRAGMA foreign_keys = ON")
        try requireIntegerPragma("PRAGMA foreign_keys", expected: 1)
        try execute("PRAGMA temp_store = FILE")
        try requireIntegerPragma("PRAGMA temp_store", expected: 1)
        try execute("PRAGMA cache_size = -\(Self.sqlitePageCacheKiB)")
        try requireIntegerPragma(
            "PRAGMA cache_size",
            expected: -Int64(Self.sqlitePageCacheKiB)
        )
        try execute("PRAGMA wal_autocheckpoint = 1000")
        try requireIntegerPragma("PRAGMA wal_autocheckpoint", expected: 1_000)
        try execute("PRAGMA trusted_schema = OFF")
        try requireIntegerPragma("PRAGMA trusted_schema", expected: 0)
    }

    private func requireTextPragma(
        assignment: String,
        expected: String
    ) throws {
        let statement = try prepare(assignment)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              try columnText(statement, at: 0).lowercased() == expected,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
    }

    private func requireIntegerPragma(
        _ sql: String,
        expected: Int64
    ) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_int64(statement, 0) == expected,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw JournalManagedMediaReferenceCatalogError.invalidSchema
        }
    }

    private func poisonConnection() {
        isPoisoned = true
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func requireDatabase() throws -> OpaquePointer {
        if isPoisoned {
            throw JournalManagedMediaReferenceCatalogError.poisoned
        }
        guard let database else {
            throw JournalManagedMediaReferenceCatalogError.closed
        }
        return database
    }

    private func execute(_ sql: String) throws {
        let database = try requireDatabase()
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw currentSQLiteError()
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        let database = try requireDatabase()
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw currentSQLiteError()
        }
        return statement
    }

    private func bind(
        _ value: String,
        to statement: OpaquePointer,
        at index: Int32
    ) throws {
        let result = value.withCString {
            sqlite3_bind_text(
                statement,
                index,
                $0,
                -1,
                SQLITE_TRANSIENT_MANAGED_MEDIA_REFERENCE
            )
        }
        guard result == SQLITE_OK else { throw currentSQLiteError() }
    }

    private func bind(
        _ value: Int64,
        to statement: OpaquePointer,
        at index: Int32
    ) throws {
        guard sqlite3_bind_int64(statement, index, value) == SQLITE_OK else {
            throw currentSQLiteError()
        }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw currentSQLiteError()
        }
    }

    private func columnText(
        _ statement: OpaquePointer,
        at index: Int32
    ) throws -> String {
        guard let text = sqlite3_column_text(statement, index) else {
            throw JournalManagedMediaReferenceCatalogError.sqlite(
                SQLITE_CORRUPT
            )
        }
        return String(cString: text)
    }

    private func currentSQLiteError()
        -> JournalManagedMediaReferenceCatalogError
    {
        if isPoisoned { return .poisoned }
        guard let database else { return .closed }
        return .sqlite(sqlite3_extended_errcode(database))
    }
}

private let SQLITE_TRANSIENT_MANAGED_MEDIA_REFERENCE = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
