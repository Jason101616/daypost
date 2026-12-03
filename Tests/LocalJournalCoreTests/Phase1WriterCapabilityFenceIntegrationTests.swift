import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1WriterCapabilityFenceIntegrationTests: XCTestCase {
    func testEveryWriterKindRejectsChangedCapabilityBeforeAnySharedWrite()
        async throws
    {
        let fixture = try WriterFenceFixture()
        defer { fixture.remove() }
        let legacy = fixture.composition.makeRepository(
            writerPolicy: .legacyCompatibleWrites,
            writerContext: fixture.context
        )
        let first = try await fixture.create(
            repository: legacy,
            date: "2026-08-01"
        )
        let second = try await fixture.create(
            repository: legacy,
            date: "2026-08-02"
        )
        let lineage = fixture.lineage(generation: 1, seed: "a")
        let expectation = fixture.expectation(lineage: lineage)
        let fence = ProbeWriterCapabilityFence(
            intents: [JournalCanonicalAccessIntent(url: fixture.root, access: .read)]
        )
        let repository = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: lineage),
            writerContext: fixture.context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: expectation
            )
        )
        let rootBefore = try treeSnapshot(fixture.root)
        let supportBefore = try treeSnapshot(fixture.supportLocation.recoveryRootURL)

        let createdID = EntryID()
        fence.reject(with: .writerNoLongerAuthorized) // revoke
        assertCapabilityChanged(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: createdID,
                    locator: try StorageLocator.current(
                        entryID: createdID,
                        dateString: "2026-08-03"
                    ),
                    title: "blocked",
                    body: "blocked"
                )
            )
        )
        fence.reject(with: .lineageChanged) // raised requirements/new head
        assertCapabilityChanged(
            await repository.save(
                SaveEntryCommand(
                    operationID: UUID(),
                    entryID: first.id,
                    expectedRevision: first.revision,
                    title: "blocked",
                    body: "blocked"
                )
            )
        )
        fence.reject(with: .writerNoLongerAuthorized) // acknowledgement replacement
        assertCapabilityChanged(
            await repository.setStarred(
                SetStarredCommand(
                    operationID: UUID(),
                    entryID: first.id,
                    expectedRevision: first.revision,
                    isStarred: true
                )
            )
        )
        fence.reject(with: .rollbackDetected)
        assertCapabilityChanged(
            await repository.applyMedia(
                MediaMutationCommand(
                    operationID: UUID(),
                    entryID: first.id,
                    expectedRevision: first.revision,
                    mutation: .add(refs: [MediaRef(globalKey: "fence:test")])
                )
            )
        )
        fence.reject(with: .lineageChanged)
        assertCapabilityChanged(
            await repository.lifecycle(
                LifecycleCommand(
                    operationID: UUID(),
                    entryID: first.id,
                    expectedRevision: first.revision,
                    action: .moveToTrash
                )
            )
        )
        // A registry that cannot be read right now (a placeholder still
        // downloading) is a transient wait, not a changed approval: it must
        // not make the app tear down a valid writer. It still rejects before
        // any shared write.
        fence.reject(with: .registryUnavailable)
        assertRejection(
            await repository.batch(
                BatchLifecycleCommand(
                    operationID: UUID(),
                    targets: [first, second].map {
                        LifecycleTarget(
                            entryID: $0.id,
                            expectedRevision: $0.revision
                        )
                    },
                    action: .moveToTrash
                )
            )
        )

        XCTAssertEqual(fence.validationCount, 6)
        XCTAssertEqual(try treeSnapshot(fixture.root), rootBefore)
        XCTAssertEqual(
            try treeSnapshot(fixture.supportLocation.recoveryRootURL),
            supportBefore,
            "Fence rejection must create no WAL, receipt, or recovery directory."
        )
    }

    func testFenceRunsInsideCanonicalAccessorAndRootLockBeforePrepareWithDedupedIntents()
        async throws
    {
        let fixture = try WriterFenceFixture()
        defer { fixture.remove() }
        let probe = WriterFenceScopeProbe()
        let eventDirectory = fixture.root
            .appendingPathComponent(".localjournal", isDirectory: true)
            .appendingPathComponent("writer-capabilities", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent("events", isDirectory: true)
        let fence = ProbeWriterCapabilityFence(
            intents: [
                JournalCanonicalAccessIntent(url: fixture.root, access: .read),
                JournalCanonicalAccessIntent(url: eventDirectory, access: .read),
                JournalCanonicalAccessIntent(url: eventDirectory, access: .read),
            ],
            probe: probe
        )
        let coordinator = ScopeRecordingCoordinator(probe: probe) {
            // Simulate revocation after the repository was constructed and
            // after canonical access was requested, but before its accessor.
            fence.reject(with: .writerNoLongerAuthorized)
        }
        let lock = ScopeRecordingLock(probe: probe)
        let transaction = FenceRecordingTransaction()
        let lineage = fixture.lineage(generation: 1, seed: "b")
        let repository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            writerPolicy: fixture.policy(lineage: lineage),
            writerContext: fixture.context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: fixture.expectation(lineage: lineage)
            ),
            transactionCoordinator: transaction,
            exclusiveLock: lock,
            branchLog: try JournalEntryBranchLog(rootURL: fixture.root),
            branchOutbox: try fixture.branchOutbox(),
            canonicalAccessCoordinator: coordinator
        )
        let entryID = EntryID()
        assertCapabilityChanged(
            await repository.create(
                CreateEntryCommand(
                    operationID: UUID(),
                    entryID: entryID,
                    locator: try StorageLocator.current(
                        entryID: entryID,
                        dateString: "2026-08-04"
                    ),
                    title: "blocked",
                    body: "blocked"
                )
            )
        )

        XCTAssertEqual(fence.scopeObservations, [.init(inAccessor: true, inLock: true)])
        XCTAssertEqual(transaction.prepareCount, 0)
        XCTAssertEqual(transaction.executeCount, 0)
        XCTAssertEqual(lock.callCount, 1)
        let captured = coordinator.lastIntents
        XCTAssertEqual(captured.filter { $0.url == fixture.root }.count, 1)
        XCTAssertEqual(captured.filter { $0.url == eventDirectory }.count, 1)
        XCTAssertEqual(
            captured.first(where: { $0.url == fixture.root })?.access,
            .write(.namespace),
            "The existing mutation write intent must subsume the fence root read."
        )
    }

    func testActivatedWriterNeverSilentlyInfersAnUnfencedMode() async throws {
        let fixture = try WriterFenceFixture()
        defer { fixture.remove() }
        let lineage = fixture.lineage(generation: 1, seed: "c")
        let liveWithoutBinding = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: lineage),
            writerContext: fixture.context
        )
        let syntheticWithoutBinding = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: nil),
            writerContext: fixture.context
        )

        for repository in [liveWithoutBinding, syntheticWithoutBinding] {
            let entryID = EntryID()
            assertCapabilityChanged(
                await repository.create(
                    CreateEntryCommand(
                        operationID: UUID(),
                        entryID: entryID,
                        locator: try StorageLocator.current(
                            entryID: entryID,
                            dateString: "2026-08-05"
                        ),
                        title: "blocked",
                        body: "blocked"
                    )
                )
            )
        }

        let explicitFixture = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: nil),
            writerContext: fixture.context,
            writerCapabilityBinding: .isolatedTestingWithoutFence
        )
        _ = try appliedValue(
            await explicitFixture.create(
                try fixture.createCommand(date: "2026-08-06")
            )
        )
    }

    func testOldRepositoryRemainsFencedAfterReapprovalAndNewExpectationWrites()
        async throws
    {
        let fixture = try WriterFenceFixture()
        defer { fixture.remove() }
        let oldLineage = fixture.lineage(generation: 1, seed: "d")
        let newLineage = fixture.lineage(generation: 2, seed: "e")
        let oldExpectation = fixture.expectation(lineage: oldLineage)
        let newExpectation = fixture.expectation(lineage: newLineage)
        let fence = AuthoritativeExpectationFence(
            rootURL: fixture.root,
            expectation: oldExpectation
        )
        let oldRepository = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: oldLineage),
            writerContext: fixture.context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: oldExpectation
            )
        )

        fence.replaceAuthority(with: newExpectation)
        assertCapabilityChanged(
            await oldRepository.create(try fixture.createCommand(date: "2026-08-08"))
        )
        let newRepository = fixture.composition.makeRepository(
            writerPolicy: fixture.policy(lineage: newLineage),
            writerContext: fixture.context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: newExpectation
            )
        )
        _ = try appliedValue(
            await newRepository.create(try fixture.createCommand(date: "2026-08-09"))
        )
    }

    func testCancellationBeforeCanonicalAccessorProducesNoLateWrite() async throws {
        let fixture = try WriterFenceFixture()
        defer { fixture.remove() }
        let coordinator = CancellationHoldingCoordinator()
        let transaction = FenceRecordingTransaction()
        let fence = ProbeWriterCapabilityFence(
            intents: [JournalCanonicalAccessIntent(url: fixture.root, access: .read)]
        )
        let lineage = fixture.lineage(generation: 1, seed: "f")
        let repository = FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: try POSIXJournalFileSystem(rootURL: fixture.root),
            writerPolicy: fixture.policy(lineage: lineage),
            writerContext: fixture.context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: fixture.expectation(lineage: lineage)
            ),
            transactionCoordinator: transaction,
            exclusiveLock: ScopeRecordingLock(probe: WriterFenceScopeProbe()),
            branchLog: try JournalEntryBranchLog(rootURL: fixture.root),
            branchOutbox: try fixture.branchOutbox(),
            canonicalAccessCoordinator: coordinator
        )
        let before = try treeSnapshot(fixture.root)
        let command = try fixture.createCommand(date: "2026-08-10")
        let task = Task {
            await repository.create(command)
        }
        XCTAssertEqual(coordinator.entered.wait(timeout: .now() + 2), .success)
        task.cancel()
        let result = await task.value
        guard case .rejected(_, let rejection) = result else {
            return XCTFail("Cancellation did not reject before access: \(result)")
        }
        XCTAssertEqual(rejection.code, .cancelled)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try treeSnapshot(fixture.root), before)
        XCTAssertEqual(transaction.prepareCount, 0)
        XCTAssertEqual(transaction.executeCount, 0)
        XCTAssertEqual(fence.validationCount, 0)
    }

    func testRealRegistryFenceRevocationRejectsBeforeCanonicalOrWALWrite()
        async throws
    {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalRealFence-\(UUID().uuidString)",
            isDirectory: true
        )
        let root = container.appendingPathComponent("journal", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let coordinator = try NSFileCoordinatorJournalCanonicalAccess(
            rootURL: root,
            fileSystem: fileSystem
        )
        let witness = RealFenceWitnessStore()
        let registry = try JournalVersionedWriterActivationRegistry(
            journalRootURL: root,
            fileSystem: fileSystem,
            canonicalAccessCoordinator: coordinator,
            witnessStore: witness
        )
        let deviceDigest = String(repeating: "7", count: 64)
        let currentWriter = JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: deviceDigest,
            appBuild: 100,
            protocolVersion: .branchSnapshotV4
        )
        try await registry.register(
            JournalWriterDeviceRegistration(
                acknowledgement: currentWriter,
                registrationID: UUID(),
                registeredAt: Date(timeIntervalSince1970: 10)
            )
        )
        try await registry.approve(
            JournalVersionedWriterApproval(
                approvingDeviceIdentityDigest: deviceDigest,
                requiredDeviceIdentityDigests: [deviceDigest],
                minimumCompatibleBuild: 100,
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 20)
            )
        )
        let inspection = await registry.inspect(for: currentWriter)
        guard case .activated(let activation) = inspection.resolution,
              let lineage = activation.capabilityLineage,
              let identity = fileSystem.rootIdentity else {
            return XCTFail("Real registry did not produce a bound activation.")
        }
        let fence = await registry.makeLiveFence()
        let rootID = JournalRootID(fileSystemRootIdentity: identity)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent("support", isDirectory: true),
            withIntermediateDirectories: false
        )
        let support = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: container.appendingPathComponent("support", isDirectory: true)
        )
        let composition = try JournalRepositoryComposition(
            journalRootURL: root,
            supportLocation: support
        )
        let context = JournalRepositoryWriterContext(
            writerID: "opaque-real-fence-writer",
            currentBuild: 100,
            deviceIdentityDigest: deviceDigest,
            rootIdentityDigest: registry.descriptorRootIdentityDigest,
            clock: FenceFixedClock()
        )
        let expectation = JournalWriterCapabilityFenceExpectation(
            lineage: lineage,
            currentWriter: currentWriter
        )
        let repository = composition.makeRepository(
            writerPolicy: .activated(activation),
            writerContext: context,
            writerCapabilityBinding: .live(
                fence: fence,
                expectation: expectation
            )
        )
        let created = try appliedValue(
            await repository.create(
                try realFenceCreateCommand(
                    date: "2026-08-11",
                    title: "Allowed before revoke"
                )
            )
        )

        try await registry.revoke(
            JournalVersionedWriterRevocation(
                revokingDeviceIdentityDigest: deviceDigest,
                explicitRevocationID: UUID(),
                revokedAt: Date(timeIntervalSince1970: 30)
            )
        )
        let readOnlySnapshot = try await repository.snapshot()
        XCTAssertEqual(readOnlySnapshot.active.map(\.id), [created.id])
        XCTAssertEqual(readOnlySnapshot.active.first?.entry.body, created.entry.body)
        let canonicalBefore = try treeSnapshot(root)
        let recoveryBefore = try treeSnapshot(support.recoveryRootURL)
        assertCapabilityChanged(
            await repository.create(
                try realFenceCreateCommand(
                    date: "2026-08-12",
                    title: "Blocked after revoke"
                )
            )
        )
        XCTAssertEqual(try treeSnapshot(root), canonicalBefore)
        XCTAssertEqual(try treeSnapshot(support.recoveryRootURL), recoveryBefore)
    }
}

