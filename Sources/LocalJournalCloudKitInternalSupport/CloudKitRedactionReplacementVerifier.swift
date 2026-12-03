import CryptoKit
import Foundation

public struct CloudKitRedactionReplacementBounds: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let maximumLogicalSlotCount: Int
    public let maximumFencePageCount: Int
    public let maximumCoveredComponentCount: Int
    public let maximumOperationMemberCount: Int

    public init(
        maximumLogicalSlotCount: Int,
        maximumFencePageCount: Int,
        maximumCoveredComponentCount: Int,
        maximumOperationMemberCount: Int
    ) {
        precondition(maximumLogicalSlotCount >= 0)
        precondition(maximumFencePageCount >= 0)
        precondition(maximumCoveredComponentCount >= 0)
        precondition(maximumOperationMemberCount >= 0)
        self.maximumLogicalSlotCount = maximumLogicalSlotCount
        self.maximumFencePageCount = maximumFencePageCount
        self.maximumCoveredComponentCount = maximumCoveredComponentCount
        self.maximumOperationMemberCount = maximumOperationMemberCount
    }

    public var description: String {
        "CloudKitRedactionReplacementBounds(slots: \(maximumLogicalSlotCount), pages: \(maximumFencePageCount), components: \(maximumCoveredComponentCount), operationMembers: \(maximumOperationMemberCount))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitBaselineLogicalSlotRoot: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let logicalSlotCount: Int
    public let logicalSlotRootDigest: String

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        logicalSlotCount: Int,
        logicalSlotRootDigest: String
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.logicalSlotCount = logicalSlotCount
        self.logicalSlotRootDigest = logicalSlotRootDigest
    }

    public var description: String {
        "CloudKitBaselineLogicalSlotRoot(slots: \(logicalSlotCount))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitOriginalEnvelopeEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let logicalSlotDigest: String
    public let entryDigest: String
    public let operationDigest: String
    public let envelopeDigest: String
    public let chunkManifestDigest: String
    /// Upstream codec receipt: exact envelope/chunk bytes, reducer validation,
    /// and event self-hash were already verified before this content-free gate.
    public let isValid: Bool

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        envelopeDigest: String,
        chunkManifestDigest: String,
        isValid: Bool
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.logicalSlotDigest = logicalSlotDigest
        self.entryDigest = entryDigest
        self.operationDigest = operationDigest
        self.envelopeDigest = envelopeDigest
        self.chunkManifestDigest = chunkManifestDigest
        self.isValid = isValid
    }

    public var description: String {
        "CloudKitOriginalEnvelopeEvidence(valid: \(isValid))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitRedactionManifestEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let logicalSlotDigest: String
    public let entryDigest: String
    public let operationDigest: String
    public let originalEnvelopeDigest: String
    public let originalChunkManifestDigest: String
    public let manifestDigest: String
    public let replacementStubDigest: String
    public let purgeFenceDigest: String
    public let isAcknowledged: Bool
    /// Upstream codec/schema validation; this verifier additionally recomputes
    /// the canonical content-free manifest digest and all cross-bindings.
    public let isValid: Bool

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        originalEnvelopeDigest: String,
        originalChunkManifestDigest: String,
        manifestDigest: String,
        replacementStubDigest: String,
        purgeFenceDigest: String,
        isAcknowledged: Bool,
        isValid: Bool
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.logicalSlotDigest = logicalSlotDigest
        self.entryDigest = entryDigest
        self.operationDigest = operationDigest
        self.originalEnvelopeDigest = originalEnvelopeDigest
        self.originalChunkManifestDigest = originalChunkManifestDigest
        self.manifestDigest = manifestDigest
        self.replacementStubDigest = replacementStubDigest
        self.purgeFenceDigest = purgeFenceDigest
        self.isAcknowledged = isAcknowledged
        self.isValid = isValid
    }

    public var description: String {
        "CloudKitRedactionManifestEvidence(valid: \(isValid), acknowledged: \(isAcknowledged))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitPurgeFenceEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let entryDigest: String
    public let fenceDigest: String
    public let declaredPageCount: Int
    public let declaredCoveredComponentCount: Int
    public let pageContentRootDigest: String
    public let isAcknowledged: Bool
    /// Upstream codec/schema validation. Canonical fence identity, page closure,
    /// same-entry binding, and acknowledgements are rechecked below.
    public let isValid: Bool

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        entryDigest: String,
        fenceDigest: String,
        declaredPageCount: Int,
        declaredCoveredComponentCount: Int,
        pageContentRootDigest: String,
        isAcknowledged: Bool,
        isValid: Bool
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.entryDigest = entryDigest
        self.fenceDigest = fenceDigest
        self.declaredPageCount = declaredPageCount
        self.declaredCoveredComponentCount = declaredCoveredComponentCount
        self.pageContentRootDigest = pageContentRootDigest
        self.isAcknowledged = isAcknowledged
        self.isValid = isValid
    }

    public var description: String {
        "CloudKitPurgeFenceEvidence(pages: \(declaredPageCount), components: \(declaredCoveredComponentCount), valid: \(isValid), acknowledged: \(isAcknowledged))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitPurgeFencePageEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let entryDigest: String
    public let fenceDigest: String
    public let ordinal: Int
    public let declaredPageCount: Int
    public let declaredCoveredComponentCount: Int
    public let coveredComponentDigests: [String]
    public let pageContentDigest: String
    public let isAcknowledged: Bool
    /// Upstream codec/schema validation. Page digest/root/bindings are also
    /// recomputed by this verifier and cannot be replaced by this flag.
    public let isValid: Bool

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        entryDigest: String,
        fenceDigest: String,
        ordinal: Int,
        declaredPageCount: Int,
        declaredCoveredComponentCount: Int,
        coveredComponentDigests: [String],
        pageContentDigest: String,
        isAcknowledged: Bool,
        isValid: Bool
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.entryDigest = entryDigest
        self.fenceDigest = fenceDigest
        self.ordinal = ordinal
        self.declaredPageCount = declaredPageCount
        self.declaredCoveredComponentCount = declaredCoveredComponentCount
        self.coveredComponentDigests = coveredComponentDigests
        self.pageContentDigest = pageContentDigest
        self.isAcknowledged = isAcknowledged
        self.isValid = isValid
    }

    public var description: String {
        "CloudKitPurgeFencePageEvidence(ordinal: \(ordinal), components: \(declaredCoveredComponentCount), valid: \(isValid), acknowledged: \(isAcknowledged))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitRedactedEventStubEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let logicalSlotDigest: String
    public let entryDigest: String
    public let operationDigest: String
    public let purgeFenceDigest: String
    public let stubDigest: String
    public let contentByteCount: Int
    public let isAcknowledged: Bool
    /// Upstream codec/schema validation. The content-free byte count and
    /// canonical stub digest are independently recomputed below.
    public let isValid: Bool

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        purgeFenceDigest: String,
        stubDigest: String,
        contentByteCount: Int,
        isAcknowledged: Bool,
        isValid: Bool
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.logicalSlotDigest = logicalSlotDigest
        self.entryDigest = entryDigest
        self.operationDigest = operationDigest
        self.purgeFenceDigest = purgeFenceDigest
        self.stubDigest = stubDigest
        self.contentByteCount = contentByteCount
        self.isAcknowledged = isAcknowledged
        self.isValid = isValid
    }

    public var description: String {
        "CloudKitRedactedEventStubEvidence(bytes: \(contentByteCount), valid: \(isValid), acknowledged: \(isAcknowledged))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitRedactionReplacementEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let manifest: CloudKitRedactionManifestEvidence?
    public let purgeFence: CloudKitPurgeFenceEvidence?
    public let purgeFencePages: [CloudKitPurgeFencePageEvidence]
    public let stub: CloudKitRedactedEventStubEvidence?

    public init(
        manifest: CloudKitRedactionManifestEvidence?,
        purgeFence: CloudKitPurgeFenceEvidence?,
        purgeFencePages: [CloudKitPurgeFencePageEvidence],
        stub: CloudKitRedactedEventStubEvidence?
    ) {
        self.manifest = manifest
        self.purgeFence = purgeFence
        self.purgeFencePages = purgeFencePages
        self.stub = stub
    }

    public var description: String {
        "CloudKitRedactionReplacementEvidence(manifest: \(manifest != nil), fence: \(purgeFence != nil), pages: \(purgeFencePages.count), stub: \(stub != nil))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitLogicalSlotEvidence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let logicalSlotDigest: String
    public let entryDigest: String
    public let operationDigest: String
    public let expectedOriginalEnvelopeDigest: String
    public let expectedOriginalChunkManifestDigest: String
    public let originalEnvelope: CloudKitOriginalEnvelopeEvidence?
    public let replacement: CloudKitRedactionReplacementEvidence?

    public init(
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        expectedOriginalEnvelopeDigest: String,
        expectedOriginalChunkManifestDigest: String,
        originalEnvelope: CloudKitOriginalEnvelopeEvidence?,
        replacement: CloudKitRedactionReplacementEvidence?
    ) {
        self.logicalSlotDigest = logicalSlotDigest
        self.entryDigest = entryDigest
        self.operationDigest = operationDigest
        self.expectedOriginalEnvelopeDigest = expectedOriginalEnvelopeDigest
        self.expectedOriginalChunkManifestDigest = expectedOriginalChunkManifestDigest
        self.originalEnvelope = originalEnvelope
        self.replacement = replacement
    }

    public var description: String {
        "CloudKitLogicalSlotEvidence(original: \(originalEnvelope != nil), replacement: \(replacement != nil))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitOperationLogicalMemberRoot: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let accountGeneration: UInt64
    public let namespaceDigest: String
    public let operationDigest: String
    public let memberCount: Int
    public let memberRootDigest: String
    public let memberSlotDigests: [String]

    public init(
        accountGeneration: UInt64,
        namespaceDigest: String,
        operationDigest: String,
        memberCount: Int,
        memberRootDigest: String,
        memberSlotDigests: [String]
    ) {
        self.accountGeneration = accountGeneration
        self.namespaceDigest = namespaceDigest
        self.operationDigest = operationDigest
        self.memberCount = memberCount
        self.memberRootDigest = memberRootDigest
        self.memberSlotDigests = memberSlotDigests
    }

    public var description: String {
        "CloudKitOperationLogicalMemberRoot(members: \(memberCount))"
    }

    public var debugDescription: String { description }
}

public struct CloudKitFreshRestoreVerificationResult: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let logicalSlotRootDigest: String
    public let logicalSlotCount: Int
    public let originalEnvelopeCount: Int
    public let redactionReplacementCount: Int
    public let validatedOperationRootCount: Int

    public init(
        logicalSlotRootDigest: String,
        logicalSlotCount: Int,
        originalEnvelopeCount: Int,
        redactionReplacementCount: Int,
        validatedOperationRootCount: Int
    ) {
        self.logicalSlotRootDigest = logicalSlotRootDigest
        self.logicalSlotCount = logicalSlotCount
        self.originalEnvelopeCount = originalEnvelopeCount
        self.redactionReplacementCount = redactionReplacementCount
        self.validatedOperationRootCount = validatedOperationRootCount
    }

    public var description: String {
        "CloudKitFreshRestoreVerificationResult(slots: \(logicalSlotCount), originals: \(originalEnvelopeCount), replacements: \(redactionReplacementCount), operations: \(validatedOperationRootCount))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitRedactionReplacementError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case invalidDigest
    case invalidAccountGeneration
    case logicalSlotCountExceedsLimit(advertised: Int, limit: Int)
    case fencePageCountExceedsLimit(advertised: Int, limit: Int)
    case coveredComponentCountExceedsLimit(advertised: Int, limit: Int)
    case operationMemberCountExceedsLimit(advertised: Int, limit: Int)
    case logicalSlotCountMismatch
    case duplicateLogicalSlot
    case logicalSlotRootMismatch
    case missingOriginalOrReplacement
    case mixedOriginalAndReplacement
    case invalidOriginalEnvelope
    case originalEnvelopeBindingMismatch
    case missingRedactionManifest
    case invalidRedactionManifest
    case redactionManifestNotAcknowledged
    case redactionManifestBindingMismatch
    case missingPurgeFence
    case invalidPurgeFence
    case purgeFenceNotAcknowledged
    case purgeFenceBindingMismatch
    case missingRedactedStub
    case invalidRedactedStub
    case redactedStubNotAcknowledged
    case redactedStubContainsContent(advertisedByteCount: Int)
    case redactedStubBindingMismatch
    case missingPurgeFencePage(ordinal: Int)
    case duplicatePurgeFencePage(ordinal: Int)
    case invalidPurgeFencePage(ordinal: Int)
    case purgeFencePageNotAcknowledged(ordinal: Int)
    case purgeFencePageBindingMismatch(ordinal: Int)
    case purgeFencePageRootMismatch
    case deletedComponentNotCovered
    case accountGenerationMismatch
    case namespaceMismatch
    case operationMemberCountMismatch
    case operationMemberRootMismatch
    case operationMemberMissing
    case operationBindingMismatch

    public var description: String {
        switch self {
        case .invalidDigest: return "CloudKitRedactionReplacementError.invalidDigest"
        case .invalidAccountGeneration: return "CloudKitRedactionReplacementError.invalidAccountGeneration"
        case .logicalSlotCountExceedsLimit(let advertised, let limit):
            return "CloudKitRedactionReplacementError.logicalSlotCountExceedsLimit(\(advertised), \(limit))"
        case .fencePageCountExceedsLimit(let advertised, let limit):
            return "CloudKitRedactionReplacementError.fencePageCountExceedsLimit(\(advertised), \(limit))"
        case .coveredComponentCountExceedsLimit(let advertised, let limit):
            return "CloudKitRedactionReplacementError.coveredComponentCountExceedsLimit(\(advertised), \(limit))"
        case .operationMemberCountExceedsLimit(let advertised, let limit):
            return "CloudKitRedactionReplacementError.operationMemberCountExceedsLimit(\(advertised), \(limit))"
        case .logicalSlotCountMismatch: return "CloudKitRedactionReplacementError.logicalSlotCountMismatch"
        case .duplicateLogicalSlot: return "CloudKitRedactionReplacementError.duplicateLogicalSlot"
        case .logicalSlotRootMismatch: return "CloudKitRedactionReplacementError.logicalSlotRootMismatch"
        case .missingOriginalOrReplacement: return "CloudKitRedactionReplacementError.missingOriginalOrReplacement"
        case .mixedOriginalAndReplacement: return "CloudKitRedactionReplacementError.mixedOriginalAndReplacement"
        case .invalidOriginalEnvelope: return "CloudKitRedactionReplacementError.invalidOriginalEnvelope"
        case .originalEnvelopeBindingMismatch: return "CloudKitRedactionReplacementError.originalEnvelopeBindingMismatch"
        case .missingRedactionManifest: return "CloudKitRedactionReplacementError.missingRedactionManifest"
        case .invalidRedactionManifest: return "CloudKitRedactionReplacementError.invalidRedactionManifest"
        case .redactionManifestNotAcknowledged: return "CloudKitRedactionReplacementError.redactionManifestNotAcknowledged"
        case .redactionManifestBindingMismatch: return "CloudKitRedactionReplacementError.redactionManifestBindingMismatch"
        case .missingPurgeFence: return "CloudKitRedactionReplacementError.missingPurgeFence"
        case .invalidPurgeFence: return "CloudKitRedactionReplacementError.invalidPurgeFence"
        case .purgeFenceNotAcknowledged: return "CloudKitRedactionReplacementError.purgeFenceNotAcknowledged"
        case .purgeFenceBindingMismatch: return "CloudKitRedactionReplacementError.purgeFenceBindingMismatch"
        case .missingRedactedStub: return "CloudKitRedactionReplacementError.missingRedactedStub"
        case .invalidRedactedStub: return "CloudKitRedactionReplacementError.invalidRedactedStub"
        case .redactedStubNotAcknowledged: return "CloudKitRedactionReplacementError.redactedStubNotAcknowledged"
        case .redactedStubContainsContent(let count):
            return "CloudKitRedactionReplacementError.redactedStubContainsContent(\(count))"
        case .redactedStubBindingMismatch: return "CloudKitRedactionReplacementError.redactedStubBindingMismatch"
        case .missingPurgeFencePage(let ordinal):
            return "CloudKitRedactionReplacementError.missingPurgeFencePage(\(ordinal))"
        case .duplicatePurgeFencePage(let ordinal):
            return "CloudKitRedactionReplacementError.duplicatePurgeFencePage(\(ordinal))"
        case .invalidPurgeFencePage(let ordinal):
            return "CloudKitRedactionReplacementError.invalidPurgeFencePage(\(ordinal))"
        case .purgeFencePageNotAcknowledged(let ordinal):
            return "CloudKitRedactionReplacementError.purgeFencePageNotAcknowledged(\(ordinal))"
        case .purgeFencePageBindingMismatch(let ordinal):
            return "CloudKitRedactionReplacementError.purgeFencePageBindingMismatch(\(ordinal))"
        case .purgeFencePageRootMismatch: return "CloudKitRedactionReplacementError.purgeFencePageRootMismatch"
        case .deletedComponentNotCovered: return "CloudKitRedactionReplacementError.deletedComponentNotCovered"
        case .accountGenerationMismatch: return "CloudKitRedactionReplacementError.accountGenerationMismatch"
        case .namespaceMismatch: return "CloudKitRedactionReplacementError.namespaceMismatch"
        case .operationMemberCountMismatch: return "CloudKitRedactionReplacementError.operationMemberCountMismatch"
        case .operationMemberRootMismatch: return "CloudKitRedactionReplacementError.operationMemberRootMismatch"
        case .operationMemberMissing: return "CloudKitRedactionReplacementError.operationMemberMissing"
        case .operationBindingMismatch: return "CloudKitRedactionReplacementError.operationBindingMismatch"
        }
    }

    public var debugDescription: String { description }
}

/// Pure local validation for the Phase 6 logical-slot substitution rule. This
/// type constructs no CloudKit container/database/service and performs no I/O.
public struct CloudKitRedactionReplacementVerifier: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let bounds: CloudKitRedactionReplacementBounds

    public init(bounds: CloudKitRedactionReplacementBounds) {
        self.bounds = bounds
    }

    public var description: String {
        "CloudKitRedactionReplacementVerifier(\(bounds))"
    }

    public var debugDescription: String { description }

    public func verifyFreshRestore(
        baseline: CloudKitBaselineLogicalSlotRoot,
        slots: [CloudKitLogicalSlotEvidence],
        operationRoots: [CloudKitOperationLogicalMemberRoot]
    ) throws -> CloudKitFreshRestoreVerificationResult {
        // Declared and actual fanout limits are checked before dictionaries,
        // sets, sorting, hashing, or any component materialization.
        try preflightBounds(
            baseline: baseline,
            slots: slots,
            operationRoots: operationRoots
        )

        guard baseline.accountGeneration > 0 else {
            throw CloudKitRedactionReplacementError.invalidAccountGeneration
        }
        try Self.requireDigests([
            baseline.namespaceDigest,
            baseline.logicalSlotRootDigest,
        ])
        guard baseline.logicalSlotCount == slots.count else {
            throw CloudKitRedactionReplacementError.logicalSlotCountMismatch
        }

        var slotsByDigest: [String: CloudKitLogicalSlotEvidence] = [:]
        slotsByDigest.reserveCapacity(slots.count)
        var originalCount = 0
        var replacementCount = 0
        for slot in slots {
            try Self.requireDigests([
                slot.logicalSlotDigest,
                slot.entryDigest,
                slot.operationDigest,
                slot.expectedOriginalEnvelopeDigest,
                slot.expectedOriginalChunkManifestDigest,
            ])
            guard slotsByDigest.updateValue(slot, forKey: slot.logicalSlotDigest) == nil else {
                throw CloudKitRedactionReplacementError.duplicateLogicalSlot
            }
            switch try verify(
                slot: slot,
                accountGeneration: baseline.accountGeneration,
                namespaceDigest: baseline.namespaceDigest
            ) {
            case .original: originalCount += 1
            case .replacement: replacementCount += 1
            }
        }

        let root = Self.logicalSlotRootDigest(Array(slotsByDigest.keys))
        guard root == baseline.logicalSlotRootDigest else {
            throw CloudKitRedactionReplacementError.logicalSlotRootMismatch
        }

        for operation in operationRoots {
            try verify(
                operationRoot: operation,
                slotsByDigest: slotsByDigest,
                accountGeneration: baseline.accountGeneration,
                namespaceDigest: baseline.namespaceDigest
            )
        }

        return CloudKitFreshRestoreVerificationResult(
            logicalSlotRootDigest: root,
            logicalSlotCount: slots.count,
            originalEnvelopeCount: originalCount,
            redactionReplacementCount: replacementCount,
            validatedOperationRootCount: operationRoots.count
        )
    }

    public static func logicalSlotRootDigest(_ logicalSlotDigests: [String]) -> String {
        digest(
            domain: "LocalJournal.CloudKit.LogicalSlotRoot.v1",
            fields: logicalSlotDigests.sorted().map { Data($0.utf8) }
        )
    }

    public static func operationMemberRootDigest(_ logicalSlotDigests: [String]) -> String {
        digest(
            domain: "LocalJournal.CloudKit.OperationMemberRoot.v1",
            fields: logicalSlotDigests.sorted().map { Data($0.utf8) }
        )
    }

    public static func pageContentDigest(
        fenceDigest: String,
        ordinal: Int,
        pageCount: Int,
        coveredComponentDigests: [String]
    ) -> String {
        digest(
            domain: "LocalJournal.CloudKit.PurgeFencePageContent.v1",
            fields: [
                Data(fenceDigest.utf8),
                integerBytes(ordinal),
                integerBytes(pageCount),
            ] + coveredComponentDigests.sorted().map { Data($0.utf8) }
        )
    }

    public static func pageContentRootDigest(_ orderedPageContentDigests: [String]) -> String {
        digest(
            domain: "LocalJournal.CloudKit.PurgeFencePageRoot.v1",
            fields: orderedPageContentDigests.map { Data($0.utf8) }
        )
    }

    /// Recomputes the canonical, content-free redaction manifest digest. The
    /// caller's codec-validation flag cannot substitute for this binding.
    public static func redactionManifestDigest(
        namespaceDigest: String,
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        originalEnvelopeDigest: String,
        originalChunkManifestDigest: String,
        replacementStubDigest: String,
        purgeFenceDigest: String
    ) -> String {
        digest(
            domain: "LocalJournal.CloudKit.RedactionManifest.v1",
            fields: [
                namespaceDigest,
                logicalSlotDigest,
                entryDigest,
                operationDigest,
                originalEnvelopeDigest,
                originalChunkManifestDigest,
                replacementStubDigest,
                purgeFenceDigest,
            ].map { Data($0.utf8) }
        )
    }

    /// Canonical identity for the same-entry permanent purge authority. Page
    /// closure remains independently bound and verified by its declared root.
    public static func purgeFenceDigest(
        namespaceDigest: String,
        entryDigest: String
    ) -> String {
        digest(
            domain: "LocalJournal.CloudKit.PurgeFence.v1",
            fields: [namespaceDigest, entryDigest].map { Data($0.utf8) }
        )
    }

    /// Canonical identity for an encrypted, content-free redacted event stub.
    public static func redactedStubDigest(
        namespaceDigest: String,
        logicalSlotDigest: String,
        entryDigest: String,
        operationDigest: String,
        purgeFenceDigest: String,
        contentByteCount: Int
    ) -> String {
        digest(
            domain: "LocalJournal.CloudKit.RedactedEventStub.v1",
            fields: [
                Data(namespaceDigest.utf8),
                Data(logicalSlotDigest.utf8),
                Data(entryDigest.utf8),
                Data(operationDigest.utf8),
                Data(purgeFenceDigest.utf8),
                integerBytes(contentByteCount),
            ]
        )
    }

    private enum SlotResolution {
        case original
        case replacement
    }

    private func preflightBounds(
        baseline: CloudKitBaselineLogicalSlotRoot,
        slots: [CloudKitLogicalSlotEvidence],
        operationRoots: [CloudKitOperationLogicalMemberRoot]
    ) throws {
        guard baseline.logicalSlotCount >= 0 else {
            throw CloudKitRedactionReplacementError.logicalSlotCountMismatch
        }
        guard baseline.logicalSlotCount <= bounds.maximumLogicalSlotCount else {
            throw CloudKitRedactionReplacementError.logicalSlotCountExceedsLimit(
                advertised: baseline.logicalSlotCount,
                limit: bounds.maximumLogicalSlotCount
            )
        }
        guard slots.count <= bounds.maximumLogicalSlotCount else {
            throw CloudKitRedactionReplacementError.logicalSlotCountExceedsLimit(
                advertised: slots.count,
                limit: bounds.maximumLogicalSlotCount
            )
        }

        for operation in operationRoots {
            guard operation.memberCount >= 0 else {
                throw CloudKitRedactionReplacementError.operationMemberCountMismatch
            }
            guard operation.memberCount <= bounds.maximumOperationMemberCount else {
                throw CloudKitRedactionReplacementError.operationMemberCountExceedsLimit(
                    advertised: operation.memberCount,
                    limit: bounds.maximumOperationMemberCount
                )
            }
            guard operation.memberSlotDigests.count <= bounds.maximumOperationMemberCount else {
                throw CloudKitRedactionReplacementError.operationMemberCountExceedsLimit(
                    advertised: operation.memberSlotDigests.count,
                    limit: bounds.maximumOperationMemberCount
                )
            }
        }

        for slot in slots {
            guard let replacement = slot.replacement else { continue }
            if let fence = replacement.purgeFence {
                guard fence.declaredPageCount >= 0 else {
                    throw CloudKitRedactionReplacementError.purgeFenceBindingMismatch
                }
                guard fence.declaredPageCount <= bounds.maximumFencePageCount else {
                    throw CloudKitRedactionReplacementError.fencePageCountExceedsLimit(
                        advertised: fence.declaredPageCount,
                        limit: bounds.maximumFencePageCount
                    )
                }
                guard fence.declaredCoveredComponentCount >= 0 else {
                    throw CloudKitRedactionReplacementError.purgeFenceBindingMismatch
                }
                guard fence.declaredCoveredComponentCount <= bounds.maximumCoveredComponentCount else {
                    throw CloudKitRedactionReplacementError.coveredComponentCountExceedsLimit(
                        advertised: fence.declaredCoveredComponentCount,
                        limit: bounds.maximumCoveredComponentCount
                    )
                }
            }
            guard replacement.purgeFencePages.count <= bounds.maximumFencePageCount else {
                throw CloudKitRedactionReplacementError.fencePageCountExceedsLimit(
                    advertised: replacement.purgeFencePages.count,
                    limit: bounds.maximumFencePageCount
                )
            }
            var advertisedCoveredCount = 0
            var actualCoveredCount = 0
            for page in replacement.purgeFencePages {
                guard page.declaredCoveredComponentCount >= 0 else {
                    throw CloudKitRedactionReplacementError.purgeFencePageBindingMismatch(
                        ordinal: page.ordinal
                    )
                }
                advertisedCoveredCount = try boundedSum(
                    advertisedCoveredCount,
                    page.declaredCoveredComponentCount
                )
                actualCoveredCount = try boundedSum(
                    actualCoveredCount,
                    page.coveredComponentDigests.count
                )
            }
            guard advertisedCoveredCount <= bounds.maximumCoveredComponentCount else {
                throw CloudKitRedactionReplacementError.coveredComponentCountExceedsLimit(
                    advertised: advertisedCoveredCount,
                    limit: bounds.maximumCoveredComponentCount
                )
            }
            guard actualCoveredCount <= bounds.maximumCoveredComponentCount else {
                throw CloudKitRedactionReplacementError.coveredComponentCountExceedsLimit(
                    advertised: actualCoveredCount,
                    limit: bounds.maximumCoveredComponentCount
                )
            }
        }
    }

    private func boundedSum(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            throw CloudKitRedactionReplacementError.coveredComponentCountExceedsLimit(
                advertised: Int.max,
                limit: bounds.maximumCoveredComponentCount
            )
        }
        return sum
    }

    private func verify(
        slot: CloudKitLogicalSlotEvidence,
        accountGeneration: UInt64,
        namespaceDigest: String
    ) throws -> SlotResolution {
        switch (slot.originalEnvelope, slot.replacement) {
        case (.some, .some):
            throw CloudKitRedactionReplacementError.mixedOriginalAndReplacement
        case (.none, .none):
            throw CloudKitRedactionReplacementError.missingOriginalOrReplacement
        case (.some(let original), .none):
            try verifyBinding(
                accountGeneration: original.accountGeneration,
                namespaceDigest: original.namespaceDigest,
                expectedAccountGeneration: accountGeneration,
                expectedNamespaceDigest: namespaceDigest
            )
            guard original.isValid else {
                throw CloudKitRedactionReplacementError.invalidOriginalEnvelope
            }
            try Self.requireDigests([
                original.namespaceDigest,
                original.logicalSlotDigest,
                original.entryDigest,
                original.operationDigest,
                original.envelopeDigest,
                original.chunkManifestDigest,
            ])
            guard original.logicalSlotDigest == slot.logicalSlotDigest,
                  original.entryDigest == slot.entryDigest,
                  original.operationDigest == slot.operationDigest,
                  original.envelopeDigest == slot.expectedOriginalEnvelopeDigest,
                  original.chunkManifestDigest == slot.expectedOriginalChunkManifestDigest else {
                throw CloudKitRedactionReplacementError.originalEnvelopeBindingMismatch
            }
            return .original
        case (.none, .some(let replacement)):
            try verify(
                replacement: replacement,
                for: slot,
                accountGeneration: accountGeneration,
                namespaceDigest: namespaceDigest
            )
            return .replacement
        }
    }

    private func verify(
        replacement: CloudKitRedactionReplacementEvidence,
        for slot: CloudKitLogicalSlotEvidence,
        accountGeneration: UInt64,
        namespaceDigest: String
    ) throws {
        guard let manifest = replacement.manifest else {
            throw CloudKitRedactionReplacementError.missingRedactionManifest
        }
        guard let fence = replacement.purgeFence else {
            throw CloudKitRedactionReplacementError.missingPurgeFence
        }
        guard let stub = replacement.stub else {
            throw CloudKitRedactionReplacementError.missingRedactedStub
        }

        guard manifest.isValid else {
            throw CloudKitRedactionReplacementError.invalidRedactionManifest
        }
        guard manifest.isAcknowledged else {
            throw CloudKitRedactionReplacementError.redactionManifestNotAcknowledged
        }
        try verifyBinding(
            accountGeneration: manifest.accountGeneration,
            namespaceDigest: manifest.namespaceDigest,
            expectedAccountGeneration: accountGeneration,
            expectedNamespaceDigest: namespaceDigest
        )
        try Self.requireDigests([
            manifest.namespaceDigest,
            manifest.logicalSlotDigest,
            manifest.entryDigest,
            manifest.operationDigest,
            manifest.originalEnvelopeDigest,
            manifest.originalChunkManifestDigest,
            manifest.manifestDigest,
            manifest.replacementStubDigest,
            manifest.purgeFenceDigest,
        ])
        guard manifest.manifestDigest == Self.redactionManifestDigest(
            namespaceDigest: manifest.namespaceDigest,
            logicalSlotDigest: manifest.logicalSlotDigest,
            entryDigest: manifest.entryDigest,
            operationDigest: manifest.operationDigest,
            originalEnvelopeDigest: manifest.originalEnvelopeDigest,
            originalChunkManifestDigest: manifest.originalChunkManifestDigest,
            replacementStubDigest: manifest.replacementStubDigest,
            purgeFenceDigest: manifest.purgeFenceDigest
        ) else {
            throw CloudKitRedactionReplacementError.invalidRedactionManifest
        }
        guard manifest.logicalSlotDigest == slot.logicalSlotDigest,
              manifest.entryDigest == slot.entryDigest,
              manifest.operationDigest == slot.operationDigest,
              manifest.originalEnvelopeDigest == slot.expectedOriginalEnvelopeDigest,
              manifest.originalChunkManifestDigest == slot.expectedOriginalChunkManifestDigest else {
            throw CloudKitRedactionReplacementError.redactionManifestBindingMismatch
        }

        guard fence.isValid else {
            throw CloudKitRedactionReplacementError.invalidPurgeFence
        }
        guard fence.isAcknowledged else {
            throw CloudKitRedactionReplacementError.purgeFenceNotAcknowledged
        }
        try verifyBinding(
            accountGeneration: fence.accountGeneration,
            namespaceDigest: fence.namespaceDigest,
            expectedAccountGeneration: accountGeneration,
            expectedNamespaceDigest: namespaceDigest
        )
        try Self.requireDigests([
            fence.namespaceDigest,
            fence.entryDigest,
            fence.fenceDigest,
            fence.pageContentRootDigest,
        ])
        guard fence.fenceDigest == Self.purgeFenceDigest(
            namespaceDigest: fence.namespaceDigest,
            entryDigest: fence.entryDigest
        ) else {
            throw CloudKitRedactionReplacementError.invalidPurgeFence
        }
        guard fence.entryDigest == slot.entryDigest,
              fence.fenceDigest == manifest.purgeFenceDigest else {
            throw CloudKitRedactionReplacementError.purgeFenceBindingMismatch
        }

        guard stub.isValid else {
            throw CloudKitRedactionReplacementError.invalidRedactedStub
        }
        guard stub.isAcknowledged else {
            throw CloudKitRedactionReplacementError.redactedStubNotAcknowledged
        }
        guard stub.contentByteCount == 0 else {
            throw CloudKitRedactionReplacementError.redactedStubContainsContent(
                advertisedByteCount: stub.contentByteCount
            )
        }
        try verifyBinding(
            accountGeneration: stub.accountGeneration,
            namespaceDigest: stub.namespaceDigest,
            expectedAccountGeneration: accountGeneration,
            expectedNamespaceDigest: namespaceDigest
        )
        try Self.requireDigests([
            stub.namespaceDigest,
            stub.logicalSlotDigest,
            stub.entryDigest,
            stub.operationDigest,
            stub.purgeFenceDigest,
            stub.stubDigest,
        ])
        guard stub.stubDigest == Self.redactedStubDigest(
            namespaceDigest: stub.namespaceDigest,
            logicalSlotDigest: stub.logicalSlotDigest,
            entryDigest: stub.entryDigest,
            operationDigest: stub.operationDigest,
            purgeFenceDigest: stub.purgeFenceDigest,
            contentByteCount: stub.contentByteCount
        ) else {
            throw CloudKitRedactionReplacementError.invalidRedactedStub
        }
        guard stub.logicalSlotDigest == slot.logicalSlotDigest,
              stub.entryDigest == slot.entryDigest,
              stub.operationDigest == slot.operationDigest,
              stub.purgeFenceDigest == fence.fenceDigest,
              stub.stubDigest == manifest.replacementStubDigest else {
            throw CloudKitRedactionReplacementError.redactedStubBindingMismatch
        }

        try verifyFencePages(
            replacement.purgeFencePages,
            fence: fence,
            slot: slot,
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest
        )
    }

    private func verifyFencePages(
        _ pages: [CloudKitPurgeFencePageEvidence],
        fence: CloudKitPurgeFenceEvidence,
        slot: CloudKitLogicalSlotEvidence,
        accountGeneration: UInt64,
        namespaceDigest: String
    ) throws {
        var pagesByOrdinal: [Int: CloudKitPurgeFencePageEvidence] = [:]
        pagesByOrdinal.reserveCapacity(pages.count)
        for page in pages {
            guard page.ordinal >= 0, page.ordinal < fence.declaredPageCount else {
                throw CloudKitRedactionReplacementError.purgeFencePageBindingMismatch(
                    ordinal: page.ordinal
                )
            }
            guard pagesByOrdinal.updateValue(page, forKey: page.ordinal) == nil else {
                throw CloudKitRedactionReplacementError.duplicatePurgeFencePage(
                    ordinal: page.ordinal
                )
            }
        }

        var orderedPages: [CloudKitPurgeFencePageEvidence] = []
        orderedPages.reserveCapacity(fence.declaredPageCount)
        for ordinal in 0..<fence.declaredPageCount {
            guard let page = pagesByOrdinal[ordinal] else {
                throw CloudKitRedactionReplacementError.missingPurgeFencePage(
                    ordinal: ordinal
                )
            }
            orderedPages.append(page)
        }

        var covered = Set<String>()
        covered.reserveCapacity(fence.declaredCoveredComponentCount)
        var actualCoveredCount = 0
        for page in orderedPages {
            guard page.isValid else {
                throw CloudKitRedactionReplacementError.invalidPurgeFencePage(
                    ordinal: page.ordinal
                )
            }
            guard page.isAcknowledged else {
                throw CloudKitRedactionReplacementError.purgeFencePageNotAcknowledged(
                    ordinal: page.ordinal
                )
            }
            try verifyBinding(
                accountGeneration: page.accountGeneration,
                namespaceDigest: page.namespaceDigest,
                expectedAccountGeneration: accountGeneration,
                expectedNamespaceDigest: namespaceDigest
            )
            try Self.requireDigests([
                page.namespaceDigest,
                page.entryDigest,
                page.fenceDigest,
                page.pageContentDigest,
            ] + page.coveredComponentDigests)
            guard page.entryDigest == slot.entryDigest,
                  page.fenceDigest == fence.fenceDigest,
                  page.declaredPageCount == fence.declaredPageCount,
                  page.declaredCoveredComponentCount == page.coveredComponentDigests.count else {
                throw CloudKitRedactionReplacementError.purgeFencePageBindingMismatch(
                    ordinal: page.ordinal
                )
            }
            let expectedPageDigest = Self.pageContentDigest(
                fenceDigest: fence.fenceDigest,
                ordinal: page.ordinal,
                pageCount: fence.declaredPageCount,
                coveredComponentDigests: page.coveredComponentDigests
            )
            guard page.pageContentDigest == expectedPageDigest else {
                throw CloudKitRedactionReplacementError.invalidPurgeFencePage(
                    ordinal: page.ordinal
                )
            }
            for component in page.coveredComponentDigests {
                guard covered.insert(component).inserted else {
                    throw CloudKitRedactionReplacementError.purgeFencePageBindingMismatch(
                        ordinal: page.ordinal
                    )
                }
            }
            actualCoveredCount += page.coveredComponentDigests.count
        }
        guard actualCoveredCount == fence.declaredCoveredComponentCount else {
            throw CloudKitRedactionReplacementError.purgeFenceBindingMismatch
        }
        let root = Self.pageContentRootDigest(orderedPages.map(\.pageContentDigest))
        guard root == fence.pageContentRootDigest else {
            throw CloudKitRedactionReplacementError.purgeFencePageRootMismatch
        }
        guard covered.contains(slot.expectedOriginalEnvelopeDigest),
              covered.contains(slot.expectedOriginalChunkManifestDigest) else {
            throw CloudKitRedactionReplacementError.deletedComponentNotCovered
        }
    }

    private func verify(
        operationRoot: CloudKitOperationLogicalMemberRoot,
        slotsByDigest: [String: CloudKitLogicalSlotEvidence],
        accountGeneration: UInt64,
        namespaceDigest: String
    ) throws {
        try verifyBinding(
            accountGeneration: operationRoot.accountGeneration,
            namespaceDigest: operationRoot.namespaceDigest,
            expectedAccountGeneration: accountGeneration,
            expectedNamespaceDigest: namespaceDigest
        )
        try Self.requireDigests([
            operationRoot.namespaceDigest,
            operationRoot.operationDigest,
            operationRoot.memberRootDigest,
        ] + operationRoot.memberSlotDigests)
        guard operationRoot.memberCount == operationRoot.memberSlotDigests.count,
              Set(operationRoot.memberSlotDigests).count == operationRoot.memberCount else {
            throw CloudKitRedactionReplacementError.operationMemberCountMismatch
        }
        guard Self.operationMemberRootDigest(operationRoot.memberSlotDigests)
                == operationRoot.memberRootDigest else {
            throw CloudKitRedactionReplacementError.operationMemberRootMismatch
        }
        for member in operationRoot.memberSlotDigests {
            guard let slot = slotsByDigest[member] else {
                throw CloudKitRedactionReplacementError.operationMemberMissing
            }
            guard slot.operationDigest == operationRoot.operationDigest else {
                throw CloudKitRedactionReplacementError.operationBindingMismatch
            }
        }
    }

    private func verifyBinding(
        accountGeneration: UInt64,
        namespaceDigest: String,
        expectedAccountGeneration: UInt64,
        expectedNamespaceDigest: String
    ) throws {
        guard accountGeneration > 0 else {
            throw CloudKitRedactionReplacementError.invalidAccountGeneration
        }
        guard accountGeneration == expectedAccountGeneration else {
            throw CloudKitRedactionReplacementError.accountGenerationMismatch
        }
        guard namespaceDigest == expectedNamespaceDigest else {
            throw CloudKitRedactionReplacementError.namespaceMismatch
        }
    }

    private static func requireDigests(_ values: [String]) throws {
        guard values.allSatisfy(isSHA256) else {
            throw CloudKitRedactionReplacementError.invalidDigest
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static func digest(domain: String, fields: [Data]) -> String {
        var bytes = Data(domain.utf8)
        bytes.append(0)
        bytes.append(integerBytes(fields.count))
        for field in fields {
            bytes.append(integerBytes(field.count))
            bytes.append(field)
        }
        return SHA256.hash(data: bytes).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func integerBytes(_ value: Int) -> Data {
        var bigEndian = UInt64(value).bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }
}
