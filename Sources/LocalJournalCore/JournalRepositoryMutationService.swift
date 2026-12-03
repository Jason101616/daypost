import Foundation

/// Incremental UI-facing projection of repository state. Logical identity is
/// authoritative; the reverse index preserves compatibility with views that
/// still select entries by their physical storage basename.
public struct VersionedJournalState: Equatable, Sendable {
    private var entriesByID: [EntryID: VersionedEntry]
    private var logicalIDByStorageID: [String: EntryID]
    private var activeProjection: [VersionedEntry]
    private var trashProjection: [VersionedEntry]
    public private(set) var issues: [JournalIssue]

    public init(snapshot: JournalSnapshot = JournalSnapshot(active: [], trash: [])) {
        entriesByID = [:]
        logicalIDByStorageID = [:]
        activeProjection = []
        trashProjection = []
        issues = snapshot.issues
        for entry in snapshot.active + snapshot.trash {
            if let displacedID = logicalIDByStorageID[entry.locator.storageBasename],
               displacedID != entry.id {
                let issue = JournalIssue(
                    entryID: entry.id,
                    kind: .identityMismatch,
                    component: .identity
                )
                if !issues.contains(issue) {
                    issues.append(issue)
                }
                continue
            }
            if let previous = entriesByID[entry.id] {
                logicalIDByStorageID.removeValue(forKey: previous.locator.storageBasename)
            }
            entriesByID[entry.id] = entry
            logicalIDByStorageID[entry.locator.storageBasename] = entry.id
        }
        activeProjection = entriesByID.values
            .filter { !$0.entry.sidecar.isTrashed }
            .sorted(by: Self.entrySort)
        trashProjection = entriesByID.values
            .filter { $0.entry.sidecar.isTrashed }
            .sorted(by: Self.entrySort)
    }

    public var active: [VersionedEntry] { activeProjection }

    public var trash: [VersionedEntry] { trashProjection }

    public var activeEntries: [JournalEntry] { active.map(\.entry) }
    public var trashEntries: [JournalEntry] { trash.map(\.entry) }

    public func entry(logicalID: EntryID) -> VersionedEntry? {
        entriesByID[logicalID]
    }

    public func entry(storageID: String) -> VersionedEntry? {
        logicalIDByStorageID[storageID].flatMap { entriesByID[$0] }
    }

    public func logicalID(storageID: String) -> EntryID? {
        logicalIDByStorageID[storageID]
    }

    public mutating func replace(with snapshot: JournalSnapshot) {
        self = VersionedJournalState(snapshot: snapshot)
    }

    @discardableResult
    public mutating func apply(_ changes: JournalMutationChangeSet) -> Bool {
        var candidate = self
        for entryID in changes.deletions {
            candidate.remove(entryID)
        }
        for entry in changes.upserts {
            if !candidate.upsert(entry) {
                return false
            }
        }
        self = candidate
        return true
    }

    @discardableResult
    public mutating func upsert(_ entry: VersionedEntry) -> Bool {
        if let displacedID = logicalIDByStorageID[entry.locator.storageBasename],
           displacedID != entry.id {
            let issue = JournalIssue(
                entryID: entry.id,
                kind: .identityMismatch,
                component: .identity
            )
            if !issues.contains(issue) {
                issues.append(issue)
            }
            return false
        }
        if let previous = entriesByID[entry.id] {
            logicalIDByStorageID.removeValue(forKey: previous.locator.storageBasename)
            removeFromProjection(previous.id)
        }
        entriesByID[entry.id] = entry
        logicalIDByStorageID[entry.locator.storageBasename] = entry.id
        insertIntoProjection(entry)
        return true
    }

    @discardableResult
    public mutating func remove(_ entryID: EntryID) -> VersionedEntry? {
        guard let removed = entriesByID.removeValue(forKey: entryID) else { return nil }
        logicalIDByStorageID.removeValue(forKey: removed.locator.storageBasename)
        removeFromProjection(entryID)
        return removed
    }

    private mutating func removeFromProjection(_ entryID: EntryID) {
        if let index = activeProjection.firstIndex(where: { $0.id == entryID }) {
            activeProjection.remove(at: index)
        }
        if let index = trashProjection.firstIndex(where: { $0.id == entryID }) {
            trashProjection.remove(at: index)
        }
    }

