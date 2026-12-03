import CryptoKit
import Darwin
import Foundation
import LocalJournalCore

enum JournalManagedReplacementPath:
    String,
    CaseIterable,
    Codable,
    Hashable,
    Sendable
{
    case searchCache
    case startupSnapshot
    case timelineCatalog
    case iCloudEntryHydrationCoordinator
    case firstInstallDraftCloudStore

    var retirementSwitch: JournalManagedRetirementSwitch {
        switch self {
        case .searchCache:
            .searchCache
        case .startupSnapshot:
            .startupSnapshot
        case .timelineCatalog:
            .timelineCatalog
        case .iCloudEntryHydrationCoordinator:
            .iCloudEntryHydrationCoordinator
        case .firstInstallDraftCloudStore:
            .firstInstallDraftCloudStore
        }
    }
}

enum JournalManagedReplacementMode: String, Codable, Equatable, Sendable {
    case document
    case legacyImport
    case compatibilityFixture
    case managed
}

enum JournalManagedReplacementMilestone:
    String,
    Codable,
    Equatable,
    Sendable
{
    case hour72Default
    case postHour72GuardedInternal
}

enum JournalManagedReplacementAuthority:
    String,
    Codable,
    Equatable,
    Sendable
{
    case fileJournalRepository
    case managedSQLite
}

enum JournalManagedReplacementCompatibilityAccess:
    String,
    Codable,
    Equatable,
    Sendable
{
    case disabled
    case nonAuthoritative
    case readOnly
    case readWrite
}

enum JournalManagedReplacementDisposition:
    String,
    Codable,
    Equatable,
    Sendable
{
    case retainedFileRepository
    case retainedHour72Default
    case deniedAuthorityMismatch
    case deniedRetirementIneligible
    case deniedEvidenceMismatch
    case replacementSelected
    case rollbackCompatibilityRestarted
    case deniedRollbackWouldCreateSecondWriter
    case deniedRollbackWouldLowerHighWater
}

struct JournalManagedReplacementServiceState:
    Codable,
    Equatable,
    Sendable
{
    let cloudFetchEnabled: Bool
    let cloudPublishEnabled: Bool
    let mediaTransferEnabled: Bool

    static let allAvailable = Self(
        cloudFetchEnabled: true,
        cloudPublishEnabled: true,
        mediaTransferEnabled: true
    )

    static let allPaused = Self(
        cloudFetchEnabled: false,
        cloudPublishEnabled: false,
        mediaTransferEnabled: false
    )
}

enum JournalManagedReplacementFixtureOwnership:
    String,
    Codable,
    Equatable,
    Sendable
{
    case taskOwnedFixture
    case livePersonalJournal
    case unowned
}

struct JournalManagedReplacementVerificationContext: Equatable, Sendable {
    let runRootURL: URL
    let sourceDigest: String
    let namespaceDigest: String
    let storeIdentityDigest: String
    let highWaterState: JournalManagedAuthorityHighWaterState
    let highWaterGeneration: UInt64
    let fixtureOwnership: JournalManagedReplacementFixtureOwnership
    let observationGeneration: UInt64
    let observationArtifactDigest: String
    let highWaterArtifactDigest: String
}

struct JournalManagedReplacementArtifactSet: Equatable, Sendable {
    let sourceURL: URL
    let reconstructionURL: URL
    let equivalenceURL: URL
    let observationURL: URL
    let highWaterURL: URL
}

enum JournalManagedReplacementVerificationError:
    Error,
    Equatable,
    Sendable
{
    case fixtureOwnershipRequired
    case invalidContext
    case evidenceMismatch
    case artifactCapabilityRequired
    case unsafeArtifact
    case artifactDigestMismatch
    case capabilityMismatch
    case capabilityConsumed
}

