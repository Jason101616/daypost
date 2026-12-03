import Foundation

public enum JournalRepositoryError: Error, Equatable, Sendable {
    case rootUnavailable
    /// App-local WAL could not be brought to one durable terminal state. The
    /// error intentionally carries no path, operation identifier, or payload.
    case recoveryRequired
    case entryNotFound(EntryID)
    case branchConflict(EntryID)
    case branchHistoryInvalid
    /// Exact branch-managed canonical bytes no longer match an acknowledged
    /// projection. Details are exposed through `branchSnapshot()` records;
    /// the error itself is deliberately content-, path-, and ID-free.
    case canonicalDivergence
}

extension JournalRepositoryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .canonicalDivergence:
            return "Canonical journal data diverged from authoritative history."
        case .recoveryRequired:
            return "Journal recovery is required."
        case .branchHistoryInvalid:
            return "Authoritative journal history is invalid."
        case .branchConflict:
            return "Authoritative journal history contains a conflict."
        case .rootUnavailable:
            return "The journal root is unavailable."
        case .entryNotFound:
            return "The journal entry was not found."
        }
    }
}

/// Actor-isolated read model for the revision-aware repository migration.
///
public protocol JournalRepository: Actor, Sendable {
    func snapshot() async throws -> JournalSnapshot
    func entry(id: EntryID) async throws -> VersionedEntry
    func create(_ command: CreateEntryCommand) async -> RepositoryResult<VersionedEntry>
    func save(_ command: SaveEntryCommand) async -> RepositoryResult<VersionedEntry>
    func setStarred(_ command: SetStarredCommand) async -> RepositoryResult<VersionedEntry>
    func applyMedia(_ command: MediaMutationCommand) async -> RepositoryResult<VersionedEntry>
    func lifecycle(_ command: LifecycleCommand) async -> RepositoryResult<LifecycleValue>
    func batch(_ command: BatchLifecycleCommand) async -> RepositoryResult<[LifecycleValue]>
    func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue>
    func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]>
    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]>
    func branchSnapshot() async throws -> JournalEntryBranchSnapshot
}

public extension JournalRepository {
    /// Existing alternate repositories remain source-compatible, but cannot
    /// silently claim that an authoritative branch namespace is empty.
    func branchSnapshot() async throws -> JournalEntryBranchSnapshot {
        throw JournalRepositoryError.branchHistoryInvalid
    }

    func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue> {
        .rejected(
            operationID: command.operationID,
            error: RepositoryRejection(code: .unsupportedSchema)
        )
    }
}

public actor FileJournalRepository: JournalRepository {
    public nonisolated let rootURL: URL
    nonisolated let writerPolicy: JournalRepositoryWriterPolicy
    private let writer: FileJournalRepositoryWriter

    /// Public construction is permanently read-only. Mutation-capable
    /// repositories are created only by `JournalRepositoryComposition`, which
    /// supplies the canonical filesystem, app-local transaction coordinator,
    /// and real root lock as one trusted unit.
    public init(rootURL: URL) {
        self.init(
            rootURL: rootURL,
            fileSystem: POSIXJournalFileSystem(),
            writerPolicy: .readOnlyCompatibility,
            writerContext: nil,
            writerCapabilityBinding: nil,
            transactionCoordinator: nil,
            exclusiveLock: nil,
            eventStore: nil,
            branchLog: nil,
            branchOutbox: nil,
            branchHistoryValidator: nil,
            canonicalAccessCoordinator: UncoordinatedJournalCanonicalAccess()
        )
    }

    init(
        rootURL: URL,
        fileSystem: any JournalFileSystem,
        writerPolicy: JournalRepositoryWriterPolicy = .readOnlyCompatibility,
        writerContext: JournalRepositoryWriterContext? = nil,
        writerCapabilityBinding: JournalRepositoryWriterCapabilityBinding? = nil,
        transactionCoordinator: (any JournalRepositoryTransactionCoordinating)? = nil,
        exclusiveLock: (any JournalRepositoryExclusiveLock)? = nil,
        eventStore: (any JournalEventStore)? = nil,
        branchLog: JournalEntryBranchLog? = nil,
        branchOutbox: (any JournalEntryBranchOutboxStoring)? = nil,
        branchHistoryValidator:
            (any JournalWriterCapabilityHistoryValidating)? = nil,
        canonicalAccessCoordinator: any JournalCanonicalAccessCoordinating =
            UncoordinatedJournalCanonicalAccess()
    ) {
        let standardizedRootURL = rootURL.standardizedFileURL
        let persistence = JournalPersistence(
            rootURL: standardizedRootURL,
            fileSystem: fileSystem
        )
        self.rootURL = standardizedRootURL
        self.writerPolicy = writerPolicy
        self.writer = FileJournalRepositoryWriter(
            rootURL: standardizedRootURL,
            fileSystem: fileSystem,
            persistence: persistence,
            writerPolicy: writerPolicy,
            writerContext: writerContext,
            writerCapabilityBinding: writerCapabilityBinding,
            transaction: transactionCoordinator,
            exclusiveLock: exclusiveLock,
            eventStore: eventStore ?? branchLog.map(FileSystemJournalEventStore.init),
            branchOutbox: branchOutbox,
            branchHistoryValidator: branchHistoryValidator,
            canonicalAccessCoordinator: canonicalAccessCoordinator
        )
    }

    public func snapshot() async throws -> JournalSnapshot {
        try await writer.snapshot()
    }

    public func entry(id: EntryID) async throws -> VersionedEntry {
        try await writer.entry(id: id)
    }

    public func create(
        _ command: CreateEntryCommand
    ) async -> RepositoryResult<VersionedEntry> {
        await writer.create(command)
    }

    public func save(
        _ command: SaveEntryCommand
    ) async -> RepositoryResult<VersionedEntry> {
        guard Self.acceptsLegacy(command.expectedVersionToken) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .unsupportedSchema)
            )
        }
        return await writer.save(command)
    }

    public func setStarred(
        _ command: SetStarredCommand
    ) async -> RepositoryResult<VersionedEntry> {
        guard Self.acceptsLegacy(command.expectedVersionToken) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .unsupportedSchema)
            )
        }
        return await writer.setStarred(command)
    }

    public func applyMedia(
        _ command: MediaMutationCommand
    ) async -> RepositoryResult<VersionedEntry> {
        guard Self.acceptsLegacy(command.expectedVersionToken) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .unsupportedSchema)
            )
        }
        return await writer.applyMedia(command)
    }

    public func lifecycle(
        _ command: LifecycleCommand
    ) async -> RepositoryResult<LifecycleValue> {
        guard Self.acceptsLegacy(command.expectedVersionToken) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .unsupportedSchema)
            )
        }
        return await writer.lifecycle(command)
    }

    public func batch(
        _ command: BatchLifecycleCommand
    ) async -> RepositoryResult<[LifecycleValue]> {
        guard command.targets.allSatisfy({
            Self.acceptsLegacy($0.expectedVersionToken)
        }) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .unsupportedSchema)
            )
        }
        return await writer.batch(command)
    }

    public func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue> {
        await writer.resolveBranchConflict(command)
    }

    public func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        await writer.operationStatus(operation)
    }

    public func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        await writer.operationStatus(operation)
    }

    public func branchSnapshot() async throws -> JournalEntryBranchSnapshot {
        try await writer.branchSnapshot()
    }

    private nonisolated static func acceptsLegacy(
        _ token: JournalVersionToken
    ) -> Bool {
        switch token {
        case .legacyPair:
            return true
        case .managedHead:
            return false
        }
    }
}
