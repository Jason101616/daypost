import Darwin
import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationTaskOwnedFixtureRunAuthorityTests: XCTestCase {
    func testBareExistingAuthorityBaseFailsClosedAndIssuerCreatesFreshPrivateRoot()
        throws
    {
        let callerSelected = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournalCallerSelectedIssuer-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: callerSelected,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: callerSelected) }

        XCTAssertThrowsError(
            try JournalTaskOwnedFixtureRunFactory(
                authorityBaseURL: callerSelected
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .invalidAuthorityBase
            )
        }

        let issuer = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        defer { issuer.removeTaskOwnedIssuer() }
        XCTAssertNotEqual(issuer.taskOwnedIssuerRootURL, callerSelected)
        XCTAssertEqual(
            try permissionBits(at: issuer.taskOwnedIssuerRootURL),
            0o700
        )
        XCTAssertEqual(
            try ownerUID(at: issuer.taskOwnedIssuerRootURL),
            geteuid()
        )
        XCTAssertThrowsError(
            try JournalTaskOwnedFixtureRunFactory(
                authorityBaseURL: issuer.taskOwnedIssuerRootURL
            )
        )
        XCTAssertNoThrow(try issuer.allocateSyntheticRun())
    }

    func testAllocateCreatesFreshExactPrivateLayoutAndExternalRegistry() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(label: "layout")
        defer { fixture.remove() }
        let factory = try fixture.factory()

        let first = try factory.allocateSyntheticRun()
        let second = try factory.allocateSyntheticRun()

        XCTAssertNotEqual(first.layout.runID, second.layout.runID)
        XCTAssertNotEqual(first.layout.runRootURL, second.layout.runRootURL)
        XCTAssertNotEqual(
            first.layout.incidentRecoveryRootURL,
            second.layout.incidentRecoveryRootURL
        )
        XCTAssertEqual(
            first.layout.incidentRecoveryRootURL.deletingLastPathComponent(),
            second.layout.incidentRecoveryRootURL.deletingLastPathComponent()
        )
        XCTAssertFalse(
            first.layout.incidentRecoveryRootURL.path.hasPrefix(
                first.layout.runRootURL.path + "/"
            )
        )
        XCTAssertEqual(
            try permissionBits(at: first.layout.incidentRecoveryRootURL),
            0o700
        )
        XCTAssertEqual(
            Set(try childNames(at: first.layout.runRootURL)),
            Set(["control", "legacy", "managed", "recovery", "artifacts"])
        )
        for directory in first.layout.reservedDirectories {
            XCTAssertEqual(try permissionBits(at: directory), 0o700)
        }
        XCTAssertEqual(try permissionBits(at: first.layout.runRootURL), 0o700)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: first.layout.allocationReceiptURL.path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: first.layout.registryURL.path
            )
        )
        XCTAssertFalse(
            first.layout.registryURL.path.hasPrefix(
                first.layout.runRootURL.path + "/"
            )
        )
        XCTAssertEqual(
            first.layout.databaseURL,
            first.layout.managedRootURL.appendingPathComponent("journal.sqlite")
        )
        XCTAssertEqual(
            first.layout.repositoryLockURL,
            first.layout.recoveryRootURL.appendingPathComponent("repository.lock")
        )
        let runID = UUID()
        let lookalike = fixture.authorityBaseURL
            .appendingPathComponent("runs-v1", isDirectory: true)
            .appendingPathComponent(
                "run-\(runID.uuidString.lowercased())",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: lookalike,
            withIntermediateDirectories: false
        )

        XCTAssertThrowsError(try fixture.factory().reopen(runID: runID))
    }

    func testIncidentRecoveryEEXISTNeverDeletesUnownedDirectory() throws {
        let fixedRunID = UUID()
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer(runIDGenerator: { fixedRunID })
        defer { factory.removeTaskOwnedIssuer() }
        let unowned = factory.taskOwnedIssuerRootURL
            .appendingPathComponent("incident-recovery-v1", isDirectory: true)
            .appendingPathComponent(
                "run-\(fixedRunID.uuidString.lowercased())",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: unowned,
            withIntermediateDirectories: false
        )
        guard chmod(unowned.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let sentinel = unowned.appendingPathComponent("unowned.bin")
        let expected = Data("must-survive".utf8)
        try expected.write(to: sentinel)

        XCTAssertThrowsError(try factory.allocateSyntheticRun())
        XCTAssertEqual(try Data(contentsOf: sentinel), expected)
    }

    func testFailedAllocationLeavesTaskOwnedArtifactsForIssuerTeardown()
        throws
    {
        let fixedRunID = UUID()
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer(
                runIDGenerator: { fixedRunID },
                afterIncidentRecoveryRootCreatedForTesting: { _ in
                    throw CocoaError(.fileWriteUnknown)
                }
            )
        defer { factory.removeTaskOwnedIssuer() }
        let runName = "run-\(fixedRunID.uuidString.lowercased())"
        let runRoot = factory.taskOwnedIssuerRootURL
            .appendingPathComponent("runs-v1", isDirectory: true)
            .appendingPathComponent(runName, isDirectory: true)
        let incidentRoot = factory.taskOwnedIssuerRootURL
            .appendingPathComponent("incident-recovery-v1", isDirectory: true)
            .appendingPathComponent(runName, isDirectory: true)

        XCTAssertThrowsError(try factory.allocateSyntheticRun())
        XCTAssertTrue(FileManager.default.fileExists(atPath: runRoot.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: incidentRoot.path)
        )
    }

    func testRegistryEEXISTNeverDeletesUnownedFile() throws {
        let fixedRunID = UUID()
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer(runIDGenerator: { fixedRunID })
        defer { factory.removeTaskOwnedIssuer() }
        let registry = factory.taskOwnedIssuerRootURL
            .appendingPathComponent("registry-v1", isDirectory: true)
            .appendingPathComponent(
                "run-\(fixedRunID.uuidString.lowercased()).json"
            )
        let expected = Data("unowned-registry".utf8)
        try expected.write(to: registry, options: .withoutOverwriting)

        XCTAssertThrowsError(try factory.allocateSyntheticRun())
        XCTAssertEqual(try Data(contentsOf: registry), expected)
    }

    func testRunRootReplacementBeforeFailureIsNeverDeleted() throws {
        let fixedRunID = UUID()
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer(
                runIDGenerator: { fixedRunID },
                afterIncidentRecoveryRootCreatedForTesting: {
                    incidentRoot in
                    let authorityRoot = incidentRoot
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                    let runRoot = authorityRoot
                        .appendingPathComponent("runs-v1", isDirectory: true)
                        .appendingPathComponent(
                            "run-\(fixedRunID.uuidString.lowercased())",
                            isDirectory: true
                        )
                    let displaced = authorityRoot.appendingPathComponent(
                        "displaced-owned-run-\(fixedRunID.uuidString.lowercased())",
                        isDirectory: true
                    )
                    try FileManager.default.moveItem(
                        at: runRoot,
                        to: displaced
                    )
                    try FileManager.default.createDirectory(
                        at: runRoot,
                        withIntermediateDirectories: false
                    )
                    guard chmod(runRoot.path, 0o700) == 0 else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    try Data("replacement-run".utf8).write(
                        to: runRoot.appendingPathComponent("sentinel.bin")
                    )
                    throw CocoaError(.fileWriteUnknown)
                }
            )
        defer { factory.removeTaskOwnedIssuer() }
        let replacementSentinel = factory.taskOwnedIssuerRootURL
            .appendingPathComponent("runs-v1", isDirectory: true)
            .appendingPathComponent(
                "run-\(fixedRunID.uuidString.lowercased())",
                isDirectory: true
            )
            .appendingPathComponent("sentinel.bin")

        XCTAssertThrowsError(try factory.allocateSyntheticRun())
        XCTAssertEqual(
            try Data(contentsOf: replacementSentinel),
            Data("replacement-run".utf8)
        )
    }

    func testReopenUsesOnlyRunIDAndMintsNonCodableSingleUseToken() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(label: "restart")
        defer { fixture.remove() }
        let allocated = try fixture.factory().allocateSyntheticRun()

        let reopened = try fixture.factory().reopen(runID: allocated.layout.runID)
        XCTAssertEqual(reopened.layout, allocated.layout)
        assertNotEncodable(reopened)

        let verification = try reopened.consumeForPreflight()
        XCTAssertEqual(verification.layout, allocated.layout)
        XCTAssertNoThrow(try verification.revalidate())
        XCTAssertThrowsError(try reopened.consumeForPreflight())
        XCTAssertThrowsError(
            try fixture.factory().reopen(runID: allocated.layout.runID)
        ) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .runAlreadyConsumed
            )
        }
    }

    func testCanonicalSHARecomputationAndAuthenticityTagForgeryCannotAuthorize()
        throws
    {
        for authorityFile in ["receipt", "registry"] {
            let fixture = try TaskOwnedRunAuthorityFixture(
                label: "hmac-\(authorityFile)"
            )
            defer { fixture.remove() }
            let token = try fixture.factory().allocateSyntheticRun()
            let url = authorityFile == "receipt"
                ? token.layout.allocationReceiptURL
                : token.layout.registryURL
            try forgeCanonicalSHAWithoutIssuerSecret(
                at: url,
                domain: authorityFile == "receipt"
                    ? "LocalJournal.TaskOwnedFixture.Allocation.v3\0"
                    : "LocalJournal.TaskOwnedFixture.Registry.v3\0"
            )

            XCTAssertThrowsError(
                try fixture.factory().reopen(runID: token.layout.runID)
            )
        }

        let tagFixture = try TaskOwnedRunAuthorityFixture(
            label: "hmac-tag"
        )
        defer { tagFixture.remove() }
        let tagToken = try tagFixture.factory().allocateSyntheticRun()
        try replaceJSONField(
            at: tagToken.layout.registryURL,
            key: "authenticityTag",
            value: String(repeating: "0", count: 64)
        )
        XCTAssertThrowsError(
            try tagFixture.factory().reopen(runID: tagToken.layout.runID)
        )
    }

    func testRegistryBindsIssuerUIDModeAndParentIdentityContinuously() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(
            label: "registry-owner-binding"
        )
        defer { fixture.remove() }
        let token = try fixture.factory().allocateSyntheticRun()
        let object = try jsonObject(at: token.layout.registryURL)

        XCTAssertEqual(object["issuerOwnerUID"] as? NSNumber, NSNumber(value: geteuid()))
        XCTAssertEqual(object["issuerMode"] as? NSNumber, NSNumber(value: 0o700))
        XCTAssertNotNil(object["issuerParentIdentity"])
        XCTAssertNotNil(object["registryRootIdentity"])
        XCTAssertNotNil(object["incidentRecoveryBaseIdentity"])
        XCTAssertNotNil(object["incidentRecoveryRootIdentity"])

        XCTAssertEqual(
            chmod(fixture.authorityBaseURL.path, 0o750),
            0
        )
        XCTAssertThrowsError(
            try fixture.factory().reopen(runID: token.layout.runID)
        )
    }

    func testConsumePersistsOneTerminalGenerationAcrossPreviouslyReopenedTokens()
        throws
    {
        let fixture = try TaskOwnedRunAuthorityFixture(
            label: "durable-terminal"
        )
        defer { fixture.remove() }
        let factory = try fixture.factory()
        let first = try factory.allocateSyntheticRun()
        let competing = try factory.reopen(runID: first.layout.runID)

        let verification = try first.consumeForPreflight()
        XCTAssertNoThrow(try verification.revalidate())
        XCTAssertThrowsError(try competing.consumeForPreflight()) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .runAlreadyConsumed
            )
        }
        XCTAssertThrowsError(try factory.reopen(runID: first.layout.runID)) {
            error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .runAlreadyConsumed
            )
        }
        let registry = try jsonObject(at: first.layout.registryURL)
        XCTAssertEqual(registry["lifecycleState"] as? String, "consumed")
        XCTAssertEqual(registry["registryGeneration"] as? NSNumber, 2)
    }

    func testValidActiveRegistryReplayCannotReopenOrConsumeAgainInRetainedIssuer()
        throws
    {
        let fixture = try TaskOwnedRunAuthorityFixture(
            label: "valid-active-replay"
        )
        defer { fixture.remove() }
        let factory = try fixture.factory()
        let first = try factory.allocateSyntheticRun()
        let competing = try factory.reopen(runID: first.layout.runID)
        let validActiveRegistryBytes = try Data(
            contentsOf: first.layout.registryURL
        )

        _ = try first.consumeForPreflight()
        try validActiveRegistryBytes.write(
            to: first.layout.registryURL,
            options: []
        )
        XCTAssertEqual(
            try Data(contentsOf: first.layout.registryURL),
            validActiveRegistryBytes
        )

        XCTAssertThrowsError(
            try factory.reopen(runID: first.layout.runID)
        ) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .runAlreadyConsumed
            )
        }
        XCTAssertThrowsError(try competing.consumeForPreflight()) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .runAlreadyConsumed
            )
        }
    }

    func testFailedPreconsumeValidationLeavesGenerationRetryable() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(
            label: "retry-before-consume"
        )
        defer { fixture.remove() }
        let token = try fixture.factory().allocateSyntheticRun()
        let target = token.layout.legacyRootURL
        let displaced = token.layout.runRootURL.appendingPathComponent(
            ".displaced-legacy",
            isDirectory: true
        )
        try FileManager.default.moveItem(at: target, to: displaced)
        try FileManager.default.createDirectory(
            at: target,
            withIntermediateDirectories: false
        )

        XCTAssertThrowsError(try token.consumeForPreflight())
        let active = try jsonObject(at: token.layout.registryURL)
        XCTAssertEqual(active["lifecycleState"] as? String, "active")
        XCTAssertEqual(active["registryGeneration"] as? NSNumber, 1)

        try FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: displaced, to: target)
        let verification = try token.consumeForPreflight()
        XCTAssertNoThrow(try verification.revalidate())
    }

    func testCopiedMarkerOrWholeRunCannotAuthorizeDifferentIdentity() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(label: "copied-marker")
        defer { fixture.remove() }
        let factory = try fixture.factory()
        let donor = try factory.allocateSyntheticRun()
        let recipient = try factory.allocateSyntheticRun()
        let donorBytes = try Data(contentsOf: donor.layout.allocationReceiptURL)

        try FileManager.default.removeItem(
            at: recipient.layout.allocationReceiptURL
        )
        try donorBytes.write(to: recipient.layout.allocationReceiptURL)

        XCTAssertThrowsError(
            try fixture.factory().reopen(runID: recipient.layout.runID)
        )

        let wholeRunFixture = try TaskOwnedRunAuthorityFixture(
            label: "copied-run"
        )
        defer { wholeRunFixture.remove() }
        let allocated = try wholeRunFixture.factory().allocateSyntheticRun()
        let replacement = wholeRunFixture.authorityBaseURL.appendingPathComponent(
            "replacement-run",
            isDirectory: true
        )
        try FileManager.default.copyItem(
            at: allocated.layout.runRootURL,
            to: replacement
        )
        try FileManager.default.removeItem(at: allocated.layout.runRootURL)
        try FileManager.default.moveItem(
            at: replacement,
            to: allocated.layout.runRootURL
        )

        XCTAssertThrowsError(
            try wholeRunFixture.factory().reopen(
                runID: allocated.layout.runID
            )
        )
    }

    func testReplacingAnyReservedDirectoryFailsRetainedIdentityValidation()
        throws
    {
        for component in ["control", "legacy", "managed", "recovery", "artifacts"] {
            let fixture = try TaskOwnedRunAuthorityFixture(
                label: "swap-\(component)"
            )
            defer { fixture.remove() }
            let token = try fixture.factory().allocateSyntheticRun()
            let verification = try token.consumeForPreflight()
            let target = token.layout.runRootURL.appendingPathComponent(
                component,
                isDirectory: true
            )
            let displaced = token.layout.runRootURL.appendingPathComponent(
                ".displaced-\(component)",
                isDirectory: true
            )
            try FileManager.default.moveItem(at: target, to: displaced)
            try FileManager.default.createDirectory(
                at: target,
                withIntermediateDirectories: false
            )

            XCTAssertThrowsError(try verification.revalidate())
            XCTAssertThrowsError(
                try fixture.factory().reopen(runID: token.layout.runID)
            )
        }
    }

    func testMissingCorruptOrRolledBackRegistryFailsClosed() throws {
        enum Damage {
            case missing
            case corrupt
            case rollback
        }

        for damage in [Damage.missing, .corrupt, .rollback] {
            let fixture = try TaskOwnedRunAuthorityFixture(
                label: "registry-\(String(describing: damage))"
            )
            defer { fixture.remove() }
            let token = try fixture.factory().allocateSyntheticRun()
            switch damage {
            case .missing:
                try FileManager.default.removeItem(at: token.layout.registryURL)
            case .corrupt:
                try Data("not-json".utf8).write(to: token.layout.registryURL)
            case .rollback:
                let bytes = try Data(contentsOf: token.layout.registryURL)
                let object = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: bytes)
                        as? [String: Any]
                )
                var rolledBack = object
                rolledBack["registryGeneration"] = 0
                let changed = try JSONSerialization.data(
                    withJSONObject: rolledBack,
                    options: [.sortedKeys]
                )
                try changed.write(to: token.layout.registryURL)
            }

            XCTAssertThrowsError(
                try fixture.factory().reopen(runID: token.layout.runID)
            )
        }
    }

    func testReceiptAndRegistrySymlinkOrHardLinkFailClosed() throws {
        enum AuthorityFile {
            case receipt
            case registry
        }
        enum LinkKind {
            case symbolic
            case hard
        }

        for authorityFile in [AuthorityFile.receipt, .registry] {
            for linkKind in [LinkKind.symbolic, .hard] {
                let fixture = try TaskOwnedRunAuthorityFixture(
                    label: """
                    link-\(String(describing: authorityFile))-\
                    \(String(describing: linkKind))
                    """
                )
                defer { fixture.remove() }
                let token = try fixture.factory().allocateSyntheticRun()
                let marker = authorityFile == .receipt
                    ? token.layout.allocationReceiptURL
                    : token.layout.registryURL
                let target = fixture.authorityBaseURL.appendingPathComponent(
                    "authority-file-target"
                )
                try FileManager.default.copyItem(at: marker, to: target)
                try FileManager.default.removeItem(at: marker)
                switch linkKind {
                case .symbolic:
                    try FileManager.default.createSymbolicLink(
                        at: marker,
                        withDestinationURL: target
                    )
                case .hard:
                    try FileManager.default.linkItem(at: target, to: marker)
                }

                XCTAssertThrowsError(
                    try fixture.factory().reopen(
                        runID: token.layout.runID
                    )
                )
            }
        }
    }

    func testAuthorityBaseReplacementFailsClosed() throws {
        let fixture = try TaskOwnedRunAuthorityFixture(label: "base-swap")
        defer { fixture.remove() }
        let factory = try fixture.factory()
        let token = try factory.allocateSyntheticRun()
        let displaced = fixture.containerURL.appendingPathComponent(
            "displaced-authority",
            isDirectory: true
        )
        try FileManager.default.moveItem(
            at: fixture.authorityBaseURL,
            to: displaced
        )
        try FileManager.default.createDirectory(
            at: fixture.authorityBaseURL,
            withIntermediateDirectories: false
        )

        XCTAssertThrowsError(try factory.reopen(runID: token.layout.runID))
    }
}