private struct JournalManagedReplacementVerificationSeal:
    Equatable,
    Sendable
{
    let path: JournalManagedReplacementPath
    let binding: JournalManagedRetirementEvidenceBinding
    let reconstructedSourceDigest: String
    let reconstructedReplacementDigest: String
    let equivalenceSourceDigest: String
    let equivalenceReplacementDigest: String
    let firstBuildDigest: String
    let secondBuildDigest: String
    let sourceDigest: String
    let namespaceDigest: String
    let storeIdentityDigest: String
    let highWaterState: JournalManagedAuthorityHighWaterState
    let highWaterGeneration: UInt64
    let fixtureOwnership: JournalManagedReplacementFixtureOwnership
    let observationGeneration: UInt64
    let runRootURL: URL
    let sourceArtifactURL: URL
    let reconstructionArtifactURL: URL
    let equivalenceArtifactURL: URL
    let observationArtifactURL: URL
    let highWaterArtifactURL: URL
    let observationArtifactDigest: String
    let highWaterArtifactDigest: String
}

private final class JournalManagedReplacementCapabilityState:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var consumed = false

    func consume() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else {
            throw JournalManagedReplacementVerificationError
                .capabilityConsumed
        }
        consumed = true
    }
}

/// Intentionally non-Codable and single-use. Only successful artifact
/// verification can construct this capability.
struct JournalManagedReplacementArtifactCapability: Sendable {
    fileprivate let seal: JournalManagedReplacementVerificationSeal
    private let state = JournalManagedReplacementCapabilityState()

    fileprivate init(seal: JournalManagedReplacementVerificationSeal) {
        self.seal = seal
    }

    fileprivate func consume() throws {
        try state.consume()
    }
}

struct JournalManagedReplacementReceipt: Equatable, Sendable {
    let path: JournalManagedReplacementPath
    let binding: JournalManagedRetirementEvidenceBinding
    let reconstructedSourceDigest: String
    let reconstructedReplacementDigest: String
    let equivalenceSourceDigest: String
    let equivalenceReplacementDigest: String
    let observation: JournalManagedRetirementObservationReceipt
    private let verificationSeal:
        JournalManagedReplacementVerificationSeal?

    init(
        path: JournalManagedReplacementPath,
        binding: JournalManagedRetirementEvidenceBinding,
        reconstructedSourceDigest: String,
        reconstructedReplacementDigest: String,
        equivalenceSourceDigest: String,
        equivalenceReplacementDigest: String,
        observation: JournalManagedRetirementObservationReceipt
    ) {
        self.path = path
        self.binding = binding
        self.reconstructedSourceDigest = reconstructedSourceDigest
        self.reconstructedReplacementDigest =
            reconstructedReplacementDigest
        self.equivalenceSourceDigest = equivalenceSourceDigest
        self.equivalenceReplacementDigest =
            equivalenceReplacementDigest
        self.observation = observation
        verificationSeal = nil
    }

    private init(
        verified claim: Self,
        seal: JournalManagedReplacementVerificationSeal
    ) {
        path = claim.path
        binding = claim.binding
        reconstructedSourceDigest = claim.reconstructedSourceDigest
        reconstructedReplacementDigest =
            claim.reconstructedReplacementDigest
        equivalenceSourceDigest = claim.equivalenceSourceDigest
        equivalenceReplacementDigest =
            claim.equivalenceReplacementDigest
        observation = claim.observation
        verificationSeal = seal
    }

    fileprivate func isVerified(
        for context: JournalManagedReplacementVerificationContext
    ) -> Bool {
        guard let seal = verificationSeal else { return false }
        return Self.seal(seal, matches: self, context: context)
    }