    private mutating func insertIntoProjection(_ entry: VersionedEntry) {
        if entry.entry.sidecar.isTrashed {
            trashProjection.insert(
                entry,
                at: Self.insertionIndex(for: entry, in: trashProjection)
            )
        } else {
            activeProjection.insert(
                entry,
                at: Self.insertionIndex(for: entry, in: activeProjection)
            )
        }
    }

    private static func insertionIndex(
        for entry: VersionedEntry,
        in projection: [VersionedEntry]
    ) -> Int {
        var lower = 0
        var upper = projection.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entrySort(entry, projection[middle]) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }

    private static func entrySort(_ lhs: VersionedEntry, _ rhs: VersionedEntry) -> Bool {
        if lhs.entry.date != rhs.entry.date {
            return lhs.entry.date > rhs.entry.date
        }
        return lhs.locator.storageBasename > rhs.locator.storageBasename
    }
}

private func mutationLocatorSort(
    _ lhs: StorageLocator,
    _ rhs: StorageLocator
) -> Bool {
    if lhs.dateString != rhs.dateString {
        return lhs.dateString < rhs.dateString
    }
    return lhs.storageBasename < rhs.storageBasename
}

public struct JournalMutationChangeSet: Equatable, Sendable {
    public var upserts: [VersionedEntry]
    public var deletions: [EntryID]

    public init(upserts: [VersionedEntry] = [], deletions: [EntryID] = []) {
        self.upserts = upserts
        self.deletions = deletions
    }
}

public enum JournalRepositoryMutationFailure: Error, LocalizedError, Equatable, Sendable {
    case invalidIdentity

    public var errorDescription: String? {
        switch self {
        case .invalidIdentity:
            return "The journal entry identity is invalid."
        }
    }
}

public enum JournalRepositoryMutationResolution: Equatable, Sendable {
    case committed(JournalMutationChangeSet)
    case conflict(current: VersionedEntry)
    case pending(JournalRepositoryOperation)
    case requiresSnapshot
    case rejected(RepositoryRejection)
    case failed(JournalRepositoryMutationFailure)
}

/// A pending editor save may consume only the exact revision produced by its
/// operation. A later revision (or a deletion) is not a successful
/// materialization of the pending save, even when the durable operation itself
/// completed successfully.
public enum JournalPendingEntryMaterialization: Equatable, Sendable {
    case exact
    case missing
    case superseded

    public static func evaluate(
        operationID: UUID,
        entryID: EntryID,
        current: VersionedEntry?
    ) -> JournalPendingEntryMaterialization {
        guard let current else { return .missing }
        guard current.id == entryID,
              current.revision.operationID == operationID
        else { return .superseded }
        return .exact
    }
}

/// Narrow production capability used only while ordinary mutation is blocked
/// by an authoritative V4 branch conflict. The controller never hands the app
/// a general-purpose mutation service in that state.
public actor JournalBranchConflictResolutionService {
    private let mutations: JournalRepositoryMutationService

    init(mutations: JournalRepositoryMutationService) {
        self.mutations = mutations
    }

    public func resolve(
        entryID: EntryID,
        expectedHeadHashes: [String],
        expectedLocators: [StorageLocator],
        resolution: JournalBranchResolution
    ) async -> JournalRepositoryMutationResolution {
        await mutations.resolveBranchConflict(
            entryID: entryID,
            expectedHeadHashes: expectedHeadHashes,
            expectedLocators: expectedLocators,
            resolution: resolution
        )
    }

    public func reconcile(
        _ operation: JournalRepositoryOperation
    ) async -> JournalRepositoryMutationResolution {
        guard case .resolveBranchConflict = operation else {
            return .rejected(RepositoryRejection(code: .invalidCommand))
        }
        return await mutations.reconcile(operation)
    }
}

