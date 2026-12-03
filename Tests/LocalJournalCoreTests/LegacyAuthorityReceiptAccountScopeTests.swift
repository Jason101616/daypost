import Foundation
import XCTest
@testable import LocalJournalCore

final class LegacyAuthorityReceiptAccountScopeTests: XCTestCase {
    func testMutationRepositoryRetainsProductionGatesAndLegacyServiceCompatibility()
        async throws
    {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let verifier = LegacyAuthorityReceiptAccountScopeVerifier(
            accountScopeDigest: String(repeating: "f", count: 64)
        )
        let controller = try fixture.controller(verifier: verifier)
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)

        let repository = try await controller.makeMutationRepository()
        let repositoryService = JournalRepositoryMutationService(
            repository: repository
        )
        guard case .committed = await repositoryService.create(
            dateString: "2026-10-01",
            title: "repository",
            body: "repository"
        ) else {
            return XCTFail("The gated live repository did not accept mutation")
        }

        let legacyService = try await controller.makeMutationService()
        guard case .committed = await legacyService.create(
            dateString: "2026-10-02",
            title: "service",
            body: "service"
        ) else {
            return XCTFail("The compatibility mutation service did not write")
        }
        let finalSnapshot = try await repository.snapshot()
        XCTAssertEqual(finalSnapshot.active.count, 2)
    }

    func testTrustedVerifierBindsReceiptWithoutCallerSuppliedDigest() async throws {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let accountDigest = String(repeating: "a", count: 64)
        let verifier = LegacyAuthorityReceiptAccountScopeVerifier(
            accountScopeDigest: accountDigest
        )
        let controller = try fixture.controller(verifier: verifier)
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)

        let receipt = try await controller.issueLegacyAuthorityReceipt()

        XCTAssertEqual(receipt.accountScopeDigest, accountDigest)
        XCTAssertEqual(
            try fixture.authorityLedger.load()?.legacyReceipt,
            receipt
        )
    }

    func testAccountChangeBetweenInspectionAndPersistFailsWithoutReceipt()
        async throws
    {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let verifier = LegacyAuthorityReceiptAccountScopeVerifier(
            accountScopeDigest: String(repeating: "b", count: 64)
        )
        await verifier.rotateAccountAfterNextCapture(
            to: String(repeating: "c", count: 64)
        )
        let controller = try fixture.controller(verifier: verifier)
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)

        do {
            _ = try await controller.issueLegacyAuthorityReceipt()
            XCTFail("An account change issued a stale legacy authority receipt")
        } catch {
            XCTAssertEqual(
                error as? JournalLegacyAuthorityAccountScopeError,
                .staleAccountScope
            )
        }
        XCTAssertNil(try fixture.authorityLedger.load())
    }

    func testAccountSessionGenerationChangeWithSameDigestFailsWithoutReceipt()
        async throws
    {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let verifier = LegacyAuthorityReceiptAccountScopeVerifier(
            accountScopeDigest: String(repeating: "d", count: 64)
        )
        await verifier.advanceSessionAfterNextCapture()
        let controller = try fixture.controller(verifier: verifier)
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)

        do {
            _ = try await controller.issueLegacyAuthorityReceipt()
            XCTFail("A stale account session issued a legacy authority receipt")
        } catch {
            XCTAssertEqual(
                error as? JournalLegacyAuthorityAccountScopeError,
                .staleAccountScope
            )
        }
        XCTAssertNil(try fixture.authorityLedger.load())
    }

    func testUnavailableTrustedVerifierFailsClosedWithoutReceipt() async throws {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let controller = try fixture.controller(
            verifier: UnavailableJournalLegacyAuthorityAccountScopeVerifier()
        )
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)

        do {
            _ = try await controller.issueLegacyAuthorityReceipt()
            XCTFail("An unavailable account verifier issued a receipt")
        } catch {
            XCTAssertEqual(
                error as? JournalLegacyAuthorityAccountScopeError,
                .unavailable
            )
        }
        XCTAssertNil(try fixture.authorityLedger.load())
    }

    func testRootMutationBetweenInspectionAndReceiptPersistFailsClosedAndFreshRetrySucceeds()
        async throws
    {
        let fixture = try LegacyAuthorityReceiptFixture()
        defer { fixture.remove() }
        let verifier = LegacyAuthorityReceiptAccountScopeVerifier(
            accountScopeDigest: String(repeating: "9", count: 64)
        )
        let controller = try fixture.controller(verifier: verifier)
        let activated = try await fixture.activate(controller)
        XCTAssertTrue(activated.isWritable)
        let repository = try await controller.makeMutationRepository()
        let mutations = JournalRepositoryMutationService(repository: repository)
        await verifier.runBeforeNextIssue {
            guard case .committed = await mutations.create(
                dateString: "2026-10-03",
                title: "receipt race",
                body: "committed after receipt inspection"
            ) else {
                throw LegacyAuthorityReceiptHookError.mutationDidNotCommit
            }
        }

        do {
            _ = try await controller.issueLegacyAuthorityReceipt()
            XCTFail("A root mutation issued stale legacy authority evidence")
        } catch {
            XCTAssertEqual(
                error as? JournalLegacyAuthorityReceiptError,
                .staleRootEvidence
            )
        }
        XCTAssertNil(try fixture.authorityLedger.load())

        let freshReceipt = try await controller.issueLegacyAuthorityReceipt()
        XCTAssertEqual(
            try fixture.authorityLedger.load()?.legacyReceipt,
            freshReceipt
        )
    }
}