    fileprivate static func seal(
        _ seal: JournalManagedReplacementVerificationSeal,
        matches claim: Self,
        context: JournalManagedReplacementVerificationContext
    ) -> Bool {
        seal.path == claim.path
            && seal.binding == claim.binding
            && seal.reconstructedSourceDigest
                == claim.reconstructedSourceDigest
            && seal.reconstructedReplacementDigest
                == claim.reconstructedReplacementDigest
            && seal.equivalenceSourceDigest
                == claim.equivalenceSourceDigest
            && seal.equivalenceReplacementDigest
                == claim.equivalenceReplacementDigest
            && seal.firstBuildDigest == claim.observation.firstBuildDigest
            && seal.secondBuildDigest == claim.observation.secondBuildDigest
            && seal.runRootURL
                == context.runRootURL.standardizedFileURL
                    .resolvingSymlinksInPath()
            && seal.sourceDigest == context.sourceDigest
            && seal.namespaceDigest == context.namespaceDigest
            && seal.storeIdentityDigest == context.storeIdentityDigest
            && seal.highWaterState == context.highWaterState
            && seal.highWaterGeneration == context.highWaterGeneration
            && seal.fixtureOwnership == context.fixtureOwnership
            && seal.observationGeneration == context.observationGeneration
            && seal.observationArtifactDigest
                == context.observationArtifactDigest
            && seal.highWaterArtifactDigest
                == context.highWaterArtifactDigest
    }

    fileprivate static func verified(
        _ claim: Self,
        seal: JournalManagedReplacementVerificationSeal
    ) -> Self {
        Self(verified: claim, seal: seal)
    }
}

struct JournalManagedReplacementReceiptVerifier: Sendable {
    func verify(
        _ claim: JournalManagedReplacementReceipt,
        context: JournalManagedReplacementVerificationContext
    ) throws -> JournalManagedReplacementReceipt {
        throw JournalManagedReplacementVerificationError
            .artifactCapabilityRequired
    }

    func verify(
        _ claim: JournalManagedReplacementReceipt,
        context: JournalManagedReplacementVerificationContext,
        using capability: JournalManagedReplacementArtifactCapability
    ) throws -> JournalManagedReplacementReceipt {
        try capability.consume()
        guard Self.contextIsValid(context, binding: claim.binding) else {
            throw JournalManagedReplacementVerificationError.invalidContext
        }
        guard Self.claimIsExact(claim) else {
            throw JournalManagedReplacementVerificationError.evidenceMismatch
        }
        guard JournalManagedReplacementReceipt.seal(
            capability.seal,
            matches: claim,
            context: context
        ) else {
            throw JournalManagedReplacementVerificationError
                .capabilityMismatch
        }
        return JournalManagedReplacementReceipt.verified(
            claim,
            seal: capability.seal
        )
    }

    fileprivate static func contextIsValid(
        _ context: JournalManagedReplacementVerificationContext,
        binding: JournalManagedRetirementEvidenceBinding
    ) -> Bool {
        canonicalDigest(context.sourceDigest)
            && canonicalDigest(context.namespaceDigest)
            && canonicalDigest(context.storeIdentityDigest)
            && canonicalDigest(context.observationArtifactDigest)
            && canonicalDigest(context.highWaterArtifactDigest)
            && context.runRootURL.isFileURL
            && context.sourceDigest == binding.integratedSourceDigest
            && context.highWaterState == .managedCommitted
            && context.highWaterGeneration > 0
            && context.observationGeneration == binding.observationGeneration
    }

    fileprivate static func claimIsExact(
        _ claim: JournalManagedReplacementReceipt
    ) -> Bool {
        let observation = claim.observation
        return observation.binding == claim.binding
            && canonicalDigest(claim.reconstructedSourceDigest)
            && claim.reconstructedSourceDigest
                == claim.reconstructedReplacementDigest
            && canonicalDigest(claim.equivalenceSourceDigest)
            && claim.equivalenceSourceDigest
                == claim.equivalenceReplacementDigest
            && canonicalDigest(observation.firstBuildDigest)
            && canonicalDigest(observation.secondBuildDigest)
            && observation.firstBuildDigest != observation.secondBuildDigest
            && observation.declaredWindowCompleted
            && observation.mixedVersionPolicyPassed
    }

