import Darwin
import Foundation

@_silgen_name("flock")
private func journalDraftRecoveryFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// A redacted failure surface for app-local draft recovery. Errors deliberately
/// omit draft text, entry titles, filesystem paths, and underlying error text.
public enum JournalDraftRecoveryError: Error, LocalizedError, Equatable, Sendable {
    case invalidRecord
    case recordTooLarge
    case capacityExceeded
    case generationConflict
    case generationExhausted
    case unsupportedSchema
    case corruptStorage
    case unsafeStorage
    case backupExclusionFailed
    case ioFailure(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidRecord:
            return "The draft recovery record is invalid."
        case .recordTooLarge:
            return "The draft is too large for local recovery."
        case .capacityExceeded:
            return "Local draft recovery has reached its safe capacity."
        case .generationConflict:
            return "A different draft already uses this recovery generation."
        case .generationExhausted:
            return "The draft recovery generation is exhausted."
        case .unsupportedSchema:
            return "The draft recovery format is unsupported."
        case .corruptStorage:
            return "Local draft recovery is corrupt."
        case .unsafeStorage:
            return "Local draft recovery storage is unsafe."
        case .backupExclusionFailed:
            return "Local draft recovery could not be excluded from backup."
        case .ioFailure:
            return "Local draft recovery could not complete an I/O operation."
        }
    }
}

/// The latest recoverable editor state for one mounted draft.
///
/// `generation` is caller-owned and must increase monotonically for a given
/// `editorInstanceID`. A relaunched caller can use `nextGeneration(for:)` or
/// inspect `loadAll()` before issuing the next save. Generation, rather than
/// wall-clock time, is authoritative when concurrent or stale writers race.
///
/// Draft text follows LocalJournal's existing plaintext-at-rest model. The
/// store protects it with app-local placement, mode 0600, and backup exclusion;
/// this type never logs or embeds text in errors or filenames.
public struct JournalDraftRecoveryRecord: Codable, Equatable, Sendable {
    public var rootID: JournalRootID
    public var editorInstanceID: UUID
    public var generation: UInt64
    public var entryID: EntryID?
    public var date: Date
    public var title: String
    public var body: String
    public var baseRevision: Revision?
    public var updatedAt: Date
    private var marksCleanBaselineValue: Bool?

    /// True when the durable recovery payload represents the editor's clean
    /// canonical baseline rather than an unsaved draft. The encoded marker is
    /// optional so schema-v1 records written before this field existed continue
    /// to decode as `false` without a schema migration.
    public var marksCleanBaseline: Bool {
        marksCleanBaselineValue == true
    }

    private enum CodingKeys: String, CodingKey {
        case rootID
        case editorInstanceID
        case generation
        case entryID
        case date
        case title
        case body
        case baseRevision
        case updatedAt
        case marksCleanBaselineValue = "marksCleanBaseline"
    }

    public init(
        rootID: JournalRootID,
        editorInstanceID: UUID,
        generation: UInt64,
        entryID: EntryID?,
        date: Date,
        title: String,
        body: String,
        baseRevision: Revision?,
        updatedAt: Date = Date(),
        marksCleanBaseline: Bool = false
    ) {
        self.rootID = rootID
        self.editorInstanceID = editorInstanceID
        self.generation = generation
        self.entryID = entryID
        self.date = date
        self.title = title
        self.body = body
        self.baseRevision = baseRevision
        self.updatedAt = updatedAt
        self.marksCleanBaselineValue = marksCleanBaseline ? true : nil
    }
}

extension JournalDraftRecoveryRecord {
    /// Whether this checkpoint's text is exactly what `entry` already holds.
    /// The editor loads an empty sidecar title from the body's first heading,
    /// so both that projection and the plain sidecar title count as a match.
    public func hasSameText(as entry: JournalEntry) -> Bool {
        let draftTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let sidecarTitle = entry.sidecar.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if draftTitle == sidecarTitle,
           body == JournalEntry.bodyByRemovingLeadingTitleHeading(
               from: entry.body,
               title: sidecarTitle
           ) {
            return true
        }
        guard sidecarTitle.isEmpty, let displayTitle = entry.displayTitle else {
            return false
        }
        return draftTitle == displayTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            && body == JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: entry.body,
                title: displayTitle
            )
    }

    /// Writing that exists only in this app-local checkpoint: an unsaved edit
    /// of `canonical` that neither the entry nor this lineage's recovery
    /// conflict copy holds. Clean-baseline markers carry no new writing.
    public func holdsWritingMissingFrom(
        canonical: VersionedEntry,
        conflictCopy: VersionedEntry?
    ) -> Bool {
        guard !marksCleanBaseline,
              entryID == canonical.id,
              !hasSameText(as: canonical.entry)
        else { return false }
        if let conflictCopy, hasSameText(as: conflictCopy.entry) {
            return false
        }
        return true
    }

    /// An edit checkpointed against exactly the canonical revision that is
    /// still current: saving it is a sequential edit, never an overwrite of
    /// someone else's newer text, so it may be promoted without asking.
    public func isExactBaseEdit(of canonical: VersionedEntry) -> Bool {
        guard let baseRevision,
              baseRevision == canonical.revision,
              Calendar.current.isDate(date, inSameDayAs: canonical.entry.date)
        else { return false }
        return holdsWritingMissingFrom(canonical: canonical, conflictCopy: nil)
    }
}

public enum JournalDraftRecoverySaveDisposition: Equatable, Sendable {
    case saved
    case unchanged
    case ignoredStale(latestGeneration: UInt64)
    /// Another process/window durably removed this editor lineage through the
    /// reported generation. This is not storage corruption and must not be
    /// retried as a canonical save.
    case discarded(latestGeneration: UInt64)
}

/// The result of re-establishing an exact draft checkpoint immediately before
/// a content-producing journal repository mutation. Callers must admit only
/// `ready`; both other cases represent a stale editor lineage.
public enum JournalDraftRecoveryMutationReadiness: Equatable, Sendable {
    case ready
    case superseded(latestGeneration: UInt64)
    case discarded(latestGeneration: UInt64)
}

public enum JournalDraftRecoveryMutationBlock: Equatable, Sendable {
    case superseded(latestGeneration: UInt64)
    case discarded(latestGeneration: UInt64)
}

public enum JournalDraftRecoveryLeaseRelease: Equatable, Sendable {
    case clean
    /// The repository callback returned, but recovery-lock identity or release
    /// could not be proven. The callback value remains authoritative; callers
    /// must retain recovery state and enter reconciliation instead of retrying.
    case indeterminate
}

public enum JournalDraftRecoveryLeasedMutationResult<Value: Sendable>: Sendable {
    case blocked(JournalDraftRecoveryMutationBlock)
    case performed(value: Value, release: JournalDraftRecoveryLeaseRelease)
}

extension JournalDraftRecoveryLeasedMutationResult: Equatable where Value: Equatable {}

private final class JournalDraftRecoveryProcessCommitCoordinator: @unchecked Sendable {
    final class Permit: @unchecked Sendable {
        private let stateLock = NSLock()
        private var coordinator: JournalDraftRecoveryProcessCommitCoordinator?

        fileprivate init(_ coordinator: JournalDraftRecoveryProcessCommitCoordinator) {
            self.coordinator = coordinator
        }

        func release(poisoned: Bool = false) {
            stateLock.lock()
            let coordinator = coordinator
            self.coordinator = nil
            stateLock.unlock()
            coordinator?.releasePermit(poisoned: poisoned)
        }

        deinit {
            release()
        }
    }

    private enum State: Equatable {
        case available
        case held
        case poisoned
    }

    private let condition = NSCondition()
    private var state: State

    init(initiallyPoisoned: Bool = false) {
        state = initiallyPoisoned ? .poisoned : .available
    }

