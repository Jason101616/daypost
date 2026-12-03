import CryptoKit
import Foundation

public protocol JournalRepositoryClock: Sendable {
    func now() -> Date
}

public struct SystemJournalRepositoryClock: JournalRepositoryClock, Sendable {
    public init() {}
    public func now() -> Date { Date() }
}

/// Privacy-safe runtime inputs for a revisioned writer. IDs and root/device
/// values are opaque caller-provided identifiers or SHA-256 digests; the writer
/// never derives them from a journal title, path, or device display name.
public struct JournalRepositoryWriterContext: Sendable {
    public var writerID: String
    public var currentBuild: Int
    public var deviceIdentityDigest: String
    public var rootIdentityDigest: String
    public var clock: any JournalRepositoryClock

    public init(
        writerID: String,
        currentBuild: Int,
        deviceIdentityDigest: String,
        rootIdentityDigest: String,
        clock: any JournalRepositoryClock = SystemJournalRepositoryClock()
    ) {
        self.writerID = writerID
        self.currentBuild = currentBuild
        self.deviceIdentityDigest = deviceIdentityDigest.lowercased()
        self.rootIdentityDigest = rootIdentityDigest.lowercased()
        self.clock = clock
    }
}

/// Explicit capability-fencing mode for a mutation-capable repository.
///
/// Production revisioned writers use `live`, binding the repository to the
/// exact append-only capability head and current writer acknowledgement that
/// produced its policy. The unfenced case exists only for isolated fixtures
/// whose synthetic activation deliberately has no shared capability lineage;
/// selecting it is never inferred from a missing fence.
enum JournalRepositoryWriterCapabilityBinding: Sendable {
    case live(
        fence: any JournalWriterCapabilityFencing,
        expectation: JournalWriterCapabilityFenceExpectation
    )
    case isolatedTestingWithoutFence
}

/// Narrow injection boundary so writer code does not assume where transaction
/// recovery artifacts live. The production transaction engine and future
/// app-local recovery coordinator can both conform without changing repository
/// semantics.
public protocol JournalRepositoryTransactionCoordinating: Sendable {
    /// Completes the sole recoverable committed transaction (and discards safe
    /// pre-decision staging) before a composition-backed snapshot is read.
    /// Multiple or malformed pending transactions must fail closed.
    func prepareForRead() throws

    /// Establishes the root-wide recovery barrier before the writer observes a
    /// CAS snapshot. A single committed transaction for `operationID` is left
    /// for semantic reconciliation; any other single committed transaction is
    /// rolled forward first. Multiple/blocked transactions fail closed.
    func prepareForMutation(operationID: UUID) throws

    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome

    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome
}

extension JournalTransactionEngine: JournalRepositoryTransactionCoordinating {}

/// Cross-instance, root-scoped exclusion injected by the composition root.
/// Writer construction itself never creates a lock file or other journal data.
public protocol JournalRepositoryExclusiveLock: Sendable {
    func withLock<T>(_ operation: () throws -> T) throws -> T
}

extension JournalRepositoryLock: JournalRepositoryExclusiveLock {}

public enum JournalRepositoryOperation: Codable, Equatable, Sendable {
    case create(CreateEntryCommand)
    case save(SaveEntryCommand)
    case setStarred(SetStarredCommand)
    case media(MediaMutationCommand)
    case lifecycle(LifecycleCommand)
    case batch(BatchLifecycleCommand)
    case resolveBranchConflict(ResolveBranchConflictCommand)

    public var operationID: UUID {
        switch self {
        case .create(let command): command.operationID
        case .save(let command): command.operationID
        case .setStarred(let command): command.operationID
        case .media(let command): command.operationID
        case .lifecycle(let command): command.operationID
        case .batch(let command): command.operationID
        case .resolveBranchConflict(let command): command.operationID
        }
    }

    public var entryIDs: [EntryID] {
        switch self {
        case .create(let command): [command.entryID]
        case .save(let command): [command.entryID]
        case .setStarred(let command): [command.entryID]
        case .media(let command): [command.entryID]
        case .lifecycle(let command): [command.entryID]
        case .batch(let command):
            command.targets.map(\.entryID).sorted(by: entryIDSort)
        case .resolveBranchConflict(let command): [command.entryID]
        }
    }
}

/// Incremental lifecycle output. `alreadyApplied` returns the entry currently
/// readable for that logical ID, which may have a later revision if another
/// operation followed the retried command; it never labels that later revision
/// as the original operation's exact output.
public enum LifecycleValue: Equatable, Sendable {
    case entry(VersionedEntry)
    case deleted(EntryID)
}

final class FileJournalRepositoryWriter: @unchecked Sendable {
    private enum EncodingMode: Equatable, Sendable {
        case legacyCompatibleV2
        case revisionedPairV3
    }

    private struct Runtime {
        var context: JournalRepositoryWriterContext
        var transaction: any JournalRepositoryTransactionCoordinating
        var exclusiveLock: any JournalRepositoryExclusiveLock
        var encodingMode: EncodingMode
        var capabilityBinding: JournalRepositoryWriterCapabilityBinding?
        var branchLog: (any JournalEventStore)?
        var branchOutbox: (any JournalEntryBranchOutboxStoring)?
        var authorizationLineage: JournalWriterCapabilityLineage?
        var writerAcknowledgement: JournalWriterDeviceAcknowledgement?

        var usesAuthoritativeBranches: Bool { branchLog != nil }
    }

    /// One validated view of the branch namespace for a single operation's
    /// coordinator + root-lock critical section. Appends update this value in
    /// memory, so parent capture, conflict checks, projection, and result
    /// materialization do not repeatedly rescan the full immutable history.
    private struct BranchMutationContext {
        var snapshot: JournalEntryBranchSnapshot
        /// Entries this operation may write. Holds on any other entry (a
        /// fork, divergent files, another writer's unfinished operation) are
        /// that entry's problem and must not close writing for this one.
        var scope: Set<EntryID> = []
    }

    /// Entries whose authoritative history or canonical files are unsettled.
    /// Each set closes writes to its own entries only.
    private struct EntryHolds {
        var divergent: Set<EntryID> = []
        var conflicted: Set<EntryID> = []
        /// This device's own operation is unfinished; recovery owns it.
        var ownInFlight: Set<EntryID> = []
        /// Another writer's operation (or an unreadable event) has not
        /// finished arriving; that writer owns it.
        var foreignInFlight: Set<EntryID> = []

        var all: Set<EntryID> {
            divergent.union(conflicted).union(ownInFlight)
                .union(foreignInFlight)
        }
    }

    private struct EncodedPair {
        var markdownData: Data
        var sidecarData: Data
        var entry: VersionedEntry
    }

    private enum CanonicalArtifactData: Equatable {
        case present(Data)
        case absent
    }

    private struct CanonicalArtifactExpectation {
        var entryID: EntryID
        var eventHash: String
        var operationID: UUID
        var locator: StorageLocator
        var artifact: JournalCanonicalProjectionArtifact
        var collection: JournalCanonicalProjectionExpectation
        var data: CanonicalArtifactData
    }

    private struct CanonicalProjectionAudit {
        var divergences: [JournalEntryCanonicalDivergence]
        var pendingOperationIDs: Set<UUID>
        var exactOperationIDs: Set<UUID>
    }

    private struct LegacyEntriesIndex: Codable, Sendable {
        var dates: [String]
    }

    private struct LegacyIndexDocument: Sendable {
        var values: Set<String>
        /// `nil` distinguishes a missing cache from an existing valid empty
        /// cache. Formatting is intentionally excluded: build-23 pretty JSON
        /// must not be rewritten when membership is unchanged.
        var originalValues: Set<String>?
    }

    private struct LegacyIndexState: Sendable {
        /// `nil` means an existing derived cache is malformed, unavailable, or
        /// nonregular. Canonical entry writes continue while that exact item is
        /// preserved and surfaced by snapshot diagnostics.
        var entries: LegacyIndexDocument?
        var trash: LegacyIndexDocument?

        mutating func include(_ locator: StorageLocator, isTrashed: Bool) {
            if var entries {
                entries.values.insert(locator.storageBasename)
                self.entries = entries
            }
            if var trash {
                if isTrashed {
                    trash.values.insert(locator.storageBasename)
                } else {
                    trash.values.remove(locator.storageBasename)
                }
                self.trash = trash
            }
        }

        mutating func remove(_ locator: StorageLocator) {
            if var entries {
                entries.values.remove(locator.storageBasename)
                self.entries = entries
            }
            if var trash {
                trash.values.remove(locator.storageBasename)
                self.trash = trash
            }
        }
    }

    private enum Reconciliation {
        case proceed
        case alreadyApplied
    }

    private enum WriterFailure: Error {
        case unsupportedWriter
        case missingDependency
        case invalidCommand
        case entryNotFound
        case destinationOccupied
        case operationPayloadMismatch
        case recoveryRequired
        case writerCapabilityChanged
        case branchConflict
        case canonicalDivergence
        /// Another writer's operation on this entry is still arriving.
        case entryStillArriving
        /// The registry could not be read right now (a placeholder still
        /// downloading, a File Provider hiccup); nothing about the writer's
        /// approval is known to have changed.
        case writerCheckUnavailable
    }

    private let rootURL: URL
    private let fileSystem: any JournalFileSystem
    private let persistence: JournalPersistence
    private let writerPolicy: JournalRepositoryWriterPolicy
    private let writerContext: JournalRepositoryWriterContext?
    private let writerCapabilityBinding: JournalRepositoryWriterCapabilityBinding?
    private let transaction: (any JournalRepositoryTransactionCoordinating)?
    private let exclusiveLock: (any JournalRepositoryExclusiveLock)?
    private let branchLog: (any JournalEventStore)?
    private let branchOutbox: (any JournalEntryBranchOutboxStoring)?
    private let branchHistoryValidator:
        (any JournalWriterCapabilityHistoryValidating)?
    private let canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating

    init(
        rootURL: URL,
        fileSystem: any JournalFileSystem,
        persistence: JournalPersistence,
        writerPolicy: JournalRepositoryWriterPolicy,
        writerContext: JournalRepositoryWriterContext?,
        writerCapabilityBinding: JournalRepositoryWriterCapabilityBinding?,
        transaction: (any JournalRepositoryTransactionCoordinating)?,
        exclusiveLock: (any JournalRepositoryExclusiveLock)?,
        eventStore: (any JournalEventStore)?,
        branchOutbox: (any JournalEntryBranchOutboxStoring)?,
        branchHistoryValidator:
            (any JournalWriterCapabilityHistoryValidating)?,
        canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.fileSystem = fileSystem
        self.persistence = persistence
        self.writerPolicy = writerPolicy
        self.writerContext = writerContext
        self.writerCapabilityBinding = writerCapabilityBinding
        self.transaction = transaction
        self.exclusiveLock = exclusiveLock
        self.branchLog = eventStore
        self.branchOutbox = branchOutbox
        self.branchHistoryValidator = branchHistoryValidator
        self.canonicalAccessCoordinator = canonicalAccessCoordinator
    }

