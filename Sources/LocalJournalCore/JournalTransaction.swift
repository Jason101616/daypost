import CryptoKit
import Darwin
import Foundation

public struct JournalFileMutation: Sendable {
    public var relativePath: String
    public var newData: Data?

    public init(relativePath: String, newData: Data?) {
        self.relativePath = relativePath
        self.newData = newData
    }
}

/// Stable identity of the caller's logical command. Use `.payload` with a
/// canonical encoding of the typed command, or `.digest` when that digest was
/// already computed by the command layer. When omitted, the transaction's
/// mutation digest remains the semantic identity for source compatibility.
public enum JournalSemanticCommand: Sendable {
    case payload(Data)
    case digest(String)
}

public enum JournalTransactionExecutionOutcome: Equatable, Sendable {
    case applied
    case recoveredAndApplied
    case alreadyApplied
}

/// Result of reconciling a caller retry before rebuilding or revalidating its
/// current mutation bytes. Semantic conflict is a status rather than a throw;
/// malformed or unsafe persisted state still throws and remains untouched.
public enum JournalOperationReconciliationOutcome: Equatable, Sendable {
    case alreadyApplied
    case recoveredAndApplied
    /// Staging for this exact semantic command was proven to have no durable
    /// commit decision and was safely discarded. A command retry may proceed;
    /// a status-only query reports a terminal not-applied result.
    case discardedUncommitted
    case unknown
    case conflict
}

public enum JournalTransactionFailureMode: Sendable {
    /// Before the durable commit decision, remove this invocation's staging
    /// directory. After the decision, preserve it for roll-forward recovery.
    case cleanupBeforeDecision
    /// Model process termination: preserve every artifact exactly as it exists
    /// when an injected/filesystem error is raised.
    case simulatedCrash
}

public enum JournalTransactionWriteRole: Hashable, Sendable {
    case oldPayload(relativePath: String)
    case newPayload(relativePath: String)
    case manifest
    case commitPreparation
    case canonicalTemporary(relativePath: String)
    case receipt
}

public enum JournalTransactionFaultPoint: Hashable, Sendable {
    case beforeDirectoryCreate(path: String)
    case beforeWrite(role: JournalTransactionWriteRole, path: String)
    case beforeFileSync(path: String)
    case beforeDirectorySync(path: String)
    case beforeCommitDecision(operationID: UUID)
    case beforeCanonicalReplace(relativePath: String)
    case beforeCanonicalDelete(relativePath: String)
    case beforeReceiptInstall(operationID: UUID)
    case beforeCleanup(operationID: UUID)
}

public typealias JournalTransactionFaultInjector = @Sendable (JournalTransactionFaultPoint) throws -> Void

public enum JournalTransactionRecoveryOutcome: Equatable, Sendable {
    case discardedUncommitted
    case rolledForward
    case alreadyAppliedAndCleaned
    case blocked(reason: String)
}

public struct JournalTransactionRecoveryRecord: Equatable, Sendable {
    public var transactionDirectoryName: String
    public var operationID: UUID?
    public var outcome: JournalTransactionRecoveryOutcome

    public init(
        transactionDirectoryName: String,
        operationID: UUID?,
        outcome: JournalTransactionRecoveryOutcome
    ) {
        self.transactionDirectoryName = transactionDirectoryName
        self.operationID = operationID
        self.outcome = outcome
    }
}

public enum JournalTransactionError: Error, LocalizedError, Sendable {
    case emptyCommand
    case invalidRelativePath(String)
    case reservedRelativePath(String)
    case duplicateRelativePath(String)
    case unsafeItem(path: String, itemType: JournalFileSystemItemType)
    case operationIDConflict(operationID: UUID, existingDigest: String, requestedDigest: String)
    case malformedArtifact(path: String, reason: String)
    case payloadDigestMismatch(path: String)
    case canonicalStateMismatch(relativePath: String, expected: String, actual: String)
    case rootUnavailable(path: String)
    case rootIdentityChanged(path: String)
    case invalidRecoveryConfiguration(String)
    case invalidSemanticCommandDigest(String)
    /// Another durable operation still owns the root recovery barrier. This
    /// case is intentionally content-free so repository/app callers can fail
    /// closed without exposing app-local artifact names or canonical paths.
    case pendingRecoveryBarrier
    /// The transaction reached a point where this invocation cannot prove
    /// that no durable commit decision exists. Callers must preserve the
    /// operation identity and reconcile; treating this as terminal could allow
    /// a later roll-forward after the UI has reported failure.
    case operationOutcomePending
    case recoveryBlocked(operationID: UUID, reason: String)
    case cleanupFailed(operationID: UUID, original: String, cleanup: String)

    public var errorDescription: String? {
        switch self {
        case .emptyCommand:
            return "A journal transaction must contain at least one file mutation."
        case .invalidRelativePath(let path):
            return "Invalid canonical journal relative path: \(path)"
        case .reservedRelativePath(let path):
            return "Journal transaction commands cannot modify the reserved path: \(path)"
        case .duplicateRelativePath(let path):
            return "Journal transaction contains the same canonical path twice: \(path)"
        case let .unsafeItem(path, itemType):
            return "Refusing transaction access to non-regular item at \(path): \(itemType.rawValue)"
        case let .operationIDConflict(operationID, existingDigest, requestedDigest):
            return "Operation \(operationID.uuidString) already exists with digest \(existingDigest), not \(requestedDigest)."
        case let .malformedArtifact(path, reason):
            return "Malformed transaction artifact at \(path): \(reason)"
        case .payloadDigestMismatch(let path):
            return "Transaction payload digest does not match at \(path)."
        case let .canonicalStateMismatch(relativePath, expected, actual):
            return "Canonical file \(relativePath) is \(actual); recovery requires \(expected)."
        case .rootUnavailable(let path):
            return "Journal root must already be an accessible directory: \(path)"
        case .rootIdentityChanged(let path):
            return "Journal root identity changed after transaction engine initialization: \(path)"
        case .invalidRecoveryConfiguration(let reason):
            return "Invalid repository recovery configuration: \(reason)"
        case .invalidSemanticCommandDigest(let value):
            return "Semantic command digest is not a SHA-256 digest: \(value)"
        case .pendingRecoveryBarrier:
            return "Journal recovery must complete before another operation can begin."
        case .operationOutcomePending:
            return "The journal operation outcome is pending durable reconciliation."
        case let .recoveryBlocked(operationID, reason):
            return "Recovery for \(operationID.uuidString) is blocked: \(reason)"
        case let .cleanupFailed(operationID, original, cleanup):
            return "Transaction \(operationID.uuidString) failed (\(original)) and staging cleanup also failed (\(cleanup))."
        }
    }
}

/// Routes canonical journal work and private recovery work to separately
/// anchored filesystems. Cross-root renames and paths outside both anchors fail
/// closed. This preserves the transaction algorithm's single filesystem seam
/// without permitting recovery artifacts to fall back into the journal root.
private struct JournalTransactionRoutingFileSystem: JournalFileSystem, Sendable {
    private enum Domain {
        case canonical
        case recovery
    }

    let canonicalRootURL: URL
    let recoveryRootURL: URL
    let canonical: any JournalFileSystem
    let recovery: any JournalFileSystem

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try fileSystem(for: domain(of: url)).itemType(at: url)
    }

    func createDirectory(at url: URL) throws {
        try fileSystem(for: domain(of: url)).createDirectory(at: url)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try fileSystem(for: domain(of: url)).contentsOfDirectory(at: url)
    }

    func readRegularFile(at url: URL) throws -> Data {
        try fileSystem(for: domain(of: url)).readRegularFile(at: url)
    }

    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try fileSystem(for: domain(of: url)).writeNewRegularFile(data, to: url)
    }

    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        let sourceDomain = try domain(of: sourceURL)
        let destinationDomain = try domain(of: destinationURL)
        guard sameDomain(sourceDomain, destinationDomain) else {
            throw JournalFileSystemError.pathEscapesRoot(
                root: redactedRootName(sourceDomain),
                path: "cross-root rename"
            )
        }
        try fileSystem(for: sourceDomain).moveReplacingRegularFile(
            at: sourceURL,
            to: destinationURL
        )
    }

    func removeRegularFile(at url: URL) throws {
        try fileSystem(for: domain(of: url)).removeRegularFile(at: url)
    }

    func removeEmptyDirectory(at url: URL) throws {
        try fileSystem(for: domain(of: url)).removeEmptyDirectory(at: url)
    }

    func synchronizeRegularFile(at url: URL) throws {
        try fileSystem(for: domain(of: url)).synchronizeRegularFile(at: url)
    }

    func synchronizeDirectory(at url: URL) throws {
        try fileSystem(for: domain(of: url)).synchronizeDirectory(at: url)
    }

    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        guard let domain = try? domain(of: url) else { return nil }
        return fileSystem(for: domain).volumeSupportsCaseSensitiveNames(at: url)
    }

    private func domain(of url: URL) throws -> Domain {
        let standardized = url.standardizedFileURL
        let inCanonical = Self.contains(standardized, root: canonicalRootURL)
        let inRecovery = Self.contains(standardized, root: recoveryRootURL)
        switch (inCanonical, inRecovery) {
        case (true, false): return .canonical
        case (false, true): return .recovery
        default:
            throw JournalFileSystemError.pathEscapesRoot(
                root: "journal-or-recovery",
                path: "unroutable repository path"
            )
        }
    }

    private func fileSystem(for domain: Domain) -> any JournalFileSystem {
        switch domain {
        case .canonical: return canonical
        case .recovery: return recovery
        }
    }

    private func sameDomain(_ left: Domain, _ right: Domain) -> Bool {
        switch (left, right) {
        case (.canonical, .canonical), (.recovery, .recovery): return true
        default: return false
        }
    }

    private func redactedRootName(_ domain: Domain) -> String {
        switch domain {
        case .canonical: return "journal"
        case .recovery: return "recovery"
        }
    }

    static func contains(_ url: URL, root: URL) -> Bool {
        if url.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix)
    }
}