    func acquire() throws -> Permit {
        condition.lock()
        while state == .held {
            condition.wait()
        }
        guard state != .poisoned else {
            condition.unlock()
            throw JournalDraftRecoveryError.unsafeStorage
        }
        state = .held
        condition.unlock()
        return Permit(self)
    }

    private func releasePermit(poisoned: Bool) {
        condition.lock()
        precondition(state == .held)
        state = poisoned ? .poisoned : .available
        condition.broadcast()
        condition.unlock()
    }
}

private final class JournalDraftRecoveryProcessCommitCoordinatorRegistry: @unchecked Sendable {
    private static let maximumRootCount = 1_024
    private let lock = NSLock()
    /// Strong references deliberately preserve poison until process relaunch.
    private var coordinators: [JournalRootID: JournalDraftRecoveryProcessCommitCoordinator] = [:]
    private let overflowCoordinator = JournalDraftRecoveryProcessCommitCoordinator(
        initiallyPoisoned: true
    )

    func coordinator(
        for rootID: JournalRootID
    ) -> JournalDraftRecoveryProcessCommitCoordinator {
        lock.lock()
        defer { lock.unlock() }
        if let current = coordinators[rootID] {
            return current
        }
        guard coordinators.count < Self.maximumRootCount else {
            return overflowCoordinator
        }
        let created = JournalDraftRecoveryProcessCommitCoordinator()
        coordinators[rootID] = created
        return created
    }
}

struct JournalDraftRecoveryLimits: Sendable {
    var maximumEncodedBytes: Int = 1_200_000
    var maximumTitleBytes: Int = 64 * 1024
    var maximumBodyBytes: Int = 1024 * 1024
    var maximumRecords: Int = 32
    var maximumCanonicalArtifacts: Int = 128
    /// Durable removal floors are independent of recoverable-record capacity.
    /// They cannot be time/boot garbage-collected because another live process
    /// may still hold an old draft. The compact ledger keeps this high bound
    /// out of the recovery directory's artifact count.
    var maximumGenerationFloorEntries: Int = 65_536
    var maximumGenerationFloorLedgerBytes: Int = 8 * 1024 * 1024

    func validated() -> JournalDraftRecoveryLimits {
        JournalDraftRecoveryLimits(
            maximumEncodedBytes: max(maximumEncodedBytes, 1),
            maximumTitleBytes: max(maximumTitleBytes, 1),
            maximumBodyBytes: max(maximumBodyBytes, 1),
            maximumRecords: max(maximumRecords, 1),
            maximumCanonicalArtifacts: max(maximumCanonicalArtifacts, maximumRecords),
            maximumGenerationFloorEntries: max(maximumGenerationFloorEntries, 1),
            maximumGenerationFloorLedgerBytes: max(maximumGenerationFloorLedgerBytes, 4_096)
        )
    }
}

struct JournalDraftRecoveryHooks: @unchecked Sendable {
    var beforeInstall: (@Sendable () -> Void)?

    init(beforeInstall: (@Sendable () -> Void)? = nil) {
        self.beforeInstall = beforeInstall
    }
}

/// App-local, root-scoped durable storage for editor drafts.
///
/// The store is intentionally independent from canonical journal writes. A
/// caller removes a generation only after its canonical save or conflict-copy
/// save reaches a terminal durable state.
public final class JournalDraftRecoveryStore: @unchecked Sendable {
    struct GenerationHighWaterKey: Hashable, Sendable {
        var rootID: JournalRootID
        var editorInstanceID: UUID
    }

    /// Stores may coordinate different roots concurrently, so the process-wide
    /// generation map carries its own synchronization.
    final class ProcessGenerationHighWater: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [GenerationHighWaterKey: UInt64] = [:]