private final class TaskOwnedRunAuthorityFixture {
    let containerURL: URL
    let authorityBaseURL: URL
    private let retainedFactory: JournalTaskOwnedFixtureRunFactory

    init(label: String) throws {
        _ = label
        retainedFactory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        authorityBaseURL = retainedFactory.taskOwnedIssuerRootURL
        containerURL = authorityBaseURL.deletingLastPathComponent()
    }

    func factory() throws -> JournalTaskOwnedFixtureRunFactory {
        retainedFactory
    }

    func remove() {
        retainedFactory.removeTaskOwnedIssuer()
    }
}

private func jsonObject(at url: URL) throws -> [String: Any] {
    try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: url))
            as? [String: Any]
    )
}

private func replaceJSONField(
    at url: URL,
    key: String,
    value: Any
) throws {
    var object = try jsonObject(at: url)
    object[key] = value
    try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys]
    ).write(to: url)
}

private func forgeCanonicalSHAWithoutIssuerSecret(
    at url: URL,
    domain: String
) throws {
    var object = try jsonObject(at: url)
    if object["registryGeneration"] != nil {
        object["registryGeneration"] = 99
    } else {
        object["layoutVersion"] = 99
    }
    let retainedAuthenticityTag = object["authenticityTag"]
    object.removeValue(forKey: "selfDigest")
    object.removeValue(forKey: "authenticityTag")
    var bytes = Data(domain.utf8)
    bytes.append(
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
    )
    object["selfDigest"] = SHA256.hash(data: bytes).map {
        String(format: "%02x", $0)
    }.joined()
    object["authenticityTag"] = retainedAuthenticityTag
    try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys]
    ).write(to: url)
}

private func childNames(at url: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: nil
    ).map(\.lastPathComponent)
}

private func permissionBits(at url: URL) throws -> mode_t {
    var information = stat()
    let result = url.path.withCString { Darwin.lstat($0, &information) }
    guard result == 0 else {
        throw CocoaError(.fileReadUnknown)
    }
    return information.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
}

private func ownerUID(at url: URL) throws -> uid_t {
    var information = stat()
    let result = url.path.withCString { Darwin.lstat($0, &information) }
    guard result == 0 else {
        throw CocoaError(.fileReadUnknown)
    }
    return information.st_uid
}

private func assertNotEncodable(
    _ value: Any,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertFalse(value is any Encodable, file: file, line: line)
}