/// Durable multi-file transaction staging for journal repositories.
///
/// The engine owns only `transactions` and `receipts` below an explicitly
/// supplied app-local recovery root. The journal root contains canonical user
/// data and same-directory canonical temporary files only. The engine makes the
/// commit decision durable before canonical changes, then installs only
/// verified staged payloads. A committed partial install is always rolled
/// forward; it is never rolled back.
final class JournalTransactionEngine: @unchecked Sendable {
    private struct NormalizedMutation {
        var relativePath: String
        var newData: Data?
        var newDigest: String?
    }

    private struct PayloadDescriptor: Codable, Equatable {
        var stagedRelativePath: String
        var digest: String
        var byteCount: Int
    }

    private struct ManifestEntry: Codable, Equatable {
        var relativePath: String
        var oldPayload: PayloadDescriptor?
        var newPayload: PayloadDescriptor?
    }

    private struct Manifest: Codable, Equatable {
        var schemaVersion: Int
        var operationID: UUID
        var semanticCommandDigest: String
        var mutationDigest: String
        var entries: [ManifestEntry]
    }

    private struct CommitDecision: Codable, Equatable {
        var schemaVersion: Int
        var operationID: UUID
        var semanticCommandDigest: String
        var mutationDigest: String
        var manifestDigest: String
    }

    private struct Receipt: Codable, Equatable {
        var schemaVersion: Int
        var operationID: UUID
        var semanticCommandDigest: String
        var mutationDigest: String
        var manifestDigest: String
    }

    private struct CommandDigestEntry: Codable {
        var relativePath: String
        var newDigest: String?
        var newByteCount: Int?
    }

    private struct CommandDigestEnvelope: Codable {
        var schemaVersion: Int
        var entries: [CommandDigestEntry]
    }

    private struct VerifiedManifest {
        var manifest: Manifest
        var manifestDigest: String
        var newDataByPath: [String: Data]
    }

    private enum PayloadVerificationMode: Equatable {
        case allPayloads
        case newPayloadsOnly
        case descriptorsOnly

        var verifiesOldPayloads: Bool { self == .allPayloads }
        var verifiesNewPayloads: Bool { self != .descriptorsOnly }
    }

    private struct RootIdentity: Equatable {
        var volumeDevice: UInt64
        var inode: UInt64

        init(_ information: stat) {
            self.volumeDevice = UInt64(bitPattern: Int64(information.st_dev))
            self.inode = UInt64(information.st_ino)
        }
    }

    private enum ObservedCanonicalState: Equatable {
        case missing
        case regular(digest: String, byteCount: Int)

        var description: String {
            switch self {
            case .missing:
                return "missing"
            case let .regular(digest, byteCount):
                return "regular(sha256=\(digest), bytes=\(byteCount))"
            }
        }
    }

    private struct InternalRecoveryResult {
        var outcome: JournalTransactionRecoveryOutcome
        var semanticCommandDigest: String?
    }

    private struct PendingTransactionCandidate {
        enum State {
            case uncommitted
            case committed
            case blocked(reason: String)
        }

        var transactionURL: URL
        var directoryName: String
        var operationID: UUID?
        var state: State
    }

    let rootURL: URL
    let recoveryRootURL: URL
    private let fileSystem: any JournalFileSystem
    private let committedMutationPublisher:
        any JournalCommittedMutationPublishing
    private let faultInjector: JournalTransactionFaultInjector?
    private let lock = NSRecursiveLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let initialRootIdentity: RootIdentity?
    private let initialRecoveryRootIdentity: RootIdentity?
    private let configurationError: JournalTransactionError?

    init(
        rootURL: URL,
        recoveryRootURL: URL,
        canonicalFileSystem: any JournalFileSystem = POSIXJournalFileSystem(),
        recoveryFileSystem: any JournalFileSystem = POSIXJournalFileSystem(),
        committedMutationPublisher:
            any JournalCommittedMutationPublishing =
                NoOpJournalCommittedMutationPublisher(),
        faultInjector: JournalTransactionFaultInjector? = nil
    ) {
        let canonicalRoot = rootURL.standardizedFileURL
        let recoveryRoot = recoveryRootURL.standardizedFileURL
        self.rootURL = canonicalRoot
        self.recoveryRootURL = recoveryRoot
        self.fileSystem = JournalTransactionRoutingFileSystem(
            canonicalRootURL: canonicalRoot,
            recoveryRootURL: recoveryRoot,
            canonical: canonicalFileSystem,
            recovery: recoveryFileSystem
        )
        self.committedMutationPublisher = committedMutationPublisher
        self.faultInjector = faultInjector
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.initialRootIdentity = Self.rootIdentity(at: canonicalRoot)
        self.initialRecoveryRootIdentity = Self.rootIdentity(at: recoveryRoot)
        if !canonicalRoot.isFileURL || !recoveryRoot.isFileURL {
            self.configurationError = .invalidRecoveryConfiguration(
                "journal and recovery roots must be file URLs"
            )
        } else if JournalTransactionRoutingFileSystem.contains(
            canonicalRoot,
            root: recoveryRoot
        ) || JournalTransactionRoutingFileSystem.contains(
            recoveryRoot,
            root: canonicalRoot
        ) {
            self.configurationError = .invalidRecoveryConfiguration(
                "journal and recovery roots must be disjoint"
            )
        } else {
            self.configurationError = nil
        }
        self.encoder.outputFormatting = [.sortedKeys]
    }