        func generation(for key: GenerationHighWaterKey) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return values[key] ?? 0
        }

        func raise(_ generation: UInt64, for key: GenerationHighWaterKey) {
            lock.lock()
            defer { lock.unlock() }
            if generation > (values[key] ?? 0) {
                values[key] = generation
            }
        }
    }

    private final class LockedDirectoryLease: @unchecked Sendable {
        let supportDescriptor: Int32
        let directoryDescriptor: Int32
        let lockDescriptor: Int32

        private let stateLock = NSLock()
        private var processPermit: JournalDraftRecoveryProcessCommitCoordinator.Permit?
        private var releaseResult: Bool?

        init(
            supportDescriptor: Int32,
            directoryDescriptor: Int32,
            lockDescriptor: Int32,
            processPermit: JournalDraftRecoveryProcessCommitCoordinator.Permit
        ) {
            self.supportDescriptor = supportDescriptor
            self.directoryDescriptor = directoryDescriptor
            self.lockDescriptor = lockDescriptor
            self.processPermit = processPermit
        }

        @discardableResult
        func release(poisoned: Bool = false) -> Bool {
            stateLock.lock()
            let permit = processPermit
            processPermit = nil
            let previousResult = releaseResult
            stateLock.unlock()
            guard let permit else { return previousResult ?? false }

            var clean = !poisoned
            while journalDraftRecoveryFlock(lockDescriptor, LOCK_UN) != 0 {
                if errno == EINTR { continue }
                clean = false
                break
            }
            if Darwin.close(lockDescriptor) != 0 { clean = false }
            if Darwin.close(directoryDescriptor) != 0 { clean = false }
            if Darwin.close(supportDescriptor) != 0 { clean = false }
            permit.release(poisoned: !clean)
            stateLock.lock()
            releaseResult = clean
            stateLock.unlock()
            return clean
        }

        deinit {
            release()
        }
    }

    private struct LockedSaveResult {
        var disposition: JournalDraftRecoverySaveDisposition
        var generationToCommit: UInt64?
    }

    private enum LockedMutationAdmission: Sendable {
        case ready(LockedDirectoryLease)
        case blocked(JournalDraftRecoveryMutationBlock)
    }

    private static let schemaVersion = 1
    private static let generationFloorSchemaVersion = 1
    private static let generationFloorArtifactKind = "draft-generation-floor-ledger"
    private static let directoryName = "draft-recovery-v1"
    private static let lockName = ".draft-recovery.lock"
    private static let temporaryPrefix = ".draft-tmp-"
    private static let generationFloorLedgerPrefix = "floor-ledger-"
    private static let processCommitCoordinatorRegistry =
        JournalDraftRecoveryProcessCommitCoordinatorRegistry()
    private static let sharedProcessGenerationHighWater = ProcessGenerationHighWater()

    private let rootID: JournalRootID
    private let supportLocation: JournalRepositorySupportLocation
    private let fileManager: FileManager
    private let limits: JournalDraftRecoveryLimits
    private let hooks: JournalDraftRecoveryHooks
    private let processCommitCoordinator: JournalDraftRecoveryProcessCommitCoordinator
    private let processGenerationHighWater: ProcessGenerationHighWater

    var recoveryDirectoryURL: URL {
        supportLocation.recoveryRootURL.appendingPathComponent(
            Self.directoryName,
            isDirectory: true
        )
    }

    public init(
        rootID: JournalRootID,
        fileManager: FileManager = .default
    ) throws {
        self.rootID = rootID
        self.supportLocation = try JournalRepositorySupportLocation.applicationSupport(
            for: rootID,
            fileManager: fileManager
        )
        self.fileManager = fileManager
        self.limits = JournalDraftRecoveryLimits().validated()
        self.hooks = JournalDraftRecoveryHooks()
        self.processCommitCoordinator = Self.processCommitCoordinatorRegistry.coordinator(
            for: rootID
        )
        self.processGenerationHighWater = Self.sharedProcessGenerationHighWater
    }

    init(
        supportLocation: JournalRepositorySupportLocation,
        limits: JournalDraftRecoveryLimits = JournalDraftRecoveryLimits(),
        hooks: JournalDraftRecoveryHooks = JournalDraftRecoveryHooks(),
        processGenerationHighWater: ProcessGenerationHighWater? = nil,
        fileManager: FileManager = .default
    ) {
        self.rootID = supportLocation.rootID
        self.supportLocation = supportLocation
        self.fileManager = fileManager
        self.limits = limits.validated()
        self.hooks = hooks
        self.processCommitCoordinator = Self.processCommitCoordinatorRegistry.coordinator(
            for: supportLocation.rootID
        )
        self.processGenerationHighWater = processGenerationHighWater
            ?? Self.sharedProcessGenerationHighWater
    }

    @discardableResult
    public func save(
        _ record: JournalDraftRecoveryRecord
    ) throws -> JournalDraftRecoverySaveDisposition {
        try validate(record)
        let encoded = try encode(record)
        guard encoded.count <= limits.maximumEncodedBytes else {
            throw JournalDraftRecoveryError.recordTooLarge
        }

        var generationToCommit: UInt64?
        return try withLockedDirectory(
            processStateCommit: {
                if let generationToCommit {
                    self.raiseGenerationFloor(
                        generationToCommit,
                        editorInstanceID: record.editorInstanceID
                    )
                }
            }
        ) { directoryDescriptor in
            let result = try saveLocked(
                record,
                encoded: encoded,
                directoryDescriptor: directoryDescriptor
            )
            generationToCommit = result.generationToCommit
            return result.disposition
        }
    }

    /// Acquires the same in-process and cross-process commit lock used by
    /// `save`/`remove`, validates and persists the exact checkpoint, and keeps
    /// that lock held for the scoped journal repository callback.
    private func acquireLockedMutationAdmission(
        for record: JournalDraftRecoveryRecord
    ) throws -> LockedMutationAdmission {
        try validate(record)
        let encoded = try encode(record)
        guard encoded.count <= limits.maximumEncodedBytes else {
            throw JournalDraftRecoveryError.recordTooLarge
        }

        let lockedDirectory = try acquireLockedDirectoryLease()
        var transferred = false
        var poisonOnRelease = false
        defer {
            if !transferred {
                lockedDirectory.release(poisoned: poisonOnRelease)
            }
        }
        do {
            let result = try saveLocked(
                record,
                encoded: encoded,
                directoryDescriptor: lockedDirectory.directoryDescriptor
            )
            if let generation = result.generationToCommit {
                raiseGenerationFloor(
                    generation,
                    editorInstanceID: record.editorInstanceID
                )
            }
            try validateLockedDirectoryLease(lockedDirectory)

            switch result.disposition {
            case .saved, .unchanged:
                transferred = true
                return .ready(lockedDirectory)
            case .ignoredStale(let latestGeneration):
                return .blocked(
                    .superseded(latestGeneration: latestGeneration)
                )
            case .discarded(let latestGeneration):
                return .blocked(
                    .discarded(latestGeneration: latestGeneration)
                )
            }
        } catch {
            do {
                try validateLockedDirectoryLease(lockedDirectory)
            } catch {
                poisonOnRelease = true
                throw JournalDraftRecoveryError.unsafeStorage
            }
            throw error
        }
    }

    /// Linearizes one journal repository callback with recovery checkpoint
    /// save/remove across processes. The callback is never invoked when the
    /// caller was cancelled before admission. Once invoked, cancellation cannot
    /// release the lease early; the callback result is awaited and returned.
    public func withConfirmedJournalMutation<Value: Sendable>(
        _ record: JournalDraftRecoveryRecord,
        operation: @escaping @Sendable () async -> Value
    ) async throws -> JournalDraftRecoveryLeasedMutationResult<Value> {
        let acquisition = Task.detached(priority: .userInitiated) {
            try self.acquireLockedMutationAdmission(for: record)
        }
        let admission = try await acquisition.value
        switch admission {
        case .blocked(let block):
            return .blocked(block)
        case .ready(let lease):
            guard !Task.isCancelled else {
                _ = lease.release()
                throw CancellationError()
            }
            let value = await operation()
            // Releasing the cross-process lease is part of the user-initiated
            // mutation's critical path. A lower-priority task here makes the
            // awaiting caller block on utility work and triggers a real QoS
            // inversion under contention.
            let release = await Task.detached(priority: .userInitiated) {
                self.finishLockedMutationLease(lease)
            }.value
            return .performed(value: value, release: release)
        }
    }

    /// Test-only, non-scoped snapshot of mutation readiness. The recovery lock
    /// is released before this method returns, so production code must never
    /// use its `.ready` result to authorize a later repository mutation. Use
    /// `withConfirmedJournalMutation` for that linearized boundary.
    func mutationReadinessSnapshotForTesting(
        _ record: JournalDraftRecoveryRecord
    ) throws -> JournalDraftRecoveryMutationReadiness {
        switch try acquireLockedMutationAdmission(for: record) {
        case .ready(let lease):
            guard lease.release() else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            return .ready
        case .blocked(.superseded(let latestGeneration)):
            return .superseded(latestGeneration: latestGeneration)
        case .blocked(.discarded(let latestGeneration)):
            return .discarded(latestGeneration: latestGeneration)
        }
    }

    /// Runs only while the process permit and cross-process flock are held.
    private func saveLocked(
        _ record: JournalDraftRecoveryRecord,
        encoded: Data,
        directoryDescriptor: Int32
    ) throws -> LockedSaveResult {
        let scan = try scanDirectory(directoryDescriptor)
        let latest = scan.latestByEditor[record.editorInstanceID]
        let removalFloor = scan.generationFloorByEditor[
            record.editorInstanceID
        ] ?? 0
        let processFloor = generationFloor(
            editorInstanceID: record.editorInstanceID
        )
        if record.generation <= removalFloor {
            let floor = max(removalFloor, processFloor)
            return LockedSaveResult(
                disposition: .discarded(latestGeneration: floor),
                generationToCommit: floor
            )
        }
        if let latest {
            if latest.record.generation > record.generation {
                return LockedSaveResult(
                    disposition: .ignoredStale(
                        latestGeneration: latest.record.generation
                    ),
                    generationToCommit: latest.record.generation
                )
            }
            if latest.record.generation == record.generation {
                if latest.record.generation < processFloor {
                    return LockedSaveResult(
                        disposition: .ignoredStale(
                            latestGeneration: processFloor
                        ),
                        generationToCommit: processFloor
                    )
                }
                guard latest.record == record else {
                    throw JournalDraftRecoveryError.generationConflict
                }
                try pruneOlderGenerations(
                    than: record.generation,
                    editorInstanceID: record.editorInstanceID,
                    scan: scan,
                    directoryDescriptor: directoryDescriptor
                )
                return LockedSaveResult(
                    disposition: .unchanged,
                    generationToCommit: latest.record.generation
                )
            }
        }
        let durableFloor = max(
            processFloor,
            max(latest?.record.generation ?? 0, removalFloor)
        )
        if record.generation <= durableFloor {
            return LockedSaveResult(
                disposition: .ignoredStale(latestGeneration: durableFloor),
                generationToCommit: durableFloor
            )
        }
        if latest == nil, scan.latestByEditor.count >= limits.maximumRecords {
            throw JournalDraftRecoveryError.capacityExceeded
        }
        guard scan.canonical.count < limits.maximumCanonicalArtifacts else {
            throw JournalDraftRecoveryError.capacityExceeded
        }

        let canonicalName = try Self.canonicalName(
            editorInstanceID: record.editorInstanceID,
            generation: record.generation
        )
        guard scan.canonical.allSatisfy({ $0.name != canonicalName }) else {
            throw JournalDraftRecoveryError.generationConflict
        }

        let temporaryName = Self.temporaryPrefix + UUID().uuidString.lowercased()
        let created = try createTemporaryFile(
            named: temporaryName,
            data: encoded,
            directoryDescriptor: directoryDescriptor
        )
        var installed = false
        defer {
            if !installed {
                removeOwnedTemporaryIfPresent(
                    named: temporaryName,
                    expected: created,
                    directoryDescriptor: directoryDescriptor
                )
            }
        }

        hooks.beforeInstall?()
        try installExclusive(
            temporaryName: temporaryName,
            canonicalName: canonicalName,
            directoryDescriptor: directoryDescriptor
        )
        installed = true
        try synchronize(directoryDescriptor)

        let installedArtifact = try readCanonical(
            named: canonicalName,
            expectedFilename: ParsedCanonicalName(
                editorInstanceID: record.editorInstanceID,
                generation: record.generation
            ),
            directoryDescriptor: directoryDescriptor
        )
        guard installedArtifact.information.st_dev == created.st_dev,
              installedArtifact.information.st_ino == created.st_ino,
              installedArtifact.record == record else {
            throw JournalDraftRecoveryError.unsafeStorage
        }

        let refreshed = try scanDirectory(directoryDescriptor)
        try pruneOlderGenerations(
            than: record.generation,
            editorInstanceID: record.editorInstanceID,
            scan: refreshed,
            directoryDescriptor: directoryDescriptor
        )
        return LockedSaveResult(
            disposition: .saved,
            generationToCommit: record.generation
        )
    }

    public func load(editorInstanceID: UUID) throws -> JournalDraftRecoveryRecord? {
        var observedGeneration: UInt64?
        return try withLockedDirectory(
            processStateCommit: {
                if let observedGeneration {
                    self.raiseGenerationFloor(
                        observedGeneration,
                        editorInstanceID: editorInstanceID
                    )
                }
            }
        ) { directoryDescriptor in
            let record = try scanDirectory(directoryDescriptor)
                .latestByEditor[editorInstanceID]?.record
            observedGeneration = record?.generation
            return record
        }
    }

    /// Returns one latest record per editor in deterministic order: newest
    /// `updatedAt` first, then lowercase editor UUID, then generation.
    public func loadAll() throws -> [JournalDraftRecoveryRecord] {
        var observedGenerations: [(UUID, UInt64)] = []
        return try withLockedDirectory(
            processStateCommit: {
                for (editorInstanceID, generation) in observedGenerations {
                    self.raiseGenerationFloor(
                        generation,
                        editorInstanceID: editorInstanceID
                    )
                }
            }
        ) { directoryDescriptor in
            let values = try scanDirectory(directoryDescriptor).latestByEditor.values.map(\.record)
            observedGenerations = values.map {
                ($0.editorInstanceID, $0.generation)
            }
            return values.sorted(by: Self.recordOrder)
        }
    }

    /// Returns a relaunch-safe next generation. A concurrent writer may still
    /// win after this call; `save` safely reports stale/conflicting generations.
    public func nextGeneration(for editorInstanceID: UUID) throws -> UInt64 {
        var generationToCommit: UInt64?
        return try withLockedDirectory(
            processStateCommit: {
                if let generationToCommit {
                    self.raiseGenerationFloor(
                        generationToCommit,
                        editorInstanceID: editorInstanceID
                    )
                }
            }
        ) { directoryDescriptor in
            let scan = try scanDirectory(directoryDescriptor)
            let latestGeneration = scan.latestByEditor[
                editorInstanceID
            ]?.record.generation ?? 0
            let durableRemovalFloor = scan.generationFloorByEditor[
                editorInstanceID
            ] ?? 0
            let observedFloor = max(
                latestGeneration,
                max(
                    durableRemovalFloor,
                    generationFloor(editorInstanceID: editorInstanceID)
                )
            )
            guard observedFloor < UInt64.max else {
                throw JournalDraftRecoveryError.generationExhausted
            }
            generationToCommit = observedFloor
            return observedFloor + 1
        }
    }

    /// Removes only validated canonical generations. A bound prevents an older
    /// terminal save from deleting a newer draft produced while it was pending.
    @discardableResult
    public func remove(
        editorInstanceID: UUID,
        throughGeneration: UInt64? = nil
    ) throws -> Bool {
        var generationToCommit: UInt64?
        return try withLockedDirectory(
            processStateCommit: {
                if let generationToCommit {
                    self.raiseGenerationFloor(
                        generationToCommit,
                        editorInstanceID: editorInstanceID
                    )
                }
            }
        ) { directoryDescriptor in
            let scan = try scanDirectory(directoryDescriptor)
            let candidates = scan.canonical.filter { artifact in
                artifact.record.editorInstanceID == editorInstanceID
                    && throughGeneration.map { artifact.record.generation <= $0 } ?? true
            }
            guard let removalFloor = throughGeneration
                ?? candidates.map(\.record.generation).max() else {
                return false
            }
            // Persist the content-free high-water before unlinking the draft.
            // A crash between these steps may retain an old record, but no
            // other process can ever expose or re-save that removed generation.
            try persistGenerationFloor(
                removalFloor,
                editorInstanceID: editorInstanceID,
                scan: scan,
                directoryDescriptor: directoryDescriptor
            )
            for candidate in candidates {
                try unlinkValidated(
                    candidate,
                    directoryDescriptor: directoryDescriptor
                )
            }
            if !candidates.isEmpty {
                try synchronize(directoryDescriptor)
            }
            generationToCommit = removalFloor
            return !candidates.isEmpty
        }
    }

    private func generationFloor(editorInstanceID: UUID) -> UInt64 {
        processGenerationHighWater.generation(
            for: GenerationHighWaterKey(
                rootID: rootID,
                editorInstanceID: editorInstanceID
            )
        )
    }

    private func raiseGenerationFloor(
        _ generation: UInt64,
        editorInstanceID: UUID
    ) {
        let key = GenerationHighWaterKey(
            rootID: rootID,
            editorInstanceID: editorInstanceID
        )
        processGenerationHighWater.raise(generation, for: key)
    }

    private func validate(_ record: JournalDraftRecoveryRecord) throws {
        guard record.rootID == rootID,
              record.generation > 0,
              record.date.timeIntervalSinceReferenceDate.isFinite,
              record.updatedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw JournalDraftRecoveryError.invalidRecord
        }
        guard record.title.lengthOfBytes(using: .utf8) <= limits.maximumTitleBytes,
              record.body.lengthOfBytes(using: .utf8) <= limits.maximumBodyBytes else {
            throw JournalDraftRecoveryError.recordTooLarge
        }
        switch (record.entryID, record.baseRevision) {
        case (nil, nil):
            break
        case let (.some(entryID), .some(revision)) where revision.entryID == entryID:
            break
        case (.some, nil):
            break
        default:
            throw JournalDraftRecoveryError.invalidRecord
        }
    }

    private func encode(_ record: JournalDraftRecoveryRecord) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(
                Envelope(schemaVersion: Self.schemaVersion, record: record)
            )
        } catch {
            throw JournalDraftRecoveryError.invalidRecord
        }
    }

    private func decode(_ data: Data) throws -> JournalDraftRecoveryRecord {
        let decoder = JSONDecoder()
        let version: VersionProbe
        do {
            version = try decoder.decode(VersionProbe.self, from: data)
        } catch {
            throw JournalDraftRecoveryError.corruptStorage
        }
        guard version.schemaVersion == Self.schemaVersion else {
            throw JournalDraftRecoveryError.unsupportedSchema
        }
        let envelope: Envelope
        do {
            envelope = try decoder.decode(Envelope.self, from: data)
        } catch {
            throw JournalDraftRecoveryError.corruptStorage
        }
        do {
            try validate(envelope.record)
        } catch {
            throw JournalDraftRecoveryError.corruptStorage
        }
        return envelope.record
    }

    private func encodeGenerationFloorLedger(
        ledgerGeneration: UInt64,
        floors: [UUID: UInt64]
    ) throws -> Data {
        guard ledgerGeneration > 0,
              floors.count <= limits.maximumGenerationFloorEntries,
              floors.values.allSatisfy({ $0 > 0 }) else {
            throw JournalDraftRecoveryError.capacityExceeded
        }
        let entries = floors.map {
            GenerationFloorEntry(editorInstanceID: $0.key, generation: $0.value)
        }.sorted {
            $0.editorInstanceID.uuidString.lowercased()
                < $1.editorInstanceID.uuidString.lowercased()
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(
                GenerationFloorLedgerEnvelope(
                    floorSchemaVersion: Self.generationFloorSchemaVersion,
                    artifactKind: Self.generationFloorArtifactKind,
                    rootID: rootID,
                    ledgerGeneration: ledgerGeneration,
                    entries: entries
                )
            )
            guard data.count <= limits.maximumGenerationFloorLedgerBytes else {
                throw JournalDraftRecoveryError.capacityExceeded
            }
            return data
        } catch let error as JournalDraftRecoveryError {
            throw error
        } catch {
            throw JournalDraftRecoveryError.invalidRecord
        }
    }

    private func decodeGenerationFloorLedger(
        _ data: Data
    ) throws -> GenerationFloorLedgerEnvelope {
        guard data.count <= limits.maximumGenerationFloorLedgerBytes else {
            throw JournalDraftRecoveryError.capacityExceeded
        }
        let ledger: GenerationFloorLedgerEnvelope
        do {
            ledger = try JSONDecoder().decode(GenerationFloorLedgerEnvelope.self, from: data)
        } catch {
            throw JournalDraftRecoveryError.corruptStorage
        }
        guard ledger.floorSchemaVersion == Self.generationFloorSchemaVersion,
              ledger.artifactKind == Self.generationFloorArtifactKind else {
            throw JournalDraftRecoveryError.unsupportedSchema
        }
        guard ledger.rootID == rootID,
              ledger.ledgerGeneration > 0,
              ledger.entries.count <= limits.maximumGenerationFloorEntries,
              ledger.entries.allSatisfy({ $0.generation > 0 }),
              Set(ledger.entries.map(\.editorInstanceID)).count == ledger.entries.count else {
            throw JournalDraftRecoveryError.corruptStorage
        }
        return ledger
    }

    private func withLockedDirectory<T>(
        processStateCommit: (() -> Void)? = nil,
        _ operation: (Int32) throws -> T
    ) throws -> T {
        let lockedDirectory = try acquireLockedDirectoryLease()
        do {
            let value = try operation(lockedDirectory.directoryDescriptor)
            try validateLockedDirectoryLease(lockedDirectory)
            processStateCommit?()
            guard lockedDirectory.release() else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            return value
        } catch {
            // A path replacement can split cooperating processes across two
            // different flock inodes. Prefer the binding failure over the
            // original operation error so a caller can never treat an orphaned
            // descriptor write as a safe, retryable storage failure.
            let bindingIsValid: Bool
            do {
                try validateLockedDirectoryLease(lockedDirectory)
                bindingIsValid = true
            } catch {
                bindingIsValid = false
            }
            let releasedCleanly = lockedDirectory.release(
                poisoned: !bindingIsValid
            )
            guard bindingIsValid, releasedCleanly else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            throw error
        }
    }

    /// All store operations use this order: process permit -> support namespace
    /// -> recovery directory -> cross-process flock. A journal mutation retains
    /// the returned object across its repository await; ordinary save/remove
    /// release it at the end of `withLockedDirectory`.
    private func acquireLockedDirectoryLease() throws -> LockedDirectoryLease {
        let processPermit = try processCommitCoordinator.acquire()
        var supportDescriptor: Int32 = -1
        var directoryDescriptor: Int32 = -1
        var lockDescriptor: Int32 = -1
        var lockAcquired = false
        do {
            do {
                _ = try supportLocation.prepare(fileManager: fileManager)
            } catch let supportError as JournalRepositorySupportError {
                if case .backupExclusionFailed = supportError {
                    throw JournalDraftRecoveryError.backupExclusionFailed
                }
                throw JournalDraftRecoveryError.unsafeStorage
            } catch {
                throw JournalDraftRecoveryError.unsafeStorage
            }

            supportDescriptor = try openDirectory(
                at: supportLocation.recoveryRootURL
            )
            directoryDescriptor = try prepareRecoveryDirectory(
                supportDescriptor: supportDescriptor
            )
            try excludeRecoveryDirectoryFromBackup(
                directoryDescriptor: directoryDescriptor
            )
            lockDescriptor = try openOrCreateLockFile(
                directoryDescriptor: directoryDescriptor
            )
            try acquireLock(lockDescriptor)
            lockAcquired = true
            try validateDirectoryBinding(
                supportDescriptor: supportDescriptor,
                directoryDescriptor: directoryDescriptor
            )
            try validateLockBinding(
                directoryDescriptor: directoryDescriptor,
                lockDescriptor: lockDescriptor
            )
            return LockedDirectoryLease(
                supportDescriptor: supportDescriptor,
                directoryDescriptor: directoryDescriptor,
                lockDescriptor: lockDescriptor,
                processPermit: processPermit
            )
        } catch {
            var releaseIsClean = true
            if lockAcquired {
                releaseIsClean = releaseLock(lockDescriptor)
            }
            if lockDescriptor >= 0 {
                if Darwin.close(lockDescriptor) != 0 { releaseIsClean = false }
            }
            if directoryDescriptor >= 0 {
                if Darwin.close(directoryDescriptor) != 0 { releaseIsClean = false }
            }
            if supportDescriptor >= 0 {
                if Darwin.close(supportDescriptor) != 0 { releaseIsClean = false }
            }
            let unsafeBinding = (error as? JournalDraftRecoveryError) == .unsafeStorage
            processPermit.release(poisoned: unsafeBinding || !releaseIsClean)
            throw error
        }
    }

    private func validateLockedDirectoryLease(
        _ lease: LockedDirectoryLease
    ) throws {
        try validateDirectoryBinding(
            supportDescriptor: lease.supportDescriptor,
            directoryDescriptor: lease.directoryDescriptor
        )
        try validateLockBinding(
            directoryDescriptor: lease.directoryDescriptor,
            lockDescriptor: lease.lockDescriptor
        )
    }

    private func finishLockedMutationLease(
        _ lease: LockedDirectoryLease
    ) -> JournalDraftRecoveryLeaseRelease {
        let bindingIsValid: Bool
        do {
            try validateLockedDirectoryLease(lease)
            bindingIsValid = true
        } catch {
            bindingIsValid = false
        }
        let releasedCleanly = lease.release(poisoned: !bindingIsValid)
        return bindingIsValid && releasedCleanly ? .clean : .indeterminate
    }

    private func prepareRecoveryDirectory(
        supportDescriptor: Int32
    ) throws -> Int32 {
        var created = false
        let mkdirResult = Self.directoryName.withCString {
            Darwin.mkdirat(supportDescriptor, $0, mode_t(0o700))
        }
        if mkdirResult == 0 {
            created = true
        } else if errno != EEXIST {
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        guard let inspected = try inspectAt(
            parentDescriptor: supportDescriptor,
            name: Self.directoryName
        ), itemType(inspected) == .directory else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let descriptor = Self.directoryName.withCString {
            Darwin.openat(
                supportDescriptor,
                $0,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        do {
            let opened = try descriptorInformation(descriptor)
            guard itemType(opened) == .directory,
                  sameIdentity(opened, inspected),
                  Darwin.fchmod(descriptor, mode_t(0o700)) == 0 else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            if created {
                try synchronize(descriptor)
                try synchronize(supportDescriptor)
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private func excludeRecoveryDirectoryFromBackup(
        directoryDescriptor: Int32
    ) throws {
        let before = try descriptorInformation(directoryDescriptor)
        do {
            var target = recoveryDirectoryURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try target.setResourceValues(values)
            let observed = try target.resourceValues(forKeys: [.isExcludedFromBackupKey])
            guard observed.isExcludedFromBackup == true else {
                throw JournalDraftRecoveryError.backupExclusionFailed
            }
        } catch let error as JournalDraftRecoveryError {
            throw error
        } catch {
            throw JournalDraftRecoveryError.backupExclusionFailed
        }
        let after = try descriptorInformation(directoryDescriptor)
        guard sameIdentity(before, after) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
    }

    private func openOrCreateLockFile(
        directoryDescriptor: Int32
    ) throws -> Int32 {
        var created = false
        var descriptor = Self.lockName.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
        }
        if descriptor >= 0 {
            created = true
        } else if errno == EEXIST {
            descriptor = Self.lockName.withCString {
                Darwin.openat(
                    directoryDescriptor,
                    $0,
                    O_RDWR | O_CLOEXEC | O_NOFOLLOW
                )
            }
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        do {
            let information = try descriptorInformation(descriptor)
            guard itemType(information) == .regularFile,
                  information.st_nlink == 1 else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            if created {
                guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
                    throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
                }
                try synchronize(descriptor)
                try synchronize(directoryDescriptor)
            } else {
                guard permissions(information) == mode_t(0o600) else {
                    throw JournalDraftRecoveryError.unsafeStorage
                }
            }
            guard let installed = try inspectAt(
                parentDescriptor: directoryDescriptor,
                name: Self.lockName
            ), sameIdentity(installed, information) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private func acquireLock(_ descriptor: Int32) throws {
        while journalDraftRecoveryFlock(descriptor, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
    }

    private func releaseLock(_ descriptor: Int32) -> Bool {
        while journalDraftRecoveryFlock(descriptor, LOCK_UN) != 0 {
            if errno != EINTR { return false }
        }
        return true
    }

    private func validateDirectoryBinding(
        supportDescriptor: Int32,
        directoryDescriptor: Int32
    ) throws {
        guard let pathInformation = try inspectAt(
            parentDescriptor: supportDescriptor,
            name: Self.directoryName
        ) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let opened = try descriptorInformation(directoryDescriptor)
        guard itemType(pathInformation) == .directory,
              itemType(opened) == .directory,
              permissions(opened) == mode_t(0o700),
              sameIdentity(pathInformation, opened) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
    }

    private func validateLockBinding(
        directoryDescriptor: Int32,
        lockDescriptor: Int32
    ) throws {
        guard let pathInformation = try inspectAt(
            parentDescriptor: directoryDescriptor,
            name: Self.lockName
        ) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let opened = try descriptorInformation(lockDescriptor)
        guard itemType(pathInformation) == .regularFile,
              itemType(opened) == .regularFile,
              pathInformation.st_nlink == 1,
              opened.st_nlink == 1,
              permissions(opened) == mode_t(0o600),
              sameIdentity(pathInformation, opened) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
    }

    private func scanDirectory(_ directoryDescriptor: Int32) throws -> ScanResult {
        let names = try directoryNames(directoryDescriptor)
        guard names.count <= limits.maximumCanonicalArtifacts * 2 + 96 else {
            throw JournalDraftRecoveryError.capacityExceeded
        }

        var canonical: [StoredArtifact] = []
        var ledgers: [StoredGenerationFloorLedger] = []
        for name in names.sorted() where name != Self.lockName {
            guard let information = try inspectAt(
                parentDescriptor: directoryDescriptor,
                name: name
            ) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            guard itemType(information) == .regularFile,
                  information.st_nlink == 1,
                  permissions(information) == mode_t(0o600) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            if name.hasPrefix(Self.temporaryPrefix) {
                guard information.st_size >= 0,
                      information.st_size <= off_t(max(
                        limits.maximumEncodedBytes,
                        limits.maximumGenerationFloorLedgerBytes
                      )) else {
                    throw JournalDraftRecoveryError.corruptStorage
                }
                continue
            }
            if let ledgerGeneration = Self.parseGenerationFloorLedgerName(name) {
                ledgers.append(
                    try readGenerationFloorLedger(
                        named: name,
                        expectedGeneration: ledgerGeneration,
                        directoryDescriptor: directoryDescriptor
                    )
                )
                continue
            }
            guard let parsed = Self.parseCanonicalName(name) else {
                throw JournalDraftRecoveryError.corruptStorage
            }
            canonical.append(
                try readCanonical(
                    named: name,
                    expectedFilename: parsed,
                    directoryDescriptor: directoryDescriptor
                )
            )
        }
        let latestLedger = ledgers.max {
            $0.ledgerGeneration < $1.ledgerGeneration
        }
        let generationFloorByEditor = latestLedger?.floors ?? [:]
        if let latestLedger {
            for older in ledgers where older.name != latestLedger.name {
                guard older.floors.allSatisfy({ editor, generation in
                    (generationFloorByEditor[editor] ?? 0) >= generation
                }) else {
                    throw JournalDraftRecoveryError.corruptStorage
                }
            }
        }

        // Finish any discard interrupted after the ledger became durable but
        // before its record unlink. The ledger stays authoritative throughout.
        let discarded = canonical.filter { artifact in
            artifact.record.generation <= (
                generationFloorByEditor[artifact.record.editorInstanceID] ?? 0
            )
        }
        for artifact in discarded {
            try unlinkValidated(artifact, directoryDescriptor: directoryDescriptor)
        }
        if !discarded.isEmpty {
            try synchronize(directoryDescriptor)
            let discardedNames = Set(discarded.map(\.name))
            canonical.removeAll { discardedNames.contains($0.name) }
        }

        // A record save is durable before older generations are pruned. Heal
        // that crash window on every scan so valid historical artifacts cannot
        // exhaust the canonical-record budget.
        var newestRecordByEditor: [UUID: StoredArtifact] = [:]
        for artifact in canonical {
            let editor = artifact.record.editorInstanceID
            if let current = newestRecordByEditor[editor] {
                if artifact.record.generation > current.record.generation {
                    newestRecordByEditor[editor] = artifact
                }
            } else {
                newestRecordByEditor[editor] = artifact
            }
        }
        let supersededRecords = canonical.filter { artifact in
            newestRecordByEditor[artifact.record.editorInstanceID]?.name != artifact.name
        }
        for artifact in supersededRecords {
            try unlinkValidated(artifact, directoryDescriptor: directoryDescriptor)
        }
        if !supersededRecords.isEmpty {
            try synchronize(directoryDescriptor)
            let supersededNames = Set(supersededRecords.map(\.name))
            canonical.removeAll { supersededNames.contains($0.name) }
        }

        if let latestLedger {
            let superseded = ledgers.filter { $0.name != latestLedger.name }
            for ledger in superseded {
                try unlinkValidatedGenerationFloorLedger(
                    ledger,
                    directoryDescriptor: directoryDescriptor
                )
            }
            if !superseded.isEmpty {
                try synchronize(directoryDescriptor)
            }
        }
        guard canonical.count <= limits.maximumCanonicalArtifacts else {
            throw JournalDraftRecoveryError.capacityExceeded
        }

        var latestByEditor: [UUID: StoredArtifact] = [:]
        for artifact in canonical {
            let editor = artifact.record.editorInstanceID
            if let current = latestByEditor[editor] {
                if artifact.record.generation > current.record.generation {
                    latestByEditor[editor] = artifact
                }
            } else {
                latestByEditor[editor] = artifact
            }
        }
        guard latestByEditor.count <= limits.maximumRecords else {
            throw JournalDraftRecoveryError.capacityExceeded
        }
        return ScanResult(
            canonical: canonical,
            generationFloorLedger: latestLedger,
            generationFloorByEditor: generationFloorByEditor,
            latestByEditor: latestByEditor
        )
    }

    private func readGenerationFloorLedger(
        named name: String,
        expectedGeneration: UInt64,
        directoryDescriptor: Int32
    ) throws -> StoredGenerationFloorLedger {
        guard let inspected = try inspectAt(
            parentDescriptor: directoryDescriptor,
            name: name
        ), itemType(inspected) == .regularFile,
           inspected.st_nlink == 1,
           permissions(inspected) == mode_t(0o600),
           inspected.st_size > 0,
           inspected.st_size <= off_t(limits.maximumGenerationFloorLedgerBytes) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let descriptor = name.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        defer { _ = Darwin.close(descriptor) }
        let opened = try descriptorInformation(descriptor)
        guard itemType(opened) == .regularFile,
              opened.st_nlink == 1,
              permissions(opened) == mode_t(0o600),
              sameIdentity(inspected, opened),
              opened.st_size == inspected.st_size else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let data = try readExactly(descriptor: descriptor, count: Int(opened.st_size))
        let after = try descriptorInformation(descriptor)
        guard sameIdentity(opened, after), after.st_size == opened.st_size else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let ledger = try decodeGenerationFloorLedger(data)
        guard ledger.ledgerGeneration == expectedGeneration else {
            throw JournalDraftRecoveryError.corruptStorage
        }
        return StoredGenerationFloorLedger(
            name: name,
            ledgerGeneration: ledger.ledgerGeneration,
            floors: Dictionary(
                uniqueKeysWithValues: ledger.entries.map {
                    ($0.editorInstanceID, $0.generation)
                }
            ),
            information: opened
        )
    }

    private func readCanonical(
        named name: String,
        expectedFilename: ParsedCanonicalName,
        directoryDescriptor: Int32
    ) throws -> StoredArtifact {
        guard let inspected = try inspectAt(
            parentDescriptor: directoryDescriptor,
            name: name
        ), itemType(inspected) == .regularFile,
           inspected.st_nlink == 1,
           permissions(inspected) == mode_t(0o600),
           inspected.st_size > 0,
           inspected.st_size <= off_t(limits.maximumEncodedBytes) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let descriptor = name.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        defer { _ = Darwin.close(descriptor) }
        let opened = try descriptorInformation(descriptor)
        guard itemType(opened) == .regularFile,
              opened.st_nlink == 1,
              permissions(opened) == mode_t(0o600),
              sameIdentity(inspected, opened),
              opened.st_size == inspected.st_size else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let data = try readExactly(
            descriptor: descriptor,
            count: Int(opened.st_size)
        )
        let after = try descriptorInformation(descriptor)
        guard sameIdentity(opened, after), after.st_size == opened.st_size else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let record = try decode(data)
        guard record.editorInstanceID == expectedFilename.editorInstanceID,
              record.generation == expectedFilename.generation else {
            throw JournalDraftRecoveryError.corruptStorage
        }
        return StoredArtifact(name: name, record: record, information: opened)
    }

    private func createTemporaryFile(
        named name: String,
        data: Data,
        directoryDescriptor: Int32
    ) throws -> stat {
        let descriptor = name.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        var needsClose = true
        do {
            var information = try descriptorInformation(descriptor)
            guard itemType(information) == .regularFile,
                  information.st_nlink == 1,
                  Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            try writeAll(data, descriptor: descriptor)
            try synchronize(descriptor)
            information = try descriptorInformation(descriptor)
            guard information.st_size == off_t(data.count),
                  permissions(information) == mode_t(0o600),
                  let pathInformation = try inspectAt(
                    parentDescriptor: directoryDescriptor,
                    name: name
                  ), sameIdentity(pathInformation, information) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            let closeResult = Darwin.close(descriptor)
            needsClose = false
            guard closeResult == 0 else {
                throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
            }
            return information
        } catch {
            if needsClose { _ = Darwin.close(descriptor) }
            throw error
        }
    }

    private func installExclusive(
        temporaryName: String,
        canonicalName: String,
        directoryDescriptor: Int32
    ) throws {
        let result = temporaryName.withCString { temporaryPointer in
            canonicalName.withCString { canonicalPointer in
                Darwin.renameatx_np(
                    directoryDescriptor,
                    temporaryPointer,
                    directoryDescriptor,
                    canonicalPointer,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        guard result == 0 else {
            if errno == EEXIST {
                throw JournalDraftRecoveryError.generationConflict
            }
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
    }

    private func pruneOlderGenerations(
        than generation: UInt64,
        editorInstanceID: UUID,
        scan: ScanResult,
        directoryDescriptor: Int32
    ) throws {
        let older = scan.canonical.filter {
            $0.record.editorInstanceID == editorInstanceID
                && $0.record.generation < generation
        }
        guard !older.isEmpty else { return }
        for artifact in older {
            try unlinkValidated(artifact, directoryDescriptor: directoryDescriptor)
        }
        try synchronize(directoryDescriptor)
    }

    private func persistGenerationFloor(
        _ generation: UInt64,
        editorInstanceID: UUID,
        scan: ScanResult,
        directoryDescriptor: Int32
    ) throws {
        if (scan.generationFloorByEditor[editorInstanceID] ?? 0) >= generation {
            return
        }
        var floors = scan.generationFloorByEditor
        if floors[editorInstanceID] == nil,
           floors.count >= limits.maximumGenerationFloorEntries {
            throw JournalDraftRecoveryError.capacityExceeded
        }
        floors[editorInstanceID] = generation
        let previousLedgerGeneration = scan.generationFloorLedger?.ledgerGeneration ?? 0
        guard previousLedgerGeneration < UInt64.max else {
            throw JournalDraftRecoveryError.generationExhausted
        }
        let ledgerGeneration = previousLedgerGeneration + 1
        let encoded = try encodeGenerationFloorLedger(
            ledgerGeneration: ledgerGeneration,
            floors: floors
        )
        let canonicalName = try Self.generationFloorLedgerName(
            generation: ledgerGeneration
        )

        let temporaryName = Self.temporaryPrefix + UUID().uuidString.lowercased()
        let created = try createTemporaryFile(
            named: temporaryName,
            data: encoded,
            directoryDescriptor: directoryDescriptor
        )
        var installed = false
        defer {
            if !installed {
                removeOwnedTemporaryIfPresent(
                    named: temporaryName,
                    expected: created,
                    directoryDescriptor: directoryDescriptor
                )
            }
        }
        try installExclusive(
            temporaryName: temporaryName,
            canonicalName: canonicalName,
            directoryDescriptor: directoryDescriptor
        )
        installed = true
        try synchronize(directoryDescriptor)

        let installedLedger = try readGenerationFloorLedger(
            named: canonicalName,
            expectedGeneration: ledgerGeneration,
            directoryDescriptor: directoryDescriptor
        )
        guard installedLedger.information.st_dev == created.st_dev,
              installedLedger.information.st_ino == created.st_ino,
              installedLedger.floors == floors else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        if let previous = scan.generationFloorLedger {
            try unlinkValidatedGenerationFloorLedger(
                previous,
                directoryDescriptor: directoryDescriptor
            )
            try synchronize(directoryDescriptor)
        }
    }

    private func unlinkValidated(
        _ artifact: StoredArtifact,
        directoryDescriptor: Int32
    ) throws {
        guard let current = try inspectAt(
            parentDescriptor: directoryDescriptor,
            name: artifact.name
        ), itemType(current) == .regularFile,
           current.st_nlink == 1,
           sameIdentity(current, artifact.information) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let result = artifact.name.withCString {
            Darwin.unlinkat(directoryDescriptor, $0, 0)
        }
        guard result == 0 else {
            if errno == ENOENT { return }
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
    }

    private func unlinkValidatedGenerationFloorLedger(
        _ artifact: StoredGenerationFloorLedger,
        directoryDescriptor: Int32
    ) throws {
        guard let current = try inspectAt(
            parentDescriptor: directoryDescriptor,
            name: artifact.name
        ), itemType(current) == .regularFile,
           current.st_nlink == 1,
           sameIdentity(current, artifact.information) else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        let result = artifact.name.withCString {
            Darwin.unlinkat(directoryDescriptor, $0, 0)
        }
        guard result == 0 else {
            if errno == ENOENT { return }
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
    }

    private func removeOwnedTemporaryIfPresent(
        named name: String,
        expected: stat,
        directoryDescriptor: Int32
    ) {
        guard let current = (try? inspectAt(
            parentDescriptor: directoryDescriptor,
            name: name
        )) ?? nil,
              itemType(current) == .regularFile,
              current.st_nlink == 1,
              sameIdentity(current, expected) else {
            return
        }
        if name.withCString({ Darwin.unlinkat(directoryDescriptor, $0, 0) }) == 0 {
            try? synchronize(directoryDescriptor)
        }
    }

    private func openDirectory(at url: URL) throws -> Int32 {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else {
            throw JournalDraftRecoveryError.unsafeStorage
        }
        do {
            let information = try descriptorInformation(descriptor)
            guard itemType(information) == .directory,
                  permissions(information) == mode_t(0o700) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
            return descriptor
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private func inspectAt(
        parentDescriptor: Int32,
        name: String
    ) throws -> stat? {
        var information = stat()
        let result = name.withCString {
            Darwin.fstatat(
                parentDescriptor,
                $0,
                &information,
                AT_SYMLINK_NOFOLLOW
            )
        }
        if result == 0 { return information }
        if errno == ENOENT { return nil }
        throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
    }

    private func descriptorInformation(_ descriptor: Int32) throws -> stat {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        return information
    }

    private func directoryNames(_ descriptor: Int32) throws -> [String] {
        // `dup`/`F_DUPFD_CLOEXEC` would share the directory stream offset with
        // `descriptor`, causing a second scan in the same locked operation to
        // start at EOF. Re-open `.` relative to the already validated directory
        // instead so every scan has an independent open-file description.
        let reopened = Darwin.openat(
            descriptor,
            ".",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard reopened >= 0 else {
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        do {
            let expected = try descriptorInformation(descriptor)
            let actual = try descriptorInformation(reopened)
            guard itemType(actual) == .directory,
                  sameIdentity(expected, actual) else {
                throw JournalDraftRecoveryError.unsafeStorage
            }
        } catch {
            _ = Darwin.close(reopened)
            throw error
        }
        guard let directory = Darwin.fdopendir(reopened) else {
            _ = Darwin.close(reopened)
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        defer { _ = Darwin.closedir(directory) }
        var names: [String] = []
        errno = 0
        while let entry = Darwin.readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." {
                names.append(name)
            }
            errno = 0
        }
        if errno != 0 {
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
        return names
    }

    private func readExactly(descriptor: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        let readCount: Int = try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < count {
                let result = Darwin.pread(
                    descriptor,
                    base.advanced(by: offset),
                    count - offset,
                    off_t(offset)
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
                }
                if result == 0 { break }
                offset += result
            }
            return offset
        }
        guard readCount == count else {
            throw JournalDraftRecoveryError.corruptStorage
        }
        return data
    }

    private func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let result = Darwin.write(
                    descriptor,
                    base.advanced(by: offset),
                    buffer.count - offset
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
                }
                guard result > 0 else {
                    throw JournalDraftRecoveryError.ioFailure(code: EIO)
                }
                offset += result
            }
        }
    }

    private func synchronize(_ descriptor: Int32) throws {
        while Darwin.fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw JournalDraftRecoveryError.ioFailure(code: capturedErrno())
        }
    }

    private func capturedErrno() -> Int32 {
        errno == 0 ? EIO : errno
    }

    private static func canonicalName(
        editorInstanceID: UUID,
        generation: UInt64
    ) throws -> String {
        guard generation > 0 else {
            throw JournalDraftRecoveryError.invalidRecord
        }
        let generationText = String(generation)
        guard generationText.count <= 20 else {
            throw JournalDraftRecoveryError.invalidRecord
        }
        return "draft-\(editorInstanceID.uuidString.lowercased())-"
            + String(repeating: "0", count: 20 - generationText.count)
            + generationText
            + ".json"
    }

    private static func generationFloorLedgerName(
        generation: UInt64
    ) throws -> String {
        guard generation > 0 else {
            throw JournalDraftRecoveryError.invalidRecord
        }
        let generationText = String(generation)
        guard generationText.count <= 20 else {
            throw JournalDraftRecoveryError.invalidRecord
        }
        return generationFloorLedgerPrefix
            + String(repeating: "0", count: 20 - generationText.count)
            + generationText
            + ".json"
    }

    private static func parseCanonicalName(_ name: String) -> ParsedCanonicalName? {
        guard name.hasPrefix("draft-"), name.hasSuffix(".json") else { return nil }
        let stem = String(name.dropFirst(6).dropLast(5))
        guard stem.count == 57 else { return nil }
        let editorText = String(stem.prefix(36))
        let separatorIndex = stem.index(stem.startIndex, offsetBy: 36)
        guard stem[separatorIndex] == "-",
              editorText == editorText.lowercased(),
              let editor = UUID(uuidString: editorText),
              editor.uuidString.lowercased() == editorText else {
            return nil
        }
        let generationText = String(stem.suffix(20))
        guard generationText.allSatisfy(\.isNumber),
              let generation = UInt64(generationText),
              generation > 0 else {
            return nil
        }
        return ParsedCanonicalName(
            editorInstanceID: editor,
            generation: generation
        )
    }

    private static func parseGenerationFloorLedgerName(
        _ name: String
    ) -> UInt64? {
        guard name.hasPrefix(generationFloorLedgerPrefix), name.hasSuffix(".json") else {
            return nil
        }
        let stem = String(
            name.dropFirst(generationFloorLedgerPrefix.count).dropLast(5)
        )
        guard stem.count == 20,
              stem.allSatisfy(\.isNumber),
              let generation = UInt64(stem),
              generation > 0 else {
            return nil
        }
        return generation
    }

    private static func recordOrder(
        _ lhs: JournalDraftRecoveryRecord,
        _ rhs: JournalDraftRecoveryRecord
    ) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        let lhsEditor = lhs.editorInstanceID.uuidString.lowercased()
        let rhsEditor = rhs.editorInstanceID.uuidString.lowercased()
        if lhsEditor != rhsEditor { return lhsEditor < rhsEditor }
        return lhs.generation > rhs.generation
    }

    private func itemType(_ information: stat) -> JournalFileSystemItemType {
        switch information.st_mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        case S_IFIFO: return .fifo
        case S_IFSOCK: return .socket
        case S_IFCHR: return .characterDevice
        case S_IFBLK: return .blockDevice
        default: return .other
        }
    }

    private func permissions(_ information: stat) -> mode_t {
        information.st_mode & mode_t(0o777)
    }

    private func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var record: JournalDraftRecoveryRecord
    }

    private struct VersionProbe: Decodable {
        var schemaVersion: Int
    }

    private struct GenerationFloorLedgerEnvelope: Codable {
        var floorSchemaVersion: Int
        var artifactKind: String
        var rootID: JournalRootID
        var ledgerGeneration: UInt64
        var entries: [GenerationFloorEntry]
    }

    private struct GenerationFloorEntry: Codable {
        var editorInstanceID: UUID
        var generation: UInt64
    }

    private struct ParsedCanonicalName {
        var editorInstanceID: UUID
        var generation: UInt64
    }

    private struct StoredArtifact {
        var name: String
        var record: JournalDraftRecoveryRecord
        var information: stat
    }

    private struct StoredGenerationFloorLedger {
        var name: String
        var ledgerGeneration: UInt64
        var floors: [UUID: UInt64]
        var information: stat
    }

    private struct ScanResult {
        var canonical: [StoredArtifact]
        var generationFloorLedger: StoredGenerationFloorLedger?
        var generationFloorByEditor: [UUID: UInt64]
        var latestByEditor: [UUID: StoredArtifact]
    }
}