    fileprivate static func canonicalDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

enum JournalManagedReplacementArtifactVerifier {
    static func issueCapability(
        for claim: JournalManagedReplacementReceipt,
        context: JournalManagedReplacementVerificationContext,
        artifacts: JournalManagedReplacementArtifactSet
    ) throws -> JournalManagedReplacementArtifactCapability {
        guard context.fixtureOwnership == .taskOwnedFixture else {
            throw JournalManagedReplacementVerificationError
                .fixtureOwnershipRequired
        }
        guard JournalManagedReplacementReceiptVerifier.contextIsValid(
            context,
            binding: claim.binding
        ) else {
            throw JournalManagedReplacementVerificationError.invalidContext
        }
        guard JournalManagedReplacementReceiptVerifier.claimIsExact(claim)
        else {
            throw JournalManagedReplacementVerificationError.evidenceMismatch
        }

        let expectedObservationDigest = sha256(
            observationArtifactData(
                binding: claim.binding,
                reconstructedSourceDigest:
                    claim.reconstructedSourceDigest,
                equivalenceSourceDigest: claim.equivalenceSourceDigest,
                observation: claim.observation
            )
        )
        let expectedHighWaterDigest = sha256(
            highWaterArtifactData(
                sourceDigest: context.sourceDigest,
                namespaceDigest: context.namespaceDigest,
                storeIdentityDigest: context.storeIdentityDigest,
                state: context.highWaterState,
                generation: context.highWaterGeneration,
                ownership: context.fixtureOwnership,
                observationGeneration: context.observationGeneration
            )
        )
        guard context.observationArtifactDigest
                == expectedObservationDigest,
              context.highWaterArtifactDigest
                == expectedHighWaterDigest else {
            throw JournalManagedReplacementVerificationError.invalidContext
        }

        let rawRoot = context.runRootURL.standardizedFileURL
        var rootInformation = stat()
        guard Darwin.lstat(rawRoot.path, &rootInformation) == 0,
              rootInformation.st_mode & S_IFMT == S_IFDIR else {
            throw JournalManagedReplacementVerificationError.unsafeArtifact
        }
        let runRoot = rawRoot.resolvingSymlinksInPath()
        let required: [(URL, String)] = [
            (artifacts.sourceURL, context.sourceDigest),
            (
                artifacts.reconstructionURL,
                claim.reconstructedSourceDigest
            ),
            (artifacts.equivalenceURL, claim.equivalenceSourceDigest),
            (artifacts.observationURL, context.observationArtifactDigest),
            (artifacts.highWaterURL, context.highWaterArtifactDigest),
        ]
        let resolved = required.map {
            $0.0.standardizedFileURL.resolvingSymlinksInPath()
        }
        guard resolved.allSatisfy({
            isStrictDescendant($0, of: runRoot)
        }), Set(resolved.map(\.path)).count == resolved.count else {
            throw JournalManagedReplacementVerificationError.unsafeArtifact
        }
        for requiredArtifact in required {
            let actualDigest = try regularArtifactDigest(
                at: requiredArtifact.0
            )
            guard actualDigest == requiredArtifact.1 else {
                throw JournalManagedReplacementVerificationError
                    .artifactDigestMismatch
            }
        }

        let observation = claim.observation
        return JournalManagedReplacementArtifactCapability(
            seal: JournalManagedReplacementVerificationSeal(
                path: claim.path,
                binding: claim.binding,
                reconstructedSourceDigest:
                    claim.reconstructedSourceDigest,
                reconstructedReplacementDigest:
                    claim.reconstructedReplacementDigest,
                equivalenceSourceDigest: claim.equivalenceSourceDigest,
                equivalenceReplacementDigest:
                    claim.equivalenceReplacementDigest,
                firstBuildDigest: observation.firstBuildDigest,
                secondBuildDigest: observation.secondBuildDigest,
                sourceDigest: context.sourceDigest,
                namespaceDigest: context.namespaceDigest,
                storeIdentityDigest: context.storeIdentityDigest,
                highWaterState: context.highWaterState,
                highWaterGeneration: context.highWaterGeneration,
                fixtureOwnership: context.fixtureOwnership,
                observationGeneration: context.observationGeneration,
                runRootURL: runRoot,
                sourceArtifactURL: resolved[0],
                reconstructionArtifactURL: resolved[1],
                equivalenceArtifactURL: resolved[2],
                observationArtifactURL: resolved[3],
                highWaterArtifactURL: resolved[4],
                observationArtifactDigest:
                    context.observationArtifactDigest,
                highWaterArtifactDigest:
                    context.highWaterArtifactDigest
            )
        )
    }

