import CryptoKit
import Foundation
import LocalJournalCore

/// Internal managed repository. It conforms to the shared repository surface
/// but remains unavailable to shipping AppModel composition until the exact
/// Phase 5 fixture cutover capability has been consumed.
actor SQLiteJournalRepository: JournalRepository {
    static let conformsToLegacyJournalRepository = true

    private let store: JournalManagedStore
    private let writerEvidence: JournalManagedWriterEvidence

    init(
        store: JournalManagedStore,
        writerEvidence: JournalManagedWriterEvidence
    ) {
        self.store = store
        self.writerEvidence = writerEvidence
    }

    func commit(
        _ command: SQLiteManagedRepositoryCommand,
        failurePoint: JournalManagedTransactionPoint? = nil,
        ioFault: JournalManagedCommandIOFault? = nil
    ) async throws -> SQLiteManagedRepositoryCommit {
        try validate(command)
        let priorStatus = try await store.storedOperationStatus(
            operationID: command.operationID
        )
        if case .incomplete = priorStatus {
            throw SQLiteJournalRepositoryError.incompleteOperation
        }
        let isExactRetry: Bool
        if case .complete = priorStatus {
            isExactRetry = true
        } else {
            isExactRetry = false
        }

        if !isExactRetry {
            for change in command.changes {
                let current = try await store.headEventHashes(
                    entryID: change.entryID.description
                )
                guard current == change.expectedHeadHashes else {
                    throw SQLiteJournalRepositoryError.revisionConflict
                }
                if let expectedDigest = change.expectedHeadSetDigest {
                    guard expectedDigest == Self.headSetDigest(current) else {
                        throw SQLiteJournalRepositoryError.revisionConflict
                    }
                }
                if case .resolveSnapshot = change {
                    try await validateManagedConflictResolution(change)
                }
            }
        }

        let operationEntryIDs = command.changes.map(\.entryID).sorted {
            $0.description < $1.description
        }
        let declaredMembers = operationEntryIDs.count > 1 ? operationEntryIDs : nil
        var events: [(change: SQLiteManagedEntryChange, event: JournalManagedEventV1)] = []
        for change in command.changes {
            let event: JournalManagedEventV1
            switch change {
            case let .snapshot(entryID, _, snapshot),
                 let .resolveSnapshot(entryID, _, _, snapshot):
                event = try JournalManagedEventV1.snapshot(
                    journalNamespaceID: command.namespaceID,
                    entryID: entryID,
                    operationID: command.operationID,
                    semanticCommandDigest: command.semanticCommandDigest,
                    parentEventHashes: change.expectedHeadHashes,
                    operationEntryIDs: declaredMembers,
                    writerEvidence: writerEvidence,
                    snapshot: snapshot
                )
            case let .tombstone(entryID, _, semantic, _):
                event = try JournalManagedEventV1.tombstone(
                    journalNamespaceID: command.namespaceID,
                    entryID: entryID,
                    operationID: command.operationID,
                    semanticCommandDigest: command.semanticCommandDigest,
                    parentEventHashes: change.expectedHeadHashes,
                    operationEntryIDs: declaredMembers,
                    writerEvidence: writerEvidence,
                    deletionSemantic: semantic
                )
            case let .resolveTombstone(
                entryID,
                expectedHeadHashes,
                _,
                _
            ):
                event = try JournalManagedEventV1.tombstone(
                    journalNamespaceID: command.namespaceID,
                    entryID: entryID,
                    operationID: command.operationID,
                    semanticCommandDigest: command.semanticCommandDigest,
                    parentEventHashes: expectedHeadHashes,
                    operationEntryIDs: declaredMembers,
                    writerEvidence: writerEvidence,
                    deletionSemantic: .permanent
                )
            }
            events.append((change, event))
        }

        let canonicalEvents = try events.map { pair in
            (pair.change, pair.event, try pair.event.canonicalJSONData())
        }
        let manifest = Self.operationManifest(
            canonicalEvents.map { ($0.1.entryID, $0.2) }
        )
        let logicalDigest = Self.digest(
            domain: "LocalJournal.ManagedSyncLogical.v1",
            data: manifest
        )
        var members: [JournalManagedStoreMutation.Member] = []
        var revisions: [ManagedHeadRevision] = []
        for (change, event, canonicalEvent) in canonicalEvents {
            let currentSummary = try await store.projectionSummary(
                entryID: event.entryID.description
            )
            let generation = isExactRetry
                ? (currentSummary?.projectionGeneration ?? 1)
                : ((currentSummary?.projectionGeneration ?? 0) + 1)
            let headSetDigest = Self.headSetDigest([event.selfHash])
            let projection: (
                title: String,
                body: String,
                createdAt: Int64?,
                createdAtProvenance: JournalManagedCreatedAtProvenance,
                updatedAt: Int64,
                starred: Bool,
                lifecycle: Int
            )
            switch change {
            case let .snapshot(_, _, snapshot),
                 let .resolveSnapshot(_, _, _, snapshot):
                projection = (
                    snapshot.title,
                    snapshot.body,
                    snapshot.createdAtMilliseconds,
                    snapshot.createdAtProvenance,
                    snapshot.updatedAtMilliseconds,
                    snapshot.isStarred,
                    snapshot.isTrashed ? 1 : 0
                )
            case let .tombstone(_, _, semantic, updatedAt):
                projection = (
                    "",
                    "",
                    nil,
                    .unknown,
                    updatedAt,
                    false,
                    semantic == .trash ? 1 : 2
                )
            case let .resolveTombstone(_, _, _, updatedAt):
                projection = (
                    "", "", nil, .unknown, updatedAt, false, 2
                )
            }
            members.append(
                JournalManagedStoreMutation.Member(
                    entryID: event.entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: event.parentEventHashes,
                    enforceExpectedHeadCAS: true,
                    expectedHeadHashes: change.expectedHeadHashes,
                    expectedHeadSetDigest: change.expectedHeadSetDigest,
                    completeHeadSetDigest: headSetDigest,
                    title: projection.title,
                    body: projection.body,
                    createdAtMilliseconds: projection.createdAt,
                    createdAtProvenance: projection.createdAtProvenance,
                    updatedAtMilliseconds: projection.updatedAt,
                    isStarred: projection.starred,
                    lifecycleState: projection.lifecycle,
                    conflictState: 0,
                    projectionGeneration: generation,
                    exportTargetDigest: Self.defaultExportTargetDigest
                )
            )
            revisions.append(
                try ManagedHeadRevision(
                    entryID: event.entryID,
                    selectedHeadHash: event.selfHash,
                    completeHeadSetDigest: headSetDigest,
                    operationID: command.operationID
                )
            )
        }
        let mutation = JournalManagedStoreMutation(
            namespaceID: command.namespaceID,
            operationID: command.operationID.uuidString.lowercased(),
            semanticDigest: command.semanticCommandDigest,
            canonicalManifest: manifest,
            members: members,
            syncChangeID: "operation-\(command.operationID.uuidString.lowercased())",
            syncLogicalKind: 0,
            syncLogicalDigest: logicalDigest,
            createdAtMilliseconds: command.createdAtMilliseconds,
            deviceMediaBindings: command.deviceMediaBindings,
            deviceMediaBindingRemovals: command.deviceMediaBindingRemovals
        )
        let outcome: JournalManagedMutationOutcome
        do {
            let permanentDeletes = canonicalEvents.compactMap {
                change, event, _ -> JournalManagedPurgeRequest? in
                let entryID: EntryID
                switch change {
                case .tombstone(let value, _, .permanent, _):
                    entryID = value
                case .resolveTombstone(let value, _, _, _):
                    entryID = value
                default:
                    return nil
                }
                return JournalManagedPurgeRequest(
                    namespaceID: command.namespaceID,
                    entryID: entryID,
                    operationID: command.operationID,
                    purgeID: Self.digest(
                        domain: "LocalJournal.ManagedPurgeID.v1",
                        data: Data(
                            "\(command.operationID.uuidString.lowercased())\0\(entryID.description)"
                                .utf8
                        )
                    ),
                    tombstoneEventHash: event.selfHash
                )
            }
            if !permanentDeletes.isEmpty {
                guard permanentDeletes.count == canonicalEvents.count else {
                    throw SQLiteJournalRepositoryError.invalidCommand
                }
                outcome = try await store.applyCanonicalManagedPurges(
                    mutation,
                    requests: permanentDeletes,
                    failurePoint: failurePoint,
                    ioFault: ioFault
                )
            } else {
                outcome = try await store.applyCanonicalManaged(
                    mutation,
                    failurePoint: failurePoint,
                    ioFault: ioFault
                )
            }
        } catch JournalManagedStoreError.operationEvidenceMismatch {
            throw SQLiteJournalRepositoryError.revisionConflict
        }
        if outcome == .alreadyCommitted {
            revisions = try await store.storedOperationRevisions(
                operationID: command.operationID
            )
        }
        return SQLiteManagedRepositoryCommit(
            outcome: outcome,
            revisions: revisions.sorted { $0.entryID.description < $1.entryID.description }
        )
    }

    func snapshot() async throws -> JournalSnapshot {
        JournalSnapshot(
            active: try await versionedEntries(lifecycleState: 0),
            trash: try await versionedEntries(lifecycleState: 1)
        )
    }

    func entry(id: EntryID) async throws -> VersionedEntry {
        try await versionedEntry(from: try await managedEntry(id: id))
    }

    func create(
        _ command: CreateEntryCommand
    ) async -> RepositoryResult<VersionedEntry> {
        do {
            try command.validate()
            guard command.mediaRefs.isEmpty,
                  command.creationMetadata?.pinnedMedia.isEmpty != false,
                  command.creationMetadata?.hiddenMedia.isEmpty != false else {
                return rejection(command.operationID, .unsupportedSchema)
            }
            let semanticDigest = try Self.semanticDigest(command)
            if let revisions = try await storedOperationRevisionsIfComplete(
                operationID: command.operationID,
                semanticDigest: semanticDigest
            ) {
                guard revisions.count == 1 else {
                    return rejection(command.operationID, .recoveryRequired)
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: try await versionedEntry(at: revisions[0])
                )
            }
            let now = Self.nowMilliseconds()
            let createdAt = command.creationMetadata?.createdAt.map {
                Int64(($0.timeIntervalSince1970 * 1_000).rounded())
            } ?? now
            let managed = try JournalManagedSnapshotV1(
                journalDay: command.locator.dateString,
                title: command.title,
                body: command.body,
                isStarred: command.creationMetadata?.isStarred ?? false,
                isTrashed: false,
                createdAtMilliseconds: createdAt,
                createdAtProvenance: .nativeManagedCreate,
                updatedAtMilliseconds: now,
                portableMediaReferences: [],
                pinnedPortableMediaIDs: [],
                hiddenPortableMediaIDs: []
            )
            return try await applyRepositoryCommand(
                operationID: command.operationID,
                semanticDigest: semanticDigest,
                changes: [
                    .snapshot(
                        entryID: command.entryID,
                        expectedRevision: nil,
                        snapshot: managed
                    ),
                ]
            )
        } catch SQLiteJournalRepositoryError.incompleteOperation {
            return rejection(command.operationID, .recoveryRequired)
        } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
            return rejection(command.operationID, .operationIDPayloadMismatch)
        } catch {
            return rejection(command.operationID, .invalidCommand)
        }
    }

    func save(
        _ command: SaveEntryCommand
    ) async -> RepositoryResult<VersionedEntry> {
        await mutateSnapshot(
            operationID: command.operationID,
            entryID: command.entryID,
            expectedVersionToken: command.expectedVersionToken,
            semanticDigest: { try Self.semanticDigest(command) }
        ) { current in
            try Self.replacing(
                current,
                title: command.title,
                body: command.body,
                updatedAtMilliseconds: Self.nowMilliseconds()
            )
        }
    }

    func setStarred(
        _ command: SetStarredCommand
    ) async -> RepositoryResult<VersionedEntry> {
        await mutateSnapshot(
            operationID: command.operationID,
            entryID: command.entryID,
            expectedVersionToken: command.expectedVersionToken,
            semanticDigest: { try Self.semanticDigest(command) }
        ) { current in
            try Self.replacing(
                current,
                isStarred: command.isStarred,
                updatedAtMilliseconds: Self.nowMilliseconds()
            )
        }
    }

    func applyMedia(
        _ command: MediaMutationCommand
    ) async -> RepositoryResult<VersionedEntry> {
        guard let expectedRevision = Self.managedRevision(
            from: command.expectedVersionToken
        ), expectedRevision.entryID == command.entryID else {
            return rejection(command.operationID, .unsupportedSchema)
        }
        do {
            try command.validate()
            let semanticDigest = try Self.semanticDigest(command)
            if let revisions = try await storedOperationRevisionsIfComplete(
                operationID: command.operationID,
                semanticDigest: semanticDigest
            ) {
                guard revisions.count == 1 else {
                    return rejection(command.operationID, .recoveryRequired)
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: try await versionedEntry(at: revisions[0])
                )
            }
            let current = try await managedEntry(id: command.entryID)
            let now = Self.nowMilliseconds()
            let protectedPayloads = try await store.protectedDeviceMediaPayloads(
                portableMediaIDs: current.snapshot.portableMediaReferences.map(
                    \.portableMediaID
                )
            )
            let media = try Self.applyingManagedMediaMutation(
                command.mutation,
                namespaceID: try await store.journalNamespaceID(),
                entryID: command.entryID,
                current: current.snapshot,
                protectedPayloads: protectedPayloads,
                updatedAtMilliseconds: now
            )
            return try await applyRepositoryCommand(
                operationID: command.operationID,
                semanticDigest: semanticDigest,
                changes: [
                    .snapshot(
                        entryID: command.entryID,
                        expectedRevision: expectedRevision,
                        snapshot: media.snapshot
                    ),
                ],
                deviceMediaBindings: media.bindings,
                deviceMediaBindingRemovals: media.bindingRemovals
            )
        } catch SQLiteJournalRepositoryError.entryNotFound {
            return rejection(command.operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.incompleteOperation {
            return rejection(command.operationID, .recoveryRequired)
        } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
            return rejection(command.operationID, .operationIDPayloadMismatch)
        } catch JournalPortableMediaError.invalidIdentifier,
                JournalPortableMediaError.invalidMetadata,
                JournalPortableMediaError.invalidDigest,
                JournalPortableMediaError.oversizedPayload {
            return rejection(command.operationID, .unsupportedSchema)
        } catch {
            return rejection(command.operationID, .invalidCommand)
        }
    }

    func lifecycle(
        _ command: LifecycleCommand
    ) async -> RepositoryResult<LifecycleValue> {
        switch command.action {
        case .deletePermanently:
            guard let expectedRevision = Self.managedRevision(
                from: command.expectedVersionToken
            ), expectedRevision.entryID == command.entryID else {
                return rejection(command.operationID, .unsupportedSchema)
            }
            do {
                try command.validate()
                let semanticDigest = try Self.semanticDigest(command)
                if let revisions = try await storedOperationRevisionsIfComplete(
                    operationID: command.operationID,
                    semanticDigest: semanticDigest
                ) {
                    guard revisions.count == 1,
                          revisions[0].entryID == command.entryID else {
                        return rejection(command.operationID, .recoveryRequired)
                    }
                    return .alreadyApplied(
                        operationID: command.operationID,
                        value: .deleted(command.entryID)
                    )
                }
                let current = try await managedEntry(id: command.entryID)
                guard current.snapshot.isTrashed else {
                    return rejection(command.operationID, .invalidCommand)
                }
                let commit = try await commit(
                    SQLiteManagedRepositoryCommand(
                        namespaceID: try await store.journalNamespaceID(),
                        operationID: command.operationID,
                        semanticCommandDigest: semanticDigest,
                        changes: [
                            .tombstone(
                                entryID: command.entryID,
                                expectedRevision: expectedRevision,
                                deletionSemantic: .permanent,
                                updatedAtMilliseconds: Self.nowMilliseconds()
                            ),
                        ],
                        createdAtMilliseconds: Self.nowMilliseconds()
                    )
                )
                let value = LifecycleValue.deleted(command.entryID)
                switch commit.outcome {
                case .committed:
                    return .applied(operationID: command.operationID, value: value)
                case .alreadyCommitted:
                    return .alreadyApplied(operationID: command.operationID, value: value)
                }
            } catch SQLiteJournalRepositoryError.revisionConflict {
                if let current = try? await entry(id: command.entryID) {
                    return .conflict(operationID: command.operationID, current: current)
                }
                return rejection(command.operationID, .entryNotFound)
            } catch SQLiteJournalRepositoryError.entryNotFound {
                return rejection(command.operationID, .entryNotFound)
            } catch SQLiteJournalRepositoryError.incompleteOperation {
                return rejection(command.operationID, .recoveryRequired)
            } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
                return rejection(command.operationID, .operationIDPayloadMismatch)
            } catch {
                return rejection(command.operationID, .invalidCommand)
            }
        case .move(let locator):
            let result = await mutateSnapshot(
                operationID: command.operationID,
                entryID: command.entryID,
                expectedVersionToken: command.expectedVersionToken,
                semanticDigest: { try Self.semanticDigest(command) }
            ) { current in
                try Self.replacing(
                    current,
                    journalDay: locator.dateString,
                    updatedAtMilliseconds: Self.nowMilliseconds()
                )
            }
            return result.mapLifecycle()
        case .moveToTrash:
            let result = await mutateSnapshot(
                operationID: command.operationID,
                entryID: command.entryID,
                expectedVersionToken: command.expectedVersionToken,
                semanticDigest: { try Self.semanticDigest(command) }
            ) { current in
                try Self.replacing(
                    current,
                    isTrashed: true,
                    updatedAtMilliseconds: Self.nowMilliseconds()
                )
            }
            return result.mapLifecycle()
        case .restoreFromTrash:
            let result = await mutateSnapshot(
                operationID: command.operationID,
                entryID: command.entryID,
                expectedVersionToken: command.expectedVersionToken,
                semanticDigest: { try Self.semanticDigest(command) }
            ) { current in
                try Self.replacing(
                    current,
                    isTrashed: false,
                    updatedAtMilliseconds: Self.nowMilliseconds()
                )
            }
            return result.mapLifecycle()
        }
    }

    func batch(
        _ command: BatchLifecycleCommand
    ) async -> RepositoryResult<[LifecycleValue]> {
        let revisions = command.targets.compactMap {
            Self.managedRevision(from: $0.expectedVersionToken)
        }
        guard revisions.count == command.targets.count,
              zip(revisions, command.targets).allSatisfy({
                  $0.entryID == $1.entryID
              }) else {
            return rejection(command.operationID, .unsupportedSchema)
        }
        do {
            try command.validate()
            let semanticDigest = try Self.semanticDigest(command)
            if let stored = try await storedOperationRevisionsIfComplete(
                operationID: command.operationID,
                semanticDigest: semanticDigest
            ) {
                let byEntry = Dictionary(
                    uniqueKeysWithValues: stored.map { ($0.entryID, $0) }
                )
                guard stored.count == command.targets.count,
                      command.targets.allSatisfy({ byEntry[$0.entryID] != nil }) else {
                    return rejection(command.operationID, .recoveryRequired)
                }
                if command.action == .deletePermanently {
                    return .alreadyApplied(
                        operationID: command.operationID,
                        value: command.targets.map { .deleted($0.entryID) }
                    )
                }
                var values: [LifecycleValue] = []
                for target in command.targets {
                    values.append(
                        .entry(
                            try await versionedEntry(
                                at: byEntry[target.entryID]!
                            )
                        )
                    )
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: values
                )
            }
            var changes: [SQLiteManagedEntryChange] = []
            for (target, revision) in zip(command.targets, revisions) {
                let current = try await managedEntry(id: target.entryID)
                if command.action == .deletePermanently {
                    guard current.snapshot.isTrashed else {
                        return rejection(command.operationID, .invalidCommand)
                    }
                    changes.append(
                        .tombstone(
                            entryID: target.entryID,
                            expectedRevision: revision,
                            deletionSemantic: .permanent,
                            updatedAtMilliseconds: Self.nowMilliseconds()
                        )
                    )
                } else {
                    let snapshot = try Self.replacing(
                        current.snapshot,
                        isTrashed: command.action == .moveToTrash,
                        updatedAtMilliseconds: Self.nowMilliseconds()
                    )
                    changes.append(
                        .snapshot(
                        entryID: target.entryID,
                        expectedRevision: revision,
                        snapshot: snapshot
                        )
                    )
                }
            }
            let commit = try await commit(
                SQLiteManagedRepositoryCommand(
                    namespaceID: try await store.journalNamespaceID(),
                    operationID: command.operationID,
                    semanticCommandDigest: semanticDigest,
                    changes: changes,
                    createdAtMilliseconds: Self.nowMilliseconds()
                )
            )
            var values: [LifecycleValue] = []
            if command.action == .deletePermanently {
                values = command.targets.map { .deleted($0.entryID) }
            } else {
                for target in command.targets {
                    values.append(
                        .entry(try await entry(id: target.entryID))
                    )
                }
            }
            switch commit.outcome {
            case .committed:
                return .applied(operationID: command.operationID, value: values)
            case .alreadyCommitted:
                return .alreadyApplied(operationID: command.operationID, value: values)
            }
        } catch SQLiteJournalRepositoryError.revisionConflict {
            if let target = command.targets.first,
               let current = try? await entry(id: target.entryID) {
                return .conflict(operationID: command.operationID, current: current)
            }
            return rejection(command.operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.entryNotFound {
            return rejection(command.operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.incompleteOperation {
            return rejection(command.operationID, .recoveryRequired)
        } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
            return rejection(command.operationID, .operationIDPayloadMismatch)
        } catch {
            return rejection(command.operationID, .invalidCommand)
        }
    }

    func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue> {
        do {
            try command.validate()
            let semanticDigest = try Self.semanticDigest(command)
            if let revisions = try await storedOperationRevisionsIfComplete(
                operationID: command.operationID,
                semanticDigest: semanticDigest
            ) {
                guard revisions.count == 1,
                      revisions[0].entryID == command.entryID else {
                    return rejection(command.operationID, .recoveryRequired)
                }
                if case .tombstone = command.resolution {
                    return .alreadyApplied(
                        operationID: command.operationID,
                        value: .deleted(command.entryID)
                    )
                }
                return .alreadyApplied(
                    operationID: command.operationID,
                    value: .entry(try await versionedEntry(at: revisions[0]))
                )
            }
            guard try await store.headEventHashes(
                entryID: command.entryID.description
            ) == command.expectedHeadHashes else {
                throw SQLiteJournalRepositoryError.revisionConflict
            }
            guard try await managedConflictLocators(
                entryID: command.entryID,
                headHashes: command.expectedHeadHashes
            ) == command.expectedLocators else {
                throw SQLiteJournalRepositoryError.revisionConflict
            }
            let now = Self.nowMilliseconds()
            let change: SQLiteManagedEntryChange
            switch command.resolution {
            case .snapshot(let content):
                guard content.mediaRefs.isEmpty,
                      content.pinnedMedia.isEmpty,
                      content.hiddenMedia.isEmpty,
                      let summary = try await store.projectionSummary(
                        entryID: command.entryID.description
                      ) else {
                    return rejection(command.operationID, .unsupportedSchema)
                }
                let snapshot = try JournalManagedSnapshotV1(
                    journalDay: content.locator.dateString,
                    title: content.title,
                    body: content.body,
                    isStarred: content.isStarred,
                    isTrashed: content.isTrashed,
                    createdAtMilliseconds: summary.createdAtMilliseconds,
                    createdAtProvenance: summary.createdAtProvenance,
                    updatedAtMilliseconds: now,
                    portableMediaReferences: [],
                    pinnedPortableMediaIDs: [],
                    hiddenPortableMediaIDs: []
                )
                change = .resolveSnapshot(
                    entryID: command.entryID,
                    expectedHeadHashes: command.expectedHeadHashes,
                    expectedHeadSetDigest: Self.headSetDigest(
                        command.expectedHeadHashes
                    ),
                    snapshot: snapshot
                )
            case .tombstone:
                change = .resolveTombstone(
                    entryID: command.entryID,
                    expectedHeadHashes: command.expectedHeadHashes,
                    expectedHeadSetDigest: Self.headSetDigest(
                        command.expectedHeadHashes
                    ),
                    updatedAtMilliseconds: now
                )
            }
            let commit = try await commit(
                SQLiteManagedRepositoryCommand(
                    namespaceID: try await store.journalNamespaceID(),
                    operationID: command.operationID,
                    semanticCommandDigest: semanticDigest,
                    changes: [change],
                    createdAtMilliseconds: now
                )
            )
            let value: LifecycleValue
            switch command.resolution {
            case .snapshot:
                value = .entry(try await entry(id: command.entryID))
            case .tombstone:
                value = .deleted(command.entryID)
            }
            switch commit.outcome {
            case .committed:
                return .applied(operationID: command.operationID, value: value)
            case .alreadyCommitted:
                return .alreadyApplied(operationID: command.operationID, value: value)
            }
        } catch SQLiteJournalRepositoryError.revisionConflict {
            if let current = try? await entry(id: command.entryID) {
                return .conflict(operationID: command.operationID, current: current)
            }
            return rejection(command.operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.incompleteOperation {
            return rejection(command.operationID, .recoveryRequired)
        } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
            return rejection(command.operationID, .operationIDPayloadMismatch)
        } catch {
            return rejection(command.operationID, .invalidCommand)
        }
    }

    func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        await repositoryOperationStatus(operation)
    }

    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        await repositoryOperationStatus(operation)
    }

    func managedEntry(id: EntryID) async throws -> SQLiteManagedEntry {
        guard let summary = try await store.projectionSummary(entryID: id.description),
              let eventHash = summary.selectedEventHash else {
            throw SQLiteJournalRepositoryError.entryNotFound
        }
        let event: JournalManagedEventV1
        do {
            guard let value = try await store.canonicalManagedEvent(eventHash: eventHash) else {
                throw SQLiteJournalRepositoryError.invalidCanonicalEvent
            }
            event = value
        } catch is JournalManagedEventError {
            throw SQLiteJournalRepositoryError.invalidCanonicalEvent
        }
        let projectionBody = try await store.projectionBody(entryID: id.description)
        guard case .snapshot(let snapshot) = event.payload else {
            if case .tombstone = event.payload {
                throw SQLiteJournalRepositoryError.entryNotFound
            }
            throw SQLiteJournalRepositoryError.invalidProjection
        }
        guard snapshot.title == summary.title,
              snapshot.body == projectionBody,
              snapshot.createdAtMilliseconds == summary.createdAtMilliseconds,
              snapshot.createdAtProvenance == summary.createdAtProvenance,
              snapshot.updatedAtMilliseconds == summary.updatedAtMilliseconds,
              snapshot.isStarred == summary.isStarred,
              (snapshot.isTrashed ? 1 : 0) == summary.lifecycleState else {
            throw SQLiteJournalRepositoryError.invalidProjection
        }
        let revision = try ManagedHeadRevision(
            entryID: id,
            selectedHeadHash: eventHash,
            completeHeadSetDigest: summary.completeHeadSetDigest,
            operationID: event.operationID
        )
        return SQLiteManagedEntry(snapshot: snapshot, revision: revision)
    }

    func timelineWindow(
        lifecycleState: Int? = nil,
        limit: Int,
        offset: Int = 0
    ) async throws -> JournalManagedProjectionWindow {
        try await store.projectionWindow(
            lifecycleState: lifecycleState,
            limit: limit,
            offset: offset
        )
    }

    func operationStatus(
        _ operationID: UUID
    ) async throws -> JournalManagedStoredOperationStatus {
        try await store.storedOperationStatus(operationID: operationID)
    }

    func ackInboxIntegrity() async throws -> JournalManagedAckInboxIntegrity {
        try await store.ackInboxIntegrity()
    }

    func close() async {
        await store.close()
    }

    private func versionedEntries(
        lifecycleState: Int
    ) async throws -> [VersionedEntry] {
        var offset = 0
        var entries: [VersionedEntry] = []
        while true {
            let window = try await store.projectionWindow(
                lifecycleState: lifecycleState,
                limit: 1_000,
                offset: offset
            )
            for summary in window.summaries {
                entries.append(
                    try await versionedEntry(
                        from: try await managedEntry(
                            id: EntryID(summary.entryID)
                        )
                    )
                )
            }
            offset += window.summaries.count
            if offset >= window.totalMatchingCount { break }
        }
        return entries
    }

    private func validateManagedConflictResolution(
        _ change: SQLiteManagedEntryChange
    ) async throws {
        guard case let .resolveSnapshot(
            entryID,
            expectedHeadHashes,
            expectedHeadSetDigest,
            proposed
        ) = change,
        expectedHeadHashes.count >= 2,
        expectedHeadSetDigest == Self.headSetDigest(expectedHeadHashes) else {
            throw SQLiteJournalRepositoryError.revisionConflict
        }
        var heads: [JournalManagedSnapshotV1] = []
        for hash in expectedHeadHashes {
            guard let event = try await store.canonicalManagedEvent(
                eventHash: hash
            ), event.entryID == entryID,
               case .snapshot(let snapshot) = event.payload else {
                throw SQLiteJournalRepositoryError.revisionConflict
            }
            heads.append(snapshot)
        }
        guard let first = heads.first,
              heads.dropFirst().allSatisfy({
                $0.journalDay == first.journalDay
                    && $0.createdAtMilliseconds
                        == first.createdAtMilliseconds
                    && $0.createdAtProvenance
                        == first.createdAtProvenance
              }),
              proposed.journalDay == first.journalDay,
              proposed.createdAtMilliseconds == first.createdAtMilliseconds,
              proposed.createdAtProvenance == first.createdAtProvenance else {
            throw SQLiteJournalRepositoryError.revisionConflict
        }
    }

    private func managedConflictLocators(
        entryID: EntryID,
        headHashes: [String]
    ) async throws -> [StorageLocator] {
        var locators = Set<StorageLocator>()
        for hash in headHashes {
            guard let event = try await store.canonicalManagedEvent(
                eventHash: hash
            ), event.entryID == entryID,
               case .snapshot(let snapshot) = event.payload else {
                throw SQLiteJournalRepositoryError.revisionConflict
            }
            locators.insert(
                try StorageLocator.current(
                    entryID: entryID,
                    dateString: snapshot.journalDay
                )
            )
        }
        return locators.sorted {
            if $0.dateString != $1.dateString {
                return $0.dateString < $1.dateString
            }
            return $0.storageBasename < $1.storageBasename
        }
    }

    private func versionedEntry(
        from managed: SQLiteManagedEntry
    ) async throws -> VersionedEntry {
        let snapshot = managed.snapshot
        guard let day = DateFormatting.day(from: snapshot.journalDay) else {
            throw SQLiteJournalRepositoryError.invalidProjection
        }
        let locator = try StorageLocator.current(
            entryID: managed.revision.entryID,
            dateString: snapshot.journalDay
        )
        let protectedPayloads = try await store.protectedDeviceMediaPayloads(
            portableMediaIDs: snapshot.portableMediaReferences.map(\.portableMediaID)
        )
        let mediaRefs = snapshot.portableMediaReferences.map { reference in
            if let payload = protectedPayloads[reference.portableMediaID],
               let decoded = try? JSONDecoder().decode(MediaRef.self, from: payload) {
                return decoded
            }
            return Self.placeholderMediaRef(reference)
        }
        let refsByID = Dictionary(
            uniqueKeysWithValues: zip(
                snapshot.portableMediaReferences.map(\.portableMediaID),
                mediaRefs
            )
        )
        let sidecar = JournalSidecar(
            entryID: managed.revision.entryID.description,
            date: snapshot.journalDay,
            title: snapshot.title,
            isStarred: snapshot.isStarred,
            pinnedMedia: snapshot.pinnedPortableMediaIDs.compactMap {
                refsByID[$0]
            },
            hiddenMedia: snapshot.hiddenPortableMediaIDs.compactMap {
                refsByID[$0]
            },
            mediaRefs: mediaRefs,
            isTrashed: snapshot.isTrashed,
            lastEditedDevice: "Managed Journal",
            createdAt: snapshot.createdAtMilliseconds.map {
                Date(timeIntervalSince1970: Double($0) / 1_000)
            },
            updatedAt: Date(
                timeIntervalSince1970:
                    Double(snapshot.updatedAtMilliseconds) / 1_000
            )
        )
        return VersionedEntry(
            id: managed.revision.entryID,
            entry: JournalEntry(
                date: day,
                body: snapshot.body,
                sidecar: sidecar,
                entryID: managed.revision.entryID.description
            ),
            versionToken: .managedHead(managed.revision),
            locator: locator
        )
    }

    private func storedOperationRevisionsIfComplete(
        operationID: UUID,
        semanticDigest: String
    ) async throws -> [ManagedHeadRevision]? {
        switch try await store.storedOperationStatus(operationID: operationID) {
        case .unknown:
            return nil
        case .incomplete:
            throw SQLiteJournalRepositoryError.incompleteOperation
        case .complete(let expectedMembers, let actualMembers):
            guard expectedMembers == actualMembers,
                  try await store.storedOperationSemanticDigest(
                    operationID: operationID
                  ) == semanticDigest else {
                throw SQLiteJournalRepositoryError.operationIDPayloadMismatch
            }
            let revisions = try await store.storedOperationRevisions(
                operationID: operationID
            )
            guard revisions.count == expectedMembers else {
                throw SQLiteJournalRepositoryError.incompleteOperation
            }
            return revisions
        }
    }

    private func versionedEntry(
        at revision: ManagedHeadRevision
    ) async throws -> VersionedEntry {
        guard let event = try await store.canonicalManagedEvent(
            eventHash: revision.selectedHeadHash
        ), event.entryID == revision.entryID,
           event.operationID == revision.operationID,
           case .snapshot(let snapshot) = event.payload else {
            throw SQLiteJournalRepositoryError.invalidCanonicalEvent
        }
        return try await versionedEntry(
            from: SQLiteManagedEntry(snapshot: snapshot, revision: revision)
        )
    }

    private func applyRepositoryCommand(
        operationID: UUID,
        semanticDigest: String,
        changes: [SQLiteManagedEntryChange],
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        deviceMediaBindingRemovals: [JournalPortableMediaID] = []
    ) async throws -> RepositoryResult<VersionedEntry> {
        do {
            let outcome = try await commit(
                SQLiteManagedRepositoryCommand(
                    namespaceID: try await store.journalNamespaceID(),
                    operationID: operationID,
                    semanticCommandDigest: semanticDigest,
                    changes: changes,
                    createdAtMilliseconds: Self.nowMilliseconds(),
                    deviceMediaBindings: deviceMediaBindings,
                    deviceMediaBindingRemovals: deviceMediaBindingRemovals
                )
            )
            guard let revision = outcome.revisions.first else {
                return rejection(operationID, .recoveryRequired)
            }
            let value = try await entry(id: revision.entryID)
            switch outcome.outcome {
            case .committed:
                return .applied(operationID: operationID, value: value)
            case .alreadyCommitted:
                return .alreadyApplied(operationID: operationID, value: value)
            }
        } catch SQLiteJournalRepositoryError.revisionConflict {
            if let entryID = changes.first?.entryID,
               let current = try? await entry(id: entryID) {
                return .conflict(operationID: operationID, current: current)
            }
            return rejection(operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.entryNotFound {
            return rejection(operationID, .entryNotFound)
        }
    }

    private func mutateSnapshot(
        operationID: UUID,
        entryID: EntryID,
        expectedVersionToken: JournalVersionToken,
        semanticDigest: () throws -> String,
        transform: (JournalManagedSnapshotV1) throws -> JournalManagedSnapshotV1
    ) async -> RepositoryResult<VersionedEntry> {
        guard let expectedRevision = Self.managedRevision(
            from: expectedVersionToken
        ), expectedRevision.entryID == entryID else {
            return rejection(operationID, .unsupportedSchema)
        }
        do {
            let digest = try semanticDigest()
            if let revisions = try await storedOperationRevisionsIfComplete(
                operationID: operationID,
                semanticDigest: digest
            ) {
                guard revisions.count == 1 else {
                    return rejection(operationID, .recoveryRequired)
                }
                return .alreadyApplied(
                    operationID: operationID,
                    value: try await versionedEntry(at: revisions[0])
                )
            }
            let current = try await managedEntry(id: entryID)
            let changed = try transform(current.snapshot)
            return try await applyRepositoryCommand(
                operationID: operationID,
                semanticDigest: digest,
                changes: [
                    .snapshot(
                        entryID: entryID,
                        expectedRevision: expectedRevision,
                        snapshot: changed
                    ),
                ]
            )
        } catch SQLiteJournalRepositoryError.entryNotFound {
            return rejection(operationID, .entryNotFound)
        } catch SQLiteJournalRepositoryError.incompleteOperation {
            return rejection(operationID, .recoveryRequired)
        } catch SQLiteJournalRepositoryError.operationIDPayloadMismatch {
            return rejection(operationID, .operationIDPayloadMismatch)
        } catch {
            return rejection(operationID, .invalidCommand)
        }
    }

    private func repositoryOperationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        do {
            switch try await store.storedOperationStatus(
                operationID: operation.operationID
            ) {
            case .unknown:
                return .unknown(operationID: operation.operationID)
            case .incomplete:
                return .pending(
                    PendingRepositoryOperation(
                        operationID: operation.operationID,
                        entryIDs: operation.entryIDs
                    )
                )
            case .complete:
                let revisions = try await store.storedOperationRevisions(
                    operationID: operation.operationID
                )
                return .completed(
                    operationID: operation.operationID,
                    value: revisions.map(\.entryID)
                )
            }
        } catch {
            return .rejected(
                operationID: operation.operationID,
                error: RepositoryRejection(code: .temporarilyUnavailable)
            )
        }
    }

    private func rejection<Value: Sendable>(
        _ operationID: UUID,
        _ code: RepositoryRejection.Code
    ) -> RepositoryResult<Value> {
        .rejected(
            operationID: operationID,
            error: RepositoryRejection(code: code)
        )
    }

    private static func semanticDigest<Value: Encodable>(
        _ value: Value
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return digest(
            domain: "LocalJournal.ManagedRepositoryCommand.v1",
            data: try encoder.encode(value)
        )
    }

    private static func applyingManagedMediaMutation(
        _ mutation: MediaMutation,
        namespaceID: String,
        entryID: EntryID,
        current: JournalManagedSnapshotV1,
        protectedPayloads: [JournalPortableMediaID: Data],
        updatedAtMilliseconds: Int64
    ) throws -> ManagedMediaMutationResult {
        var portable = Dictionary(
            uniqueKeysWithValues: current.portableMediaReferences.map {
                ($0.portableMediaID, $0)
            }
        )
        var local: [JournalPortableMediaID: MediaRef] = [:]
        for (id, payload) in protectedPayloads {
            if let value = try? JSONDecoder().decode(MediaRef.self, from: payload) {
                local[id] = value
            }
        }
        var pinned = Set(current.pinnedPortableMediaIDs)
        var hidden = Set(current.hiddenPortableMediaIDs)
        var touched: [JournalPortableMediaID: MediaRef] = [:]
        var removed = Set<JournalPortableMediaID>()

        func existingID(for ref: MediaRef) -> JournalPortableMediaID? {
            local.first(where: { $0.value.representsSameMedia(as: ref) })?.key
        }

        func upsert(_ ref: MediaRef) throws -> JournalPortableMediaID {
            let id: JournalPortableMediaID
            if let existing = existingID(for: ref) {
                id = existing
            } else {
                id = try JournalPortableMediaID(
                    rawValue: digest(
                        domain: "LocalJournal.PortableMedia.NativeIdentity.v1",
                        data: Data(UUID().uuidString.lowercased().utf8)
                    )
                )
            }
            portable[id] = try portableMediaReference(ref, id: id)
            local[id] = local[id].map {
                $0.mergedPreferringCurrentDeviceData(with: ref)
            } ?? ref
            touched[id] = local[id]
            return id
        }

        switch mutation {
        case .add(let refs), .refreshMetadata(let refs), .restore(let refs):
            for ref in refs { _ = try upsert(ref) }
        case .remove(let refs):
            for ref in refs {
                guard let id = existingID(for: ref) else { continue }
                portable[id] = nil
                local[id] = nil
                pinned.remove(id)
                hidden.remove(id)
                removed.insert(id)
            }
        case .setPinned(let ref, let isPinned):
            let id = try upsert(ref)
            if isPinned {
                pinned.insert(id)
                hidden.remove(id)
            } else {
                pinned.remove(id)
            }
        case .setHidden(let ref, let isHidden):
            let id = try upsert(ref)
            if isHidden {
                hidden.insert(id)
                pinned.remove(id)
            } else {
                hidden.remove(id)
            }
        case .updateAvailability(let ref, _):
            _ = try upsert(ref)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bindings = try touched.map { id, ref in
            JournalManagedLegacyDeviceMediaBinding(
                portableMediaID: id,
                bindingKind: 0,
                protectedLocalPayload: try encoder.encode(ref),
                bindingState: 0,
                updatedAtMilliseconds: updatedAtMilliseconds
            )
        }.sorted {
            $0.portableMediaID < $1.portableMediaID
        }
        return ManagedMediaMutationResult(
            snapshot: try JournalManagedSnapshotV1(
                journalDay: current.journalDay,
                title: current.title,
                body: current.body,
                isStarred: current.isStarred,
                isTrashed: current.isTrashed,
                createdAtMilliseconds: current.createdAtMilliseconds,
                createdAtProvenance: current.createdAtProvenance,
                updatedAtMilliseconds: updatedAtMilliseconds,
                portableMediaReferences: Array(portable.values),
                pinnedPortableMediaIDs: Array(pinned),
                hiddenPortableMediaIDs: Array(hidden)
            ),
            bindings: bindings,
            bindingRemovals: Array(removed).sorted()
        )
    }

    private static func portableMediaReference(
        _ ref: MediaRef,
        id: JournalPortableMediaID
    ) throws -> JournalPortableMediaReference {
        let kind: JournalPortableMediaKind
        switch ref.mediaType {
        case .photo: kind = .image
        case .video: kind = .video
        case .unknown: kind = .unknown
        }
        let captureDate = ref.creationDate.map {
            Int64(($0.timeIntervalSince1970 * 1_000).rounded())
        }
        let duration = ref.duration.map {
            Int64(($0 * 1_000).rounded())
        }
        let location: JournalPortableMediaLocation?
        if let latitude = ref.latitude, let longitude = ref.longitude {
            location = JournalPortableMediaLocation(
                latitude: latitude,
                longitude: longitude
            )
        } else {
            location = nil
        }
        let blobHash = ref.externalContentHash.flatMap {
            isDigest($0.lowercased()) ? $0.lowercased() : nil
        }
        return try JournalPortableMediaReference(
            id: id,
            kind: kind,
            captureDateMilliseconds: captureDate,
            durationMilliseconds: duration,
            pixelWidth: ref.pixelWidth,
            pixelHeight: ref.pixelHeight,
            location: location,
            managedBlobContentHash: blobHash
        )
    }

    private static func placeholderMediaRef(
        _ reference: JournalPortableMediaReference
    ) -> MediaRef {
        let kind: JournalMediaType
        switch reference.kind {
        case .image: kind = .photo
        case .video: kind = .video
        case .audio, .unknown: kind = .unknown
        }
        return MediaRef(
            globalKey: reference.portableMediaID.rawValue,
            creationDate: reference.captureDateMilliseconds.map {
                Date(timeIntervalSince1970: Double($0) / 1_000)
            },
            mediaType: kind,
            duration: reference.durationMilliseconds.map {
                Double($0) / 1_000
            },
            pixelWidth: reference.pixelWidth,
            pixelHeight: reference.pixelHeight,
            externalContentHash: reference.managedBlobContentHash,
            latitude: reference.location?.latitude,
            longitude: reference.location?.longitude
        )
    }

    private static func replacing(
        _ snapshot: JournalManagedSnapshotV1,
        journalDay: String? = nil,
        title: String? = nil,
        body: String? = nil,
        isStarred: Bool? = nil,
        isTrashed: Bool? = nil,
        updatedAtMilliseconds: Int64
    ) throws -> JournalManagedSnapshotV1 {
        try JournalManagedSnapshotV1(
            journalDay: journalDay ?? snapshot.journalDay,
            title: title ?? snapshot.title,
            body: body ?? snapshot.body,
            isStarred: isStarred ?? snapshot.isStarred,
            isTrashed: isTrashed ?? snapshot.isTrashed,
            createdAtMilliseconds: snapshot.createdAtMilliseconds,
            createdAtProvenance: snapshot.createdAtProvenance,
            updatedAtMilliseconds: updatedAtMilliseconds,
            portableMediaReferences: snapshot.portableMediaReferences,
            pinnedPortableMediaIDs: snapshot.pinnedPortableMediaIDs,
            hiddenPortableMediaIDs: snapshot.hiddenPortableMediaIDs
        )
    }

    private static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }

    private static func managedRevision(
        from token: JournalVersionToken
    ) -> ManagedHeadRevision? {
        switch token {
        case .managedHead(let revision):
            return revision
        case .legacyPair:
            return nil
        }
    }

    private func validate(_ command: SQLiteManagedRepositoryCommand) throws {
        guard Self.isDigest(command.namespaceID),
              Self.isDigest(command.semanticCommandDigest),
              command.createdAtMilliseconds >= 0,
              !command.changes.isEmpty,
              Set(command.changes.map(\.entryID)).count == command.changes.count,
              Set(command.deviceMediaBindingRemovals).count
                == command.deviceMediaBindingRemovals.count else {
            throw SQLiteJournalRepositoryError.invalidCommand
        }
        for change in command.changes {
            let hashes = change.expectedHeadHashes
            guard hashes == hashes.sorted(),
                  Set(hashes).count == hashes.count,
                  hashes.allSatisfy(Self.isDigest) else {
                throw SQLiteJournalRepositoryError.invalidCommand
            }
            if let digest = change.expectedHeadSetDigest,
               !Self.isDigest(digest) {
                throw SQLiteJournalRepositoryError.invalidCommand
            }
        }
    }

    private static func operationManifest(
        _ values: [(EntryID, Data)]
    ) -> Data {
        var result = Data("LocalJournal.ManagedOperationManifest.v1".utf8)
        result.append(0)
        for (entryID, bytes) in values.sorted(by: {
            $0.0.description < $1.0.description
        }) {
            append(Data(entryID.description.utf8), to: &result)
            append(bytes, to: &result)
        }
        return result
    }

    private static func headSetDigest(_ hashes: [String]) -> String {
        var data = Data()
        for hash in hashes.sorted() {
            append(Data(hash.utf8), to: &data)
        }
        return digest(domain: "LocalJournal.ManagedHeadSet.v1", data: data)
    }

    private static func append(_ value: Data, to result: inout Data) {
        var count = UInt64(value.count).bigEndian
        withUnsafeBytes(of: &count) { result.append(contentsOf: $0) }
        result.append(value)
    }

    private static func digest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private static let defaultExportTargetDigest = digest(
        domain: "LocalJournal.ManagedExportTarget.v1",
        data: Data("default-test-only-export".utf8)
    )
}

enum SQLiteJournalRepositoryError: Error, Equatable, Sendable {
    case invalidCommand
    case entryNotFound
    case revisionConflict
    case incompleteOperation
    case operationIDPayloadMismatch
    case invalidCanonicalEvent
    case invalidProjection
}

struct SQLiteManagedRepositoryCommand: Equatable, Sendable {
    var namespaceID: String
    var operationID: UUID
    var semanticCommandDigest: String
    var changes: [SQLiteManagedEntryChange]
    var createdAtMilliseconds: Int64
    var deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding]
    var deviceMediaBindingRemovals: [JournalPortableMediaID]

    init(
        namespaceID: String = String(repeating: "a", count: 64),
        operationID: UUID,
        semanticCommandDigest: String,
        changes: [SQLiteManagedEntryChange],
        createdAtMilliseconds: Int64 = 1,
        deviceMediaBindings: [JournalManagedLegacyDeviceMediaBinding] = [],
        deviceMediaBindingRemovals: [JournalPortableMediaID] = []
    ) {
        self.namespaceID = namespaceID
        self.operationID = operationID
        self.semanticCommandDigest = semanticCommandDigest
        self.changes = changes
        self.createdAtMilliseconds = createdAtMilliseconds
        self.deviceMediaBindings = deviceMediaBindings
        self.deviceMediaBindingRemovals = deviceMediaBindingRemovals.sorted()
    }
}

enum SQLiteManagedEntryChange: Equatable, Sendable {
    case snapshot(
        entryID: EntryID,
        expectedRevision: ManagedHeadRevision?,
        snapshot: JournalManagedSnapshotV1
    )
    case resolveSnapshot(
        entryID: EntryID,
        expectedHeadHashes: [String],
        expectedHeadSetDigest: String,
        snapshot: JournalManagedSnapshotV1
    )
    case resolveTombstone(
        entryID: EntryID,
        expectedHeadHashes: [String],
        expectedHeadSetDigest: String,
        updatedAtMilliseconds: Int64
    )
    case tombstone(
        entryID: EntryID,
        expectedRevision: ManagedHeadRevision,
        deletionSemantic: JournalManagedDeletionSemantic,
        updatedAtMilliseconds: Int64
    )

    var entryID: EntryID {
        switch self {
        case .snapshot(let entryID, _, _),
             .resolveSnapshot(let entryID, _, _, _),
             .resolveTombstone(let entryID, _, _, _),
             .tombstone(let entryID, _, _, _):
            entryID
        }
    }

    var expectedHeadHashes: [String] {
        switch self {
        case .snapshot(_, nil, _):
            []
        case .snapshot(_, let revision?, _),
             .tombstone(_, let revision, _, _):
            [revision.selectedHeadHash]
        case .resolveSnapshot(_, let hashes, _, _),
             .resolveTombstone(_, let hashes, _, _):
            hashes
        }
    }

    var expectedHeadSetDigest: String? {
        switch self {
        case .snapshot(_, nil, _):
            nil
        case .snapshot(_, let revision?, _),
             .tombstone(_, let revision, _, _):
            revision.completeHeadSetDigest
        case .resolveSnapshot(_, _, let digest, _),
             .resolveTombstone(_, _, let digest, _):
            digest
        }
    }
}

struct SQLiteManagedRepositoryCommit: Equatable, Sendable {
    let outcome: JournalManagedMutationOutcome
    let revisions: [ManagedHeadRevision]
}

struct SQLiteManagedEntry: Equatable, Sendable {
    let snapshot: JournalManagedSnapshotV1
    let revision: ManagedHeadRevision
}

private struct ManagedMediaMutationResult {
    let snapshot: JournalManagedSnapshotV1
    let bindings: [JournalManagedLegacyDeviceMediaBinding]
    let bindingRemovals: [JournalPortableMediaID]
}

private extension RepositoryResult where Value == VersionedEntry {
    func mapLifecycle() -> RepositoryResult<LifecycleValue> {
        switch self {
        case .applied(let operationID, let value):
            return .applied(operationID: operationID, value: .entry(value))
        case .alreadyApplied(let operationID, let value):
            return .alreadyApplied(operationID: operationID, value: .entry(value))
        case .conflict(let operationID, let current):
            return .conflict(operationID: operationID, current: current)
        case .pending(let pending):
            return .pending(pending)
        case .rejected(let operationID, let error):
            return .rejected(operationID: operationID, error: error)
        }
    }
}