private final class LegacyAuthorityReceiptFixture: @unchecked Sendable {
    let container: URL
    let root: URL
    let repositories: URL
    let rootID: JournalRootID
    let composition: JournalRepositoryComposition
    let context: JournalRepositoryWriterContext
    let authorityLedger: JournalManagedAuthorityHighWaterLedger

    private let deviceIdentityDigest = String(repeating: "e", count: 64)
    private let build = 100
    private let clock = LegacyAuthorityReceiptClock(
        date: Date(timeIntervalSince1970: 400)
    )

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalLegacyAuthorityReceipt-\(UUID().uuidString)",
            isDirectory: true
        )
        root = container.appendingPathComponent("journal", isDirectory: true)
        repositories = container.appendingPathComponent(
            "repositories",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: true
        )
        rootID = try JournalRootID.descriptorAnchored(at: root)
        let support = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        composition = try JournalRepositoryComposition(
            journalRootURL: root,
            supportLocation: support,
            requiredRootID: rootID,
            canonicalAccessCoordinator: nil
        )
        context = JournalRepositoryWriterContext(
            writerID: "legacy-authority-receipt-fixture",
            currentBuild: build,
            deviceIdentityDigest: deviceIdentityDigest,
            rootIdentityDigest: rootID.opaqueValue,
            clock: clock
        )
        authorityLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: LegacyAuthorityReceiptMirror(),
            keychainMirror: LegacyAuthorityReceiptMirror()
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }

    func controller(
        verifier: any JournalLegacyAuthorityAccountScopeVerifying
    ) throws -> JournalProductionAccessController {
        try JournalProductionAccessController(
            composition: composition,
            writerContext: context,
            backupProvider: LegacyAuthorityReceiptBackupProvider(),
            clock: clock,
            faultInjector: nil,
            legacyAuthorityAccountScopeVerifier: verifier,
            legacyAuthorityLedger: authorityLedger
        )
    }

    func activate(
        _ controller: JournalProductionAccessController
    ) async throws -> JournalProductionAccessSnapshot {
        let registration = try await controller.issueRegistrationTicket()
        _ = try await controller.registerDevice(registration)
        let approval = try await controller.issueApprovalTicket(
            JournalProductionApprovalRequest(
                requiredDeviceIdentityDigests: [deviceIdentityDigest],
                minimumCompatibleBuild: build
            )
        )
        return try await controller.activate(approval)
    }
}

private actor LegacyAuthorityReceiptAccountScopeVerifier:
    JournalLegacyAuthorityAccountScopeVerifying
{
    private enum PendingChange: Sendable {
        case account(String)
        case session
    }

    private let verifierID = UUID()
    private var accountScopeDigest: String
    private var sessionGeneration: UInt64 = 1
    private var pendingChange: PendingChange?
    private var beforeNextIssue: (@Sendable () async throws -> Void)?

    init(accountScopeDigest: String) {
        self.accountScopeDigest = accountScopeDigest
    }

    func rotateAccountAfterNextCapture(to digest: String) {
        pendingChange = .account(digest)
    }

    func advanceSessionAfterNextCapture() {
        pendingChange = .session
    }

    func runBeforeNextIssue(
        _ operation: @escaping @Sendable () async throws -> Void
    ) {
        beforeNextIssue = operation
    }

    func captureCurrentAccountScope() throws
        -> JournalLegacyAuthorityAccountScopeWitness
    {
        let captured = try currentWitness()
        switch pendingChange {
        case .account(let digest):
            accountScopeDigest = digest
            sessionGeneration += 1
        case .session:
            sessionGeneration += 1
        case nil:
            break
        }
        pendingChange = nil
        return captured
    }

    func revalidateAndIssue(
        _ captured: JournalLegacyAuthorityAccountScopeWitness,
        operation: @escaping @Sendable (
            JournalLegacyAuthorityAccountScopeWitness
        ) async throws -> JournalLegacyAuthorityReceipt
    ) async throws -> JournalLegacyAuthorityReceipt {
        let current = try currentWitness()
        guard current == captured else {
            throw JournalLegacyAuthorityAccountScopeError.staleAccountScope
        }
        let beforeIssue = beforeNextIssue
        beforeNextIssue = nil
        try await beforeIssue?()
        let revalidated = try currentWitness()
        guard revalidated == captured else {
            throw JournalLegacyAuthorityAccountScopeError.staleAccountScope
        }
        return try await operation(revalidated)
    }

    private func currentWitness() throws
        -> JournalLegacyAuthorityAccountScopeWitness
    {
        try JournalLegacyAuthorityAccountScopeWitness(
            opaqueDigest: accountScopeDigest,
            sessionGeneration: sessionGeneration,
            verifierID: verifierID
        )
    }
}

private enum LegacyAuthorityReceiptHookError: Error {
    case mutationDidNotCommit
}

private final class LegacyAuthorityReceiptMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var data: Data?

    func load() throws -> Data? {
        lock.withLock { data }
    }

    func persist(_ data: Data) throws {
        lock.withLock { self.data = data }
    }
}

private struct LegacyAuthorityReceiptBackupProvider:
    JournalProductionBackupReadinessProviding,
    Sendable
{
    func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness {
        .ready(
            JournalProductionBackupEvidence(
                backupID: UUID(),
                rootID: requirement.rootID,
                scanGeneration: requirement.scanGeneration,
                completedAt: Date(timeIntervalSince1970: 1)
            )
        )
    }
}

private struct LegacyAuthorityReceiptClock: JournalRepositoryClock, Sendable {
    var date: Date

    func now() -> Date { date }
}