private final class WriterFenceFixture {
    let container: URL
    let root: URL
    let rootID: JournalRootID
    let supportLocation: JournalRepositorySupportLocation
    let composition: JournalRepositoryComposition
    let context: JournalRepositoryWriterContext

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalFenceIntegration-\(UUID().uuidString)",
            isDirectory: true
        )
        root = container.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent("support", isDirectory: true),
            withIntermediateDirectories: false
        )
        rootID = JournalRootID(identityMaterial: UUID().uuidString)
        supportLocation = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: container.appendingPathComponent("support", isDirectory: true)
        )
        composition = try JournalRepositoryComposition(
            journalRootURL: root,
            supportLocation: supportLocation
        )
        context = JournalRepositoryWriterContext(
            writerID: "opaque-fence-writer",
            currentBuild: 100,
            deviceIdentityDigest: String(repeating: "1", count: 64),
            rootIdentityDigest: rootID.opaqueValue,
            clock: FenceFixedClock()
        )
    }

    func lineage(generation: UInt64, seed: Character) -> JournalWriterCapabilityLineage {
        JournalWriterCapabilityLineage(
            lineageID: String(repeating: "9", count: 64),
            headEventHash: String(repeating: String(seed), count: 64),
            generation: generation
        )
    }

    func expectation(
        lineage: JournalWriterCapabilityLineage
    ) -> JournalWriterCapabilityFenceExpectation {
        JournalWriterCapabilityFenceExpectation(
            lineage: lineage,
            currentWriter: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: context.deviceIdentityDigest,
                appBuild: context.currentBuild,
                protocolVersion: .branchSnapshotV4
            )
        )
    }

    func policy(
        lineage: JournalWriterCapabilityLineage?
    ) -> JournalRepositoryWriterPolicy {
        .activated(
            JournalVersionedWriterActivation(
                rootIdentityDigest: rootID.opaqueValue,
                minimumCompatibleBuild: 100,
                requiredDeviceIdentityDigests: [context.deviceIdentityDigest],
                acknowledgements: [
                    JournalWriterDeviceAcknowledgement(
                        deviceIdentityDigest: context.deviceIdentityDigest,
                        appBuild: 100,
                        protocolVersion: .branchSnapshotV4
                    ),
                ],
                explicitApprovalID: UUID(),
                approvedAt: Date(timeIntervalSince1970: 1_700_000_000),
                capabilityLineage: lineage
            )
        )
    }

    func createCommand(date: String) throws -> CreateEntryCommand {
        let entryID = EntryID()
        return CreateEntryCommand(
            operationID: UUID(),
            entryID: entryID,
            locator: try StorageLocator.current(entryID: entryID, dateString: date),
            title: date,
            body: date
        )
    }

    func branchOutbox() throws -> JournalEntryBranchOutboxStore {
        let recoveryRoot = try supportLocation.prepare()
        return JournalEntryBranchOutboxStore(
            recoveryRootURL: recoveryRoot,
            fileSystem: try POSIXJournalFileSystem(rootURL: recoveryRoot)
        )
    }

    func create(
        repository: FileJournalRepository,
        date: String
    ) async throws -> VersionedEntry {
        try appliedValue(await repository.create(try createCommand(date: date)))
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }
}