    func snapshot() async throws -> JournalSnapshot {
        try await recoverAuthoritativeStateIfNeeded()
        let hasRecoveryBarrier = transaction != nil && exclusiveLock != nil
        let plan = hasRecoveryBarrier
            ? JournalCanonicalAccessPlan.recovery(rootURL: rootURL)
            : JournalCanonicalAccessPlan.snapshot(rootURL: rootURL)
        do {
            return try await canonicalAccessCoordinator.coordinate(
                intents: plan.intents
            ) { [self] updated in
                try validateCoordinatedCanonicalAccess(
                    requested: plan.intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                if let transaction, let exclusiveLock {
                    return try exclusiveLock.withLock {
                        do {
                            try transaction.prepareForRead()
                        } catch {
                            throw JournalRepositoryError.recoveryRequired
                        }
                        let branches = try loadBranchSnapshot()
                        let projection = try persistence.snapshot()
                        return try readableSnapshot(
                            projection: projection,
                            branches: branches
                        )
                    }
                }
                return try withReadLockIfWriterEnabled {
                    let branches = try loadBranchSnapshot()
                    let projection = try persistence.snapshot()
                    return try readableSnapshot(
                        projection: projection,
                        branches: branches
                    )
                }
            }
        } catch let failure as JournalCanonicalAccessFailure
            where failure.reason == .staleRoot
                && canonicalAccessCoordinator is UncoordinatedJournalCanonicalAccess {
            // Preserve the public compatibility reader's established missing-
            // root contract. Production composition uses the coordinated path
            // and receives the richer typed stale-root failure.
            throw JournalRepositoryError.rootUnavailable
        }
    }

    func entry(id: EntryID) async throws -> VersionedEntry {
        let snapshot = try await snapshot()
        // The journal snapshot shows a held entry's last authenticated
        // version so one entry cannot blank the list. A single-entry read is
        // the caller asking for the exact current entry, so it stays closed.
        for issue in snapshot.issues where issue.entryID == id {
            switch issue.kind {
            case .canonicalDivergence:
                throw JournalRepositoryError.canonicalDivergence
            case .branchConflict:
                throw JournalRepositoryError.branchConflict(id)
            default:
                continue
            }
        }
        guard let entry = findEntry(id, in: snapshot) else {
            throw JournalRepositoryError.entryNotFound(id)
        }
        return entry
    }

    func branchSnapshot() async throws -> JournalEntryBranchSnapshot {
        // Diagnostic inspection never mutates canonical state. It audits exact
        // bytes and exposes divergence records even when normal reads are
        // fail-closed; `snapshot`/status/mutation own autonomous recovery.
        let plan = JournalCanonicalAccessPlan.snapshot(rootURL: rootURL)
        return try await canonicalAccessCoordinator.coordinate(
            intents: plan.intents
        ) { [self] updated in
            try validateCoordinatedCanonicalAccess(
                requested: plan.intents,
                updated: updated,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            guard let branchLog else {
                return try JournalEntryBranchGraph.validate(events: [])
            }
            if let transaction, let exclusiveLock {
                return try exclusiveLock.withLock {
                    try transaction.prepareForRead()
                    let loaded = try branchLog.load()
                    try validateBranchAuthorizationHistory(loaded)
                    return try auditedBranchSnapshot(loaded).0
                }
            }
            let loaded = try branchLog.load()
            try validateBranchAuthorizationHistory(loaded)
            return try auditedBranchSnapshot(loaded).0
        }
    }

    func create(_ command: CreateEntryCommand) async -> RepositoryResult<VersionedEntry> {
        let operation = JournalRepositoryOperation.create(command)
        do {
            let prepared = try prepare(operation)
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(
                operation: operation,
                capabilityRuntime: prepared.runtime
            ) { [self] in
                try prepared.runtime.exclusiveLock.withLock {
                try validateWriterCapability(prepared.runtime)
                try prepared.runtime.transaction.prepareForMutation(
                    operationID: operation.operationID
                )
                var branchContext = try makeBranchMutationContext(
                    runtime: prepared.runtime,
                    scope: Set(operation.entryIDs)
                )
                if try existingAuthoritativeOperation(
                    operation,
                    semanticCommand: prepared.semanticCommand,
                    runtime: prepared.runtime,
                    context: &branchContext
                ) {
                    return try alreadyAppliedEntry(
                        operationID: command.operationID,
                        entryID: command.entryID,
                        branches: branchContext?.snapshot
                    )
                }
                try reconcileCurrentBranchHeads(
                    entryIDs: operation.entryIDs,
                    runtime: prepared.runtime,
                    excluding: operation.operationID,
                    context: &branchContext
                )
                switch try reconcile(
                    operation: operation,
                    semanticCommand: prepared.semanticCommand,
                    transaction: prepared.runtime.transaction
                ) {
                case .alreadyApplied:
                    return try alreadyAppliedEntry(
                        operationID: command.operationID,
                        entryID: command.entryID,
                        branches: branchContext?.snapshot
                    )
                case .proceed:
                    break
                }

                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try branchState(
                        runtime: prepared.runtime,
                        context: branchContext,
                        allowingIncomplete: operation.operationID
                    ),
                    allowingIncomplete: operation.operationID,
                    scope: Set(operation.entryIDs)
                )
                guard findEntry(command.entryID, in: snapshot) == nil,
                      !snapshot.issues.contains(where: { $0.entryID == command.entryID }) else {
                    throw WriterFailure.invalidCommand
                }
                guard try pairIsMissing(command.locator) else {
                    throw WriterFailure.destinationOccupied
                }

                let canonicalMedia = mergeMedia(existing: [], incoming: command.mediaRefs)
                let creationMetadata = command.creationMetadata
                let now = prepared.runtime.context.clock.now()
                let creationDate = creationMetadata?.createdAt ?? now
                let sidecar = JournalSidecar(
                    schemaVersion: prepared.runtime.encodingMode == .revisionedPairV3
                        ? JournalSidecar.latestSupportedSchemaVersion
                        : 2,
                    entryID: command.locator.storageBasename,
                    date: command.locator.dateString,
                    title: normalizedTitle(command.title),
                    isStarred: creationMetadata?.isStarred ?? false,
                    pinnedMedia: creationMetadata.map {
                        mergeMedia(existing: [], incoming: $0.pinnedMedia)
                    } ?? canonicalMedia,
                    hiddenMedia: creationMetadata.map {
                        mergeMedia(existing: [], incoming: $0.hiddenMedia)
                    } ?? [],
                    mediaRefs: canonicalMedia,
                    isTrashed: false,
                    lastEditedDevice: prepared.runtime.context.writerID,
                    createdAt: creationDate,
                    updatedAt: creationDate
                )
                let pair = try encodePair(
                    entryID: command.entryID,
                    locator: command.locator,
                    body: command.body,
                    sidecar: sidecar,
                    baseRevision: .legacy,
                    operationID: command.operationID,
                    context: prepared.runtime.context,
                    now: creationDate,
                    encodingMode: prepared.runtime.encodingMode
                )
                var indexState = try loadLegacyIndexState(snapshot: snapshot)
                indexState.include(command.locator, isTrashed: false)
                let mutations = try writeMutations(pair, locator: command.locator)
                    + legacyIndexMutations(indexState)
                var authoritativeEvents: [JournalEntryBranchEvent] = []
                if prepared.runtime.usesAuthoritativeBranches {
                    let parents = try parentHashes(
                        for: nil,
                        entryID: command.entryID,
                        runtime: prepared.runtime,
                        operationID: operation.operationID,
                        context: &branchContext
                    )
                    let event = try snapshotBranchEvent(
                        entry: pair.entry,
                        parents: parents,
                        operation: operation,
                        semanticCommand: prepared.semanticCommand,
                        projection: branchProjection(mutations),
                        runtime: prepared.runtime
                    )
                    try appendAuthoritativeEvents(
                        [event],
                        runtime: prepared.runtime,
                        context: &branchContext
                    )
                    authoritativeEvents = [event]
                }
                let outcome: JournalTransactionExecutionOutcome
                do {
                    outcome = try prepared.runtime.transaction.execute(
                    operationID: command.operationID,
                    mutations: mutations,
                    semanticCommand: prepared.semanticCommand,
                    failureMode: .cleanupBeforeDecision
                    )
                } catch {
                    if prepared.runtime.usesAuthoritativeBranches {
                        throw JournalTransactionError.operationOutcomePending
                    }
                    throw error
                }
                try recordProjectionComplete(
                    events: authoritativeEvents,
                    runtime: prepared.runtime,
                    context: &branchContext
                )
                return try versionedResult(
                    outcome: outcome,
                    operationID: command.operationID,
                    built: pair.entry,
                    entryID: command.entryID,
                    branches: branchContext?.snapshot
                )
                }
            }
        } catch {
            return failureResult(operation: operation, error: error)
        }
    }

    func save(_ command: SaveEntryCommand) async -> RepositoryResult<VersionedEntry> {
        await mutateEntry(
            operation: .save(command),
            entryID: command.entryID,
            expectedRevision: command.expectedRevision
        ) { entry, _ in
            entry.body = command.body
            entry.sidecar.title = self.normalizedTitle(command.title)
        }
    }

    func setStarred(_ command: SetStarredCommand) async -> RepositoryResult<VersionedEntry> {
        await mutateEntry(
            operation: .setStarred(command),
            entryID: command.entryID,
            expectedRevision: command.expectedRevision
        ) { entry, _ in
            entry.sidecar.isStarred = command.isStarred
        }
    }

    func applyMedia(_ command: MediaMutationCommand) async -> RepositoryResult<VersionedEntry> {
        await mutateEntry(
            operation: .media(command),
            entryID: command.entryID,
            expectedRevision: command.expectedRevision,
            isNoOp: { before, after in
                // A media mutation that only moved "last seen" or availability
                // state is not a change: writing it made one entry grow a new
                // revision every few seconds (and every launch re-upload it).
                Self.durableMediaState(before.sidecar) == Self.durableMediaState(after.sidecar)
            }
        ) { entry, _ in
            self.apply(command.mutation, to: &entry.sidecar)
        }
    }

    private static func durableMediaState(_ sidecar: JournalSidecar) -> [[MediaRef]] {
        [sidecar.mediaRefs, sidecar.pinnedMedia, sidecar.hiddenMedia].map {
            $0.map(\.withoutVolatileState)
        }
    }

    func lifecycle(_ command: LifecycleCommand) async -> RepositoryResult<LifecycleValue> {
        let operation = JournalRepositoryOperation.lifecycle(command)
        do {
            let prepared = try prepare(operation)
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(
                operation: operation,
                capabilityRuntime: prepared.runtime
            ) { [self] in
                try prepared.runtime.exclusiveLock.withLock {
                try validateWriterCapability(prepared.runtime)
                try prepared.runtime.transaction.prepareForMutation(
                    operationID: operation.operationID
                )
                var branchContext = try makeBranchMutationContext(
                    runtime: prepared.runtime,
                    scope: Set(operation.entryIDs)
                )
                if try existingAuthoritativeOperation(
                    operation,
                    semanticCommand: prepared.semanticCommand,
                    runtime: prepared.runtime,
                    context: &branchContext
                ) {
                    return try alreadyAppliedLifecycle(
                        command,
                        branches: branchContext?.snapshot
                    )
                }
                try reconcileCurrentBranchHeads(
                    entryIDs: operation.entryIDs,
                    runtime: prepared.runtime,
                    excluding: operation.operationID,
                    context: &branchContext
                )
                switch try reconcile(
                    operation: operation,
                    semanticCommand: prepared.semanticCommand,
                    transaction: prepared.runtime.transaction
                ) {
                case .alreadyApplied:
                    return try alreadyAppliedLifecycle(
                        command,
                        branches: branchContext?.snapshot
                    )
                case .proceed:
                    break
                }

                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try branchState(
                        runtime: prepared.runtime,
                        context: branchContext,
                        allowingIncomplete: operation.operationID
                    ),
                    allowingIncomplete: operation.operationID,
                    scope: Set(operation.entryIDs)
                )
                guard let current = findEntry(command.entryID, in: snapshot) else {
                    throw WriterFailure.entryNotFound
                }
                guard current.revision == command.expectedRevision else {
                    return .conflict(
                        operationID: command.operationID,
                        current: current
                    )
                }

                let mutations: [JournalFileMutation]
                let value: LifecycleValue
                var indexState = try loadLegacyIndexState(snapshot: snapshot)
                switch command.action {
                case .move(let target):
                    guard !current.entry.sidecar.isTrashed,
                          target != current.locator,
                          try pairIsMissing(target) else {
                        throw WriterFailure.invalidCommand
                    }
                    let pair = try encodePair(
                        entryID: command.entryID,
                        locator: target,
                        body: current.entry.body,
                        sidecar: current.entry.sidecar,
                        baseRevision: current.entry.sidecar.revision,
                        operationID: command.operationID,
                        context: prepared.runtime.context,
                        now: prepared.runtime.context.clock.now(),
                        encodingMode: prepared.runtime.encodingMode
                    )
                    mutations = deleteMutations(locator: current.locator)
                        + writeMutations(pair, locator: target)
                    indexState.remove(current.locator)
                    indexState.include(target, isTrashed: false)
                    value = .entry(pair.entry)
                case .moveToTrash:
                    guard !current.entry.sidecar.isTrashed else {
                        throw WriterFailure.invalidCommand
                    }
                    var entry = current.entry
                    entry.sidecar.isTrashed = true
                    let pair = try encodePair(
                        entryID: command.entryID,
                        locator: current.locator,
                        body: entry.body,
                        sidecar: entry.sidecar,
                        baseRevision: current.entry.sidecar.revision,
                        operationID: command.operationID,
                        context: prepared.runtime.context,
                        now: prepared.runtime.context.clock.now(),
                        encodingMode: prepared.runtime.encodingMode
                    )
                    mutations = writeMutations(pair, locator: current.locator)
                    indexState.include(current.locator, isTrashed: true)
                    value = .entry(pair.entry)
                case .restoreFromTrash:
                    guard current.entry.sidecar.isTrashed else {
                        throw WriterFailure.invalidCommand
                    }
                    var entry = current.entry
                    entry.sidecar.isTrashed = false
                    let pair = try encodePair(
                        entryID: command.entryID,
                        locator: current.locator,
                        body: entry.body,
                        sidecar: entry.sidecar,
                        baseRevision: current.entry.sidecar.revision,
                        operationID: command.operationID,
                        context: prepared.runtime.context,
                        now: prepared.runtime.context.clock.now(),
                        encodingMode: prepared.runtime.encodingMode
                    )
                    mutations = writeMutations(pair, locator: current.locator)
                    indexState.include(current.locator, isTrashed: false)
                    value = .entry(pair.entry)
                case .deletePermanently:
                    guard current.entry.sidecar.isTrashed else {
                        throw WriterFailure.invalidCommand
                    }
                    mutations = deleteMutations(locator: current.locator)
                    indexState.remove(current.locator)
                    value = .deleted(command.entryID)
                }

                let allMutations = try mutations + legacyIndexMutations(indexState)
                var authoritativeEvents: [JournalEntryBranchEvent] = []
                if prepared.runtime.usesAuthoritativeBranches {
                    let parents = try parentHashes(
                        for: current,
                        entryID: current.id,
                        runtime: prepared.runtime,
                        operationID: operation.operationID,
                        context: &branchContext
                    )
                    let projection = try branchProjection(allMutations)
                    let event: JournalEntryBranchEvent
                    switch value {
                    case .entry(let entry):
                        event = try snapshotBranchEvent(
                            entry: entry,
                            parents: parents,
                            operation: operation,
                            semanticCommand: prepared.semanticCommand,
                            projection: projection,
                            runtime: prepared.runtime
                        )
                    case .deleted:
                        event = try tombstoneBranchEvent(
                            entry: current,
                            parents: parents,
                            operation: operation,
                            semanticCommand: prepared.semanticCommand,
                            projection: projection,
                            runtime: prepared.runtime
                        )
                    }
                    try appendAuthoritativeEvents(
                        [event],
                        runtime: prepared.runtime,
                        context: &branchContext
                    )
                    authoritativeEvents = [event]
                }
                let outcome: JournalTransactionExecutionOutcome
                do {
                    outcome = try prepared.runtime.transaction.execute(
                    operationID: command.operationID,
                    mutations: allMutations,
                    semanticCommand: prepared.semanticCommand,
                    failureMode: .cleanupBeforeDecision
                    )
                } catch {
                    if prepared.runtime.usesAuthoritativeBranches {
                        throw JournalTransactionError.operationOutcomePending
                    }
                    throw error
                }
                try recordProjectionComplete(
                    events: authoritativeEvents,
                    runtime: prepared.runtime,
                    context: &branchContext
                )
                switch outcome {
                case .applied:
                    return .applied(operationID: command.operationID, value: value)
                case .alreadyApplied, .recoveredAndApplied:
                    return try alreadyAppliedLifecycle(
                        command,
                        branches: branchContext?.snapshot
                    )
                }
                }
            }
        } catch {
            return failureResult(operation: operation, error: error)
        }
    }

