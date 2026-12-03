import Foundation
import CryptoKit
import XCTest
@testable import LocalJournalCore

final class FoundationRepositoryDecouplingTests: XCTestCase {
    func testRepositorySessionIDSeparatesRepositoryInstanceFromRootScope() throws {
        let scope = String(repeating: "a", count: 64)
        let firstInstance = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let secondInstance = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let first = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: scope,
            repositoryInstanceID: firstInstance,
            generation: 7
        )
        let identical = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: scope,
            repositoryInstanceID: firstInstance,
            generation: 7
        )
        let replacement = try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: scope,
            repositoryInstanceID: secondInstance,
            generation: 7
        )

        XCTAssertEqual(first, identical)
        XCTAssertNotEqual(first, replacement)
        XCTAssertEqual(first.description, "legacyFile-session:aaaaaaaaaaaa-g7")
    }

    @MainActor
    func testMutationGateRejectsReplacedRepositoryAtSameRootGeneration() async throws {
        let root = JournalRootID(identityMaterial: "same-root")
        let old = try makeSessionID(root: root, instanceSeed: "11111111-1111-4111-8111-111111111111")
        let replacement = try makeSessionID(
            root: root,
            instanceSeed: "22222222-2222-4222-8222-222222222222"
        )
        let gate = JournalSessionMutationGate(currentSession: old)
        let transitionValue = gate.closeAdmission(for: old)
        let transition = try XCTUnwrap(transitionValue)
        let mayClaim = gate.claimAfterDrain(transition)
        let didFinish = gate.finishTransition(
            transition,
            currentSession: replacement
        )
        XCTAssertTrue(mayClaim)
        XCTAssertTrue(didFinish)

        let staleAdmission = gate.acquire(for: old)
        XCTAssertNil(staleAdmission)
        let replacementAdmission = gate.acquire(for: replacement)
        XCTAssertNotNil(replacementAdmission)
        if let replacementAdmission {
            gate.release(replacementAdmission)
        }
    }

    func testSessionCompositionCarriesProtocolRepositoryAndStatusStreams() async throws {
        let repository = FoundationSessionProbeRepository()
        let rootID = JournalRootID(identityMaterial: "protocol-repository")
        let sessionID = try makeSessionID(
            root: rootID,
            instanceSeed: "33333333-3333-4333-8333-333333333333"
        )
        let session = JournalRepositorySession(
            repository: repository,
            id: sessionID,
            namespace: try JournalRepositoryNamespace(
                opaqueDigest: rootID.opaqueValue,
                legacyRootID: rootID
            ),
            capabilities: [.read, .legacyFileProjection],
            migrationStatus: .constant(.notRequired),
            syncStatus: .constant(.unavailable)
        )

        XCTAssertEqual(session.id, sessionID)
        XCTAssertEqual(session.mode, .legacyFile)
        XCTAssertTrue(session.capabilities.contains(.read))
        XCTAssertFalse(session.capabilities.contains(.managedCanonicalWrites))
        let snapshot = try await session.repository.snapshot()
        XCTAssertEqual(snapshot, JournalSnapshot(active: [], trash: []))

        var migrationIterator = session.migrationStatus.stream().makeAsyncIterator()
        var syncIterator = session.syncStatus.stream().makeAsyncIterator()
        let migrationStatus = await migrationIterator.next()
        let syncStatus = await syncIterator.next()
        XCTAssertEqual(migrationStatus, .notRequired)
        XCTAssertEqual(syncStatus, .unavailable)
    }

    func testSessionMutationServiceUsesTheExactComposedRepository() async throws {
        let repository = FoundationSessionProbeRepository()
        let rootID = JournalRootID(identityMaterial: "composed-mutation-repository")
        let session = JournalRepositorySession(
            repository: repository,
            id: try makeSessionID(
                root: rootID,
                instanceSeed: "44444444-4444-4444-8444-444444444444"
            ),
            namespace: try JournalRepositoryNamespace(
                opaqueDigest: rootID.opaqueValue,
                legacyRootID: rootID
            ),
            capabilities: [.read, .write, .legacyFileProjection],
            migrationStatus: .constant(.notRequired),
            syncStatus: .constant(.unavailable)
        )

        _ = await session.mutations.create(
            entryID: EntryID(),
            dateString: "2026-07-21",
            title: "fixture",
            body: "fixture"
        )

        let createCallCount = await repository.createCallCount
        XCTAssertEqual(createCallCount, 1)
    }

    func testReplacingRepositoryRotatesIdentityAndRequiresMonotonicGeneration() throws {
        let rootID = JournalRootID(identityMaterial: "replacement-session")
        let original = JournalRepositorySession(
            repository: FoundationSessionProbeRepository(),
            id: try makeSessionID(
                root: rootID,
                instanceSeed: "55555555-5555-4555-8555-555555555555"
            ),
            namespace: try JournalRepositoryNamespace(
                opaqueDigest: rootID.opaqueValue,
                legacyRootID: rootID
            ),
            capabilities: [.read, .legacyFileProjection],
            migrationStatus: .constant(.notRequired),
            syncStatus: .constant(.unavailable)
        )
        let replacementInstanceID = UUID(
            uuidString: "66666666-6666-4666-8666-666666666666"
        )!

        let replacement = try original.replacingRepository(
            FoundationSessionProbeRepository(),
            repositoryInstanceID: replacementInstanceID,
            generation: original.id.generation + 1,
            capabilities: [.read, .write, .legacyFileProjection]
        )

        XCTAssertEqual(replacement.id.opaqueScopeDigest, original.id.opaqueScopeDigest)
        XCTAssertEqual(replacement.id.repositoryInstanceID, replacementInstanceID)
        XCTAssertNotEqual(replacement.id, original.id)
        XCTAssertTrue(replacement.capabilities.contains(.write))
        XCTAssertFalse(original.capabilities.contains(.write))
        XCTAssertThrowsError(
            try original.replacingRepository(
                FoundationSessionProbeRepository(),
                generation: original.id.generation,
                capabilities: original.capabilities
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalRepositorySessionIdentityError,
                .invalidGeneration
            )
        }
    }

    func testWriterSwapKeepsReadScopeSoReceiveStreamIsNotFencedOff() throws {
        let rootID = JournalRootID(identityMaterial: "receive-stream-scope")
        let readOnly = JournalRepositorySession(
            repository: FoundationSessionProbeRepository(),
            id: try makeSessionID(
                root: rootID,
                instanceSeed: "77777777-7777-4777-8777-777777777777"
            ),
            namespace: try JournalRepositoryNamespace(
                opaqueDigest: rootID.opaqueValue,
                legacyRootID: rootID
            ),
            capabilities: [.read, .legacyFileProjection],
            migrationStatus: .constant(.notRequired),
            syncStatus: .constant(.unavailable)
        )
        // Writer activation, then a foreground refresh that swaps again.
        let writable = try readOnly.replacingRepository(
            FoundationSessionProbeRepository(),
            generation: readOnly.id.generation + 1,
            capabilities: [.read, .write, .legacyFileProjection]
        )
        let refreshed = try writable.replacingRepository(
            FoundationSessionProbeRepository(),
            generation: writable.id.generation + 1,
            capabilities: writable.capabilities
        )

        XCTAssertNotEqual(refreshed.id, readOnly.id)
        XCTAssertEqual(writable.id.readScope, readOnly.id.readScope)
        XCTAssertEqual(refreshed.id.readScope, readOnly.id.readScope)

        let otherRootID = JournalRootID(identityMaterial: "another-root")
        let otherRoot = try makeSessionID(
            root: otherRootID,
            instanceSeed: "77777777-7777-4777-8777-777777777777"
        )
        XCTAssertNotEqual(otherRoot.readScope, readOnly.id.readScope)
        let otherMode = try JournalRepositorySessionID(
            mode: .document,
            opaqueScopeDigest: rootID.opaqueValue,
            repositoryInstanceID: readOnly.id.repositoryInstanceID,
            generation: 1
        )
        XCTAssertNotEqual(otherMode.readScope, readOnly.id.readScope)
    }

    func testFilesystemEventStorePreservesCanonicalLegacyEventBytes() throws {
        let directRoot = try makeTemporaryDirectory(label: "event-direct")
        let adapterRoot = try makeTemporaryDirectory(label: "event-adapter")
        defer {
            try? FileManager.default.removeItem(at: directRoot)
            try? FileManager.default.removeItem(at: adapterRoot)
        }
        let entry = try makeVersionedEntry()
        let event = try JournalEntryBranchEvent.deterministicBaseline(for: entry)
        let direct = try JournalEntryBranchLog(rootURL: directRoot)
        let adapter: any JournalEventStore = try FileSystemJournalEventStore(
            rootURL: adapterRoot
        )

        XCTAssertEqual(try direct.append(event), .appended)
        let current = try adapter.load()
        _ = try adapter.appendBatch([event], validatedAgainst: current)

        XCTAssertEqual(try direct.load(), try adapter.load())
        XCTAssertEqual(
            try Data(contentsOf: eventURL(root: directRoot, event: event)),
            try Data(contentsOf: eventURL(root: adapterRoot, event: event))
        )
        XCTAssertEqual(
            try Data(contentsOf: eventURL(root: directRoot, event: event)),
            try event.canonicalJSONData()
        )
    }

    func testLegacyAuthorityReceiptIssuanceIsExactAndIdempotent() throws {
        let rootID = JournalRootID(identityMaterial: "authority-root")
        let verification = try makeVerification(rootID: rootID, fingerprintByte: "d")
        let protected = FoundationAuthorityMirror()
        let keychain = FoundationAuthorityMirror()
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protected,
            keychainMirror: keychain
        )

        let first = try ledger.confirmLegacyAuthority(verification)
        let second = try ledger.confirmLegacyAuthority(verification)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.rootIdentityDigest, rootID.opaqueValue)
        XCTAssertEqual(first.writerRegistryGenerationDigest, verification.writerRegistryGenerationDigest)
        XCTAssertEqual(first.accountScopeDigest, verification.accountScopeDigest)
        XCTAssertEqual(first.rootFingerprint, verification.rootFingerprint)
        XCTAssertEqual(try ledger.load()?.state, .legacyFileConfirmed)
        XCTAssertNotNil(protected.data)
        XCTAssertEqual(protected.data, keychain.data)
    }

    func testLegacyAuthorityReceiptRejectsMismatchedVerifiedRootEvidence() throws {
        let rootID = JournalRootID(identityMaterial: "authority-root")
        let protected = FoundationAuthorityMirror()
        let keychain = FoundationAuthorityMirror()
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protected,
            keychainMirror: keychain
        )
        _ = try ledger.confirmLegacyAuthority(
            makeVerification(rootID: rootID, fingerprintByte: "d")
        )

        XCTAssertThrowsError(
            try ledger.confirmLegacyAuthority(
                makeVerification(rootID: rootID, fingerprintByte: "e")
            )
        ) { error in
            XCTAssertEqual(error as? JournalManagedAuthorityError, .mirrorDisagreement)
        }
    }

    func testLegacyAuthorityReceiptRepairsOneMissingMirrorAfterInjectedFault() throws {
        let rootID = JournalRootID(identityMaterial: "faulted-authority-root")
        let protected = FoundationAuthorityMirror()
        let keychain = FoundationAuthorityMirror(failNextPersist: true)
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protected,
            keychainMirror: keychain
        )
        let verification = try makeVerification(rootID: rootID, fingerprintByte: "f")

        XCTAssertThrowsError(try ledger.confirmLegacyAuthority(verification))
        XCTAssertNotNil(protected.data)
        XCTAssertNil(keychain.data)

        let recovered = try ledger.confirmLegacyAuthority(verification)
        XCTAssertEqual(try ledger.load()?.legacyReceipt, recovered)
        XCTAssertEqual(protected.data, keychain.data)
    }

    func testLegacyAuthorityReceiptFailsClosedOnEqualStateMirrorDisagreement() throws {
        let rootID = JournalRootID(identityMaterial: "disagreement-root")
        let firstProtected = FoundationAuthorityMirror()
        let firstKeychain = FoundationAuthorityMirror()
        let firstLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: firstProtected,
            keychainMirror: firstKeychain
        )
        _ = try firstLedger.confirmLegacyAuthority(
            makeVerification(rootID: rootID, fingerprintByte: "1")
        )

        let secondProtected = FoundationAuthorityMirror()
        let secondKeychain = FoundationAuthorityMirror()
        let secondLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: secondProtected,
            keychainMirror: secondKeychain
        )
        _ = try secondLedger.confirmLegacyAuthority(
            makeVerification(rootID: rootID, fingerprintByte: "2")
        )

        let disagreeingLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: firstProtected,
            keychainMirror: secondKeychain
        )
        XCTAssertThrowsError(try disagreeingLedger.load()) { error in
            XCTAssertEqual(error as? JournalManagedAuthorityError, .mirrorDisagreement)
        }
    }

    func testHigherCompatibleHighWaterRepairsStaleMirrorAndBlocksLegacyReceipt() throws {
        let rootID = JournalRootID(identityMaterial: "higher-authority-root")
        let protected = FoundationAuthorityMirror()
        let keychain = FoundationAuthorityMirror()
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protected,
            keychainMirror: keychain
        )
        _ = try ledger.confirmLegacyAuthority(
            makeVerification(rootID: rootID, fingerprintByte: "3")
        )
        let legacyData = try XCTUnwrap(protected.data)
        let legacy = try JSONDecoder().decode(
            JournalManagedAuthorityHighWaterRecord.self,
            from: legacyData
        )
        let preparingData = try makeHighWaterData(
            rootID: rootID,
            state: .cutoverPreparing,
            receipt: try XCTUnwrap(legacy.legacyReceipt),
            managedWitnessDigest: String(repeating: "4", count: 64)
        )
        keychain.seed(preparingData)

        let reconciled = try XCTUnwrap(ledger.load())
        XCTAssertEqual(reconciled.state, .cutoverPreparing)
        XCTAssertEqual(protected.data, preparingData)
        XCTAssertThrowsError(
            try ledger.confirmLegacyAuthority(
                makeVerification(rootID: rootID, fingerprintByte: "3")
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityError,
                .legacyAuthorityConsumed
            )
        }
    }

    func testHigherHighWaterWithDifferentManagedWitnessFailsClosed() throws {
        let rootID = JournalRootID(identityMaterial: "managed-witness-fork")
        let seedProtected = FoundationAuthorityMirror()
        let seedKeychain = FoundationAuthorityMirror()
        let seedLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: seedProtected,
            keychainMirror: seedKeychain
        )
        _ = try seedLedger.confirmLegacyAuthority(
            makeVerification(rootID: rootID, fingerprintByte: "5")
        )
        let legacy = try JSONDecoder().decode(
            JournalManagedAuthorityHighWaterRecord.self,
            from: XCTUnwrap(seedProtected.data)
        )
        let receipt = try XCTUnwrap(legacy.legacyReceipt)
        let protected = FoundationAuthorityMirror(
            data: try makeHighWaterData(
                rootID: rootID,
                state: .cutoverPreparing,
                receipt: receipt,
                managedWitnessDigest: String(repeating: "6", count: 64)
            )
        )
        let keychain = FoundationAuthorityMirror(
            data: try makeHighWaterData(
                rootID: rootID,
                state: .managedCommitted,
                receipt: receipt,
                managedWitnessDigest: String(repeating: "7", count: 64)
            )
        )
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protected,
            keychainMirror: keychain
        )

        XCTAssertThrowsError(try ledger.load()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityError,
                .mirrorDisagreement
            )
        }
    }

    private func makeSessionID(
        root: JournalRootID,
        instanceSeed: String
    ) throws -> JournalRepositorySessionID {
        try JournalRepositorySessionID(
            mode: .legacyFile,
            opaqueScopeDigest: root.opaqueValue,
            repositoryInstanceID: XCTUnwrap(UUID(uuidString: instanceSeed)),
            generation: 1
        )
    }

    private func makeVerification(
        rootID: JournalRootID,
        fingerprintByte: Character
    ) throws -> JournalLegacyAuthorityVerification {
        try JournalLegacyAuthorityVerification(
            rootID: rootID,
            writerRegistryGenerationDigest: String(repeating: "a", count: 64),
            accountScopeDigest: String(repeating: "b", count: 64),
            rootFingerprint: String(repeating: String(fingerprintByte), count: 64),
            minimumWriterBuild: 76,
            writerProtocolVersion: .branchSnapshotV4
        )
    }

    private func makeHighWaterData(
        rootID: JournalRootID,
        state: JournalManagedAuthorityHighWaterState,
        receipt: JournalLegacyAuthorityReceipt,
        managedWitnessDigest: String
    ) throws -> Data {
        struct Material: Encodable {
            let schemaVersion: Int
            let rootIdentityDigest: String
            let state: JournalManagedAuthorityHighWaterState
            let legacyReceipt: JournalLegacyAuthorityReceipt?
            let managedWitnessDigest: String?
        }
        struct Record: Encodable {
            let schemaVersion: Int
            let rootIdentityDigest: String
            let state: JournalManagedAuthorityHighWaterState
            let legacyReceipt: JournalLegacyAuthorityReceipt?
            let managedWitnessDigest: String?
            let selfDigest: String
        }
        let material = Material(
            schemaVersion: 1,
            rootIdentityDigest: rootID.opaqueValue,
            state: state,
            legacyReceipt: receipt,
            managedWitnessDigest: managedWitnessDigest
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var digestMaterial = Data(
            "LocalJournal.ManagedAuthorityHighWater.v1\0".utf8
        )
        digestMaterial.append(try encoder.encode(material))
        let digest = SHA256.hash(data: digestMaterial).map {
            String(format: "%02x", $0)
        }.joined()
        return try encoder.encode(
            Record(
                schemaVersion: material.schemaVersion,
                rootIdentityDigest: material.rootIdentityDigest,
                state: material.state,
                legacyReceipt: material.legacyReceipt,
                managedWitnessDigest: material.managedWitnessDigest,
                selfDigest: digest
            )
        )
    }

    private func makeTemporaryDirectory(label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func makeVersionedEntry() throws -> VersionedEntry {
        let entryID = try EntryID("44444444-4444-4444-8444-444444444444")
        let dateString = "2026-07-20"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let sidecar = JournalSidecar(
            entryID: locator.storageBasename,
            date: dateString,
            title: "Canonical fixture",
            lastEditedDevice: "fixture",
            updatedAt: Date(timeIntervalSince1970: 1_784_500_000)
        )
        let entry = JournalEntry(
            date: try XCTUnwrap(DateFormatting.day(from: dateString)),
            body: "Canonical body",
            sidecar: sidecar,
            entryID: locator.storageBasename
        )
        return VersionedEntry(
            id: entryID,
            entry: entry,
            revision: try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(repeating: "c", count: 64)
            ),
            locator: locator
        )
    }

    private func eventURL(root: URL, event: JournalEntryBranchEvent) -> URL {
        root.appendingPathComponent(".localjournal", isDirectory: true)
            .appendingPathComponent("entry-branches", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("events", isDirectory: true)
            .appendingPathComponent(event.entryID.description, isDirectory: true)
            .appendingPathComponent(
                "\(event.operationID.uuidString.lowercased()).json",
                isDirectory: false
            )
    }
}

private final class FoundationAuthorityMirror: JournalManagedAuthorityMirror, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var shouldFailNextPersist: Bool

    init(data: Data? = nil, failNextPersist: Bool = false) {
        storedData = data
        shouldFailNextPersist = failNextPersist
    }

    var data: Data? { lock.withLock { storedData } }

    func seed(_ data: Data) {
        lock.withLock { storedData = data }
    }

    func load() throws -> Data? {
        lock.withLock { storedData }
    }

    func persist(_ data: Data) throws {
        try lock.withLock {
            if shouldFailNextPersist {
                shouldFailNextPersist = false
                throw FoundationAuthorityMirrorError.injectedFailure
            }
            storedData = data
        }
    }
}