private struct FenceFixedClock: JournalRepositoryClock, Sendable {
    func now() -> Date { Date(timeIntervalSince1970: 1_750_000_000) }
}

private final class RealFenceWitnessStore:
    JournalWriterCapabilityWitnessStore,
    @unchecked Sendable
{
    let rollbackProtection: JournalWriterCapabilityRollbackProtection = .ephemeral
    private let lock = NSLock()
    private var value: JournalWriterCapabilityWitness?

    func load() throws -> JournalWriterCapabilityWitness? {
        lock.withLock { value }
    }

    func persist(_ witness: JournalWriterCapabilityWitness) throws {
        lock.withLock { value = witness }
    }
}

private func realFenceCreateCommand(
    date: String,
    title: String
) throws -> CreateEntryCommand {
    let entryID = EntryID()
    return CreateEntryCommand(
        operationID: UUID(),
        entryID: entryID,
        locator: try StorageLocator.current(entryID: entryID, dateString: date),
        title: title,
        body: title
    )
}

private struct WriterFenceScopeObservation: Equatable {
    var inAccessor: Bool
    var inLock: Bool
}

private final class WriterFenceScopeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var accessor = false
    private var rootLock = false

    func withAccessor<Value>(_ operation: () throws -> Value) rethrows -> Value {
        lock.withLock { accessor = true }
        defer { lock.withLock { accessor = false } }
        return try operation()
    }

    func withRootLock<Value>(_ operation: () throws -> Value) rethrows -> Value {
        lock.withLock { rootLock = true }
        defer { lock.withLock { rootLock = false } }
        return try operation()
    }

    var observation: WriterFenceScopeObservation {
        lock.withLock {
            WriterFenceScopeObservation(inAccessor: accessor, inLock: rootLock)
        }
    }
}