    static func observationArtifactData(
        binding: JournalManagedRetirementEvidenceBinding,
        reconstructedSourceDigest: String,
        equivalenceSourceDigest: String,
        observation: JournalManagedRetirementObservationReceipt
    ) -> Data {
        Data(
            """
            LocalJournal.ManagedReplacement.Observation.v1
            scope=\(binding.scopeDigest)
            source=\(binding.integratedSourceDigest)
            generation=\(binding.observationGeneration)
            reconstruction=\(reconstructedSourceDigest)
            equivalence=\(equivalenceSourceDigest)
            firstBuild=\(observation.firstBuildDigest)
            secondBuild=\(observation.secondBuildDigest)
            completed=\(observation.declaredWindowCompleted ? 1 : 0)
            mixed=\(observation.mixedVersionPolicyPassed ? 1 : 0)

            """.utf8
        )
    }

    static func highWaterArtifactData(
        sourceDigest: String,
        namespaceDigest: String,
        storeIdentityDigest: String,
        state: JournalManagedAuthorityHighWaterState,
        generation: UInt64,
        ownership: JournalManagedReplacementFixtureOwnership,
        observationGeneration: UInt64
    ) -> Data {
        Data(
            """
            LocalJournal.ManagedReplacement.HighWater.v1
            source=\(sourceDigest)
            namespace=\(namespaceDigest)
            store=\(storeIdentityDigest)
            state=\(state.rawValue)
            generation=\(generation)
            ownership=\(ownership.rawValue)
            observationGeneration=\(observationGeneration)

            """.utf8
        )
    }