/// Typed mutation seam shared by the app and deterministic tests. It owns CAS
/// retry policy, while the file repository remains the sole persistence writer.
public actor JournalRepositoryMutationService {
    private let repository: any JournalRepository
    private let operationIDGenerator: @Sendable () -> UUID
    private var issuedOperationIDs: Set<UUID> = []
    private var issuedOperationIDOrder: [UUID] = []
    private let rememberedOperationIDLimit = 1_024

    public init(
        repository: any JournalRepository,
        operationIDGenerator: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.repository = repository
        self.operationIDGenerator = operationIDGenerator
    }

    public func create(
        entryID: EntryID = EntryID(),
        dateString: String,
        title: String,
        body: String,
        mediaRefs: [MediaRef] = [],
        creationMetadata: JournalEntryCreationMetadata? = nil
    ) async -> JournalRepositoryMutationResolution {
        await create(
            operationID: nextOperationID(),
            entryID: entryID,
            dateString: dateString,
            title: title,
            body: body,
            mediaRefs: mediaRefs,
            creationMetadata: creationMetadata
        )
    }

    func create(
        operationID: UUID,
        entryID: EntryID,
        dateString: String,
        title: String,
        body: String,
        mediaRefs: [MediaRef],
        creationMetadata: JournalEntryCreationMetadata?
    ) async -> JournalRepositoryMutationResolution {
        let command: CreateEntryCommand
        do {
            command = CreateEntryCommand(
                operationID: operationID,
                entryID: entryID,
                locator: try StorageLocator.current(entryID: entryID, dateString: dateString),
                title: title,
                body: body,
                mediaRefs: mediaRefs,
                creationMetadata: creationMetadata
            )
        } catch {
            return .failed(.invalidIdentity)
        }
        return entryResult(await repository.create(command), operation: .create(command))
    }

    /// Retries once only when the conflicting revision changed metadata other
    /// than the draft's base title/body. External text is never overwritten.
    public func saveText(
        base: VersionedEntry,
        title: String,
        body: String
    ) async -> JournalRepositoryMutationResolution {
        let first = SaveEntryCommand(
            operationID: nextOperationID(),
            entryID: base.id,
            expectedRevision: base.revision,
            title: title,
            body: body
        )
        let firstResult = await repository.save(first)
        guard case .conflict(_, let current) = firstResult else {
            return entryResult(firstResult, operation: .save(first))
        }
        guard current.entry.sidecar.title == base.entry.sidecar.title,
              current.entry.body == base.entry.body else {
            return .conflict(current: current)
        }

        let retry = SaveEntryCommand(
            operationID: nextOperationID(),
            entryID: current.id,
            expectedRevision: current.revision,
            title: title,
            body: body
        )
        return entryResult(await repository.save(retry), operation: .save(retry))
    }

    public func setStarred(
        base: VersionedEntry,
        isStarred: Bool
    ) async -> JournalRepositoryMutationResolution {
        let first = SetStarredCommand(
            operationID: nextOperationID(),
            entryID: base.id,
            expectedRevision: base.revision,
            isStarred: isStarred
        )
        let result = await repository.setStarred(first)
        guard case .conflict(_, let current) = result else {
            return entryResult(result, operation: .setStarred(first))
        }
        let retry = SetStarredCommand(
            operationID: nextOperationID(),
            entryID: current.id,
            expectedRevision: current.revision,
            isStarred: isStarred
        )
        return entryResult(
            await repository.setStarred(retry),
            operation: .setStarred(retry)
        )
    }

    public func applyMedia(
        base: VersionedEntry,
        mutation: MediaMutation
    ) async -> JournalRepositoryMutationResolution {
        let first = MediaMutationCommand(
            operationID: nextOperationID(),
            entryID: base.id,
            expectedRevision: base.revision,
            mutation: mutation
        )
        let result = await repository.applyMedia(first)
        guard case .conflict(_, let current) = result else {
            return entryResult(result, operation: .media(first))
        }
        let retry = MediaMutationCommand(
            operationID: nextOperationID(),
            entryID: current.id,
            expectedRevision: current.revision,
            mutation: mutation
        )
        return entryResult(await repository.applyMedia(retry), operation: .media(retry))
    }

    public func lifecycle(
        base: VersionedEntry,
        action: EntryLifecycleAction
    ) async -> JournalRepositoryMutationResolution {
        let command = LifecycleCommand(
            operationID: nextOperationID(),
            entryID: base.id,
            expectedRevision: base.revision,
            action: action
        )
        let result = await repository.lifecycle(command)
        // Moving to or from Trash only flips one flag, so a revision that
        // moved on underneath (another device's edit arriving) is safe to
        // retry once against the current revision.
        if case .conflict(_, let current) = result,
           action == .moveToTrash || action == .restoreFromTrash {
            let retry = LifecycleCommand(
                operationID: nextOperationID(),
                entryID: current.id,
                expectedRevision: current.revision,
                action: action
            )
            return lifecycleResult(
                await repository.lifecycle(retry),
                operation: .lifecycle(retry)
            )
        }
        return lifecycleResult(result, operation: .lifecycle(command))
    }

    public func batchLifecycle(
        bases: [VersionedEntry],
        action: BatchLifecycleAction
    ) async -> JournalRepositoryMutationResolution {
        let command = BatchLifecycleCommand(
            operationID: nextOperationID(),
            targets: bases.map {
                LifecycleTarget(entryID: $0.id, expectedRevision: $0.revision)
            },
            action: action
        )
        let result = await repository.batch(command)
        if case .conflict(_, let current) = result,
           action == .moveToTrash || action == .restoreFromTrash {
            // Same reasoning as `lifecycle`: retry once with the entry that
            // moved on re-based onto its current revision.
            let retry = BatchLifecycleCommand(
                operationID: nextOperationID(),
                targets: bases.map { base in
                    LifecycleTarget(
                        entryID: base.id,
                        expectedRevision: base.id == current.id ? current.revision : base.revision
                    )
                },
                action: action
            )
            return lifecycleValuesResult(
                await repository.batch(retry),
                operation: .batch(retry)
            )
        }
        return lifecycleValuesResult(result, operation: .batch(command))
    }

    public func resolveBranchConflict(
        entryID: EntryID,
        expectedHeadHashes: [String],
        expectedLocators: [StorageLocator],
        resolution: JournalBranchResolution
    ) async -> JournalRepositoryMutationResolution {
        let command = ResolveBranchConflictCommand(
            operationID: nextOperationID(),
            entryID: entryID,
            expectedHeadHashes: expectedHeadHashes.sorted(),
            expectedLocators: expectedLocators.sorted(by: mutationLocatorSort),
            resolution: resolution
        )
        return lifecycleResult(
            await repository.resolveBranchConflict(command),
            operation: .resolveBranchConflict(command)
        )
    }

    /// A pending/unknown durable receipt remains pending; it is never reported
    /// as a terminal failure merely because reconciliation has not converged.
    public func reconcile(
        _ operation: JournalRepositoryOperation
    ) async -> JournalRepositoryMutationResolution {
        switch await repository.reconcileOperation(operation) {
        case .unknown, .pending:
            return .pending(operation)
        case .rejected(_, let error):
            return .rejected(error)
        case .completed:
            return await completedChangeSet(for: operation)
        }
    }

    private func nextOperationID() -> UUID {
        for _ in 0..<128 {
            let candidate = operationIDGenerator()
            if issuedOperationIDs.insert(candidate).inserted {
                rememberOperationID(candidate)
                return candidate
            }
        }
        let fallback = UUID()
        issuedOperationIDs.insert(fallback)
        rememberOperationID(fallback)
        return fallback
    }

    private func rememberOperationID(_ operationID: UUID) {
        issuedOperationIDOrder.append(operationID)
        while issuedOperationIDOrder.count > rememberedOperationIDLimit {
            issuedOperationIDs.remove(issuedOperationIDOrder.removeFirst())
        }
    }

    private func entryResult(
        _ result: RepositoryResult<VersionedEntry>,
        operation: JournalRepositoryOperation
    ) -> JournalRepositoryMutationResolution {
        switch result {
        case .applied(_, let value), .alreadyApplied(_, let value):
            return .committed(JournalMutationChangeSet(upserts: [value]))
        case .conflict(_, let current):
            return .conflict(current: current)
        case .pending:
            return .pending(operation)
        case .rejected(_, let error):
            return .rejected(error)
        }
    }

    private func lifecycleResult(
        _ result: RepositoryResult<LifecycleValue>,
        operation: JournalRepositoryOperation
    ) -> JournalRepositoryMutationResolution {
        switch result {
        case .applied(_, let value), .alreadyApplied(_, let value):
            return .committed(Self.changeSet(for: [value]))
        case .conflict(_, let current):
            return .conflict(current: current)
        case .pending:
            return .pending(operation)
        case .rejected(_, let error):
            return .rejected(error)
        }
    }

    private func lifecycleValuesResult(
        _ result: RepositoryResult<[LifecycleValue]>,
        operation: JournalRepositoryOperation
    ) -> JournalRepositoryMutationResolution {
        switch result {
        case .applied(_, let values), .alreadyApplied(_, let values):
            return .committed(Self.changeSet(for: values))
        case .conflict(_, let current):
            return .conflict(current: current)
        case .pending:
            return .pending(operation)
        case .rejected(_, let error):
            return .rejected(error)
        }
    }

    private func completedChangeSet(
        for operation: JournalRepositoryOperation
    ) async -> JournalRepositoryMutationResolution {
        switch operation {
        case .batch(let command):
            return await completedBatchChangeSet(
                for: command,
                operationID: operation.operationID
            )
        case .lifecycle(let command) where command.action == .deletePermanently:
            return await completedSingleDeletion(
                entryID: command.entryID,
                operationID: operation.operationID
            )
        case .resolveBranchConflict(let command):
            switch command.resolution {
            case .tombstone:
                return await completedSingleDeletion(
                    entryID: command.entryID,
                    operationID: operation.operationID
                )
            case .snapshot:
                guard let entryID = operation.entryIDs.first else {
                    return .requiresSnapshot
                }
                do {
                    let latest = try await repository.entry(id: entryID)
                    guard latest.revision.operationID == operation.operationID else {
                        return .conflict(current: latest)
                    }
                    return .committed(
                        JournalMutationChangeSet(upserts: [latest])
                    )
                } catch {
                    return .requiresSnapshot
                }
            }
        case .create, .save, .setStarred, .media, .lifecycle:
            guard let entryID = operation.entryIDs.first else {
                return .requiresSnapshot
            }
            do {
                let latest = try await repository.entry(id: entryID)
                guard latest.revision.operationID == operation.operationID else {
                    // A completed receipt proves that the operation committed,
                    // but a later revision is not that operation's exact
                    // result. Surface the current value as a conflict instead
                    // of projecting it as the pending operation's output.
                    return .conflict(current: latest)
                }
                return .committed(JournalMutationChangeSet(upserts: [latest]))
            } catch {
                return .requiresSnapshot
            }
        }
    }

    private func completedSingleDeletion(
        entryID: EntryID,
        operationID: UUID
    ) async -> JournalRepositoryMutationResolution {
        do {
            let current = try await repository.entry(id: entryID)
            // A logical ID that exists after the completed delete was either
            // recreated or superseded. Never project the old deletion over it.
            return .conflict(current: current)
        } catch JournalRepositoryError.entryNotFound(let missingID)
            where missingID == entryID {
            return .committed(JournalMutationChangeSet(deletions: [entryID]))
        } catch {
            return .requiresSnapshot
        }
    }

    private func completedBatchChangeSet(
        for command: BatchLifecycleCommand,
        operationID: UUID
    ) async -> JournalRepositoryMutationResolution {
        if command.action == .deletePermanently {
            for target in command.targets {
                do {
                    _ = try await repository.entry(id: target.entryID)
                    // At least one ID was recreated after the batch delete.
                    // A partial incremental deletion would hide current data.
                    return .requiresSnapshot
                } catch JournalRepositoryError.entryNotFound(let missingID)
                    where missingID == target.entryID {
                    continue
                } catch {
                    return .requiresSnapshot
                }
            }
            return .committed(
                JournalMutationChangeSet(
                    deletions: command.targets.map(\.entryID)
                )
            )
        }

        var exactEntries: [VersionedEntry] = []
        for target in command.targets {
            do {
                let latest = try await repository.entry(id: target.entryID)
                guard latest.revision.operationID == operationID else {
                    return .requiresSnapshot
                }
                exactEntries.append(latest)
            } catch {
                return .requiresSnapshot
            }
        }
        return .committed(JournalMutationChangeSet(upserts: exactEntries))
    }

    private static func changeSet(for values: [LifecycleValue]) -> JournalMutationChangeSet {
        var upserts: [VersionedEntry] = []
        var deletions: [EntryID] = []
        for value in values {
            switch value {
            case .entry(let entry):
                upserts.append(entry)
            case .deleted(let entryID):
                deletions.append(entryID)
            }
        }
        return JournalMutationChangeSet(upserts: upserts, deletions: deletions)
    }
}