private final class ProbeWriterCapabilityFence:
    JournalWriterCapabilityFencing,
    @unchecked Sendable
{
    let canonicalReadIntents: [JournalCanonicalAccessIntent]
    private let lock = NSLock()
    private let probe: WriterFenceScopeProbe?
    private var rejection: JournalWriterCapabilityFenceError?
    private var validations = 0
    private var observations: [WriterFenceScopeObservation] = []

    init(
        intents: [JournalCanonicalAccessIntent],
        probe: WriterFenceScopeProbe? = nil,
        rejection: JournalWriterCapabilityFenceError? = nil
    ) {
        canonicalReadIntents = intents
        self.probe = probe
        self.rejection = rejection
    }

    var validationCount: Int { lock.withLock { validations } }
    var scopeObservations: [WriterFenceScopeObservation] {
        lock.withLock { observations }
    }

    func reject(with error: JournalWriterCapabilityFenceError) {
        lock.withLock { rejection = error }
    }

    func validate(_ expectation: JournalWriterCapabilityFenceExpectation) throws {
        _ = expectation
        let error = lock.withLock { () -> JournalWriterCapabilityFenceError? in
            validations += 1
            if let probe { observations.append(probe.observation) }
            return rejection
        }
        if let error { throw error }
    }
}

private final class AuthoritativeExpectationFence:
    JournalWriterCapabilityFencing,
    @unchecked Sendable
{
    let canonicalReadIntents: [JournalCanonicalAccessIntent]
    private let lock = NSLock()
    private var authority: JournalWriterCapabilityFenceExpectation

    init(rootURL: URL, expectation: JournalWriterCapabilityFenceExpectation) {
        canonicalReadIntents = [
            JournalCanonicalAccessIntent(url: rootURL, access: .read),
        ]
        authority = expectation
    }

    func replaceAuthority(with expectation: JournalWriterCapabilityFenceExpectation) {
        lock.withLock { authority = expectation }
    }

    func validate(_ expectation: JournalWriterCapabilityFenceExpectation) throws {
        guard lock.withLock({ authority == expectation }) else {
            throw JournalWriterCapabilityFenceError.lineageChanged
        }
    }
}