    private static func regularArtifactDigest(at url: URL) throws -> String {
        let standardized = url.standardizedFileURL
        var inspected = stat()
        guard Darwin.lstat(standardized.path, &inspected) == 0,
              inspected.st_mode & S_IFMT == S_IFREG,
              inspected.st_nlink == 1 else {
            throw JournalManagedReplacementVerificationError.unsafeArtifact
        }
        let descriptor = Darwin.open(
            standardized.path,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            throw JournalManagedReplacementVerificationError.unsafeArtifact
        }
        let handle = FileHandle(
            fileDescriptor: descriptor,
            closeOnDealloc: true
        )
        defer { try? handle.close() }
        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFREG,
              opened.st_nlink == 1,
              inspected.st_dev == opened.st_dev,
              inspected.st_ino == opened.st_ino else {
            throw JournalManagedReplacementVerificationError.unsafeArtifact
        }
        var hash = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static func isStrictDescendant(
        _ child: URL,
        of parent: URL
    ) -> Bool {
        let prefix = parent.path.hasSuffix("/")
            ? parent.path
            : parent.path + "/"
        return child.path.hasPrefix(prefix) && child.path != parent.path
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

struct JournalManagedReplacementRollbackRequest: Equatable, Sendable {
    let paths: Set<JournalManagedReplacementPath>
    let requestedCompatibilityAccess:
        JournalManagedReplacementCompatibilityAccess
    let proposedHighWaterState: JournalManagedAuthorityHighWaterState
}

struct JournalManagedReplacementCompositionInput: Equatable, Sendable {
    let mode: JournalManagedReplacementMode
    let milestone: JournalManagedReplacementMilestone
    let retirementDecision: JournalManagedRetirementDecision
    let retirementEvidenceBinding: JournalManagedRetirementEvidenceBinding
    let replacementReceipts: [JournalManagedReplacementReceipt]
    let authorityHighWaterState: JournalManagedAuthorityHighWaterState
    let activeWriterCount: Int
    let services: JournalManagedReplacementServiceState
    let rollbackRequest: JournalManagedReplacementRollbackRequest?
    let receiptVerificationContext:
        JournalManagedReplacementVerificationContext?

    init(
        mode: JournalManagedReplacementMode,
        milestone: JournalManagedReplacementMilestone,
        retirementDecision: JournalManagedRetirementDecision,
        retirementEvidenceBinding:
            JournalManagedRetirementEvidenceBinding,
        replacementReceipts: [JournalManagedReplacementReceipt],
        authorityHighWaterState: JournalManagedAuthorityHighWaterState,
        activeWriterCount: Int,
        services: JournalManagedReplacementServiceState,
        rollbackRequest: JournalManagedReplacementRollbackRequest?,
        receiptVerificationContext:
            JournalManagedReplacementVerificationContext? = nil
    ) {
        self.mode = mode
        self.milestone = milestone
        self.retirementDecision = retirementDecision
        self.retirementEvidenceBinding = retirementEvidenceBinding
        self.replacementReceipts = replacementReceipts
        self.authorityHighWaterState = authorityHighWaterState
        self.activeWriterCount = activeWriterCount
        self.services = services
        self.rollbackRequest = rollbackRequest
        self.receiptVerificationContext = receiptVerificationContext
    }
}

struct JournalManagedReplacementPathDecision: Equatable, Sendable {
    let path: JournalManagedReplacementPath
    let disposition: JournalManagedReplacementDisposition
    let replacementEnabled: Bool
    let compatibilityPathEnabled: Bool
    let compatibilityCodeRetained: Bool
    let compatibilityAccess: JournalManagedReplacementCompatibilityAccess
    let actualRetirementPerformed: Bool

    var allowsEvidenceDeletion: Bool { false }
}

struct JournalManagedReplacementPathDiagnostic:
    Codable,
    Equatable,
    Sendable
{
    let path: JournalManagedReplacementPath
    let disposition: JournalManagedReplacementDisposition
    let replacementEnabled: Bool
    let compatibilityPathEnabled: Bool
    let receiptCount: Int
}

struct JournalManagedReplacementDiagnostics:
    Codable,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    let mode: JournalManagedReplacementMode
    let milestone: JournalManagedReplacementMilestone
    let authority: JournalManagedReplacementAuthority
    let retirementDisposition: JournalManagedRetirementDisposition
    let highWaterState: JournalManagedAuthorityHighWaterState
    let activeWriterCount: Int
    let services: JournalManagedReplacementServiceState
    let paths: [JournalManagedReplacementPathDiagnostic]

    var description: String {
        "JournalManagedReplacementDiagnostics(redacted)"
    }

    var debugDescription: String { description }
}

struct JournalManagedReplacementCompositionReport: Equatable, Sendable {
    let authority: JournalManagedReplacementAuthority
    let decisions: [JournalManagedReplacementPathDecision]
    let highWaterStateAfter: JournalManagedAuthorityHighWaterState
    let activeWriterCountAfter: Int
    let services: JournalManagedReplacementServiceState
    let localSQLiteEditingEnabled: Bool
    let managedExportEnabled: Bool
    let diagnostics: JournalManagedReplacementDiagnostics

    func decision(
        for path: JournalManagedReplacementPath
    ) -> JournalManagedReplacementPathDecision? {
        decisions.first { $0.path == path }
    }
}

/// Pure Phase 11 policy. It selects no concrete application dependency and
/// performs no retirement, deletion, authority transition, or external work.
struct JournalManagedReplacementCompositionPolicy: Sendable {
    func evaluate(
        _ input: JournalManagedReplacementCompositionInput
    ) -> JournalManagedReplacementCompositionReport {
        let managedAuthorityIsCommitted =
            input.mode == .managed
            && input.authorityHighWaterState == .managedCommitted
        let authority: JournalManagedReplacementAuthority =
            managedAuthorityIsCommitted
                ? .managedSQLite
                : .fileJournalRepository
        let receiptsByPath = Dictionary(
            grouping: input.replacementReceipts,
            by: \.path
        )
        let decisions = JournalManagedReplacementPath.allCases.map { path in
            decide(
                path: path,
                input: input,
                receipts: receiptsByPath[path] ?? []
            )
        }
        let pathDiagnostics = decisions.map { decision in
            JournalManagedReplacementPathDiagnostic(
                path: decision.path,
                disposition: decision.disposition,
                replacementEnabled: decision.replacementEnabled,
                compatibilityPathEnabled:
                    decision.compatibilityPathEnabled,
                receiptCount: receiptsByPath[decision.path]?.count ?? 0
            )
        }
        let diagnostics = JournalManagedReplacementDiagnostics(
            mode: input.mode,
            milestone: input.milestone,
            authority: authority,
            retirementDisposition: input.retirementDecision.disposition,
            highWaterState: input.authorityHighWaterState,
            activeWriterCount: input.activeWriterCount,
            services: input.services,
            paths: pathDiagnostics
        )
        return JournalManagedReplacementCompositionReport(
            authority: authority,
            decisions: decisions,
            highWaterStateAfter: input.authorityHighWaterState,
            activeWriterCountAfter: input.activeWriterCount,
            services: input.services,
            localSQLiteEditingEnabled: managedAuthorityIsCommitted,
            managedExportEnabled: managedAuthorityIsCommitted,
            diagnostics: diagnostics
        )
    }

    private func decide(
        path: JournalManagedReplacementPath,
        input: JournalManagedReplacementCompositionInput,
        receipts: [JournalManagedReplacementReceipt]
    ) -> JournalManagedReplacementPathDecision {
        guard input.mode == .managed else {
            return decision(
                path,
                .retainedFileRepository,
                replacementEnabled: false,
                compatibilityPathEnabled: true,
                compatibilityAccess: .nonAuthoritative
            )
        }

        if input.rollbackRequest?.paths.contains(path) == true {
            return rollbackDecision(path: path, input: input)
        }

        guard input.milestone == .postHour72GuardedInternal else {
            return decision(
                path,
                .retainedHour72Default,
                replacementEnabled: false,
                compatibilityPathEnabled: true,
                compatibilityAccess: .nonAuthoritative
            )
        }
        guard input.authorityHighWaterState == .managedCommitted,
              input.activeWriterCount == 1 else {
            return decision(
                path,
                .deniedAuthorityMismatch,
                replacementEnabled: false,
                compatibilityPathEnabled: true,
                compatibilityAccess: .nonAuthoritative
            )
        }
        guard input.retirementDecision.disposition
                == .eligibleForGuardedInternalEnablement,
              retirementIsEnabled(
                  path.retirementSwitch,
                  in: input.retirementDecision.switches
              ) else {
            return decision(
                path,
                .deniedRetirementIneligible,
                replacementEnabled: false,
                compatibilityPathEnabled: true,
                compatibilityAccess: .nonAuthoritative
            )
        }
        guard receipts.count == 1,
              receiptIsExact(
                  receipts[0],
                  for: path,
                  expectedBinding: input.retirementEvidenceBinding,
                  verificationContext:
                    input.receiptVerificationContext,
                  authorityHighWaterState:
                    input.authorityHighWaterState
              ) else {
            return decision(
                path,
                .deniedEvidenceMismatch,
                replacementEnabled: false,
                compatibilityPathEnabled: true,
                compatibilityAccess: .nonAuthoritative
            )
        }
        return decision(
            path,
            .replacementSelected,
            replacementEnabled: true,
            compatibilityPathEnabled: false,
            compatibilityAccess: .disabled
        )
    }

    private func rollbackDecision(
        path: JournalManagedReplacementPath,
        input: JournalManagedReplacementCompositionInput
    ) -> JournalManagedReplacementPathDecision {
        guard let request = input.rollbackRequest else {
            return decision(
                path,
                .deniedAuthorityMismatch,
                replacementEnabled: false,
                compatibilityPathEnabled: false,
                compatibilityAccess: .disabled
            )
        }
        guard input.authorityHighWaterState == .managedCommitted else {
            return decision(
                path,
                .deniedAuthorityMismatch,
                replacementEnabled: false,
                compatibilityPathEnabled: false,
                compatibilityAccess: .disabled
            )
        }
        guard request.proposedHighWaterState
                == input.authorityHighWaterState else {
            return decision(
                path,
                .deniedRollbackWouldLowerHighWater,
                replacementEnabled: false,
                compatibilityPathEnabled: false,
                compatibilityAccess: .disabled
            )
        }
        guard input.activeWriterCount == 1,
              request.requestedCompatibilityAccess == .readOnly else {
            return decision(
                path,
                .deniedRollbackWouldCreateSecondWriter,
                replacementEnabled: false,
                compatibilityPathEnabled: false,
                compatibilityAccess: .disabled
            )
        }
        return decision(
            path,
            .rollbackCompatibilityRestarted,
            replacementEnabled: false,
            compatibilityPathEnabled: true,
            compatibilityAccess: .readOnly
        )
    }

    private func receiptIsExact(
        _ receipt: JournalManagedReplacementReceipt,
        for path: JournalManagedReplacementPath,
        expectedBinding: JournalManagedRetirementEvidenceBinding,
        verificationContext:
            JournalManagedReplacementVerificationContext?,
        authorityHighWaterState: JournalManagedAuthorityHighWaterState
    ) -> Bool {
        guard let verificationContext else { return false }
        return receipt.path == path
            && receipt.binding == expectedBinding
            && verificationContext.highWaterState
                == authorityHighWaterState
            && JournalManagedReplacementReceiptVerifier.contextIsValid(
                verificationContext,
                binding: expectedBinding
            )
            && JournalManagedReplacementReceiptVerifier.claimIsExact(receipt)
            && receipt.isVerified(for: verificationContext)
    }

    private func retirementIsEnabled(
        _ retirementSwitch: JournalManagedRetirementSwitch,
        in snapshot: JournalManagedRetirementSwitchSnapshot
    ) -> Bool {
        switch retirementSwitch {
        case .searchCache:
            snapshot.searchCacheRetirementEnabled
        case .startupSnapshot:
            snapshot.startupSnapshotRetirementEnabled
        case .timelineCatalog:
            snapshot.timelineCatalogRetirementEnabled
        case .iCloudEntryHydrationCoordinator:
            snapshot.iCloudEntryHydrationCoordinatorRetirementEnabled
        case .firstInstallDraftCloudStore:
            snapshot.firstInstallDraftCloudStoreRetirementEnabled
        }
    }

    private func decision(
        _ path: JournalManagedReplacementPath,
        _ disposition: JournalManagedReplacementDisposition,
        replacementEnabled: Bool,
        compatibilityPathEnabled: Bool,
        compatibilityAccess: JournalManagedReplacementCompatibilityAccess
    ) -> JournalManagedReplacementPathDecision {
        JournalManagedReplacementPathDecision(
            path: path,
            disposition: disposition,
            replacementEnabled: replacementEnabled,
            compatibilityPathEnabled: compatibilityPathEnabled,
            compatibilityCodeRetained: true,
            compatibilityAccess: compatibilityAccess,
            actualRetirementPerformed: false
        )
    }
}