    func batch(_ command: BatchLifecycleCommand) async -> RepositoryResult<[LifecycleValue]> {
        let operation = JournalRepositoryOperation.batch(command)
        let sortedTargets = command.targets.sorted {
            entryIDSort($0.entryID, $1.entryID)
        }
        do {
            let prepared = try prepare(operation)
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(
                operation: operation,
                capabilityRuntime: prepared.runtime
            ) { [self] in
                try prepared.runtime.exclusiveLock.withLock {
                try validateWriterCapability(prepared.runtime)
                try prepared.runtime.transaction.prepareForMutation(
                    operationID: operation.operationID
                )
                var branchContext = try makeBranchMutationContext(
                    runtime: prepared.runtime,
                    scope: Set(operation.entryIDs)
                )
                if try existingAuthoritativeOperation(
                    operation,
                    semanticCommand: prepared.semanticCommand,
                    runtime: prepared.runtime,
                    context: &branchContext
                ) {
                    return try alreadyAppliedBatch(
                        command,
                        sortedTargets: sortedTargets,
                        branches: branchContext?.snapshot
                    )
                }
                try reconcileCurrentBranchHeads(
                    entryIDs: operation.entryIDs,
                    runtime: prepared.runtime,
                    excluding: operation.operationID,
                    context: &branchContext
                )
                switch try reconcile(
                    operation: operation,
                    semanticCommand: prepared.semanticCommand,
                    transaction: prepared.runtime.transaction
                ) {
                case .alreadyApplied:
                    return try alreadyAppliedBatch(
                        command,
                        sortedTargets: sortedTargets,
                        branches: branchContext?.snapshot
                    )
                case .proceed:
                    break
                }

                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try branchState(
                        runtime: prepared.runtime,
                        context: branchContext,
                        allowingIncomplete: operation.operationID
                    ),
                    allowingIncomplete: operation.operationID,
                    scope: Set(operation.entryIDs)
                )
                var indexState = try loadLegacyIndexState(snapshot: snapshot)
                var currentEntries: [VersionedEntry] = []
                for target in sortedTargets {
                    guard let current = findEntry(target.entryID, in: snapshot) else {
                        throw WriterFailure.entryNotFound
                    }
                    guard current.revision == target.expectedRevision else {
                        return .conflict(
                            operationID: command.operationID,
                            current: current
                        )
                    }
                    switch command.action {
                    case .moveToTrash:
                        guard !current.entry.sidecar.isTrashed else {
                            throw WriterFailure.invalidCommand
                        }
                    case .restoreFromTrash, .deletePermanently:
                        guard current.entry.sidecar.isTrashed else {
                            throw WriterFailure.invalidCommand
                        }
                    }
                    currentEntries.append(current)
                }

                let now = prepared.runtime.context.clock.now()
                var mutations: [JournalFileMutation] = []
                var values: [LifecycleValue] = []
                for current in currentEntries {
                    switch command.action {
                    case .deletePermanently:
                        mutations += deleteMutations(locator: current.locator)
                        indexState.remove(current.locator)
                        values.append(.deleted(current.id))
                    case .moveToTrash, .restoreFromTrash:
                        var entry = current.entry
                        entry.sidecar.isTrashed = command.action == .moveToTrash
                        let pair = try encodePair(
                            entryID: current.id,
                            locator: current.locator,
                            body: entry.body,
                            sidecar: entry.sidecar,
                            baseRevision: current.entry.sidecar.revision,
                            operationID: command.operationID,
                            context: prepared.runtime.context,
                            now: now,
                            encodingMode: prepared.runtime.encodingMode
                        )
                        mutations += writeMutations(pair, locator: current.locator)
                        indexState.include(
                            current.locator,
                            isTrashed: command.action == .moveToTrash
                        )
                        values.append(.entry(pair.entry))
                    }
                }

                let allMutations = try mutations + legacyIndexMutations(indexState)
                var authoritativeEvents: [JournalEntryBranchEvent] = []
                if prepared.runtime.usesAuthoritativeBranches {
                    let projection = try branchProjection(allMutations)
                    let events = try zip(currentEntries, values).map {
                        current, value -> JournalEntryBranchEvent in
                        let parents = try parentHashes(
                            for: current,
                            entryID: current.id,
                            runtime: prepared.runtime,
                            operationID: operation.operationID,
                            context: &branchContext
                        )
                        switch value {
                        case .entry(let entry):
                            return try snapshotBranchEvent(
                                entry: entry,
                                parents: parents,
                                operation: operation,
                                semanticCommand: prepared.semanticCommand,
                                projection: projection,
                                runtime: prepared.runtime
                            )
                        case .deleted:
                            return try tombstoneBranchEvent(
                                entry: current,
                                parents: parents,
                                operation: operation,
                                semanticCommand: prepared.semanticCommand,
                                projection: projection,
                                runtime: prepared.runtime
                            )
                        }
                    }
                    try appendAuthoritativeEvents(
                        events,
                        runtime: prepared.runtime,
                        context: &branchContext
                    )
                    authoritativeEvents = events
                }
                let outcome: JournalTransactionExecutionOutcome
                do {
                    outcome = try prepared.runtime.transaction.execute(
                    operationID: command.operationID,
                    mutations: allMutations,
                    semanticCommand: prepared.semanticCommand,
                    failureMode: .cleanupBeforeDecision
                    )
                } catch {
                    if prepared.runtime.usesAuthoritativeBranches {
                        throw JournalTransactionError.operationOutcomePending
                    }
                    throw error
                }
                try recordProjectionComplete(
                    events: authoritativeEvents,
                    runtime: prepared.runtime,
                    context: &branchContext
                )
                switch outcome {
                case .applied:
                    return .applied(operationID: command.operationID, value: values)
                case .alreadyApplied, .recoveredAndApplied:
                    return try alreadyAppliedBatch(
                        command,
                        sortedTargets: sortedTargets,
                        branches: branchContext?.snapshot
                    )
                }
                }
            }
        } catch {
            return failureResult(operation: operation, error: error)
        }
    }

    func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue> {
        let operation = JournalRepositoryOperation.resolveBranchConflict(command)
        do {
            let prepared = try prepare(operation)
            guard prepared.runtime.usesAuthoritativeBranches else {
                throw WriterFailure.unsupportedWriter
            }
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(
                operation: operation,
                capabilityRuntime: prepared.runtime
            ) { [self] in
                try prepared.runtime.exclusiveLock.withLock {
                    try validateWriterCapability(prepared.runtime)
                    try prepared.runtime.transaction.prepareForMutation(
                        operationID: operation.operationID
                    )
                    var branchContext = try makeConflictResolutionBranchContext(
                        runtime: prepared.runtime
                    )
                    if try existingConflictResolutionOperation(
                        operation,
                        semanticCommand: prepared.semanticCommand,
                        context: branchContext
                    ) {
                        return try alreadyAppliedConflictResolution(
                            command,
                            branches: branchContext.snapshot
                        )
                    }
                    switch try reconcile(
                        operation: operation,
                        semanticCommand: prepared.semanticCommand,
                        transaction: prepared.runtime.transaction
                    ) {
                    case .alreadyApplied:
                        return try alreadyAppliedConflictResolution(
                            command,
                            branches: branchContext.snapshot
                        )
                    case .proceed:
                        break
                    }

                    try validateConflictResolutionSelection(
                        command,
                        branches: branchContext.snapshot
                    )
                    let projectionSnapshot = try persistence.snapshot()
                    var indexState = try loadLegacyIndexState(
                        snapshot: projectionSnapshot
                    )
                    for locator in command.expectedLocators {
                        indexState.remove(locator)
                    }

                    let value: LifecycleValue
                    var mutations: [JournalFileMutation]
                    switch command.resolution {
                    case .snapshot(let content):
                        let base = try highestConflictRevision(
                            entryID: command.entryID,
                            branches: branchContext.snapshot
                        )
                        var sidecar = base.entry.sidecar
                        sidecar.entryID = content.locator.storageBasename
                        sidecar.date = content.locator.dateString
                        sidecar.title = normalizedTitle(content.title)
                        sidecar.isStarred = content.isStarred
                        sidecar.pinnedMedia = content.pinnedMedia
                        sidecar.hiddenMedia = content.hiddenMedia
                        sidecar.mediaRefs = content.mediaRefs
                        sidecar.isTrashed = content.isTrashed
                        let pair = try encodePair(
                            entryID: command.entryID,
                            locator: content.locator,
                            body: content.body,
                            sidecar: sidecar,
                            baseRevision: base.entry.sidecar.revision,
                            operationID: command.operationID,
                            context: prepared.runtime.context,
                            now: prepared.runtime.context.clock.now(),
                            encodingMode: prepared.runtime.encodingMode
                        )
                        mutations = command.expectedLocators
                            .filter { $0 != content.locator }
                            .flatMap(deleteMutations)
                        mutations += writeMutations(
                            pair,
                            locator: content.locator
                        )
                        indexState.include(
                            content.locator,
                            isTrashed: content.isTrashed
                        )
                        value = .entry(pair.entry)

                    case .tombstone:
                        mutations = command.expectedLocators.flatMap(
                            deleteMutations
                        )
                        value = .deleted(command.entryID)
                    }

                    let allMutations = try mutations
                        + legacyIndexMutations(indexState)
                    let projection = try branchProjection(allMutations)
                    let event: JournalEntryBranchEvent
                    switch value {
                    case .entry(let entry):
                        event = try snapshotBranchEvent(
                            entry: entry,
                            parents: command.expectedHeadHashes,
                            operation: operation,
                            semanticCommand: prepared.semanticCommand,
                            projection: projection,
                            runtime: prepared.runtime
                        )
                    case .deleted:
                        event = try conflictResolutionTombstoneEvent(
                            command: command,
                            operation: operation,
                            semanticCommand: prepared.semanticCommand,
                            projection: projection,
                            runtime: prepared.runtime
                        )
                    }
                    try appendConflictResolutionEvent(
                        event,
                        runtime: prepared.runtime,
                        context: &branchContext
                    )

                    let outcome: JournalTransactionExecutionOutcome
                    do {
                        outcome = try prepared.runtime.transaction.execute(
                            operationID: command.operationID,
                            mutations: allMutations,
                            semanticCommand: prepared.semanticCommand,
                            failureMode: .cleanupBeforeDecision
                        )
                    } catch {
                        throw JournalTransactionError.operationOutcomePending
                    }
                    var optionalContext: BranchMutationContext? = branchContext
                    try recordProjectionComplete(
                        events: [event],
                        runtime: prepared.runtime,
                        context: &optionalContext
                    )
                    if let updated = optionalContext {
                        branchContext = updated
                    }
                    switch outcome {
                    case .applied:
                        return .applied(
                            operationID: command.operationID,
                            value: value
                        )
                    case .alreadyApplied, .recoveredAndApplied:
                        return try alreadyAppliedConflictResolution(
                            command,
                            branches: branchContext.snapshot
                        )
                    }
                }
            }
        } catch {
            return failureResult(operation: operation, error: error)
        }
    }

    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        do {
            let prepared = try prepareForStatus(operation)
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(operation: operation) { [self] in
                try prepared.exclusiveLock.withLock {
                try prepared.transaction.prepareForMutation(
                    operationID: operation.operationID
                )
                if let status = try authoritativeOperationStatus(
                    operation,
                    semanticCommand: prepared.semanticCommand,
                    transaction: prepared.transaction
                ) {
                    return status
                }
                switch try prepared.transaction.reconcileOperation(
                    operationID: operation.operationID,
                    semanticCommand: prepared.semanticCommand
                ) {
                case .alreadyApplied, .recoveredAndApplied:
                    return .completed(
                        operationID: operation.operationID,
                        value: operation.entryIDs
                    )
                case .unknown:
                    return .unknown(operationID: operation.operationID)
                case .discardedUncommitted:
                    return .rejected(
                        operationID: operation.operationID,
                        error: RepositoryRejection(code: .recoveryRequired)
                    )
                case .conflict:
                    return .rejected(
                        operationID: operation.operationID,
                        error: RepositoryRejection(code: .operationIDPayloadMismatch)
                    )
                }
                }
            }
        } catch {
            return statusFailure(operation: operation, error: error)
        }
    }

    /// Status/recovery is deliberately independent of current writer
    /// authorization. A command that crossed the durable commit boundary while
    /// writes were enabled must remain reconcilable after revocation, relaunch,
    /// or reconstruction as a read-only repository. This preparation path only
    /// validates and canonicalizes semantic identity; it exposes no execute
    /// capability and never evaluates writer policy, context, or live fence.
    private func prepareForStatus(
        _ operation: JournalRepositoryOperation
    ) throws -> (
        transaction: any JournalRepositoryTransactionCoordinating,
        exclusiveLock: any JournalRepositoryExclusiveLock,
        semanticCommand: JournalSemanticCommand
    ) {
        try validate(operation)
        let semanticCommand = try canonicalSemanticCommand(operation)
        guard let transaction, let exclusiveLock else {
            throw WriterFailure.missingDependency
        }
        return (transaction, exclusiveLock, semanticCommand)
    }

    private func authoritativeOperationStatus(
        _ operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        transaction: any JournalRepositoryTransactionCoordinating
    ) throws -> RepositoryOperationStatus<[EntryID]>? {
        guard let branchLog else { return nil }
        let branches: JournalEntryBranchSnapshot
        do {
            branches = try branchLog.load()
            try validateBranchAuthorizationHistory(branches)
        } catch {
            throw JournalTransactionError.operationOutcomePending
        }
        // A fork or divergence on some other entry says nothing about this
        // operation's outcome.
        let requestedEntryIDs = Set(operation.entryIDs)
        if branches.conflicts.contains(where: {
            requestedEntryIDs.contains($0.entryID)
        }) {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .branchConflict)
            )
        }
        let audit = try auditCanonicalProjection(branches)
        if audit.divergences.contains(where: {
            requestedEntryIDs.contains($0.entryID)
        }) {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .canonicalDivergence)
            )
        }
        let matching = branches.events.filter {
            $0.operationID == operation.operationID
        }
        guard !matching.isEmpty else { return nil }
        let requestedDigest = try semanticDigest(semanticCommand)
        guard matching.allSatisfy({
            $0.semanticCommandDigest == requestedDigest
        }) else {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .operationIDPayloadMismatch)
            )
        }
        let expectedIDs = Set(operation.entryIDs)
        let actualIDs = Set(matching.map(\.entryID))
        let declaredIDs = Set(
            matching.first?.operationEntryIDs ?? [matching[0].entryID]
        )
        guard declaredIDs == expectedIDs,
              matching.allSatisfy({
                  Set($0.operationEntryIDs ?? [$0.entryID]) == expectedIDs
              }),
              actualIDs.isSubset(of: expectedIDs) else {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .operationIDPayloadMismatch)
            )
        }
        guard actualIDs == expectedIDs,
              !branches.incompleteOperationIDs.contains(operation.operationID) else {
            return .pending(
                PendingRepositoryOperation(
                    operationID: operation.operationID,
                    entryIDs: operation.entryIDs
                )
            )
        }
        let matchingIsCurrentHead = expectedIDs.allSatisfy { entryID in
            branches.heads(for: entryID).contains {
                $0.event.operationID == operation.operationID
            }
        }
        if matchingIsCurrentHead,
           audit.pendingOperationIDs.contains(operation.operationID) {
            return .pending(
                PendingRepositoryOperation(
                    operationID: operation.operationID,
                    entryIDs: operation.entryIDs
                )
            )
        }
        return .completed(
            operationID: operation.operationID,
            value: operation.entryIDs
        )
    }

    private func mutateEntry(
        operation: JournalRepositoryOperation,
        entryID: EntryID,
        expectedRevision: Revision,
        isNoOp: (@Sendable (_ before: JournalEntry, _ after: JournalEntry) -> Bool)? = nil,
        mutation: @escaping @Sendable (
            inout JournalEntry,
            JournalRepositoryWriterContext
        ) -> Void
    ) async -> RepositoryResult<VersionedEntry> {
        do {
            let prepared = try prepare(operation)
            try await recoverAuthoritativeStateIfNeeded()
            return try await withCanonicalMutationAccess(
                operation: operation,
                capabilityRuntime: prepared.runtime
            ) { [self] in
                try prepared.runtime.exclusiveLock.withLock {
                try validateWriterCapability(prepared.runtime)
                try prepared.runtime.transaction.prepareForMutation(
                    operationID: operation.operationID
                )
                var branchContext = try makeBranchMutationContext(
                    runtime: prepared.runtime,
                    scope: Set(operation.entryIDs)
                )
                if try existingAuthoritativeOperation(
                    operation,
                    semanticCommand: prepared.semanticCommand,
                    runtime: prepared.runtime,
                    context: &branchContext
                ) {
                    return try alreadyAppliedEntry(
                        operationID: operation.operationID,
                        entryID: entryID,
                        branches: branchContext?.snapshot
                    )
                }
                try reconcileCurrentBranchHeads(
                    entryIDs: operation.entryIDs,
                    runtime: prepared.runtime,
                    excluding: operation.operationID,
                    context: &branchContext
                )
                switch try reconcile(
                    operation: operation,
                    semanticCommand: prepared.semanticCommand,
                    transaction: prepared.runtime.transaction
                ) {
                case .alreadyApplied:
                    return try alreadyAppliedEntry(
                        operationID: operation.operationID,
                        entryID: entryID,
                        branches: branchContext?.snapshot
                    )
                case .proceed:
                    break
                }

                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try branchState(
                        runtime: prepared.runtime,
                        context: branchContext,
                        allowingIncomplete: operation.operationID
                    ),
                    allowingIncomplete: operation.operationID,
                    scope: Set(operation.entryIDs)
                )
                guard let current = findEntry(entryID, in: snapshot) else {
                    throw WriterFailure.entryNotFound
                }
                guard current.revision == expectedRevision else {
                    return .conflict(
                        operationID: operation.operationID,
                        current: current
                    )
                }

                var entry = current.entry
                mutation(&entry, prepared.runtime.context)
                if let isNoOp, isNoOp(current.entry, entry) {
                    return .alreadyApplied(
                        operationID: operation.operationID,
                        value: current
                    )
                }
                let pair = try encodePair(
                    entryID: entryID,
                    locator: current.locator,
                    body: entry.body,
                    sidecar: entry.sidecar,
                    baseRevision: current.entry.sidecar.revision,
                    operationID: operation.operationID,
                    context: prepared.runtime.context,
                    now: prepared.runtime.context.clock.now(),
                    encodingMode: prepared.runtime.encodingMode
                )
                var indexState = try loadLegacyIndexState(snapshot: snapshot)
                indexState.include(
                    current.locator,
                    isTrashed: pair.entry.entry.sidecar.isTrashed
                )
                let mutations = try writeMutations(pair, locator: current.locator)
                    + legacyIndexMutations(indexState)
                var authoritativeEvents: [JournalEntryBranchEvent] = []
                if prepared.runtime.usesAuthoritativeBranches {
                    let parents = try parentHashes(
                        for: current,
                        entryID: entryID,
                        runtime: prepared.runtime,
                        operationID: operation.operationID,
                        context: &branchContext
                    )
                    let event = try snapshotBranchEvent(
                        entry: pair.entry,
                        parents: parents,
                        operation: operation,
                        semanticCommand: prepared.semanticCommand,
                        projection: branchProjection(mutations),
                        runtime: prepared.runtime
                    )
                    try appendAuthoritativeEvents(
                        [event],
                        runtime: prepared.runtime,
                        context: &branchContext
                    )
                    authoritativeEvents = [event]
                }
                let outcome: JournalTransactionExecutionOutcome
                do {
                    outcome = try prepared.runtime.transaction.execute(
                    operationID: operation.operationID,
                    mutations: mutations,
                    semanticCommand: prepared.semanticCommand,
                    failureMode: .cleanupBeforeDecision
                    )
                } catch {
                    if prepared.runtime.usesAuthoritativeBranches {
                        throw JournalTransactionError.operationOutcomePending
                    }
                    throw error
                }
                try recordProjectionComplete(
                    events: authoritativeEvents,
                    runtime: prepared.runtime,
                    context: &branchContext
                )
                return try versionedResult(
                    outcome: outcome,
                    operationID: operation.operationID,
                    built: pair.entry,
                    entryID: entryID,
                    branches: branchContext?.snapshot
                )
                }
            }
        } catch {
            return failureResult(operation: operation, error: error)
        }
    }

    /// Completes durable branch intents and safe delayed projections under a
    /// coordination plan containing every path in those projections. Discovery
    /// is deliberately revalidated after the root lock is acquired; a newly
    /// delivered, uncovered operation causes a retry instead of writing under
    /// an underspecified single-entry NSFileCoordinator plan.
    private func recoverAuthoritativeStateIfNeeded() async throws {
        guard let branchLog, let transaction, let exclusiveLock else { return }

        let discoveryIntent = JournalCanonicalAccessIntent(
            url: rootURL,
            access: .read
        )
        let discovery = try await canonicalAccessCoordinator.coordinate(
            intents: [discoveryIntent]
        ) { [self] updated in
            try validateCoordinatedCanonicalAccess(
                requested: [discoveryIntent],
                updated: updated,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            let branches = try branchLog.load()
            try validateBranchAuthorizationHistory(branches)
            let outbox = try branchOutbox?.load() ?? []
            return (branches, outbox)
        }
        // A composition always owns a branch log, including legacy/read-only
        // repositories. Do not let an empty authoritative namespace consume
        // and erase the transaction engine's `.discardedUncommitted` evidence
        // before `operationStatus` or a retry can reconcile that exact WAL.
        guard !discovery.0.events.isEmpty || !discovery.1.isEmpty else {
            return
        }

        // Fixed once per pass so the coordination plan below and the locked
        // recheck agree even if an operation crosses the adoption age meanwhile.
        let adoptable = adoptableOperationIDs(
            branches: discovery.0,
            outbox: discovery.1,
            branchLog: branchLog
        )
        let receiptOperationIDs = Set(
            discovery.0.projectionReceipts.map(\.operationID)
        )
        let unfinishedAdoptable = discovery.0.heads.contains { head in
            head.event.projection != nil
                && adoptable.contains(head.event.operationID)
                && !receiptOperationIDs.contains(head.event.operationID)
        }
        if discovery.1.isEmpty, !unfinishedAdoptable {
            // The root-read coordination above authenticated the branch graph
            // and proved every operation this device may finish already has a
            // receipt, so there is no recovery work. Another writer's fresh
            // operation is left to that writer; its entries stay held until
            // its pair and receipt arrive. Canonical bytes are deliberately
            // audited only once, after the mutation's write coordination and
            // root lock are acquired, so a delivery race retries instead of
            // writing under an underspecified plan.
            return
        }

        let intents = try projectionRecoveryIntents(
            branches: discovery.0,
            outbox: discovery.1,
            adoptable: adoptable
        )
        try await canonicalAccessCoordinator.coordinate(
            intents: intents
        ) { [self] updated in
            try validateCoordinatedCanonicalAccess(
                requested: intents,
                updated: updated,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            try exclusiveLock.withLock {
                do {
                    try transaction.prepareForRead()
                } catch {
                    throw JournalRepositoryError.recoveryRequired
                }

                var branches = try branchLog.load()
                try validateBranchAuthorizationHistory(branches)
                let records = try branchOutbox?.load() ?? []
                let adoptableNow = adoptable.union(records.map(\.operationID))
                let coordinatedPaths = Set(
                    updated.map { $0.url.standardizedFileURL.path }
                )
                let required = try projectionRecoveryPaths(
                    branches: branches,
                    outbox: records,
                    adoptable: adoptableNow
                )
                guard required.isSubset(of: coordinatedPaths) else {
                    throw JournalRepositoryError.recoveryRequired
                }

                // The outbox is this device's own committed intent. Appending
                // its events never touches canonical files, so a fork or
                // divergence on some other entry is no reason to leave it
                // unpublished (and the whole journal blocked behind it).
                for record in records.sorted(by: {
                    $0.operationID.uuidString < $1.operationID.uuidString
                }) {
                    try validateBranchAuthorizationEvents(record.events)
                    do {
                        branches = try branchLog.appendBatch(
                            record.events,
                            validatedAgainst: branches
                        )
                    } catch let error as JournalEntryBranchLogError {
                        if case .operationPayloadMismatch = error {
                            throw JournalRepositoryError.branchHistoryInvalid
                        }
                        throw JournalRepositoryError.recoveryRequired
                    }
                    do {
                        try branchOutbox?.remove(
                            operationID: record.operationID
                        )
                    } catch {
                        throw JournalRepositoryError.recoveryRequired
                    }
                }

                try validateBranchAuthorizationHistory(branches)
                // Divergence or a fork on one entry is that entry's hold. It
                // is reported by the audit at read and write time and must not
                // stop this device from finishing its own other operations.
                var audit = try auditCanonicalProjection(branches)
                let headOperations = Set(branches.heads.map {
                    $0.event.operationID
                }).intersection(adoptableNow)
                for operationID in headOperations.sorted(by: {
                    $0.uuidString < $1.uuidString
                }) {
                    let events = branches.events.filter {
                        $0.operationID == operationID
                    }
                    guard events.first?.projection != nil else { continue }
                    // A projection that cannot finish leaves only its own
                    // entries held (pending); it is retried on the next pass.
                    do {
                        if audit.pendingOperationIDs.contains(operationID) {
                            try projectAuthoritativeBranchOperation(
                                events: events,
                                branches: branches,
                                transaction: transaction
                            )
                            audit = try auditCanonicalProjection(branches)
                            guard audit.exactOperationIDs.contains(operationID)
                            else { continue }
                        }
                        if branches.projectionReceipt(for: operationID) == nil,
                           audit.exactOperationIDs.contains(operationID) {
                            let receipt = try branchLog.recordProjectionComplete(
                                events: events
                            )
                            branches.projectionReceipts.append(receipt)
                        }
                    } catch {
                        continue
                    }
                }
            }
        }
    }

    private func projectionRecoveryIntents(
        branches: JournalEntryBranchSnapshot,
        outbox: [JournalEntryBranchOutboxRecord],
        adoptable: Set<UUID>
    ) throws -> [JournalCanonicalAccessIntent] {
        var purposes: [String: JournalCanonicalAccessIntent.WritePurpose] = [:]
        let projections = currentProjectionPlans(
            branches: branches,
            adoptable: adoptable
        ) + outbox.compactMap { $0.events.first?.projection }
        for mutation in projections.flatMap(\.mutations) {
            let url = rootURL.appendingPathComponent(mutation.relativePath)
                .standardizedFileURL
            let purpose: JournalCanonicalAccessIntent.WritePurpose =
                mutation.newData == nil ? .delete : .createOrReplace
            if purposes[url.path] == nil || purpose != .delete {
                purposes[url.path] = purpose
            }
        }
        if !projections.isEmpty {
            for filename in ["entries-index.json", "trashed-entries-index.json"] {
                let path = rootURL.appendingPathComponent(filename)
                    .standardizedFileURL.path
                purposes[path] = .createOrReplace
            }
        }
        var intents = [
            JournalCanonicalAccessIntent(
                url: rootURL,
                access: .write(.namespace)
            ),
        ]
        intents += purposes.keys.sorted().map { path in
            JournalCanonicalAccessIntent(
                url: URL(fileURLWithPath: path),
                access: .write(purposes[path]!)
            )
        }
        return intents
    }

    private func projectionRecoveryPaths(
        branches: JournalEntryBranchSnapshot,
        outbox: [JournalEntryBranchOutboxRecord],
        adoptable: Set<UUID>
    ) throws -> Set<String> {
        let intents = try projectionRecoveryIntents(
            branches: branches,
            outbox: outbox,
            adoptable: adoptable
        )
        return Set(intents.map { $0.url.standardizedFileURL.path })
    }

    private func currentProjectionPlans(
        branches: JournalEntryBranchSnapshot,
        adoptable: Set<UUID>
    ) -> [JournalEntryBranchProjection] {
        var seen: Set<UUID> = []
        return branches.heads.compactMap { head in
            guard adoptable.contains(head.event.operationID),
                  seen.insert(head.event.operationID).inserted else {
                return nil
            }
            return head.event.projection
        }
    }

    /// How long another writer's operation may sit with its event delivered
    /// but its pair or receipt missing before this device finishes it.
    /// Normally the writer finishes within seconds; waiting avoids becoming a
    /// second writer of files that writer may already have replaced.
    static let foreignOperationAdoptionDelay: TimeInterval = 10 * 60

    /// Operations this device may finish projecting: its own committed
    /// intents (outbox, or events signed with this device's identity) and
    /// operations another writer abandoned long ago. A fresh foreign
    /// operation is left to its writer: replaying its bytes here could let
    /// iCloud's last-writer-wins keep them over that writer's newer edit.
    private func adoptableOperationIDs(
        branches: JournalEntryBranchSnapshot,
        outbox: [JournalEntryBranchOutboxRecord],
        branchLog: any JournalEventStore
    ) -> Set<UUID> {
        var adoptable = Set(outbox.map(\.operationID))
        let ownDevice = writerContext?.deviceIdentityDigest
        let now = (writerContext?.clock ?? SystemJournalRepositoryClock()).now()
        let eventsByOperation = Dictionary(
            grouping: branches.events,
            by: \.operationID
        )
        for head in branches.heads where head.event.projection != nil {
            let operationID = head.event.operationID
            guard !adoptable.contains(operationID),
                  let events = eventsByOperation[operationID] else { continue }
            if let ownDevice, events.allSatisfy({
                $0.writerAcknowledgement.deviceIdentityDigest == ownDevice
            }) {
                adoptable.insert(operationID)
                continue
            }
            let written = events.map { branchLog.modificationDate(of: $0) }
            guard written.allSatisfy({ $0 != nil }),
                  let newest = written.compactMap({ $0 }).max(),
                  now.timeIntervalSince(newest)
                    >= Self.foreignOperationAdoptionDelay else { continue }
            adoptable.insert(operationID)
        }
        return adoptable
    }

    private func withCanonicalMutationAccess<Value: Sendable>(
        operation: JournalRepositoryOperation,
        capabilityRuntime: Runtime? = nil,
        body: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let capabilityReadIntents = try capabilityReadIntents(
            for: capabilityRuntime
        )
        let plan = JournalCanonicalAccessPlan.mutation(
            rootURL: rootURL,
            operation: operation,
            capabilityReadIntents: capabilityReadIntents
        )
        return try await canonicalAccessCoordinator.coordinate(
            intents: plan.intents
        ) { [self] updated in
            try validateCoordinatedCanonicalAccess(
                requested: plan.intents,
                updated: updated,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            return try body()
        }
    }

    private func capabilityReadIntents(
        for runtime: Runtime?
    ) throws -> [JournalCanonicalAccessIntent] {
        guard let runtime,
              case .live(let fence, _) = runtime.capabilityBinding else {
            return []
        }
        let intents = fence.canonicalReadIntents
        guard intents.allSatisfy({ intent in
            if case .read = intent.access { return true }
            return false
        }) else {
            throw WriterFailure.writerCapabilityChanged
        }
        return intents
    }

    /// Called only after canonical coordination has granted every mutation
    /// intent and while the root-scoped exclusive lock is held. It is the first
    /// operation inside that lock: no recovery prepare, snapshot, WAL, receipt,
    /// index, or canonical entry write may precede it.
    private func validateWriterCapability(_ runtime: Runtime) throws {
        switch runtime.capabilityBinding {
        case .none:
            return
        case .isolatedTestingWithoutFence:
            return
        case .live(let fence, let expectation):
            do {
                try fence.validate(expectation)
            } catch JournalWriterCapabilityFenceError.registryUnavailable {
                throw WriterFailure.writerCheckUnavailable
            } catch {
                throw WriterFailure.writerCapabilityChanged
            }
        }
    }

    private func prepare(
        _ operation: JournalRepositoryOperation
    ) throws -> (runtime: Runtime, semanticCommand: JournalSemanticCommand) {
        guard let context = writerContext else {
            throw WriterFailure.unsupportedWriter
        }
        let encodingMode: EncodingMode
        let capabilityBinding: JournalRepositoryWriterCapabilityBinding?
        let activeBranchLog: (any JournalEventStore)?
        let authorizationLineage: JournalWriterCapabilityLineage?
        let writerAcknowledgement: JournalWriterDeviceAcknowledgement?
        switch writerPolicy {
        case .readOnlyCompatibility:
            throw WriterFailure.unsupportedWriter
        case .legacyCompatibleWrites:
            encodingMode = .legacyCompatibleV2
            capabilityBinding = nil
            activeBranchLog = nil
            authorizationLineage = nil
            writerAcknowledgement = nil
        case .activated(let activation):
            guard writerPolicy.decision(
                expectedRootIdentityDigest: context.rootIdentityDigest,
                currentDeviceIdentityDigest: context.deviceIdentityDigest,
                currentBuild: context.currentBuild
            ) == .enabled else {
                throw WriterFailure.unsupportedWriter
            }
            encodingMode = .revisionedPairV3
            let v4CurrentWriter = JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: context.deviceIdentityDigest,
                appBuild: context.currentBuild,
                protocolVersion: .branchSnapshotV4
            )
            switch writerCapabilityBinding {
            case .live(let fence, let expectation):
                guard let lineage = activation.capabilityLineage,
                      expectation.lineage == lineage,
                      expectation.currentWriter == v4CurrentWriter,
                      activation.acknowledgements.allSatisfy({
                          $0.protocolVersion >= .branchSnapshotV4
                      }),
                      let branchLog,
                      branchOutbox != nil else {
                    throw WriterFailure.writerCapabilityChanged
                }
                capabilityBinding = .live(
                    fence: fence,
                    expectation: expectation
                )
                activeBranchLog = branchLog
                authorizationLineage = lineage
                writerAcknowledgement = v4CurrentWriter
            case .isolatedTestingWithoutFence:
                let approved = activation.acknowledgements.first(where: {
                    $0.deviceIdentityDigest == context.deviceIdentityDigest
                })
                if (approved?.protocolVersion ?? .legacyPairV2) >= .branchSnapshotV4 {
                    guard let branchLog, branchOutbox != nil else {
                        throw WriterFailure.missingDependency
                    }
                    activeBranchLog = branchLog
                    authorizationLineage = activation.capabilityLineage
                        ?? JournalWriterCapabilityLineage(
                            lineageID: context.rootIdentityDigest,
                            headEventHash: context.rootIdentityDigest,
                            generation: 1
                        )
                    writerAcknowledgement = v4CurrentWriter
                } else {
                    // Narrow compatibility lane for pre-v4 isolated unit tests.
                    // A live production binding can never enter this branch.
                    activeBranchLog = nil
                    authorizationLineage = nil
                    writerAcknowledgement = nil
                }
                capabilityBinding = .isolatedTestingWithoutFence
            case .none:
                throw WriterFailure.writerCapabilityChanged
            }
        }
        guard validWriterID(context.writerID), context.currentBuild > 0 else {
            throw WriterFailure.invalidCommand
        }

        try validate(operation)
        let semanticCommand = try canonicalSemanticCommand(operation)
        guard let transaction, let exclusiveLock else {
            throw WriterFailure.missingDependency
        }
        return (
            Runtime(
                context: context,
                transaction: transaction,
                exclusiveLock: exclusiveLock,
                encodingMode: encodingMode,
                capabilityBinding: capabilityBinding,
                branchLog: activeBranchLog,
                branchOutbox: activeBranchLog == nil ? nil : branchOutbox,
                authorizationLineage: authorizationLineage,
                writerAcknowledgement: writerAcknowledgement
            ),
            semanticCommand
        )
    }

    private func validate(_ operation: JournalRepositoryOperation) throws {
        do {
            switch operation {
            case .create(let command): try command.validate()
            case .save(let command): try command.validate()
            case .setStarred(let command): try command.validate()
            case .media(let command): try command.validate()
            case .lifecycle(let command): try command.validate()
            case .batch(let command): try command.validate()
            case .resolveBranchConflict(let command): try command.validate()
            }
        } catch {
            throw WriterFailure.invalidCommand
        }
    }

    private func reconcile(
        operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        transaction: any JournalRepositoryTransactionCoordinating
    ) throws -> Reconciliation {
        switch try transaction.reconcileOperation(
            operationID: operation.operationID,
            semanticCommand: semanticCommand
        ) {
        case .alreadyApplied, .recoveredAndApplied:
            return .alreadyApplied
        case .unknown, .discardedUncommitted:
            return .proceed
        case .conflict:
            throw WriterFailure.operationPayloadMismatch
        }
    }

    private func canonicalSemanticCommand(
        _ operation: JournalRepositoryOperation
    ) throws -> JournalSemanticCommand {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        switch operation {
        case .create(var command):
            command.mediaRefs.sort(by: mediaSort)
            if var metadata = command.creationMetadata {
                metadata.pinnedMedia.sort(by: mediaSort)
                metadata.hiddenMedia.sort(by: mediaSort)
                command.creationMetadata = metadata
            }
            return .payload(try encoder.encode(SemanticEnvelope(kind: "create", payload: command)))
        case .save(let command):
            return .payload(try encoder.encode(SemanticEnvelope(kind: "save", payload: command)))
        case .setStarred(let command):
            return .payload(try encoder.encode(SemanticEnvelope(kind: "setStarred", payload: command)))
        case .media(var command):
            switch command.mutation {
            case .add(var refs):
                refs.sort(by: mediaSort)
                command.mutation = .add(refs: refs)
            case .refreshMetadata(var refs):
                refs.sort(by: mediaSort)
                command.mutation = .refreshMetadata(refs: refs)
            case .remove(var refs):
                refs.sort(by: mediaSort)
                command.mutation = .remove(refs: refs)
            case .restore(var refs):
                refs.sort(by: mediaSort)
                command.mutation = .restore(refs: refs)
            case .setPinned, .setHidden, .updateAvailability:
                break
            }
            return .payload(try encoder.encode(SemanticEnvelope(kind: "media", payload: command)))
        case .lifecycle(let command):
            return .payload(try encoder.encode(SemanticEnvelope(kind: "lifecycle", payload: command)))
        case .batch(var command):
            command.targets.sort { entryIDSort($0.entryID, $1.entryID) }
            return .payload(try encoder.encode(SemanticEnvelope(kind: "batch", payload: command)))
        case .resolveBranchConflict(var command):
            command.expectedHeadHashes.sort()
            command.expectedLocators.sort(by: locatorSort)
            switch command.resolution {
            case .snapshot(var content):
                content.mediaRefs.sort(by: mediaSort)
                content.pinnedMedia.sort(by: mediaSort)
                content.hiddenMedia.sort(by: mediaSort)
                command.resolution = .snapshot(content)
            case .tombstone:
                break
            }
            return .payload(
                try encoder.encode(
                    SemanticEnvelope(
                        kind: "resolveBranchConflict",
                        payload: command
                    )
                )
            )
        }
    }

    private struct SemanticEnvelope<Payload: Encodable>: Encodable {
        var schemaVersion = 1
        var kind: String
        var payload: Payload
    }

    private func encodePair(
        entryID: EntryID,
        locator: StorageLocator,
        body: String,
        sidecar originalSidecar: JournalSidecar,
        baseRevision: PersistedRevision,
        operationID: UUID,
        context: JournalRepositoryWriterContext,
        now: Date,
        encodingMode: EncodingMode
    ) throws -> EncodedPair {
        var sidecar = originalSidecar
        sidecar.entryID = locator.storageBasename
        sidecar.date = locator.dateString
        sidecar.lastEditedDevice = context.writerID
        sidecar.updatedAt = now

        let markdownData: Data
        let persistedRevision: PersistedRevision
        switch encodingMode {
        case .legacyCompatibleV2:
            guard try EntryID.legacyCompatible(
                storageBasename: locator.storageBasename
            ) == entryID else {
                throw WriterFailure.invalidCommand
            }
            sidecar.schemaVersion = 2
            sidecar.logicalEntryID = nil
            sidecar.revision = .legacy
            sidecar.markdownBodyDigest = nil
            persistedRevision = .legacy
            markdownData = try JournalMarkdownCodec.encodeLegacyBody(Data(body.utf8))
        case .revisionedPairV3:
            let bodyDigest = JournalMarkdownCodec.bodyDigest(for: body)
            let revision = try baseRevision.successor(
                writerID: context.writerID,
                operationID: operationID,
                observedDigest: bodyDigest
            )
            sidecar.schemaVersion = JournalSidecar.latestSupportedSchemaVersion
            sidecar.logicalEntryID = entryID
            sidecar.revision = revision
            sidecar.markdownBodyDigest = bodyDigest
            persistedRevision = revision
            markdownData = try JournalMarkdownCodec.encode(
                body: body,
                entryID: entryID,
                revision: revision
            )
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let sidecarData = try encoder.encode(sidecar)
        // The immutable branch snapshot and the canonical sidecar must share
        // one semantic value. ISO-8601 persistence intentionally rounds Date
        // values to its canonical precision; retaining the pre-encode
        // in-memory sidecar (often containing subsecond `now`) makes an
        // immediate encode/decode comparison fail before the first create can
        // commit. Rehydrate the exact bytes that the transaction will write so
        // nested media dates and entry timestamps use identical semantics.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var canonicalSidecar = try decoder.decode(
            JournalSidecar.self,
            from: sidecarData
        )
        // `createdAt` is a verified in-memory projection, not a sidecar key.
        // Carry it across this canonical encode/decode boundary so the entry
        // returned by a successful mutation does not lose its creation label.
        canonicalSidecar.createdAt = originalSidecar.createdAt.map {
            Date(
                timeIntervalSinceReferenceDate: floor(
                    $0.timeIntervalSinceReferenceDate
                )
            )
        }
        let pairDigest = pairDigest(markdownData: markdownData, sidecarData: sidecarData)
        let compareAndSave: Revision
        if persistedRevision.isLegacy {
            compareAndSave = try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: pairDigest
            )
        } else {
            compareAndSave = try Revision(
                entryID: entryID,
                locator: locator,
                persistedRevision: persistedRevision,
                observedDigest: pairDigest
            )
        }
        guard let date = DateFormatting.day(from: locator.dateString) else {
            throw WriterFailure.invalidCommand
        }
        return EncodedPair(
            markdownData: markdownData,
            sidecarData: sidecarData,
            entry: VersionedEntry(
                id: entryID,
                entry: JournalEntry(
                    date: date,
                    body: body,
                    sidecar: canonicalSidecar,
                    entryID: locator.storageBasename
                ),
                revision: compareAndSave,
                locator: locator
            )
        )
    }

    private func writeMutations(
        _ pair: EncodedPair,
        locator: StorageLocator
    ) -> [JournalFileMutation] {
        [
            JournalFileMutation(
                relativePath: relativePath(locator: locator, extension: "md"),
                newData: pair.markdownData
            ),
            JournalFileMutation(
                relativePath: relativePath(locator: locator, extension: "json"),
                newData: pair.sidecarData
            ),
        ]
    }

    /// Builds the two caches understood by pre-v3 readers while holding the
    /// repository lock. Existing valid values are merged with the canonical
    /// snapshot so temporarily nonresident index members are not discarded.
    /// Unknown or corrupt index bytes are never replaced opportunistically;
    /// they remain untouched as a typed diagnostic while canonical entry writes
    /// continue because indexes are rebuildable caches, not source of truth.
    private func loadLegacyIndexState(
        snapshot: JournalSnapshot
    ) throws -> LegacyIndexState {
        var indexedEntries = loadLegacyIndex(named: "entries-index.json")
        var indexedTrash = loadLegacyIndex(named: "trashed-entries-index.json")
        let canonicalEntries = Set(
            (snapshot.active + snapshot.trash).map(\.locator.storageBasename)
        )
        let canonicalTrash = Set(snapshot.trash.map(\.locator.storageBasename))
        if var entries = indexedEntries {
            entries.values.formUnion(canonicalEntries)
            indexedEntries = entries
        }
        if var trash = indexedTrash {
            trash.values.formUnion(canonicalTrash)
            indexedTrash = trash
        }
        if var entries = indexedEntries, let trash = indexedTrash {
            entries.values.formUnion(trash.values)
            indexedEntries = entries
        }
        if var trash = indexedTrash, let entries = indexedEntries {
            trash.values.formIntersection(entries.values)
            indexedTrash = trash
        }
        return LegacyIndexState(entries: indexedEntries, trash: indexedTrash)
    }

    private func loadLegacyIndex(named filename: String) -> LegacyIndexDocument? {
        let url = rootURL.appendingPathComponent(filename)
        do {
            switch try fileSystem.itemType(at: url) {
            case .missing:
                return LegacyIndexDocument(values: [], originalValues: nil)
            case .regularFile:
                break
            default:
                return nil
            }
        } catch {
            return nil
        }

        guard let data = try? fileSystem.readRegularFile(at: url) else {
            return nil
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
        guard let dictionary = object as? [String: Any],
              Set(dictionary.keys) == ["dates"],
              let dates = dictionary["dates"] as? [String]
        else {
            return nil
        }
        do {
            for value in dates {
                _ = try StorageLocator(legacyStorageBasename: value)
            }
        } catch {
            return nil
        }
        let values = Set(dates)
        return LegacyIndexDocument(values: values, originalValues: values)
    }

    private func legacyIndexMutations(
        _ state: LegacyIndexState
    ) throws -> [JournalFileMutation] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var mutations: [JournalFileMutation] = []
        if let entries = state.entries {
            let membershipChanged = entries.originalValues.map { $0 != entries.values }
                ?? !entries.values.isEmpty
            if membershipChanged {
                let data = try encoder.encode(
                    LegacyEntriesIndex(dates: entries.values.sorted(by: >))
                )
                mutations.append(
                    JournalFileMutation(relativePath: "entries-index.json", newData: data)
                )
            }
        }
        if let trash = state.trash {
            let membershipChanged = trash.originalValues.map { $0 != trash.values }
                ?? !trash.values.isEmpty
            if membershipChanged {
                let data = try encoder.encode(
                    LegacyEntriesIndex(dates: trash.values.sorted(by: >))
                )
                mutations.append(
                    JournalFileMutation(
                        relativePath: "trashed-entries-index.json",
                        newData: data
                    )
                )
            }
        }
        return mutations
    }

    private func deleteMutations(locator: StorageLocator) -> [JournalFileMutation] {
        [
            JournalFileMutation(
                relativePath: relativePath(locator: locator, extension: "md"),
                newData: nil
            ),
            JournalFileMutation(
                relativePath: relativePath(locator: locator, extension: "json"),
                newData: nil
            ),
        ]
    }

    private func relativePath(locator: StorageLocator, extension pathExtension: String) -> String {
        let parts = locator.dateString.split(separator: "-")
        return "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(pathExtension)"
    }

    private func pairIsMissing(_ locator: StorageLocator) throws -> Bool {
        let parts = locator.dateString.split(separator: "-")
        let directories = [
            rootURL.appendingPathComponent("entries", isDirectory: true),
            rootURL.appendingPathComponent("entries/\(parts[0])", isDirectory: true),
            rootURL.appendingPathComponent(
                "entries/\(parts[0])/\(parts[1])",
                isDirectory: true
            ),
        ]
        for directory in directories {
            switch try fileSystem.itemType(at: directory) {
            case .missing:
                return true
            case .directory:
                continue
            default:
                throw WriterFailure.destinationOccupied
            }
        }
        let month = directories.last!
        let markdown = month
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("md")
        let sidecar = month
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("json")
        return try fileSystem.itemType(at: markdown) == .missing
            && fileSystem.itemType(at: sidecar) == .missing
    }

    private func findEntry(_ id: EntryID, in snapshot: JournalSnapshot) -> VersionedEntry? {
        snapshot.active.first(where: { $0.id == id })
            ?? snapshot.trash.first(where: { $0.id == id })
    }

    private func loadBranchSnapshot() throws -> JournalEntryBranchSnapshot {
        guard let branchLog else {
            return try JournalEntryBranchGraph.validate(events: [])
        }
        do {
            let branches = try branchLog.load()
            try validateBranchAuthorizationHistory(branches)
            return branches
        } catch {
            throw JournalRepositoryError.branchHistoryInvalid
        }
    }

    private func validateBranchAuthorizationHistory(
        _ branches: JournalEntryBranchSnapshot
    ) throws {
        try validateBranchAuthorizationEvents(branches.events)
    }

    private func validateBranchAuthorizationEvents(
        _ events: [JournalEntryBranchEvent]
    ) throws {
        if case .isolatedTestingWithoutFence? = writerCapabilityBinding {
            return
        }
        try branchHistoryValidator?.validateMutationEvents(events)
    }

    private func auditedBranchSnapshot(
        _ supplied: JournalEntryBranchSnapshot
    ) throws -> (JournalEntryBranchSnapshot, CanonicalProjectionAudit) {
        var branches = supplied
        let audit = try auditCanonicalProjection(branches)
        branches.canonicalDivergences = audit.divergences
        return (branches, audit)
    }

    /// `scope` limits the check to the entries an operation writes; nil keeps
    /// the whole-journal check.
    private func requireNoCanonicalDivergence(
        _ branches: JournalEntryBranchSnapshot,
        within scope: Set<EntryID>? = nil
    ) throws -> CanonicalProjectionAudit {
        let audit = try auditCanonicalProjection(branches)
        guard !audit.divergences.contains(where: { divergence in
            scope?.contains(divergence.entryID) ?? true
        }) else {
            throw JournalRepositoryError.canonicalDivergence
        }
        return audit
    }

    /// Every entry each operation names: delivered members plus declared
    /// batch members that have not arrived yet.
    private func operationEntryIDs(
        in branches: JournalEntryBranchSnapshot
    ) -> [UUID: Set<EntryID>] {
        var result: [UUID: Set<EntryID>] = [:]
        for event in branches.events {
            result[event.operationID, default: []].insert(event.entryID)
            result[event.operationID, default: []].formUnion(
                event.operationEntryIDs ?? []
            )
        }
        return result
    }

    private func entryHolds(
        branches: JournalEntryBranchSnapshot,
        audit: CanonicalProjectionAudit
    ) -> EntryHolds {
        var holds = EntryHolds()
        holds.divergent = Set(audit.divergences.map(\.entryID))
        holds.conflicted = Set(branches.conflicts.map(\.entryID))
        let receiptOperationIDs = Set(
            branches.projectionReceipts.map(\.operationID)
        )
        var unfinished = Set(branches.incompleteOperationIDs)
            .union(audit.pendingOperationIDs)
        for head in branches.heads where head.event.projection != nil
            && !receiptOperationIDs.contains(head.event.operationID) {
            unfinished.insert(head.event.operationID)
        }
        guard !unfinished.isEmpty else {
            holds.foreignInFlight.formUnion(branches.pendingDeliveryEntryIDs)
            return holds
        }
        let entriesByOperation = operationEntryIDs(in: branches)
        let eventsByOperation = Dictionary(
            grouping: branches.events,
            by: \.operationID
        )
        let ownDevice = writerContext?.deviceIdentityDigest
        for operationID in unfinished {
            let entries = entriesByOperation[operationID] ?? []
            let isOwn = ownDevice != nil
                && (eventsByOperation[operationID] ?? []).allSatisfy {
                    $0.writerAcknowledgement.deviceIdentityDigest == ownDevice
                }
            if isOwn {
                holds.ownInFlight.formUnion(entries)
            } else {
                holds.foreignInFlight.formUnion(entries)
            }
        }
        holds.foreignInFlight.formUnion(branches.pendingDeliveryEntryIDs)
        return holds
    }

    private func auditCanonicalProjection(
        _ branches: JournalEntryBranchSnapshot
    ) throws -> CanonicalProjectionAudit {
        var divergences: [JournalEntryCanonicalDivergence] = []
        var pending: Set<UUID> = []
        var exact: Set<UUID> = []
        var semanticProjection: JournalSnapshot?
        let conflictedEntryIDs = Set(branches.conflicts.map(\.entryID))
        let conflictedOperationIDs = Set(
            branches.conflicts.flatMap { conflict in
                conflict.heads.map { $0.event.operationID }
            }
        )

        // A fork is not itself canonical divergence: the projection may match
        // any complete head until the user joins them. It must still match at
        // least one head exactly; otherwise an external writer changed bytes
        // outside the authenticated branch graph and resolution stays closed.
        for conflict in branches.conflicts {
            var observedMismatches: [JournalEntryCanonicalDivergence] = []
            var matchesHead = false
            for head in conflict.heads {
                let mismatches = try canonicalMismatches(
                    for: head,
                    branches: branches,
                    semanticProjection: &semanticProjection
                )
                if mismatches.isEmpty {
                    matchesHead = true
                    break
                }
                observedMismatches.append(contentsOf: mismatches)
            }
            if !matchesHead {
                divergences.append(contentsOf: observedMismatches)
            }
        }

        let headsByOperation = Dictionary(
            grouping: branches.heads.filter {
                !conflictedEntryIDs.contains($0.entryID)
            }
        ) { $0.event.operationID }

        for (operationID, heads) in headsByOperation {
            var mismatches: [JournalEntryCanonicalDivergence] = []
            var allCurrentExact = true
            for head in heads {
                let headMismatches = try canonicalMismatches(
                    for: head,
                    branches: branches,
                    semanticProjection: &semanticProjection
                )
                allCurrentExact = allCurrentExact && headMismatches.isEmpty
                mismatches.append(contentsOf: headMismatches)
            }

            if allCurrentExact {
                if !conflictedOperationIDs.contains(operationID) {
                    exact.insert(operationID)
                }
                continue
            }
            if branches.projectionReceipt(for: operationID) != nil {
                divergences.append(contentsOf: mismatches)
                continue
            }
            if try operationMatchesImmediateParents(
                heads: heads,
                branches: branches,
                semanticProjection: &semanticProjection
            ) {
                pending.insert(operationID)
            } else {
                divergences.append(contentsOf: mismatches)
            }
        }

        divergences.sort {
            if $0.entryID.description != $1.entryID.description {
                return $0.entryID.description < $1.entryID.description
            }
            if $0.authoritativeEventHash != $1.authoritativeEventHash {
                return $0.authoritativeEventHash < $1.authoritativeEventHash
            }
            if $0.locator.dateString != $1.locator.dateString {
                return $0.locator.dateString < $1.locator.dateString
            }
            if $0.locator.storageBasename != $1.locator.storageBasename {
                return $0.locator.storageBasename < $1.locator.storageBasename
            }
            return $0.artifact.rawValue < $1.artifact.rawValue
        }
        return CanonicalProjectionAudit(
            divergences: divergences,
            pendingOperationIDs: pending,
            exactOperationIDs: exact
        )
    }

    private func canonicalMismatches(
        for head: JournalEntryBranchHead,
        branches: JournalEntryBranchSnapshot,
        semanticProjection: inout JournalSnapshot?
    ) throws -> [JournalEntryCanonicalDivergence] {
        let locators = historicalLocators(
            for: head.entryID,
            branches: branches
        )
        if head.event.projection == nil {
            if semanticProjection == nil {
                semanticProjection = try persistence.snapshot()
            }
            guard try !baselineStateMatches(
                event: head.event,
                allLocators: locators,
                snapshot: semanticProjection!
            ) else { return [] }
            return [
                JournalEntryCanonicalDivergence(
                    entryID: head.entryID,
                    authoritativeEventHash: head.eventHash,
                    locator: try primaryLocator(for: head.event),
                    artifact: .sidecar,
                    expectation: collectionExpectation(for: head.event),
                    kind: .contentMismatch
                )
            ]
        }
        return try artifactExpectations(
            for: head.event,
            allLocators: locators
        ).compactMap { try canonicalMismatch($0) }
    }

    private func operationMatchesImmediateParents(
        heads: [JournalEntryBranchHead],
        branches: JournalEntryBranchSnapshot,
        semanticProjection: inout JournalSnapshot?
    ) throws -> Bool {
        let eventsByHash = Dictionary(
            uniqueKeysWithValues: branches.events.map { ($0.selfHash, $0) }
        )
        for head in heads {
            let locators = historicalLocators(
                for: head.entryID,
                branches: branches
            )
            guard !head.event.parentEventHashes.isEmpty else {
                guard try allArtifactsAreAbsent(
                    entryID: head.entryID,
                    eventHash: head.eventHash,
                    operationID: head.event.operationID,
                    locators: locators
                ) else { return false }
                continue
            }
            var matchedParent = false
            for parentHash in head.event.parentEventHashes {
                guard let parent = eventsByHash[parentHash] else {
                    return false
                }
                if parent.projection == nil {
                    if semanticProjection == nil {
                        semanticProjection = try persistence.snapshot()
                    }
                    if try baselineStateMatches(
                        event: parent,
                        allLocators: locators,
                        snapshot: semanticProjection!
                    ) {
                        matchedParent = true
                        break
                    }
                    continue
                }
                let expectations = try artifactExpectations(
                    for: parent,
                    allLocators: locators
                )
                if try expectations.allSatisfy({ expectation in
                    try canonicalMismatch(expectation) == nil
                }) {
                    matchedParent = true
                    break
                }
            }
            guard matchedParent else { return false }
        }
        return true
    }

    private func artifactExpectations(
        for event: JournalEntryBranchEvent,
        allLocators: [StorageLocator]
    ) throws -> [CanonicalArtifactExpectation] {
        let currentLocator: StorageLocator?
        let currentCollection: JournalCanonicalProjectionExpectation
        switch event.payload {
        case .snapshot(let content):
            currentLocator = content.locator
            currentCollection = collectionExpectation(for: event)
        case .tombstone:
            currentLocator = nil
            currentCollection = .absent
        }
        let byPath = Dictionary(
            uniqueKeysWithValues: (event.projection?.mutations ?? []).map {
                ($0.relativePath, $0.newData)
            }
        )
        var result: [CanonicalArtifactExpectation] = []
        for locator in allLocators {
            for artifact in [
                JournalCanonicalProjectionArtifact.markdown,
                .sidecar,
            ] {
                let path = relativePath(
                    locator: locator,
                    extension: artifact == .markdown ? "md" : "json"
                )
                let data: CanonicalArtifactData
                let collection: JournalCanonicalProjectionExpectation
                if locator == currentLocator {
                    guard let wrapped = byPath[path],
                          let expected = wrapped else {
                        throw JournalRepositoryError.branchHistoryInvalid
                    }
                    data = .present(expected)
                    collection = currentCollection
                } else {
                    data = .absent
                    collection = .absent
                }
                result.append(
                    CanonicalArtifactExpectation(
                        entryID: event.entryID,
                        eventHash: event.selfHash,
                        operationID: event.operationID,
                        locator: locator,
                        artifact: artifact,
                        collection: collection,
                        data: data
                    )
                )
            }
        }
        return result
    }

    private func canonicalMismatch(
        _ expectation: CanonicalArtifactExpectation
    ) throws -> JournalEntryCanonicalDivergence? {
        let pathExtension = expectation.artifact == .markdown ? "md" : "json"
        let url = rootURL.appendingPathComponent(
            relativePath(
                locator: expectation.locator,
                extension: pathExtension
            )
        )
        let type: JournalFileSystemItemType
        do {
            type = try fileSystem.itemType(at: url)
        } catch {
            throw JournalRepositoryError.recoveryRequired
        }
        let kind: JournalCanonicalDivergenceKind?
        switch (expectation.data, type) {
        case (.absent, .missing):
            kind = nil
        case (.absent, .regularFile):
            kind = .unexpectedFile
        case (.absent, _):
            kind = .unsafeItem
        case (.present, .missing):
            kind = .expectedFileMissing
        case (.present(let expected), .regularFile):
            do {
                kind = try fileSystem.readRegularFile(at: url) == expected
                    ? nil
                    : .contentMismatch
            } catch {
                throw JournalRepositoryError.recoveryRequired
            }
        case (.present, _):
            kind = .unsafeItem
        }
        return kind.map {
            JournalEntryCanonicalDivergence(
                entryID: expectation.entryID,
                authoritativeEventHash: expectation.eventHash,
                locator: expectation.locator,
                artifact: expectation.artifact,
                expectation: expectation.collection,
                kind: $0
            )
        }
    }

    private func allArtifactsAreAbsent(
        entryID: EntryID,
        eventHash: String,
        operationID: UUID,
        locators: [StorageLocator]
    ) throws -> Bool {
        for locator in locators {
            for artifact in [
                JournalCanonicalProjectionArtifact.markdown,
                .sidecar,
            ] {
                let expectation = CanonicalArtifactExpectation(
                    entryID: entryID,
                    eventHash: eventHash,
                    operationID: operationID,
                    locator: locator,
                    artifact: artifact,
                    collection: .absent,
                    data: .absent
                )
                guard try canonicalMismatch(expectation) == nil else {
                    return false
                }
            }
        }
        return true
    }

    private func baselineStateMatches(
        event: JournalEntryBranchEvent,
        allLocators: [StorageLocator],
        snapshot: JournalSnapshot
    ) throws -> Bool {
        guard case .snapshot(let content) = event.payload,
              let actual = findEntry(event.entryID, in: snapshot) else {
            return false
        }
        let authoritative = try content.reconstructedVersionedEntry(
            entryID: event.entryID
        )
        guard try actual.isLegacyBaselineEquivalent(to: authoritative) else {
            return false
        }
        for locator in allLocators where locator != content.locator {
            guard try allArtifactsAreAbsent(
                entryID: event.entryID,
                eventHash: event.selfHash,
                operationID: event.operationID,
                locators: [locator]
            ) else { return false }
        }
        return true
    }

    private func historicalLocators(
        for entryID: EntryID,
        branches: JournalEntryBranchSnapshot
    ) -> [StorageLocator] {
        let values = branches.events.lazy
            .filter { $0.entryID == entryID }
            .flatMap { event -> [StorageLocator] in
                switch event.payload {
                case .snapshot(let content): [content.locator]
                case .tombstone(let tombstone): tombstone.deletedLocators
                }
            }
        return Array(Set(values)).sorted {
            if $0.dateString != $1.dateString {
                return $0.dateString < $1.dateString
            }
            return $0.storageBasename < $1.storageBasename
        }
    }

    private func primaryLocator(
        for event: JournalEntryBranchEvent
    ) throws -> StorageLocator {
        switch event.payload {
        case .snapshot(let content): return content.locator
        case .tombstone(let tombstone):
            guard let locator = tombstone.deletedLocators.first else {
                throw JournalRepositoryError.branchHistoryInvalid
            }
            return locator
        }
    }

    private func collectionExpectation(
        for event: JournalEntryBranchEvent
    ) -> JournalCanonicalProjectionExpectation {
        switch event.payload {
        case .snapshot(let content):
            return ((try? content.isTrashed) == true) ? .trash : .active
        case .tombstone:
            return .absent
        }
    }

    /// Strict view for an operation. `scope` names the entries it writes:
    /// holds there fail closed, while an unrelated fork is left out of the
    /// result instead of blocking the write. Nil scope is whole-journal.
    private func authoritativeSnapshot(
        projection: JournalSnapshot,
        branches: JournalEntryBranchSnapshot,
        allowingIncomplete operationID: UUID? = nil,
        scope: Set<EntryID>? = nil
    ) throws -> JournalSnapshot {
        _ = try requireNoCanonicalDivergence(branches, within: scope)
        if !branches.incompleteOperationIDs.isEmpty {
            let entriesByOperation = operationEntryIDs(in: branches)
            guard branches.incompleteOperationIDs.allSatisfy({ incomplete in
                incomplete == operationID
                    || scope.map {
                        (entriesByOperation[incomplete] ?? []).isDisjoint(with: $0)
                    } == true
            }) else {
                throw JournalRepositoryError.recoveryRequired
            }
        }
        if let conflict = branches.conflicts.first(where: {
            scope?.contains($0.entryID) ?? true
        }) {
            throw JournalRepositoryError.branchConflict(conflict.entryID)
        }
        let unrelatedConflicts = Set(branches.conflicts.map(\.entryID))
        return try projectedSnapshot(
            projection: projection,
            branches: branches,
            heads: branches.heads.filter {
                !unrelatedConflicts.contains($0.entryID)
            },
            issues: projection.issues
        )
    }

    /// The journal as readers see it. Every branch-managed entry is built
    /// from authenticated history, never from files that disagree with it,
    /// so showing a held entry exposes nothing unauthenticated. Each hold is
    /// a typed per-entry issue: one fork, divergent pair, or delivery still
    /// in flight must not blank the whole journal. Writes stay closed for
    /// those entries in the operation paths.
    private func readableSnapshot(
        projection: JournalSnapshot,
        branches: JournalEntryBranchSnapshot
    ) throws -> JournalSnapshot {
        let audit = try auditCanonicalProjection(branches)
        let holds = entryHolds(branches: branches, audit: audit)
        var semanticProjection: JournalSnapshot? = projection
        let conflicted = Set(branches.conflicts.map(\.entryID))
        var heads = branches.heads.filter { !conflicted.contains($0.entryID) }
        for conflict in branches.conflicts {
            if let representative = try readableConflictHead(
                conflict,
                branches: branches,
                semanticProjection: &semanticProjection
            ) {
                heads.append(representative)
            }
        }
        var issues = projection.issues
        func hold(_ entryIDs: Set<EntryID>, _ kind: JournalIssue.Kind) {
            for entryID in entryIDs.sorted(by: entryIDSort) {
                issues.append(
                    JournalIssue(entryID: entryID, kind: kind, component: .revision)
                )
            }
        }
        hold(holds.divergent, .canonicalDivergence)
        hold(holds.conflicted, .branchConflict)
        hold(
            holds.ownInFlight.union(holds.foreignInFlight)
                .subtracting(holds.divergent)
                .subtracting(holds.conflicted),
            .syncPending
        )
        return try projectedSnapshot(
            projection: projection,
            branches: branches,
            heads: heads,
            issues: issues
        )
    }

    /// The version a reader sees for a forked entry until the user merges:
    /// the edit whose files are on disk, else the newest edit. An edit is
    /// preferred over a deletion so a delete-versus-edit fork never hides
    /// the text that still needs a decision.
    private func readableConflictHead(
        _ conflict: JournalEntryBranchConflict,
        branches: JournalEntryBranchSnapshot,
        semanticProjection: inout JournalSnapshot?
    ) throws -> JournalEntryBranchHead? {
        let edits = conflict.heads.filter {
            if case .snapshot = $0.event.payload { return true }
            return false
        }
        for head in edits where try canonicalMismatches(
            for: head,
            branches: branches,
            semanticProjection: &semanticProjection
        ).isEmpty {
            return head
        }
        return try edits.max { lhs, rhs in
            let left = try revisionOrder(of: lhs)
            let right = try revisionOrder(of: rhs)
            if left != right { return left < right }
            return lhs.eventHash < rhs.eventHash
        }
    }

    private func revisionOrder(of head: JournalEntryBranchHead) throws -> UInt64 {
        guard case .snapshot(let content) = head.event.payload else { return 0 }
        return try content.reconstructedVersionedEntry(entryID: head.entryID)
            .entry.sidecar.revision.sequence
    }

    private func projectedSnapshot(
        projection: JournalSnapshot,
        branches: JournalEntryBranchSnapshot,
        heads: [JournalEntryBranchHead],
        issues: [JournalIssue]
    ) throws -> JournalSnapshot {
        let managedEntryIDs = Set(branches.events.map(\.entryID))
        let creationDatesByEntryID = branches.verifiedCreationDates()
        var active = projection.active.filter { !managedEntryIDs.contains($0.id) }
        var trash = projection.trash.filter { !managedEntryIDs.contains($0.id) }
        for head in heads {
            switch head.event.payload {
            case .tombstone:
                continue
            case .snapshot(let content):
                var entry: VersionedEntry
                do {
                    entry = try content.reconstructedVersionedEntry(
                        entryID: head.entryID
                    )
                } catch {
                    throw JournalRepositoryError.branchHistoryInvalid
                }
                entry.entry.sidecar.createdAt = creationDatesByEntryID[head.entryID]
                if entry.entry.sidecar.isTrashed {
                    trash.append(entry)
                } else {
                    active.append(entry)
                }
            }
        }
        active.sort(by: authoritativeEntrySort)
        trash.sort(by: authoritativeEntrySort)
        return JournalSnapshot(
            active: active,
            trash: trash,
            issues: issues
        )
    }

    private func authoritativeEntrySort(
        _ lhs: VersionedEntry,
        _ rhs: VersionedEntry
    ) -> Bool {
        if lhs.entry.date != rhs.entry.date {
            return lhs.entry.date > rhs.entry.date
        }
        return lhs.locator.storageBasename > rhs.locator.storageBasename
    }

    private func semanticDigest(_ command: JournalSemanticCommand) throws -> String {
        switch command {
        case .payload(let payload):
            return SHA256.hash(data: payload)
                .map { String(format: "%02x", $0) }
                .joined()
        case .digest(let value):
            let normalized = value.lowercased()
            guard normalized.count == 64,
                  normalized.unicodeScalars.allSatisfy({
                      CharacterSet(charactersIn: "0123456789abcdef").contains($0)
                  }) else {
                throw WriterFailure.invalidCommand
            }
            return normalized
        }
    }

    private func branchProjection(
        _ mutations: [JournalFileMutation]
    ) throws -> JournalEntryBranchProjection {
        // Legacy index JSON is a rebuildable cache whose global membership
        // cannot be authenticated by an entry-local causal graph. Keep it in
        // the immediate canonical transaction, but never persist or replay it
        // as authoritative branch projection data.
        try JournalEntryBranchProjection(
            mutations: mutations.filter {
                $0.relativePath.hasPrefix("entries/")
            }.map {
                JournalEntryBranchProjectionMutation(
                    relativePath: $0.relativePath,
                    newData: $0.newData
                )
            }
        )
    }

    private func projectAuthoritativeBranchOperation(
        events: [JournalEntryBranchEvent],
        branches: JournalEntryBranchSnapshot,
        transaction: any JournalRepositoryTransactionCoordinating
    ) throws {
        guard let first = events.first,
              let projection = first.projection,
              events.allSatisfy({
                  $0.semanticCommandDigest == first.semanticCommandDigest
                    && $0.projection == projection
              }) else {
            throw WriterFailure.recoveryRequired
        }
        do {
            var mutations = projection.mutations.map {
                JournalFileMutation(
                    relativePath: $0.relativePath,
                    newData: $0.newData
                )
            }
            mutations += try derivedLegacyIndexRecoveryMutations(
                events: events,
                branches: branches
            )
            _ = try transaction.execute(
                operationID: first.operationID,
                mutations: mutations,
                semanticCommand: .digest(first.semanticCommandDigest),
                failureMode: .cleanupBeforeDecision
            )
        } catch {
            // Once every operation event is durable, canonical projection is
            // retryable derived state. No projection-layer error can prove the
            // logical operation was not applied.
            throw JournalTransactionError.operationOutcomePending
        }
    }

    /// Global legacy indexes are rebuildable caches, so their bytes are not
    /// trusted from an entry-local branch event. Recovery derives only the
    /// operation's locator delta from authenticated payloads and applies that
    /// delta to the currently valid cache while canonical access is held.
    private func derivedLegacyIndexRecoveryMutations(
        events: [JournalEntryBranchEvent],
        branches: JournalEntryBranchSnapshot
    ) throws -> [JournalFileMutation] {
        var state = try loadLegacyIndexState(snapshot: persistence.snapshot())
        let byHash = Dictionary(
            uniqueKeysWithValues: branches.events.map { ($0.selfHash, $0) }
        )
        for event in events {
            switch event.payload {
            case .snapshot(let content):
                for parentHash in event.parentEventHashes {
                    guard let parent = byHash[parentHash] else {
                        throw JournalRepositoryError.branchHistoryInvalid
                    }
                    switch parent.payload {
                    case .snapshot(let parentContent):
                        if parentContent.locator != content.locator {
                            state.remove(parentContent.locator)
                        }
                    case .tombstone(let tombstone):
                        for locator in tombstone.deletedLocators {
                            state.remove(locator)
                        }
                    }
                }
                state.include(content.locator, isTrashed: try content.isTrashed)
            case .tombstone(let tombstone):
                for locator in tombstone.deletedLocators {
                    state.remove(locator)
                }
            }
        }
        return try legacyIndexMutations(state)
    }

    private func existingAuthoritativeOperation(
        _ operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        runtime: Runtime,
        context: inout BranchMutationContext?
    ) throws -> Bool {
        guard runtime.usesAuthoritativeBranches else {
            return false
        }
        let branches = try branchState(
            runtime: runtime,
            context: context,
            allowingIncomplete: operation.operationID
        )
        let matching = branches.events.filter {
            $0.operationID == operation.operationID
        }
        guard !matching.isEmpty else {
            guard incompleteOperations(
                in: branches,
                touching: Set(operation.entryIDs),
                excluding: nil
            ).isEmpty else {
                throw WriterFailure.recoveryRequired
            }
            return false
        }
        let digest = try semanticDigest(semanticCommand)
        guard matching.allSatisfy({ $0.semanticCommandDigest == digest }) else {
            throw WriterFailure.operationPayloadMismatch
        }
        let expectedIDs = Set(operation.entryIDs)
        let declaredIDs = Set(matching.first?.operationEntryIDs ?? [matching[0].entryID])
        guard declaredIDs == expectedIDs,
              matching.allSatisfy({
                  Set($0.operationEntryIDs ?? [$0.entryID]) == expectedIDs
              }) else {
            throw WriterFailure.operationPayloadMismatch
        }
        let actualIDs = Set(matching.map(\.entryID))
        guard actualIDs.isSubset(of: expectedIDs) else {
            throw WriterFailure.operationPayloadMismatch
        }
        guard actualIDs == expectedIDs,
              !branches.incompleteOperationIDs.contains(operation.operationID) else {
            // A crash-partial batch has not become authoritative. The command
            // retry may append its remaining exact members before projection.
            return false
        }
        return true
    }

    private func reconcileCurrentBranchHeads(
        entryIDs: [EntryID],
        runtime: Runtime,
        excluding operationID: UUID,
        context: inout BranchMutationContext?
    ) throws {
        guard runtime.usesAuthoritativeBranches else { return }
        let branches = try branchState(
            runtime: runtime,
            context: context,
            allowingIncomplete: operationID
        )
        let requested = Set(entryIDs)
        let audit = try requireNoCanonicalDivergence(branches, within: requested)
        let requestedHeadOperations = Set(
            branches.heads.lazy
                .filter { requested.contains($0.entryID) }
                .map { $0.event.operationID }
        )
        guard requestedHeadOperations.isDisjoint(
            with: audit.pendingOperationIDs
        ) else {
            // Recovery must restart with a coordination plan containing every
            // path of the pending operation (including other batch members).
            throw JournalTransactionError.operationOutcomePending
        }
    }

    private func makeConflictResolutionBranchContext(
        runtime: Runtime
    ) throws -> BranchMutationContext {
        guard runtime.usesAuthoritativeBranches,
              let branchLog = runtime.branchLog else {
            throw WriterFailure.unsupportedWriter
        }
        do {
            let snapshot = try branchLog.load()
            try validateBranchAuthorizationHistory(snapshot)
            guard snapshot.incompleteOperationIDs.isEmpty,
                  (try runtime.branchOutbox?.load() ?? []).isEmpty else {
                throw JournalTransactionError.operationOutcomePending
            }
            let receiptOperationIDs = Set(
                snapshot.projectionReceipts.map(\.operationID)
            )
            let projectedHeadOperationIDs = Set(
                snapshot.heads.compactMap { head in
                    head.event.projection == nil
                        ? nil
                        : head.event.operationID
                }
            )
            guard projectedHeadOperationIDs.isSubset(
                of: receiptOperationIDs
            ) else {
                throw JournalTransactionError.operationOutcomePending
            }
            return BranchMutationContext(snapshot: snapshot)
        } catch let failure as WriterFailure {
            throw failure
        } catch let failure as JournalTransactionError {
            throw failure
        } catch let error as JournalEntryBranchLogError {
            if case .operationPayloadMismatch = error {
                throw WriterFailure.operationPayloadMismatch
            }
            throw WriterFailure.recoveryRequired
        } catch {
            throw WriterFailure.recoveryRequired
        }
    }

    private func existingConflictResolutionOperation(
        _ operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        context: BranchMutationContext
    ) throws -> Bool {
        let matching = context.snapshot.events.filter {
            $0.operationID == operation.operationID
        }
        guard !matching.isEmpty else { return false }
        guard matching.count == 1,
              matching[0].entryID == operation.entryIDs.first,
              matching[0].semanticCommandDigest
                == (try semanticDigest(semanticCommand)),
              matching[0].operationEntryIDs == nil,
              !context.snapshot.incompleteOperationIDs.contains(
                operation.operationID
              ) else {
            throw WriterFailure.operationPayloadMismatch
        }
        return true
    }

    private func validateConflictResolutionSelection(
        _ command: ResolveBranchConflictCommand,
        branches: JournalEntryBranchSnapshot
    ) throws {
        let matchingConflicts = branches.conflicts.filter {
            $0.entryID == command.entryID
        }
        guard matchingConflicts.count == 1,
              let conflict = matchingConflicts.first,
              conflict.heads.map(\.eventHash).sorted()
                == command.expectedHeadHashes else {
            throw WriterFailure.branchConflict
        }
        let locators = historicalLocators(
            for: command.entryID,
            branches: branches
        )
        guard locators == command.expectedLocators else {
            throw WriterFailure.branchConflict
        }

        // The target entry is intentionally allowed to disagree with either
        // conflicting projection. Every unrelated authoritative entry must
        // still be exact and fully projected before a merge may overwrite the
        // target's covered locators.
        var unrelated = try JournalEntryBranchGraph.validate(
            events: branches.events.filter { $0.entryID != command.entryID }
        )
        let unrelatedOperationIDs = Set(
            unrelated.events.map(\.operationID)
        )
        unrelated.projectionReceipts = branches.projectionReceipts.filter {
            unrelatedOperationIDs.contains($0.operationID)
        }
        // Another forked entry whose files match neither version is its own
        // merge to make; it must not make this one impossible (and vice
        // versa). Any other divergence still closes resolution.
        let unrelatedAudit = try auditCanonicalProjection(unrelated)
        let otherForks = Set(unrelated.conflicts.map(\.entryID))
        guard unrelatedAudit.divergences.allSatisfy({
            otherForks.contains($0.entryID)
        }) else {
            throw JournalRepositoryError.canonicalDivergence
        }
        guard unrelated.incompleteOperationIDs.isEmpty,
              unrelatedAudit.pendingOperationIDs.isEmpty else {
            throw WriterFailure.recoveryRequired
        }
    }

    private func highestConflictRevision(
        entryID: EntryID,
        branches: JournalEntryBranchSnapshot
    ) throws -> VersionedEntry {
        let entries = try branches.events.compactMap {
            event -> VersionedEntry? in
            guard event.entryID == entryID,
                  case .snapshot(let content) = event.payload else {
                return nil
            }
            return try content.reconstructedVersionedEntry(entryID: entryID)
        }
        guard let highest = entries.max(by: { lhs, rhs in
            let left = lhs.entry.sidecar.revision
            let right = rhs.entry.sidecar.revision
            if left.sequence != right.sequence {
                return left.sequence < right.sequence
            }
            return (left.operationID?.uuidString ?? "")
                < (right.operationID?.uuidString ?? "")
        }) else {
            throw WriterFailure.branchConflict
        }
        return highest
    }

    private func conflictResolutionTombstoneEvent(
        command: ResolveBranchConflictCommand,
        operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        projection: JournalEntryBranchProjection,
        runtime: Runtime
    ) throws -> JournalEntryBranchEvent {
        guard let lineage = runtime.authorizationLineage,
              let acknowledgement = runtime.writerAcknowledgement else {
            throw WriterFailure.writerCapabilityChanged
        }
        return try JournalEntryBranchEvent.tombstone(
            operationID: command.operationID,
            semanticCommandDigest: semanticDigest(semanticCommand),
            entryID: command.entryID,
            parentEventHashes: command.expectedHeadHashes,
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            projection: projection,
            deletedLocators: command.expectedLocators
        )
    }

    private func appendConflictResolutionEvent(
        _ event: JournalEntryBranchEvent,
        runtime: Runtime,
        context: inout BranchMutationContext
    ) throws {
        guard let branchLog = runtime.branchLog else {
            throw WriterFailure.recoveryRequired
        }
        do {
            let updated = try branchLog.appendBatch(
                [event],
                validatedAgainst: context.snapshot
            )
            guard updated.events.contains(where: {
                $0.selfHash == event.selfHash
            }), !updated.incompleteOperationIDs.contains(event.operationID)
            else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: updated,
                scope: context.scope
            )
        } catch let error as JournalEntryBranchLogError {
            if case .operationPayloadMismatch = error {
                throw WriterFailure.operationPayloadMismatch
            }
            guard let confirmed = try? branchLog.load(),
                  confirmed.events.contains(where: {
                      $0.selfHash == event.selfHash
                  }), !confirmed.incompleteOperationIDs.contains(
                    event.operationID
                  ) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: confirmed,
                scope: context.scope
            )
        } catch {
            guard let confirmed = try? branchLog.load(),
                  confirmed.events.contains(where: {
                      $0.selfHash == event.selfHash
                  }), !confirmed.incompleteOperationIDs.contains(
                    event.operationID
                  ) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: confirmed,
                scope: context.scope
            )
        }
    }

    private func alreadyAppliedConflictResolution(
        _ command: ResolveBranchConflictCommand,
        branches: JournalEntryBranchSnapshot
    ) throws -> RepositoryResult<LifecycleValue> {
        do {
            if let entry = try branches.reconstructedVersionedEntry(
                for: command.entryID
            ) {
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: .entry(entry)
                )
            }
            return .alreadyApplied(
                operationID: command.operationID,
                value: .deleted(command.entryID)
            )
        } catch JournalEntryBranchLogError.conflictingHeads {
            throw WriterFailure.branchConflict
        } catch {
            throw WriterFailure.recoveryRequired
        }
    }

    /// Only holds on the entries this operation writes close it. A fork,
    /// divergent pair, or unfinished operation elsewhere stays that entry's
    /// hold, so one entry can no longer lock writing for the whole journal.
    private func makeBranchMutationContext(
        runtime: Runtime,
        scope: Set<EntryID>
    ) throws -> BranchMutationContext? {
        guard runtime.usesAuthoritativeBranches else { return nil }
        guard let branchLog = runtime.branchLog else {
            throw WriterFailure.recoveryRequired
        }
        do {
            let snapshot = try branchLog.load()
            try validateBranchAuthorizationHistory(snapshot)
            let audit = try auditCanonicalProjection(snapshot)
            let holds = entryHolds(branches: snapshot, audit: audit)
            guard holds.divergent.isDisjoint(with: scope) else {
                throw WriterFailure.canonicalDivergence
            }
            guard holds.conflicted.isDisjoint(with: scope) else {
                throw WriterFailure.branchConflict
            }
            // Recovery has just finished everything this device owns, so an
            // own hold here means that recovery could not finish it.
            guard holds.ownInFlight.isDisjoint(with: scope) else {
                throw WriterFailure.recoveryRequired
            }
            guard holds.foreignInFlight.isDisjoint(with: scope) else {
                throw WriterFailure.entryStillArriving
            }
            return BranchMutationContext(snapshot: snapshot, scope: scope)
        } catch let failure as WriterFailure {
            throw failure
        } catch JournalRepositoryError.canonicalDivergence {
            throw WriterFailure.canonicalDivergence
        } catch let error as JournalEntryBranchLogError {
            if case .operationPayloadMismatch = error {
                throw WriterFailure.operationPayloadMismatch
            }
            throw WriterFailure.recoveryRequired
        } catch {
            throw WriterFailure.recoveryRequired
        }
    }

    private func branchState(
        runtime: Runtime,
        context: BranchMutationContext?,
        allowingIncomplete operationID: UUID? = nil
    ) throws -> JournalEntryBranchSnapshot {
        guard runtime.usesAuthoritativeBranches else {
            return try JournalEntryBranchGraph.validate(events: [])
        }
        guard let context else {
            throw WriterFailure.recoveryRequired
        }
        let branches = context.snapshot
        guard !branches.conflicts.contains(where: {
            context.scope.contains($0.entryID)
        }) else {
            throw WriterFailure.branchConflict
        }
        guard incompleteOperations(
            in: branches,
            touching: context.scope,
            excluding: operationID
        ).isEmpty else {
            throw WriterFailure.recoveryRequired
        }
        return branches
    }

    /// Crash-partial operations that name any entry in `scope`. Their events
    /// are never heads, so writing one of their entries could fork the
    /// operation once it completes; other entries are unaffected.
    private func incompleteOperations(
        in branches: JournalEntryBranchSnapshot,
        touching scope: Set<EntryID>,
        excluding operationID: UUID?
    ) -> [UUID] {
        let candidates = branches.incompleteOperationIDs.filter {
            $0 != operationID
        }
        guard !candidates.isEmpty else { return [] }
        let entriesByOperation = operationEntryIDs(in: branches)
        return candidates.filter {
            !(entriesByOperation[$0] ?? []).isDisjoint(with: scope)
        }
    }

    private func parentHashes(
        for entry: VersionedEntry?,
        entryID: EntryID,
        runtime: Runtime,
        operationID: UUID,
        context: inout BranchMutationContext?
    ) throws -> [String] {
        guard let branchLog = runtime.branchLog else { return [] }
        var branches = try branchState(
            runtime: runtime,
            context: context,
            allowingIncomplete: operationID
        )
        let heads = branches.heads(for: entryID)
        if let head = heads.first {
            guard heads.count == 1 else { throw WriterFailure.branchConflict }
            return [head.eventHash]
        }
        guard let entry else { return [] }

        let sidecarData = try fileSystem.readRegularFile(
            at: rootURL.appendingPathComponent(
                relativePath(locator: entry.locator, extension: "json")
            )
        )
        let baseline = try JournalEntryBranchEvent.deterministicBaseline(
            for: entry,
            canonicalSidecarJSON: sidecarData
        )
        do {
            let updated = try branchLog.appendBatch(
                [baseline],
                validatedAgainst: branches
            )
            context = BranchMutationContext(
                snapshot: updated,
                scope: context?.scope ?? []
            )
        } catch {
            guard let confirmed = try? branchLog.load(),
                  confirmed.events.contains(where: {
                      $0.selfHash == baseline.selfHash
                  }) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: confirmed,
                scope: context?.scope ?? []
            )
        }
        branches = try branchState(
            runtime: runtime,
            context: context,
            allowingIncomplete: operationID
        )
        guard branches.heads(for: entryID).map(\.eventHash) == [baseline.selfHash] else {
            throw WriterFailure.branchConflict
        }
        return [baseline.selfHash]
    }

    private func appendAuthoritativeEvents(
        _ events: [JournalEntryBranchEvent],
        runtime: Runtime,
        context: inout BranchMutationContext?
    ) throws {
        guard let branchLog = runtime.branchLog else { return }
        guard let firstEvent = events.first else {
            throw WriterFailure.invalidCommand
        }
        let outboxRecord: JournalEntryBranchOutboxRecord?
        if events.count > 1 {
            guard let outbox = runtime.branchOutbox else {
                throw WriterFailure.missingDependency
            }
            let record = try JournalEntryBranchOutboxRecord.make(events: events)
            do {
                try outbox.persist(record)
            } catch JournalRepositoryError.canonicalDivergence {
                throw WriterFailure.canonicalDivergence
            } catch {
                throw JournalTransactionError.operationOutcomePending
            }
            outboxRecord = record
        } else {
            outboxRecord = nil
        }
        let current = try branchState(
            runtime: runtime,
            context: context,
            allowingIncomplete: firstEvent.operationID
        )
        let expectedHashes = Set(events.map(\.selfHash))
        do {
            let updated = try branchLog.appendBatch(
                events,
                validatedAgainst: current
            )
            let storedHashes = Set(updated.events.filter {
                $0.operationID == firstEvent.operationID
            }.map(\.selfHash))
            guard storedHashes == expectedHashes,
                  !updated.incompleteOperationIDs.contains(firstEvent.operationID) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: updated,
                scope: context?.scope ?? []
            )
            if let outboxRecord {
                do {
                    try runtime.branchOutbox?.remove(
                        operationID: outboxRecord.operationID
                    )
                } catch {
                    throw JournalTransactionError.operationOutcomePending
                }
            }
        } catch let error as JournalEntryBranchLogError {
            if case .operationPayloadMismatch = error {
                throw WriterFailure.operationPayloadMismatch
            }
            guard let confirmed = try? branchLog.load(),
                  Set(confirmed.events.filter {
                      $0.operationID == firstEvent.operationID
                  }.map(\.selfHash)) == expectedHashes,
                  !confirmed.incompleteOperationIDs.contains(firstEvent.operationID) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: confirmed,
                scope: context?.scope ?? []
            )
            if let outboxRecord,
               !confirmed.incompleteOperationIDs.contains(
                    outboxRecord.operationID
               ) {
                try? runtime.branchOutbox?.remove(
                    operationID: outboxRecord.operationID
                )
            }
        } catch {
            guard let confirmed = try? branchLog.load(),
                  Set(confirmed.events.filter {
                      $0.operationID == firstEvent.operationID
                  }.map(\.selfHash)) == expectedHashes,
                  !confirmed.incompleteOperationIDs.contains(firstEvent.operationID) else {
                throw JournalTransactionError.operationOutcomePending
            }
            context = BranchMutationContext(
                snapshot: confirmed,
                scope: context?.scope ?? []
            )
            if let outboxRecord,
               !confirmed.incompleteOperationIDs.contains(
                    outboxRecord.operationID
               ) {
                try? runtime.branchOutbox?.remove(
                    operationID: outboxRecord.operationID
                )
            }
        }
    }

    private func recordProjectionComplete(
        events: [JournalEntryBranchEvent],
        runtime: Runtime,
        context: inout BranchMutationContext?
    ) throws {
        guard runtime.usesAuthoritativeBranches else { return }
        guard let first = events.first,
              let branchLog = runtime.branchLog,
              var snapshot = context?.snapshot else {
            throw JournalTransactionError.operationOutcomePending
        }
        do {
            let audit = try requireNoCanonicalDivergence(
                snapshot,
                within: Set(events.map(\.entryID))
            )
            guard audit.exactOperationIDs.contains(first.operationID) else {
                throw JournalTransactionError.operationOutcomePending
            }
            let operationEvents = snapshot.events.filter {
                $0.operationID == first.operationID
            }
            guard Set(operationEvents.map(\.selfHash))
                    == Set(events.map(\.selfHash)) else {
                throw JournalTransactionError.operationOutcomePending
            }
            let receipt = try branchLog.recordProjectionComplete(
                events: operationEvents
            )
            snapshot.projectionReceipts.removeAll {
                $0.operationID == receipt.operationID
            }
            snapshot.projectionReceipts.append(receipt)
            snapshot.projectionReceipts.sort {
                $0.operationID.uuidString < $1.operationID.uuidString
            }
            context = BranchMutationContext(
                snapshot: snapshot,
                scope: context?.scope ?? []
            )
        } catch JournalRepositoryError.canonicalDivergence {
            throw WriterFailure.canonicalDivergence
        } catch let failure as WriterFailure {
            throw failure
        } catch JournalRepositoryError.canonicalDivergence {
            throw WriterFailure.canonicalDivergence
        } catch {
            throw JournalTransactionError.operationOutcomePending
        }
    }

    private func snapshotBranchEvent(
        entry: VersionedEntry,
        parents: [String],
        operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        projection: JournalEntryBranchProjection,
        runtime: Runtime
    ) throws -> JournalEntryBranchEvent {
        guard let lineage = runtime.authorizationLineage,
              let acknowledgement = runtime.writerAcknowledgement else {
            throw WriterFailure.writerCapabilityChanged
        }
        let operationEntryIDs = operation.entryIDs.count > 1
            ? operation.entryIDs.sorted(by: entryIDSort)
            : nil
        return try JournalEntryBranchEvent.snapshot(
            operationID: operation.operationID,
            semanticCommandDigest: semanticDigest(semanticCommand),
            entryID: entry.id,
            parentEventHashes: parents,
            operationEntryIDs: operationEntryIDs,
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            projection: projection,
            content: JournalEntryBranchContent(versionedEntry: entry)
        )
    }

    private func tombstoneBranchEvent(
        entry: VersionedEntry,
        parents: [String],
        operation: JournalRepositoryOperation,
        semanticCommand: JournalSemanticCommand,
        projection: JournalEntryBranchProjection,
        runtime: Runtime
    ) throws -> JournalEntryBranchEvent {
        guard let lineage = runtime.authorizationLineage,
              let acknowledgement = runtime.writerAcknowledgement else {
            throw WriterFailure.writerCapabilityChanged
        }
        let operationEntryIDs = operation.entryIDs.count > 1
            ? operation.entryIDs.sorted(by: entryIDSort)
            : nil
        return try JournalEntryBranchEvent.tombstone(
            operationID: operation.operationID,
            semanticCommandDigest: semanticDigest(semanticCommand),
            entryID: entry.id,
            parentEventHashes: parents,
            operationEntryIDs: operationEntryIDs,
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            projection: projection,
            deletedLocators: [entry.locator]
        )
    }

    private func withReadLockIfWriterEnabled<T>(_ read: () throws -> T) throws -> T {
        guard writerPolicy != .readOnlyCompatibility else {
            return try read()
        }
        guard let exclusiveLock else {
            throw JournalRepositoryError.rootUnavailable
        }
        return try exclusiveLock.withLock(read)
    }

    private func alreadyAppliedLifecycle(
        _ command: LifecycleCommand,
        branches suppliedBranches: JournalEntryBranchSnapshot? = nil
    ) throws -> RepositoryResult<LifecycleValue> {
        if case .deletePermanently = command.action {
            do {
                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try suppliedBranches ?? loadBranchSnapshot(),
                    scope: [command.entryID]
                )
                if let current = findEntry(command.entryID, in: snapshot) {
                    // The original delete did commit, but this logical ID was
                    // recreated later. Returning `.deleted` would make an
                    // incremental caller hide the healthy new incarnation.
                    return .conflict(
                        operationID: command.operationID,
                        current: current
                    )
                }
                guard !snapshot.issues.contains(where: {
                    $0.entryID == command.entryID
                }) else {
                    throw WriterFailure.recoveryRequired
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: .deleted(command.entryID)
                )
            } catch JournalRepositoryError.canonicalDivergence {
                throw WriterFailure.canonicalDivergence
            } catch {
                throw JournalTransactionError.operationOutcomePending
            }
        }
        do {
            let snapshot = try authoritativeSnapshot(
                projection: persistence.snapshot(),
                branches: try suppliedBranches ?? loadBranchSnapshot(),
                scope: [command.entryID]
            )
            guard let current = findEntry(command.entryID, in: snapshot) else {
                throw WriterFailure.recoveryRequired
            }
            return .alreadyApplied(
                operationID: command.operationID,
                value: .entry(current)
            )
        } catch JournalRepositoryError.canonicalDivergence {
            throw WriterFailure.canonicalDivergence
        } catch {
            throw JournalTransactionError.operationOutcomePending
        }
    }

    private func alreadyAppliedBatch(
        _ command: BatchLifecycleCommand,
        sortedTargets: [LifecycleTarget],
        branches suppliedBranches: JournalEntryBranchSnapshot? = nil
    ) throws -> RepositoryResult<[LifecycleValue]> {
        if command.action == .deletePermanently {
            do {
                let snapshot = try authoritativeSnapshot(
                    projection: persistence.snapshot(),
                    branches: try suppliedBranches ?? loadBranchSnapshot(),
                    scope: Set(sortedTargets.map(\.entryID))
                )
                if let current = sortedTargets.lazy.compactMap({ target in
                    self.findEntry(target.entryID, in: snapshot)
                }).first {
                    return .conflict(
                        operationID: command.operationID,
                        current: current
                    )
                }
                let targetIDs = Set(sortedTargets.map(\.entryID))
                guard !snapshot.issues.contains(where: { issue in
                    issue.entryID.map(targetIDs.contains) == true
                }) else {
                    throw WriterFailure.recoveryRequired
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: sortedTargets.map { .deleted($0.entryID) }
                )
            } catch {
                throw JournalTransactionError.operationOutcomePending
            }
        }
        do {
            let snapshot = try authoritativeSnapshot(
                projection: persistence.snapshot(),
                branches: try suppliedBranches ?? loadBranchSnapshot(),
                scope: Set(sortedTargets.map(\.entryID))
            )
            let values = try sortedTargets.map { target -> LifecycleValue in
                guard let current = findEntry(target.entryID, in: snapshot) else {
                    throw WriterFailure.recoveryRequired
                }
                return .entry(current)
            }
            return .alreadyApplied(operationID: command.operationID, value: values)
        } catch JournalRepositoryError.canonicalDivergence {
            throw WriterFailure.canonicalDivergence
        } catch {
            throw JournalTransactionError.operationOutcomePending
        }
    }

    private func alreadyAppliedEntry(
        operationID: UUID,
        entryID: EntryID,
        branches suppliedBranches: JournalEntryBranchSnapshot? = nil
    ) throws -> RepositoryResult<VersionedEntry> {
        do {
            let snapshot = try authoritativeSnapshot(
                projection: persistence.snapshot(),
                branches: try suppliedBranches ?? loadBranchSnapshot(),
                scope: [entryID]
            )
            guard let current = findEntry(entryID, in: snapshot) else {
                throw WriterFailure.recoveryRequired
            }
            return .alreadyApplied(operationID: operationID, value: current)
        } catch {
            throw JournalTransactionError.operationOutcomePending
        }
    }

    private func versionedResult(
        outcome: JournalTransactionExecutionOutcome,
        operationID: UUID,
        built: VersionedEntry,
        entryID: EntryID,
        branches: JournalEntryBranchSnapshot? = nil
    ) throws -> RepositoryResult<VersionedEntry> {
        switch outcome {
        case .applied:
            return .applied(operationID: operationID, value: built)
        case .alreadyApplied, .recoveredAndApplied:
            return try alreadyAppliedEntry(
                operationID: operationID,
                entryID: entryID,
                branches: branches
            )
        }
    }

    private func apply(_ mutation: MediaMutation, to sidecar: inout JournalSidecar) {
        switch mutation {
        case .add(let refs):
            sidecar.mediaRefs = mergeMedia(existing: sidecar.mediaRefs, incoming: refs)
            for ref in refs {
                let canonical = canonicalMedia(ref, in: sidecar.mediaRefs)
                if !sidecar.pinnedMedia.contains(where: { mediaMatches($0, canonical) }) {
                    sidecar.pinnedMedia.append(canonical)
                }
            }
            sidecar.hiddenMedia.removeAll { hidden in
                refs.contains { mediaMatches(hidden, $0) }
            }
        case .refreshMetadata(let refs):
            sidecar.mediaRefs = mergeMedia(existing: sidecar.mediaRefs, incoming: refs)
            sidecar.pinnedMedia = refreshOrganizedMedia(
                sidecar.pinnedMedia,
                from: sidecar.mediaRefs
            )
            sidecar.hiddenMedia = refreshOrganizedMedia(
                sidecar.hiddenMedia,
                from: sidecar.mediaRefs
            )
        case .remove(let refs):
            for ref in refs {
                let canonical = canonicalMedia(ref, in: sidecar.mediaRefs)
                if !sidecar.hiddenMedia.contains(where: { mediaMatches($0, canonical) }) {
                    sidecar.hiddenMedia.append(canonical)
                }
            }
            sidecar.pinnedMedia.removeAll { pinned in
                refs.contains { mediaMatches(pinned, $0) }
            }
        case .restore(let refs):
            sidecar.mediaRefs = mergeMedia(existing: sidecar.mediaRefs, incoming: refs)
            sidecar.hiddenMedia.removeAll { hidden in
                refs.contains { mediaMatches(hidden, $0) }
            }
        case let .setPinned(ref, isPinned):
            sidecar.mediaRefs = mergeMedia(existing: sidecar.mediaRefs, incoming: [ref])
            let canonical = canonicalMedia(ref, in: sidecar.mediaRefs)
            if isPinned {
                if !sidecar.pinnedMedia.contains(where: { mediaMatches($0, canonical) }) {
                    sidecar.pinnedMedia.append(canonical)
                }
                sidecar.hiddenMedia.removeAll { mediaMatches($0, canonical) }
            } else {
                sidecar.pinnedMedia.removeAll { mediaMatches($0, canonical) }
            }
        case let .setHidden(ref, isHidden):
            sidecar.mediaRefs = mergeMedia(existing: sidecar.mediaRefs, incoming: [ref])
            let canonical = canonicalMedia(ref, in: sidecar.mediaRefs)
            if isHidden {
                if !sidecar.hiddenMedia.contains(where: { mediaMatches($0, canonical) }) {
                    sidecar.hiddenMedia.append(canonical)
                }
                sidecar.pinnedMedia.removeAll { mediaMatches($0, canonical) }
            } else {
                sidecar.hiddenMedia.removeAll { mediaMatches($0, canonical) }
            }
        case let .updateAvailability(ref, result):
            sidecar.mediaRefs = updateAvailability(
                sidecar.mediaRefs,
                matching: ref,
                result: result
            )
            sidecar.pinnedMedia = updateAvailability(
                sidecar.pinnedMedia,
                matching: ref,
                result: result
            )
            sidecar.hiddenMedia = updateAvailability(
                sidecar.hiddenMedia,
                matching: ref,
                result: result
            )
        }
    }

    private func mergeMedia(existing: [MediaRef], incoming: [MediaRef]) -> [MediaRef] {
        JournalMediaRefMerge.merge(existing + incoming)
    }

    private func canonicalMedia(_ ref: MediaRef, in refs: [MediaRef]) -> MediaRef {
        refs.first(where: { mediaMatches($0, ref) }) ?? ref
    }

    private func refreshOrganizedMedia(
        _ organized: [MediaRef],
        from canonical: [MediaRef]
    ) -> [MediaRef] {
        organized.map { ref in
            canonical.first(where: { mediaMatches($0, ref) }) ?? ref
        }
    }

    private func updateAvailability(
        _ refs: [MediaRef],
        matching ref: MediaRef,
        result: MediaAvailabilityResult
    ) -> [MediaRef] {
        refs.map { current in
            mediaMatches(current, ref) ? current.withAvailability(result) : current
        }
    }

    private func mediaMatches(_ lhs: MediaRef, _ rhs: MediaRef) -> Bool {
        lhs.stableKey == rhs.stableKey || lhs.representsSameMedia(as: rhs)
    }

    private func pairDigest(markdownData: Data, sidecarData: Data) -> String {
        var combined = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdownData.count, to: &combined)
        combined.append(markdownData)
        appendLength(sidecarData.count, to: &combined)
        combined.append(sidecarData)
        return JournalMarkdownCodec.bodyDigest(for: combined)
    }

    private func appendLength(_ count: Int, to data: inout Data) {
        var length = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
    }

    private func normalizedTitle(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func validWriterID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed.count <= 256
            && !trimmed.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })
    }

    private func rejected<Value: Sendable>(
        operationID: UUID,
        error: Error
    ) -> RepositoryResult<Value> {
        .rejected(operationID: operationID, error: rejection(for: error))
    }

    /// A transaction may have installed some or all canonical bytes after its
    /// durable commit decision even when `execute` throws. Preserve the exact
    /// logical command identity so reconciliation, rather than a terminal UI
    /// failure, determines the outcome. All proven pre-decision failures retain
    /// the ordinary typed rejection path.
    private func failureResult<Value: Sendable>(
        operation: JournalRepositoryOperation,
        error: Error
    ) -> RepositoryResult<Value> {
        if case JournalTransactionError.operationOutcomePending = error {
            return .pending(
                PendingRepositoryOperation(
                    operationID: operation.operationID,
                    entryIDs: operation.entryIDs
                )
            )
        }
        if error is JournalRepositoryLockOutcomeIndeterminate {
            return .pending(
                PendingRepositoryOperation(
                    operationID: operation.operationID,
                    entryIDs: operation.entryIDs
                )
            )
        }
        return rejected(operationID: operation.operationID, error: error)
    }

    /// A status lookup is often the continuation of a result already returned
    /// as pending. Transient root, coordination, recovery, cancellation, or I/O
    /// failures cannot prove non-application and must not release the caller to
    /// report terminal failure while a later roll-forward remains possible.
    private func statusFailure(
        operation: JournalRepositoryOperation,
        error: Error
    ) -> RepositoryOperationStatus<[EntryID]> {
        if case JournalRepositoryError.canonicalDivergence = error {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .canonicalDivergence)
            )
        }
        if case JournalTransactionError.operationIDConflict = error {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .operationIDPayloadMismatch)
            )
        }
        if let failure = error as? WriterFailure {
            switch failure {
            case .invalidCommand:
                return .rejected(
                    operationID: operation.operationID,
                    error: RepositoryRejection(code: .invalidCommand)
                )
            case .operationPayloadMismatch:
                return .rejected(
                    operationID: operation.operationID,
                    error: RepositoryRejection(code: .operationIDPayloadMismatch)
                )
            case .writerCapabilityChanged:
                return .rejected(
                    operationID: operation.operationID,
                    error: RepositoryRejection(code: .writerCapabilityChanged)
                )
            case .branchConflict:
                return .rejected(
                    operationID: operation.operationID,
                    error: RepositoryRejection(code: .branchConflict)
                )
            case .canonicalDivergence:
                return .rejected(
                    operationID: operation.operationID,
                    error: RepositoryRejection(code: .canonicalDivergence)
                )
            case .unsupportedWriter, .missingDependency, .entryNotFound,
                 .destinationOccupied, .recoveryRequired, .entryStillArriving,
                 .writerCheckUnavailable:
                break
            }
        }
        if error is JournalCommandValidationError
            || error is JournalIdentityError
            || error is JournalMarkdownCodecError
            || error is JournalSidecarCodingError {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .invalidCommand)
            )
        }
        return .pending(
            PendingRepositoryOperation(
                operationID: operation.operationID,
                entryIDs: operation.entryIDs
            )
        )
    }

    private func rejection(for error: Error) -> RepositoryRejection {
        if case JournalRepositoryError.canonicalDivergence = error {
            return RepositoryRejection(code: .canonicalDivergence)
        }
        if let failure = error as? JournalCanonicalAccessFailure {
            let code: RepositoryRejection.Code
            switch failure.reason {
            case .temporarilyUnavailable:
                code = .temporarilyUnavailable
            case .permissionDenied:
                code = .permissionDenied
            case .staleRoot:
                code = .rootIdentityChanged
            case .cancelled:
                code = .cancelled
            }
            return RepositoryRejection(code: code)
        }
        if error is CancellationError {
            return RepositoryRejection(code: .cancelled)
        }
        if let failure = error as? WriterFailure {
            switch failure {
            case .unsupportedWriter:
                return RepositoryRejection(code: .unsupportedSchema)
            case .invalidCommand:
                return RepositoryRejection(code: .invalidCommand)
            case .entryNotFound:
                return RepositoryRejection(code: .entryNotFound)
            case .operationPayloadMismatch:
                return RepositoryRejection(code: .operationIDPayloadMismatch)
            case .writerCapabilityChanged:
                return RepositoryRejection(code: .writerCapabilityChanged)
            case .branchConflict:
                return RepositoryRejection(code: .branchConflict)
            case .canonicalDivergence:
                return RepositoryRejection(code: .canonicalDivergence)
            case .entryStillArriving, .writerCheckUnavailable:
                return RepositoryRejection(code: .temporarilyUnavailable)
            case .missingDependency, .destinationOccupied, .recoveryRequired:
                return RepositoryRejection(code: .recoveryRequired)
            }
        }
        if case JournalTransactionError.operationIDConflict = error {
            return RepositoryRejection(code: .operationIDPayloadMismatch)
        }
        if error is JournalCommandValidationError
            || error is JournalIdentityError
            || error is JournalMarkdownCodecError
            || error is JournalSidecarCodingError {
            return RepositoryRejection(code: .invalidCommand)
        }
        return RepositoryRejection(code: .recoveryRequired)
    }
}

private func entryIDSort(_ lhs: EntryID, _ rhs: EntryID) -> Bool {
    lhs.description < rhs.description
}

private func mediaSort(_ lhs: MediaRef, _ rhs: MediaRef) -> Bool {
    lhs.stableKey < rhs.stableKey
}

private func locatorSort(_ lhs: StorageLocator, _ rhs: StorageLocator) -> Bool {
    if lhs.dateString != rhs.dateString {
        return lhs.dateString < rhs.dateString
    }
    return lhs.storageBasename < rhs.storageBasename
}