private final class ScopeRecordingCoordinator:
    JournalCanonicalAccessCoordinating,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let probe: WriterFenceScopeProbe
    private let beforeAccessor: @Sendable () -> Void
    private var captured: [JournalCanonicalAccessIntent] = []

    init(
        probe: WriterFenceScopeProbe,
        beforeAccessor: @escaping @Sendable () -> Void
    ) {
        self.probe = probe
        self.beforeAccessor = beforeAccessor
    }

    var lastIntents: [JournalCanonicalAccessIntent] { lock.withLock { captured } }

    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        lock.withLock { captured = intents }
        beforeAccessor()
        return try probe.withAccessor { try accessor(intents) }
    }
}

private final class ScopeRecordingLock:
    JournalRepositoryExclusiveLock,
    @unchecked Sendable
{
    private let countLock = NSLock()
    private let probe: WriterFenceScopeProbe
    private var calls = 0

    init(probe: WriterFenceScopeProbe) { self.probe = probe }
    var callCount: Int { countLock.withLock { calls } }

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        countLock.withLock { calls += 1 }
        return try probe.withRootLock(operation)
    }
}

private final class FenceRecordingTransaction:
    JournalRepositoryTransactionCoordinating,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var prepares = 0
    private var executes = 0

    var prepareCount: Int { lock.withLock { prepares } }
    var executeCount: Int { lock.withLock { executes } }

    func prepareForRead() throws {}
    func prepareForMutation(operationID: UUID) throws {
        _ = operationID
        lock.withLock { prepares += 1 }
    }
    func execute(
        operationID: UUID,
        mutations: [JournalFileMutation],
        semanticCommand: JournalSemanticCommand?,
        failureMode: JournalTransactionFailureMode
    ) throws -> JournalTransactionExecutionOutcome {
        _ = (operationID, mutations, semanticCommand, failureMode)
        lock.withLock { executes += 1 }
        return .applied
    }
    func reconcileOperation(
        operationID: UUID,
        semanticCommand: JournalSemanticCommand
    ) throws -> JournalOperationReconciliationOutcome {
        _ = (operationID, semanticCommand)
        return .unknown
    }
}