private enum FoundationAuthorityMirrorError: Error {
    case injectedFailure
}

private actor FoundationSessionProbeRepository: JournalRepository {
    private(set) var createCallCount = 0

    func snapshot() async throws -> JournalSnapshot {
        JournalSnapshot(active: [], trash: [])
    }
    func entry(id: EntryID) async throws -> VersionedEntry {
        throw JournalRepositoryError.entryNotFound(id)
    }
    func create(_ command: CreateEntryCommand) async -> RepositoryResult<VersionedEntry> {
        createCallCount += 1
        return .rejected(
            operationID: command.operationID,
            error: .init(code: .unsupportedSchema)
        )
    }
    func save(_ command: SaveEntryCommand) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func setStarred(_ command: SetStarredCommand) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func applyMedia(_ command: MediaMutationCommand) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func lifecycle(_ command: LifecycleCommand) async -> RepositoryResult<LifecycleValue> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func batch(_ command: BatchLifecycleCommand) async -> RepositoryResult<[LifecycleValue]> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func resolveBranchConflict(
        _ command: ResolveBranchConflictCommand
    ) async -> RepositoryResult<LifecycleValue> {
        .rejected(operationID: command.operationID, error: .init(code: .unsupportedSchema))
    }
    func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        .unknown(operationID: operation.operationID)
    }
    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        .unknown(operationID: operation.operationID)
    }
}