    @discardableResult
    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand? = nil,
        failureMode: JournalTransactionFailureMode = .cleanupBeforeDecision
    ) throws -> JournalTransactionExecutionOutcome {
        let byteCount = mutations.reduce(into: 0) { total, mutation in
            total += mutation.newData?.count ?? 0
        }
        let signpostID = JournalPerformanceTelemetry.signposter.makeSignpostID()
        let interval = JournalPerformanceTelemetry.signposter.beginInterval(
            "JournalMutation",
            id: signpostID,
            "files=\(mutations.count) bytes=\(byteCount)"
        )
        let started = ContinuousClock.now
        defer {
            JournalPerformanceTelemetry.signposter.endInterval(
                "JournalMutation",
                interval,
                "files=\(mutations.count) bytes=\(byteCount)"
            )
            JournalPerformanceTelemetry.logger.debug(
                "journal_mutation files=\(mutations.count, privacy: .public) bytes=\(byteCount, privacy: .public) latency_ms=\(JournalPerformanceTelemetry.milliseconds(from: started), privacy: .public)"
            )
        }
        return try lock.withLock {
            #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
            var auditTimingCheckpoint = DispatchTime.now().uptimeNanoseconds
            func auditStage(_ stage: String) {
                let now = DispatchTime.now().uptimeNanoseconds
                let milliseconds = Double(now - auditTimingCheckpoint)
                    / 1_000_000
                auditTimingCheckpoint = now
                let line = String(
                    format: "LOCALJOURNAL_V4_TRANSACTION_STAGE %@ %.3fms\n",
                    stage,
                    milliseconds
                )
                FileHandle.standardError.write(Data(line.utf8))
            }
            #endif
            try ensureInfrastructure()
            #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
            auditStage("infrastructure")
            #endif
            // `execute` receives mutation bytes that were already built from a
            // caller-observed snapshot. It must never recover some *other*
            // operation here and then install those now-stale bytes. The writer
            // owns recovery-before-snapshot; this independent engine barrier is
            // defense in depth for direct callers and injected compositions.
            try refuseExecutionWhileAnotherTransactionIsPending(
                operationID: operationID
            )
            let normalized = try normalizeMutations(mutations)
            let requestedMutationDigest = try mutationDigest(for: normalized)
            let requestedSemanticDigest = try semanticCommandDigest(
                semanticCommand,
                fallbackMutationDigest: requestedMutationDigest
            )
            let transactionURL = transactionDirectoryURL(operationID: operationID)

            if let receipt = try loadReceipt(operationID: operationID) {
                guard receipt.semanticCommandDigest == requestedSemanticDigest else {
                    throw JournalTransactionError.operationIDConflict(
                        operationID: operationID,
                        existingDigest: receipt.semanticCommandDigest,
                        requestedDigest: requestedSemanticDigest
                    )
                }
                if try fileSystem.itemType(at: transactionURL) == .missing {
                    return .alreadyApplied
                }
                let recovered = try recoverTransaction(
                    at: transactionURL,
                    operationID: operationID,
                    expectedSemanticCommandDigest: requestedSemanticDigest
                )
                switch recovered.outcome {
                case .rolledForward, .alreadyAppliedAndCleaned:
                    return .recoveredAndApplied
                case .discardedUncommitted:
                    throw JournalTransactionError.malformedArtifact(
                        path: relativeDisplayPath(transactionURL),
                        reason: "receipt existed for an uncommitted transaction"
                    )
                case .blocked(let reason):
                    throw JournalTransactionError.recoveryBlocked(
                        operationID: operationID,
                        reason: reason
                    )
                }
            }

            if try fileSystem.itemType(at: transactionURL) != .missing {
                let recovered = try recoverTransaction(
                    at: transactionURL,
                    operationID: operationID,
                    expectedSemanticCommandDigest: requestedSemanticDigest
                )
                switch recovered.outcome {
                case .rolledForward, .alreadyAppliedAndCleaned:
                    return .recoveredAndApplied
                case .discardedUncommitted:
                    break
                case .blocked(let reason):
                    throw JournalTransactionError.recoveryBlocked(
                        operationID: operationID,
                        reason: reason
                    )
                }
            }

            var didCreateTransactionDirectory = false
            do {
                try createTransactionDirectories(operationID: operationID)
                didCreateTransactionDirectory = true
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("transaction-directories")
                #endif
                let manifest = try stageManifest(
                    operationID: operationID,
                    semanticCommandDigest: requestedSemanticDigest,
                    mutationDigest: requestedMutationDigest,
                    mutations: normalized
                )
                let verified = try loadVerifiedManifest(
                    transactionURL: transactionURL,
                    expectedOperationID: operationID,
                    payloadVerification: .allPayloads
                )
                guard verified.manifest == manifest else {
                    throw JournalTransactionError.malformedArtifact(
                        path: relativeDisplayPath(manifestURL(transactionURL: transactionURL)),
                        reason: "staged manifest changed before commit"
                    )
                }
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("stage-and-verify-manifest")
                #endif
                try makeCommitDecision(verified: verified, transactionURL: transactionURL)
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("commit-decision")
                #endif
                try installCommittedManifest(verified, transactionURL: transactionURL)
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("canonical-install")
                #endif
                try publishCommittedManifest(
                    verified,
                    operationID: operationID
                )
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("file-provider-publication")
                #endif
                try writeReceipt(for: verified)
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("receipt")
                #endif
                try cleanupTransaction(at: transactionURL, operationID: operationID)
                #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
                auditStage("cleanup")
                #endif
                return .applied
            } catch {
                guard failureMode == .cleanupBeforeDecision, didCreateTransactionDirectory else {
                    throw error
                }

                // Once staging exists, an arbitrary execution failure does not
                // establish whether the final commit rename became durable.
                // Only an observed missing final commit proves that this
                // invocation cannot roll forward later. Any inspection error,
                // committed artifact, or unsafe artifact is therefore pending.
                let commitType: JournalFileSystemItemType
                do {
                    commitType = try fileSystem.itemType(
                        at: commitURL(transactionURL: transactionURL)
                    )
                } catch {
                    throw JournalTransactionError.operationOutcomePending
                }
                guard commitType == .missing else {
                    throw JournalTransactionError.operationOutcomePending
                }

                // Cleanup can fail after removing the transaction's commit
                // file. A durable receipt then remains the proof of the same
                // decision, so absence must be established for both artifacts.
                let receiptType: JournalFileSystemItemType
                do {
                    receiptType = try fileSystem.itemType(
                        at: receiptURL(operationID: operationID)
                    )
                } catch {
                    throw JournalTransactionError.operationOutcomePending
                }
                guard receiptType == .missing else {
                    throw JournalTransactionError.operationOutcomePending
                }
                do {
                    try cleanupTransaction(at: transactionURL, operationID: operationID)
                } catch let cleanupError {
                    throw JournalTransactionError.cleanupFailed(
                        operationID: operationID,
                        original: String(describing: error),
                        cleanup: String(describing: cleanupError)
                    )
                }
                throw error
            }
        }
    }

    func recoverPendingTransactions() throws -> [JournalTransactionRecoveryRecord] {
        try lock.withLock {
            try ensureInfrastructure()
            return try recoverPendingTransactionsLocked(
                deferringOperationID: nil
            )
        }
    }

    /// Composition-backed reads are allowed to finish one unambiguous durable
    /// decision before observing canonical bytes. A blocked or multi-commit WAL
    /// leaves every committed canonical state untouched and fails the read.
    func prepareForRead() throws {
        try lock.withLock {
            try ensureInfrastructure()
            let records = try recoverPendingTransactionsLocked(
                deferringOperationID: nil
            )
            guard !records.contains(where: Self.isBlockedRecoveryRecord) else {
                throw JournalTransactionError.pendingRecoveryBarrier
            }
        }
    }

    /// Runs under canonical coordination and the repository flock, before the
    /// writer snapshots CAS state. Staging for this same ID is deliberately
    /// deferred to semantic reconciliation so status can distinguish a proven
    /// uncommitted discard from an operation never observed by the engine. Safe
    /// staging for other IDs is discarded, and one other commit rolls forward.
    func prepareForMutation(operationID: UUID) throws {
        try lock.withLock {
            try ensureInfrastructure()
            let records = try recoverPendingTransactionsLocked(
                deferringOperationID: operationID
            )
            let blocked = records.filter(Self.isBlockedRecoveryRecord)
            if blocked.contains(where: { $0.operationID == operationID }) {
                // The caller is reconciling this exact logical operation, but
                // its staging cannot currently be classified. It may already
                // have a durable decision, so a terminal mutation result would
                // permit a later ghost roll-forward.
                throw JournalTransactionError.operationOutcomePending
            }
            guard blocked.isEmpty else {
                throw JournalTransactionError.pendingRecoveryBarrier
            }
        }
    }

    /// Recovery is intentionally two-phase. First discard every transaction
    /// that provably has no durable commit decision. Only after that cleanup
    /// succeeds do we consider rolling forward a commit. More than one committed
    /// directory has no trustworthy chronological order (operation UUIDs are
    /// random), so none of them may change canonical bytes.
    private func recoverPendingTransactionsLocked(
        deferringOperationID: UUID?
    ) throws -> [JournalTransactionRecoveryRecord] {
        let candidates = try pendingTransactionCandidates()
        var records: [JournalTransactionRecoveryRecord] = []
        var committed: [PendingTransactionCandidate] = []

        for candidate in candidates {
            switch candidate.state {
            case .uncommitted:
                if candidate.operationID != deferringOperationID {
                    records.append(recover(candidate))
                }
            case .committed:
                committed.append(candidate)
            case .blocked(let reason):
                records.append(
                    JournalTransactionRecoveryRecord(
                        transactionDirectoryName: candidate.directoryName,
                        operationID: candidate.operationID,
                        outcome: .blocked(reason: reason)
                    )
                )
            }
        }

        // Cleanup failures and malformed artifacts are a root-wide barrier. Do
        // not roll forward even one otherwise valid commit beside them: the
        // blocked artifact may describe overlapping canonical paths.
        if records.contains(where: Self.isBlockedRecoveryRecord) {
            records.append(contentsOf: committed.map {
                blockedRecord(
                    for: $0,
                    reason: "another transaction prevents ordered recovery"
                )
            })
            return records.sorted(by: Self.recoveryRecordSort)
        }

        guard committed.count <= 1 else {
            records.append(contentsOf: committed.map {
                blockedRecord(
                    for: $0,
                    reason: "multiple committed transactions have no durable order"
                )
            })
            return records.sorted(by: Self.recoveryRecordSort)
        }

        if let candidate = committed.first,
           candidate.operationID != deferringOperationID {
            records.append(recover(candidate))
        }
        return records.sorted(by: Self.recoveryRecordSort)
    }

    private func pendingTransactionCandidates() throws -> [PendingTransactionCandidate] {
        try fileSystem.contentsOfDirectory(at: transactionsRootURL())
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { transactionURL in
                let name = transactionURL.lastPathComponent
                let operationID = UUID(uuidString: name)
                guard operationID != nil else {
                    return PendingTransactionCandidate(
                        transactionURL: transactionURL,
                        directoryName: name,
                        operationID: nil,
                        state: .blocked(
                            reason: "transaction directory identity is invalid"
                        )
                    )
                }

                do {
                    guard try fileSystem.itemType(at: transactionURL) == .directory else {
                        return PendingTransactionCandidate(
                            transactionURL: transactionURL,
                            directoryName: name,
                            operationID: operationID,
                            state: .blocked(
                                reason: "transaction artifact is not a directory"
                            )
                        )
                    }
                    switch try fileSystem.itemType(
                        at: commitURL(transactionURL: transactionURL)
                    ) {
                    case .missing:
                        return PendingTransactionCandidate(
                            transactionURL: transactionURL,
                            directoryName: name,
                            operationID: operationID,
                            state: .uncommitted
                        )
                    case .regularFile:
                        return PendingTransactionCandidate(
                            transactionURL: transactionURL,
                            directoryName: name,
                            operationID: operationID,
                            state: .committed
                        )
                    case let type:
                        return PendingTransactionCandidate(
                            transactionURL: transactionURL,
                            directoryName: name,
                            operationID: operationID,
                            state: .blocked(
                                reason: "commit decision is not a regular file (\(type.rawValue))"
                            )
                        )
                    }
                } catch {
                    return PendingTransactionCandidate(
                        transactionURL: transactionURL,
                        directoryName: name,
                        operationID: operationID,
                        state: .blocked(reason: "transaction inspection failed")
                    )
                }
            }
    }

    private func recover(
        _ candidate: PendingTransactionCandidate
    ) -> JournalTransactionRecoveryRecord {
        guard let operationID = candidate.operationID else {
            return blockedRecord(
                for: candidate,
                reason: "transaction directory identity is invalid"
            )
        }
        do {
            let result = try recoverTransaction(
                at: candidate.transactionURL,
                operationID: operationID,
                expectedSemanticCommandDigest: nil
            )
            return JournalTransactionRecoveryRecord(
                transactionDirectoryName: candidate.directoryName,
                operationID: operationID,
                outcome: result.outcome
            )
        } catch {
            return blockedRecord(
                for: candidate,
                reason: String(describing: error)
            )
        }
    }

    private func blockedRecord(
        for candidate: PendingTransactionCandidate,
        reason: String
    ) -> JournalTransactionRecoveryRecord {
        JournalTransactionRecoveryRecord(
            transactionDirectoryName: candidate.directoryName,
            operationID: candidate.operationID,
            outcome: .blocked(reason: reason)
        )
    }

    private static func isBlockedRecoveryRecord(
        _ record: JournalTransactionRecoveryRecord
    ) -> Bool {
        if case .blocked = record.outcome { return true }
        return false
    }

    private static func recoveryRecordSort(
        _ lhs: JournalTransactionRecoveryRecord,
        _ rhs: JournalTransactionRecoveryRecord
    ) -> Bool {
        lhs.transactionDirectoryName < rhs.transactionDirectoryName
    }

    private func refuseExecutionWhileAnotherTransactionIsPending(
        operationID: UUID
    ) throws {
        let expectedDirectoryName = operationID.uuidString
        let pending = try fileSystem.contentsOfDirectory(at: transactionsRootURL())
        guard pending.allSatisfy({
            $0.lastPathComponent == expectedDirectoryName
        }) else {
            throw JournalTransactionError.pendingRecoveryBarrier
        }
    }

    /// Reconciles a retry using only its stable operation and semantic command
    /// identity. Call this before CAS/not-found validation: a prior invocation
    /// may already have changed the revision or deleted the entry even though
    /// its caller did not receive success.
    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        try lock.withLock {
            try ensureInfrastructure()
            try refuseExecutionWhileAnotherTransactionIsPending(
                operationID: operationID
            )
            let requestedSemanticDigest = try semanticCommandDigest(semanticCommand)
            let transactionURL = transactionDirectoryURL(operationID: operationID)

            do {
                if let receipt = try loadReceipt(operationID: operationID) {
                    guard receipt.semanticCommandDigest == requestedSemanticDigest else {
                        return .conflict
                    }
                    guard try fileSystem.itemType(at: transactionURL) != .missing else {
                        return .alreadyApplied
                    }
                    let recovered = try recoverTransaction(
                        at: transactionURL,
                        operationID: operationID,
                        expectedSemanticCommandDigest: requestedSemanticDigest
                    )
                    switch recovered.outcome {
                    case .rolledForward, .alreadyAppliedAndCleaned:
                        return .recoveredAndApplied
                    case .discardedUncommitted:
                        return .discardedUncommitted
                    case .blocked(let reason):
                        throw JournalTransactionError.recoveryBlocked(
                            operationID: operationID,
                            reason: reason
                        )
                    }
                }

                guard try fileSystem.itemType(at: transactionURL) != .missing else {
                    return .unknown
                }
                let recovered = try recoverTransaction(
                    at: transactionURL,
                    operationID: operationID,
                    expectedSemanticCommandDigest: requestedSemanticDigest
                )
                switch recovered.outcome {
                case .rolledForward, .alreadyAppliedAndCleaned:
                    return .recoveredAndApplied
                case .discardedUncommitted:
                    return .discardedUncommitted
                case .blocked(let reason):
                    throw JournalTransactionError.recoveryBlocked(
                        operationID: operationID,
                        reason: reason
                    )
                }
            } catch JournalTransactionError.operationIDConflict {
                return .conflict
            } catch JournalTransactionError.operationOutcomePending {
                throw JournalTransactionError.operationOutcomePending
            } catch {
                // Once semantic reconciliation starts, a storage/recovery
                // failure cannot prove the operation has no durable decision.
                // Collapse paths and underlying errors into the content-free
                // pending outcome so mutation retries never report terminal
                // failure before a later roll-forward.
                throw JournalTransactionError.operationOutcomePending
            }
        }
    }

    private func ensureInfrastructure() throws {
        if let configurationError { throw configurationError }
        let rootType = try fileSystem.itemType(at: rootURL)
        guard rootType == .directory else {
            if rootType == .missing {
                throw JournalTransactionError.rootUnavailable(path: rootURL.path)
            }
            throw JournalTransactionError.unsafeItem(path: rootURL.path, itemType: rootType)
        }
        guard let initialRootIdentity,
              let currentRootIdentity = Self.rootIdentity(at: rootURL)
        else {
            throw JournalTransactionError.rootUnavailable(path: rootURL.path)
        }
        guard currentRootIdentity == initialRootIdentity else {
            throw JournalTransactionError.rootIdentityChanged(path: rootURL.path)
        }

        let recoveryType = try fileSystem.itemType(at: recoveryRootURL)
        guard recoveryType == .directory else {
            if recoveryType == .missing {
                throw JournalTransactionError.rootUnavailable(path: "recovery")
            }
            throw JournalTransactionError.unsafeItem(
                path: "recovery",
                itemType: recoveryType
            )
        }
        guard let initialRecoveryRootIdentity,
              let currentRecoveryRootIdentity = Self.rootIdentity(at: recoveryRootURL)
        else {
            throw JournalTransactionError.rootUnavailable(path: "recovery")
        }
        guard currentRecoveryRootIdentity == initialRecoveryRootIdentity else {
            throw JournalTransactionError.rootIdentityChanged(path: "recovery")
        }

        try ensureDirectory(transactionsRootURL(), parent: recoveryRootURL)
        try ensureDirectory(receiptsRootURL(), parent: recoveryRootURL)
    }

    private func createTransactionDirectories(operationID: UUID) throws {
        let transactionURL = transactionDirectoryURL(operationID: operationID)
        guard try fileSystem.itemType(at: transactionURL) == .missing else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(transactionURL),
                reason: "transaction directory already exists"
            )
        }
        try ensureDirectory(transactionURL, parent: transactionsRootURL())
        try ensureDirectory(oldPayloadRootURL(transactionURL: transactionURL), parent: transactionURL)
        try ensureDirectory(newPayloadRootURL(transactionURL: transactionURL), parent: transactionURL)
    }

    private func stageManifest(
        operationID: UUID,
        semanticCommandDigest: String,
        mutationDigest: String,
        mutations: [NormalizedMutation]
    ) throws -> Manifest {
        let transactionURL = transactionDirectoryURL(operationID: operationID)
        var entries: [ManifestEntry] = []

        // Capture and validate every canonical old state before writing the
        // manifest or making a decision.
        for (index, mutation) in mutations.enumerated() {
            let canonical = try canonicalURL(
                for: mutation.relativePath,
                createMissingParents: false
            )
            let oldData: Data?
            switch canonical.itemType {
            case .missing:
                oldData = nil
            case .regularFile:
                oldData = try fileSystem.readRegularFile(at: canonical.url)
            default:
                throw JournalTransactionError.unsafeItem(
                    path: mutation.relativePath,
                    itemType: canonical.itemType
                )
            }

            let oldDescriptor = try oldData.map { data in
                try stagePayload(
                    data,
                    role: .oldPayload(relativePath: mutation.relativePath),
                    stagedRelativePath: "old/\(payloadFileName(index: index))",
                    transactionURL: transactionURL
                )
            }
            let newDescriptor = try mutation.newData.map { data in
                try stagePayload(
                    data,
                    role: .newPayload(relativePath: mutation.relativePath),
                    stagedRelativePath: "new/\(payloadFileName(index: index))",
                    transactionURL: transactionURL
                )
            }
            entries.append(
                ManifestEntry(
                    relativePath: mutation.relativePath,
                    oldPayload: oldDescriptor,
                    newPayload: newDescriptor
                )
            )
        }

        try syncDirectory(oldPayloadRootURL(transactionURL: transactionURL))
        try syncDirectory(newPayloadRootURL(transactionURL: transactionURL))

        let manifest = Manifest(
            schemaVersion: 2,
            operationID: operationID,
            semanticCommandDigest: semanticCommandDigest,
            mutationDigest: mutationDigest,
            entries: entries
        )
        let data = try encoder.encode(manifest)
        let url = manifestURL(transactionURL: transactionURL)
        try writeNewFile(data, to: url, role: .manifest)
        try syncDirectory(transactionURL)
        return manifest
    }

    private func stagePayload(
        _ data: Data,
        role: JournalTransactionWriteRole,
        stagedRelativePath: String,
        transactionURL: URL
    ) throws -> PayloadDescriptor {
        let url = transactionURL.appendingPathComponent(stagedRelativePath)
        try writeNewFile(data, to: url, role: role)
        return PayloadDescriptor(
            stagedRelativePath: stagedRelativePath,
            digest: Self.digest(data),
            byteCount: data.count
        )
    }

    private func makeCommitDecision(
        verified: VerifiedManifest,
        transactionURL: URL
    ) throws {
        let pendingURL = commitPreparationURL(transactionURL: transactionURL)
        let finalURL = commitURL(transactionURL: transactionURL)
        guard try fileSystem.itemType(at: pendingURL) == .missing,
              try fileSystem.itemType(at: finalURL) == .missing
        else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(transactionURL),
                reason: "commit decision artifact already exists"
            )
        }

        let decision = CommitDecision(
            schemaVersion: 2,
            operationID: verified.manifest.operationID,
            semanticCommandDigest: verified.manifest.semanticCommandDigest,
            mutationDigest: verified.manifest.mutationDigest,
            manifestDigest: verified.manifestDigest
        )
        try writeNewFile(
            try encoder.encode(decision),
            to: pendingURL,
            role: .commitPreparation
        )
        try inject(.beforeCommitDecision(operationID: verified.manifest.operationID))
        try fileSystem.moveReplacingRegularFile(at: pendingURL, to: finalURL)
        try syncDirectory(transactionURL)
    }

    private func recoverTransaction(
        at transactionURL: URL,
        operationID: UUID,
        expectedSemanticCommandDigest: String?
    ) throws -> InternalRecoveryResult {
        let transactionType = try fileSystem.itemType(at: transactionURL)
        guard transactionType == .directory else {
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(transactionURL),
                itemType: transactionType
            )
        }

        if let receipt = try loadReceipt(operationID: operationID) {
            if let expectedSemanticCommandDigest,
               receipt.semanticCommandDigest != expectedSemanticCommandDigest {
                throw JournalTransactionError.operationIDConflict(
                    operationID: operationID,
                    existingDigest: receipt.semanticCommandDigest,
                    requestedDigest: expectedSemanticCommandDigest
                )
            }
            let verified = try loadVerifiedManifest(
                transactionURL: transactionURL,
                expectedOperationID: operationID,
                payloadVerification: .descriptorsOnly
            )
            guard receipt.semanticCommandDigest == verified.manifest.semanticCommandDigest,
                  receipt.mutationDigest == verified.manifest.mutationDigest,
                  receipt.manifestDigest == verified.manifestDigest
            else {
                throw JournalTransactionError.malformedArtifact(
                    path: relativeDisplayPath(receiptURL(operationID: operationID)),
                    reason: "receipt does not authenticate the remaining manifest"
                )
            }
            try verifyCanonicalState(
                excludingSupersededDerivedCaches(verified),
                desiredNewState: true
            )
            try cleanupTransaction(at: transactionURL, operationID: operationID)
            return InternalRecoveryResult(
                outcome: .alreadyAppliedAndCleaned,
                semanticCommandDigest: receipt.semanticCommandDigest
            )
        }

        // The final `commit` file is the sole durable decision. Canonical
        // install never starts before it exists, so an ordinary staging tree
        // without that file is always safe to discard without parsing a
        // possibly partial manifest or guessing at canonical state. Cleanup is
        // still fail-closed: symlinks and other nonregular artifacts cause
        // `removeSafeTree` to throw and preserve the remaining evidence.
        let finalCommitURL = commitURL(transactionURL: transactionURL)
        switch try fileSystem.itemType(at: finalCommitURL) {
        case .missing:
            try cleanupTransaction(at: transactionURL, operationID: operationID)
            return InternalRecoveryResult(
                outcome: .discardedUncommitted,
                semanticCommandDigest: nil
            )
        case .regularFile:
            break
        case let type:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(finalCommitURL),
                itemType: type
            )
        }

        let verified = try loadVerifiedManifest(
            transactionURL: transactionURL,
            expectedOperationID: operationID,
            payloadVerification: .newPayloadsOnly
        )
        if let expectedSemanticCommandDigest,
           verified.manifest.semanticCommandDigest != expectedSemanticCommandDigest {
            throw JournalTransactionError.operationIDConflict(
                operationID: operationID,
                existingDigest: verified.manifest.semanticCommandDigest,
                requestedDigest: expectedSemanticCommandDigest
            )
        }

        guard try loadCommitDecision(
            transactionURL: transactionURL,
            verified: verified
        ) != nil else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(finalCommitURL),
                reason: "commit disappeared during recovery"
            )
        }

        let installable = try excludingSupersededDerivedCaches(verified)
        if !installable.manifest.entries.isEmpty {
            try reconcileInterruptedPublication(
                installable,
                operationID: operationID
            )
        }
        try installCommittedManifest(installable, transactionURL: transactionURL)
        if !installable.manifest.entries.isEmpty {
            try publishCommittedManifest(installable, operationID: operationID)
        }
        try writeReceipt(for: verified)
        try cleanupTransaction(at: transactionURL, operationID: operationID)
        return InternalRecoveryResult(
            outcome: .rolledForward,
            semanticCommandDigest: verified.manifest.semanticCommandDigest
        )
    }

    private func loadVerifiedManifest(
        transactionURL: URL,
        expectedOperationID: UUID,
        payloadVerification: PayloadVerificationMode
    ) throws -> VerifiedManifest {
        let url = manifestURL(transactionURL: transactionURL)
        guard try fileSystem.itemType(at: url) == .regularFile else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "missing regular manifest"
            )
        }
        let data = try fileSystem.readRegularFile(at: url)
        let manifest: Manifest
        do {
            manifest = try decoder.decode(Manifest.self, from: data)
        } catch {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "cannot decode manifest: \(error)"
            )
        }
        guard manifest.schemaVersion == 2,
              manifest.operationID == expectedOperationID,
              Self.isDigest(manifest.semanticCommandDigest),
              Self.isDigest(manifest.mutationDigest),
              !manifest.entries.isEmpty
        else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "unsupported schema, operation ID, or empty entry list"
            )
        }

        var newDataByPath: [String: Data] = [:]
        var seen: Set<String> = []
        for (index, entry) in manifest.entries.enumerated() {
            let normalizedPath = try normalizeRelativePath(entry.relativePath)
            guard normalizedPath == entry.relativePath,
                  seen.insert(pathComparisonKey(normalizedPath)).inserted
            else {
                throw JournalTransactionError.malformedArtifact(
                    path: relativeDisplayPath(url),
                    reason: "manifest contains a noncanonical or duplicate path"
                )
            }
            let expectedOldPath = "old/\(payloadFileName(index: index))"
            let expectedNewPath = "new/\(payloadFileName(index: index))"
            if let descriptor = entry.oldPayload {
                guard descriptor.stagedRelativePath == expectedOldPath else {
                    throw JournalTransactionError.malformedArtifact(
                        path: relativeDisplayPath(url),
                        reason: "old payload path is not canonical"
                    )
                }
                try validatePayloadDescriptor(descriptor)
                if payloadVerification.verifiesOldPayloads {
                    _ = try loadPayload(
                        descriptor,
                        transactionURL: transactionURL
                    )
                }
            }
            if let descriptor = entry.newPayload {
                guard descriptor.stagedRelativePath == expectedNewPath else {
                    throw JournalTransactionError.malformedArtifact(
                        path: relativeDisplayPath(url),
                        reason: "new payload path is not canonical"
                    )
                }
                try validatePayloadDescriptor(descriptor)
                if payloadVerification.verifiesNewPayloads {
                    newDataByPath[entry.relativePath] = try loadPayload(
                        descriptor,
                        transactionURL: transactionURL
                    )
                }
            }
        }
        guard manifest.entries.map(\.relativePath) == manifest.entries.map(\.relativePath).sorted() else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "manifest entries are not sorted"
            )
        }

        let recomputedMutationDigest = try mutationDigest(from: manifest.entries)
        guard recomputedMutationDigest == manifest.mutationDigest else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "mutation digest does not match manifest entries"
            )
        }
        return VerifiedManifest(
            manifest: manifest,
            manifestDigest: Self.digest(data),
            newDataByPath: newDataByPath
        )
    }

    private func validatePayloadDescriptor(_ descriptor: PayloadDescriptor) throws {
        guard descriptor.byteCount >= 0, Self.isDigest(descriptor.digest) else {
            throw JournalTransactionError.malformedArtifact(
                path: descriptor.stagedRelativePath,
                reason: "invalid payload descriptor"
            )
        }
    }

    private func loadPayload(
        _ descriptor: PayloadDescriptor,
        transactionURL: URL
    ) throws -> Data {
        try validatePayloadDescriptor(descriptor)
        let url = transactionURL.appendingPathComponent(descriptor.stagedRelativePath)
        guard try fileSystem.itemType(at: url) == .regularFile else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "payload is not a regular file"
            )
        }
        let data = try fileSystem.readRegularFile(at: url)
        guard data.count == descriptor.byteCount,
              Self.digest(data) == descriptor.digest
        else {
            throw JournalTransactionError.payloadDigestMismatch(
                path: relativeDisplayPath(url)
            )
        }
        return data
    }

    private func loadCommitDecision(
        transactionURL: URL,
        verified: VerifiedManifest
    ) throws -> CommitDecision? {
        let url = commitURL(transactionURL: transactionURL)
        let type = try fileSystem.itemType(at: url)
        guard type != .missing else { return nil }
        guard type == .regularFile else {
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(url),
                itemType: type
            )
        }
        let decision: CommitDecision
        do {
            decision = try decoder.decode(
                CommitDecision.self,
                from: fileSystem.readRegularFile(at: url)
            )
        } catch {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "cannot decode commit decision: \(error)"
            )
        }
        guard decision.schemaVersion == 2,
              decision.operationID == verified.manifest.operationID,
              decision.semanticCommandDigest == verified.manifest.semanticCommandDigest,
              decision.mutationDigest == verified.manifest.mutationDigest,
              decision.manifestDigest == verified.manifestDigest
        else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "commit decision does not authenticate the manifest"
            )
        }
        return decision
    }

    private func publishCommittedManifest(
        _ verified: VerifiedManifest,
        operationID: UUID
    ) throws {
        let mutations = try committedMutations(verified)
        try verifyCanonicalState(verified, desiredNewState: true)
        try committedMutationPublisher.publishCommittedMutations(
            operationID: operationID,
            mutations: mutations
        )
        try verifyCanonicalState(verified, desiredNewState: true)
    }

    private func reconcileInterruptedPublication(
        _ verified: VerifiedManifest,
        operationID: UUID
    ) throws {
        try committedMutationPublisher.reconcileInterruptedPublication(
            operationID: operationID,
            mutations: try committedMutations(verified)
        )
    }

    private func committedMutations(
        _ verified: VerifiedManifest
    ) throws -> [JournalCommittedMutation] {
        try verified.manifest.entries.map { entry in
            if entry.newPayload != nil,
               verified.newDataByPath[entry.relativePath] == nil {
                throw JournalTransactionError.malformedArtifact(
                    path: "transaction/new",
                    reason: "committed publication payload is unavailable"
                )
            }
            return JournalCommittedMutation(
                relativePath: entry.relativePath,
                newData: verified.newDataByPath[entry.relativePath]
            )
        }
    }

    private func installCommittedManifest(
        _ verified: VerifiedManifest,
        transactionURL: URL
    ) throws {
        guard try loadCommitDecision(transactionURL: transactionURL, verified: verified) != nil else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(commitURL(transactionURL: transactionURL)),
                reason: "canonical install requires a valid commit decision"
            )
        }

        // Refuse the entire roll-forward before changing a canonical file if an
        // external writer has produced a state that is neither old nor new.
        for entry in verified.manifest.entries {
            let observed = try observeCanonicalState(relativePath: entry.relativePath)
            guard matches(observed, descriptor: entry.oldPayload)
                    || matches(observed, descriptor: entry.newPayload)
            else {
                throw JournalTransactionError.canonicalStateMismatch(
                    relativePath: entry.relativePath,
                    expected: "verified old or new transaction state",
                    actual: observed.description
                )
            }
        }

        var parentsToSynchronize: [String: URL] = [:]
        for entry in verified.manifest.entries {
            let observed = try observeCanonicalState(relativePath: entry.relativePath)
            if matches(observed, descriptor: entry.newPayload) {
                if entry.newPayload != nil {
                    if let parent = try removeOwnedCanonicalTemporaryIfPresent(
                        relativePath: entry.relativePath,
                        operationID: verified.manifest.operationID
                    ) {
                        parentsToSynchronize[parent.path] = parent
                    }
                }
                continue
            }
            guard matches(observed, descriptor: entry.oldPayload) else {
                throw JournalTransactionError.canonicalStateMismatch(
                    relativePath: entry.relativePath,
                    expected: "verified old transaction state",
                    actual: observed.description
                )
            }
            if let newPayload = entry.newPayload,
               let data = verified.newDataByPath[entry.relativePath] {
                let parent = try installData(
                    data,
                    descriptor: newPayload,
                    relativePath: entry.relativePath,
                    operationID: verified.manifest.operationID
                )
                parentsToSynchronize[parent.path] = parent
            } else {
                if let parent = try deleteCanonicalFile(
                    relativePath: entry.relativePath
                ) {
                    parentsToSynchronize[parent.path] = parent
                }
            }
        }
        // The commit decision and every temporary payload are already durable.
        // Synchronize each changed canonical directory once after the full
        // roll-forward, rather than once per sibling file. A crash before this
        // batch sync still has the durable decision and exact WAL bytes, so
        // recovery deterministically repeats any rename or deletion that the
        // filesystem did not persist.
        for parent in parentsToSynchronize.values.sorted(by: {
            $0.path < $1.path
        }) {
            try syncDirectory(parent)
        }
        try verifyCanonicalState(verified, desiredNewState: true)
    }

    private func installData(
        _ data: Data,
        descriptor: PayloadDescriptor,
        relativePath: String,
        operationID: UUID
    ) throws -> URL {
        let canonical = try canonicalURL(for: relativePath, createMissingParents: true)
        guard canonical.itemType == .missing || canonical.itemType == .regularFile else {
            throw JournalTransactionError.unsafeItem(
                path: relativePath,
                itemType: canonical.itemType
            )
        }
        let parent = canonical.url.deletingLastPathComponent()
        let temporaryURL = canonicalTemporaryURL(
            parent: parent,
            relativePath: relativePath,
            operationID: operationID
        )
        let temporaryType = try fileSystem.itemType(at: temporaryURL)
        switch temporaryType {
        case .missing:
            try writeNewFile(
                data,
                to: temporaryURL,
                role: .canonicalTemporary(relativePath: relativePath)
            )
        case .regularFile:
            let existing = try fileSystem.readRegularFile(at: temporaryURL)
            if existing.count == descriptor.byteCount,
               Self.digest(existing) == descriptor.digest {
                try syncFile(temporaryURL)
            } else {
                // A canonical temp is never authoritative. If a previous
                // process died after a short write, remove only this owned
                // regular temp and rebuild it from the verified new WAL bytes.
                try fileSystem.removeRegularFile(at: temporaryURL)
                try writeNewFile(
                    data,
                    to: temporaryURL,
                    role: .canonicalTemporary(relativePath: relativePath)
                )
            }
        default:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(temporaryURL),
                itemType: temporaryType
            )
        }

        let current = try canonicalURL(for: relativePath, createMissingParents: false)
        guard current.itemType == .missing || current.itemType == .regularFile else {
            throw JournalTransactionError.unsafeItem(
                path: relativePath,
                itemType: current.itemType
            )
        }
        try inject(.beforeCanonicalReplace(relativePath: relativePath))
        try fileSystem.moveReplacingRegularFile(at: temporaryURL, to: canonical.url)
        return parent
    }

    private func removeOwnedCanonicalTemporaryIfPresent(
        relativePath: String,
        operationID: UUID
    ) throws -> URL? {
        let canonical = try canonicalURL(for: relativePath, createMissingParents: false)
        let parent = canonical.url.deletingLastPathComponent()
        let temporaryURL = canonicalTemporaryURL(
            parent: parent,
            relativePath: relativePath,
            operationID: operationID
        )
        switch try fileSystem.itemType(at: temporaryURL) {
        case .missing:
            return nil
        case .regularFile:
            try fileSystem.removeRegularFile(at: temporaryURL)
            return parent
        case let type:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(temporaryURL),
                itemType: type
            )
        }
    }

    private func canonicalTemporaryURL(
        parent: URL,
        relativePath: String,
        operationID: UUID
    ) -> URL {
        let operationComponent = operationID.uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        let pathHash = Self.digest(Data(relativePath.utf8)).prefix(32)
        return parent.appendingPathComponent(
            ".ljtmp-\(operationComponent)-\(pathHash).tmp"
        )
    }

    private func deleteCanonicalFile(relativePath: String) throws -> URL? {
        let canonical = try canonicalURL(for: relativePath, createMissingParents: false)
        if canonical.itemType == .missing { return nil }
        guard canonical.itemType == .regularFile else {
            throw JournalTransactionError.unsafeItem(
                path: relativePath,
                itemType: canonical.itemType
            )
        }
        try inject(.beforeCanonicalDelete(relativePath: relativePath))
        try fileSystem.removeRegularFile(at: canonical.url)
        return canonical.url.deletingLastPathComponent()
    }

    /// Root-level index caches every writer rewrites. They are rebuildable
    /// membership caches (every write merges the canonical entries back in),
    /// never the source of truth.
    static let derivedCacheRelativePaths: Set<String> = [
        "entries-index.json",
        "trashed-entries-index.json",
    ]

    /// A committed roll-forward normally needs every path at its exact old or
    /// new bytes. Another device rewrites the shared index caches all the
    /// time, so after a crash one of them is often neither; that used to
    /// leave the WAL blocked, and every later save on this device rejected,
    /// until reinstall. Writing our older index back would also roll that
    /// device's index back. Such a cache is therefore left as it is; entry
    /// files keep the exact old-or-new rule.
    private func excludingSupersededDerivedCaches(
        _ verified: VerifiedManifest
    ) throws -> VerifiedManifest {
        var installable = verified
        installable.manifest.entries = try verified.manifest.entries.filter {
            entry in
            guard Self.derivedCacheRelativePaths.contains(entry.relativePath)
            else { return true }
            let observed = try observeCanonicalState(
                relativePath: entry.relativePath
            )
            return matches(observed, descriptor: entry.oldPayload)
                || matches(observed, descriptor: entry.newPayload)
        }
        return installable
    }

    private func verifyCanonicalState(
        _ verified: VerifiedManifest,
        desiredNewState: Bool
    ) throws {
        for entry in verified.manifest.entries {
            let expected = desiredNewState ? entry.newPayload : entry.oldPayload
            let observed = try observeCanonicalState(relativePath: entry.relativePath)
            guard matches(observed, descriptor: expected) else {
                throw JournalTransactionError.canonicalStateMismatch(
                    relativePath: entry.relativePath,
                    expected: desiredNewState ? "new transaction state" : "old transaction state",
                    actual: observed.description
                )
            }
        }
    }

    private func observeCanonicalState(relativePath: String) throws -> ObservedCanonicalState {
        let canonical = try canonicalURL(for: relativePath, createMissingParents: false)
        switch canonical.itemType {
        case .missing:
            return .missing
        case .regularFile:
            let data = try fileSystem.readRegularFile(at: canonical.url)
            return .regular(digest: Self.digest(data), byteCount: data.count)
        default:
            throw JournalTransactionError.unsafeItem(
                path: relativePath,
                itemType: canonical.itemType
            )
        }
    }

    private func matches(
        _ observed: ObservedCanonicalState,
        descriptor: PayloadDescriptor?
    ) -> Bool {
        guard let descriptor else { return observed == .missing }
        return observed == .regular(
            digest: descriptor.digest,
            byteCount: descriptor.byteCount
        )
    }

    private func writeReceipt(for verified: VerifiedManifest) throws {
        let operationID = verified.manifest.operationID
        let receipt = Receipt(
            schemaVersion: 2,
            operationID: operationID,
            semanticCommandDigest: verified.manifest.semanticCommandDigest,
            mutationDigest: verified.manifest.mutationDigest,
            manifestDigest: verified.manifestDigest
        )
        let data = try encoder.encode(receipt)
        let finalURL = receiptURL(operationID: operationID)
        if let existing = try loadReceipt(operationID: operationID) {
            guard existing.semanticCommandDigest == receipt.semanticCommandDigest else {
                throw JournalTransactionError.operationIDConflict(
                    operationID: operationID,
                    existingDigest: existing.semanticCommandDigest,
                    requestedDigest: receipt.semanticCommandDigest
                )
            }
            guard existing == receipt else {
                throw JournalTransactionError.malformedArtifact(
                    path: relativeDisplayPath(finalURL),
                    reason: "receipt semantic identity matches but mutation authentication differs"
                )
            }
            return
        }

        let pendingURL = receiptPreparationURL(operationID: operationID)
        switch try fileSystem.itemType(at: pendingURL) {
        case .missing:
            try writeNewFile(data, to: pendingURL, role: .receipt)
        case .regularFile:
            if try fileSystem.readRegularFile(at: pendingURL) == data {
                try syncFile(pendingURL)
            } else {
                // The committed manifest and canonical files are authoritative;
                // a short/corrupt pending receipt is only a rebuildable temp.
                try fileSystem.removeRegularFile(at: pendingURL)
                try syncDirectory(receiptsRootURL())
                try writeNewFile(data, to: pendingURL, role: .receipt)
            }
        case let type:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(pendingURL),
                itemType: type
            )
        }
        try inject(.beforeReceiptInstall(operationID: operationID))
        try fileSystem.moveReplacingRegularFile(at: pendingURL, to: finalURL)
        try syncDirectory(receiptsRootURL())
    }

    private func loadReceipt(operationID: UUID) throws -> Receipt? {
        let url = receiptURL(operationID: operationID)
        let type = try fileSystem.itemType(at: url)
        guard type != .missing else { return nil }
        guard type == .regularFile else {
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(url),
                itemType: type
            )
        }
        let receipt: Receipt
        do {
            receipt = try decoder.decode(
                Receipt.self,
                from: fileSystem.readRegularFile(at: url)
            )
        } catch {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "cannot decode receipt: \(error)"
            )
        }
        guard receipt.schemaVersion == 2,
              receipt.operationID == operationID,
              Self.isDigest(receipt.semanticCommandDigest),
              Self.isDigest(receipt.mutationDigest),
              Self.isDigest(receipt.manifestDigest)
        else {
            throw JournalTransactionError.malformedArtifact(
                path: relativeDisplayPath(url),
                reason: "receipt identity or digest is invalid"
            )
        }
        return receipt
    }

    private func cleanupTransaction(at transactionURL: URL, operationID: UUID) throws {
        guard try fileSystem.itemType(at: transactionURL) != .missing else { return }
        try inject(.beforeCleanup(operationID: operationID))
        try removeSafeTree(at: transactionURL)
        try syncDirectory(transactionsRootURL())
    }

    private func removeSafeTree(at url: URL) throws {
        switch try fileSystem.itemType(at: url) {
        case .regularFile:
            try fileSystem.removeRegularFile(at: url)
        case .directory:
            for child in try fileSystem.contentsOfDirectory(at: url) {
                try removeSafeTree(at: child)
            }
            try fileSystem.removeEmptyDirectory(at: url)
        case .missing:
            return
        case let type:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(url),
                itemType: type
            )
        }
    }

    private func normalizeMutations(
        _ mutations: [JournalFileMutation]
    ) throws -> [NormalizedMutation] {
        guard !mutations.isEmpty else { throw JournalTransactionError.emptyCommand }
        var seen: Set<String> = []
        var normalized: [NormalizedMutation] = []
        for mutation in mutations {
            let path = try normalizeRelativePath(mutation.relativePath)
            let comparisonKey = pathComparisonKey(path)
            guard seen.insert(comparisonKey).inserted else {
                throw JournalTransactionError.duplicateRelativePath(path)
            }
            normalized.append(
                NormalizedMutation(
                    relativePath: path,
                    newData: mutation.newData,
                    newDigest: mutation.newData.map(Self.digest)
                )
            )
        }
        return normalized.sorted { $0.relativePath < $1.relativePath }
    }

    private func normalizeRelativePath(_ path: String) throws -> String {
        let normalized = path.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty,
              !normalized.hasPrefix("/"),
              !normalized.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw JournalTransactionError.invalidRelativePath(path)
        }
        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
            throw JournalTransactionError.invalidRelativePath(path)
        }
        if components[0].caseInsensitiveCompare(".localjournal") == .orderedSame {
            throw JournalTransactionError.reservedRelativePath(path)
        }
        return components.map(String.init).joined(separator: "/")
    }

    private func pathComparisonKey(_ path: String) -> String {
        // Unknown volume semantics must fail closed. Treating an unknown volume
        // as case-insensitive can reject a valid pair, but cannot let two
        // spellings alias the same canonical file within one transaction.
        guard fileSystem.volumeSupportsCaseSensitiveNames(at: rootURL) != true else {
            return path
        }
        return path.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private func mutationDigest(for mutations: [NormalizedMutation]) throws -> String {
        let entries = mutations.map {
            CommandDigestEntry(
                relativePath: $0.relativePath,
                newDigest: $0.newDigest,
                newByteCount: $0.newData?.count
            )
        }
        return try digestCommandEntries(entries)
    }

    private func mutationDigest(from entries: [ManifestEntry]) throws -> String {
        try digestCommandEntries(
            entries.map {
                CommandDigestEntry(
                    relativePath: $0.relativePath,
                    newDigest: $0.newPayload?.digest,
                    newByteCount: $0.newPayload?.byteCount
                )
            }
        )
    }

    private func digestCommandEntries(_ entries: [CommandDigestEntry]) throws -> String {
        Self.digest(
            try encoder.encode(
                CommandDigestEnvelope(schemaVersion: 1, entries: entries)
            )
        )
    }

    private func semanticCommandDigest(
        _ command: JournalSemanticCommand?,
        fallbackMutationDigest: String
    ) throws -> String {
        guard let command else { return fallbackMutationDigest }
        return try semanticCommandDigest(command)
    }

    private func semanticCommandDigest(
        _ command: JournalSemanticCommand
    ) throws -> String {
        switch command {
        case .payload(let payload):
            return Self.digest(payload)
        case .digest(let value):
            let normalized = value.lowercased()
            guard Self.isDigest(normalized) else {
                throw JournalTransactionError.invalidSemanticCommandDigest(value)
            }
            return normalized
        }
    }

    private func canonicalURL(
        for relativePath: String,
        createMissingParents: Bool
    ) throws -> (url: URL, itemType: JournalFileSystemItemType) {
        let components = relativePath.split(separator: "/").map(String.init)
        var current = rootURL
        var foundMissingParent = false
        for component in components.dropLast() {
            current.appendPathComponent(component, isDirectory: true)
            if foundMissingParent {
                if createMissingParents {
                    try ensureDirectory(current, parent: current.deletingLastPathComponent())
                }
                continue
            }
            let type = try fileSystem.itemType(at: current)
            switch type {
            case .directory:
                break
            case .missing:
                foundMissingParent = true
                if createMissingParents {
                    try ensureDirectory(current, parent: current.deletingLastPathComponent())
                    foundMissingParent = false
                }
            default:
                throw JournalTransactionError.unsafeItem(
                    path: relativeDisplayPath(current),
                    itemType: type
                )
            }
        }
        let finalURL = current.appendingPathComponent(components.last!)
        if foundMissingParent {
            return (finalURL, .missing)
        }
        return (finalURL, try fileSystem.itemType(at: finalURL))
    }

    private func ensureDirectory(_ url: URL, parent: URL) throws {
        switch try fileSystem.itemType(at: url) {
        case .missing:
            try inject(.beforeDirectoryCreate(path: relativeDisplayPath(url)))
            try fileSystem.createDirectory(at: url)
            try syncDirectory(url)
            try syncDirectory(parent)
        case .directory:
            return
        case let type:
            throw JournalTransactionError.unsafeItem(
                path: relativeDisplayPath(url),
                itemType: type
            )
        }
    }

    private func writeNewFile(
        _ data: Data,
        to url: URL,
        role: JournalTransactionWriteRole
    ) throws {
        try inject(.beforeWrite(role: role, path: relativeDisplayPath(url)))
        try fileSystem.writeNewRegularFile(data, to: url)
        try syncFile(url)
    }

    private func syncFile(_ url: URL) throws {
        try inject(.beforeFileSync(path: relativeDisplayPath(url)))
        try fileSystem.synchronizeRegularFile(at: url)
    }

    private func syncDirectory(_ url: URL) throws {
        try inject(.beforeDirectorySync(path: relativeDisplayPath(url)))
        try fileSystem.synchronizeDirectory(at: url)
    }

    private func inject(_ point: JournalTransactionFaultPoint) throws {
        try faultInjector?(point)
    }

    private static func rootIdentity(at url: URL) -> RootIdentity? {
        var information = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.lstat(path, &information)
        }
        guard result == 0,
              information.st_mode & S_IFMT == S_IFDIR
        else {
            return nil
        }
        return RootIdentity(information)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    private func payloadFileName(index: Int) -> String {
        String(format: "%04d.data", index)
    }

    private func relativeDisplayPath(_ url: URL) -> String {
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        if url.path == rootURL.path { return "journal" }
        if url.path.hasPrefix(rootPath) {
            return "journal/" + String(url.path.dropFirst(rootPath.count))
        }
        let recoveryPath = recoveryRootURL.path.hasSuffix("/")
            ? recoveryRootURL.path
            : recoveryRootURL.path + "/"
        if url.path == recoveryRootURL.path { return "recovery" }
        if url.path.hasPrefix(recoveryPath) {
            return "recovery/" + String(url.path.dropFirst(recoveryPath.count))
        }
        return "repository/unroutable"
    }

    private func transactionsRootURL() -> URL {
        recoveryRootURL.appendingPathComponent("transactions", isDirectory: true)
    }

    private func receiptsRootURL() -> URL {
        recoveryRootURL.appendingPathComponent("receipts", isDirectory: true)
    }

    private func transactionDirectoryURL(operationID: UUID) -> URL {
        transactionsRootURL().appendingPathComponent(operationID.uuidString, isDirectory: true)
    }

    private func oldPayloadRootURL(transactionURL: URL) -> URL {
        transactionURL.appendingPathComponent("old", isDirectory: true)
    }

    private func newPayloadRootURL(transactionURL: URL) -> URL {
        transactionURL.appendingPathComponent("new", isDirectory: true)
    }

    private func manifestURL(transactionURL: URL) -> URL {
        transactionURL.appendingPathComponent("manifest.json")
    }

    private func commitPreparationURL(transactionURL: URL) -> URL {
        transactionURL.appendingPathComponent("commit.pending")
    }

    private func commitURL(transactionURL: URL) -> URL {
        transactionURL.appendingPathComponent("commit")
    }

    private func receiptURL(operationID: UUID) -> URL {
        receiptsRootURL().appendingPathComponent("\(operationID.uuidString).json")
    }

    private func receiptPreparationURL(operationID: UUID) -> URL {
        receiptsRootURL().appendingPathComponent("\(operationID.uuidString).pending")
    }
}