private final class CancellationHoldingCoordinator:
    JournalCanonicalAccessCoordinating,
    @unchecked Sendable
{
    let entered = DispatchSemaphore(value: 0)

    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        entered.signal()
        do {
            try await Task.sleep(for: .seconds(30))
        } catch {
            throw JournalCanonicalAccessFailure(reason: .cancelled)
        }
        return try accessor(intents)
    }
}

private func assertRejection<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    code: RepositoryRejection.Code = .temporarilyUnavailable,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let rejection) = result else {
        return XCTFail("Expected rejection: \(result)", file: file, line: line)
    }
    XCTAssertEqual(rejection.code, code, file: file, line: line)
}

private func assertCapabilityChanged<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case .rejected(_, let rejection) = result else {
        return XCTFail("Expected writer capability rejection: \(result)", file: file, line: line)
    }
    XCTAssertEqual(rejection.code, .writerCapabilityChanged, file: file, line: line)
}

private func appliedValue<Value: Sendable>(
    _ result: RepositoryResult<Value>,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> Value {
    guard case .applied(_, let value) = result else {
        XCTFail("Expected applied result: \(result)", file: file, line: line)
        throw WriterFenceTestError.unexpectedResult
    }
    return value
}

private enum WriterFenceTestError: Error {
    case unexpectedResult
}

private func treeSnapshot(_ root: URL) throws -> [String: String] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [:] }
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
        options: []
    ) else { return [:] }
    var snapshot: [String: String] = [:]
    for case let url as URL in enumerator {
        let relative = String(url.path.dropFirst(root.path.count))
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        if values.isDirectory == true {
            snapshot[relative] = "directory"
        } else if values.isRegularFile == true {
            snapshot[relative] = (try Data(contentsOf: url)).base64EncodedString()
        } else {
            snapshot[relative] = "other"
        }
    }
    return snapshot
}
