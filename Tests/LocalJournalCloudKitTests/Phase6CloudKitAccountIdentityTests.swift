import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitAccountIdentityTests: XCTestCase {
    func testKnownVectorUsesLengthPrefixedDomainContextIdentityAndHMACSHA256() async throws {
        let fixture = try makeProvider(
            identity: "_defaultOwner",
            secret: Data(repeating: 0x11, count: 32)
        )

        let session = try await fixture.provider.resolveSession(
            generation: SyncAccountGeneration(7),
            authorization: .developmentAudit(fixture.context)
        )

        XCTAssertEqual(
            session.accountScopeDigest,
            "a15d5e7ada8fda67c0e1c027a236a3e758b17bc2874e0f64082c4606f1650624"
        )
        XCTAssertEqual(session.generation, try SyncAccountGeneration(7))
        XCTAssertEqual(session.accountScopeDigest.count, 64)
        XCTAssertTrue(session.accountScopeDigest.allSatisfy {
            $0.isNumber || ("a"..."f").contains(String($0))
        })
    }

    func testEveryExactScopeFieldAndStableIdentityAreDomainSeparated() async throws {
        let baseline = try await resolveDigest(
            container: "iCloud.com.example.daypost",
            team: "TEAM123456",
            identity: "identity-a"
        )
        let differentContainer = try await resolveDigest(
            container: "iCloud.com.example.daypost.qa",
            team: "TEAM123456",
            identity: "identity-a"
        )
        let differentTeam = try await resolveDigest(
            container: "iCloud.com.example.daypost",
            team: "TEAM654321",
            identity: "identity-a"
        )
        let differentIdentity = try await resolveDigest(
            container: "iCloud.com.example.daypost",
            team: "TEAM123456",
            identity: "identity-b"
        )

        XCTAssertNotEqual(baseline, differentContainer)
        XCTAssertNotEqual(baseline, differentTeam)
        XCTAssertNotEqual(baseline, differentIdentity)
    }

    func testLengthPrefixesPreventAdjacentFieldAmbiguity() async throws {
        let first = try await resolveDigest(
            container: "ab",
            team: "c",
            identity: "identity"
        )
        let second = try await resolveDigest(
            container: "a",
            team: "bc",
            identity: "identity"
        )

        XCTAssertNotEqual(first, second)
    }

    func testUnauthorizedProbeCallsNeitherIdentitySourceNorSecretStore() async throws {
        let fixture = try makeProvider()

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .denied
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .probeNotAuthorized)
        }
        XCTAssertEqual(fixture.identitySource.callCount, 0)
        XCTAssertEqual(fixture.secretStore.callCount, 0)
    }

    func testMismatchedAuditScopeCallsNeitherIdentitySourceNorSecretStore() async throws {
        let fixture = try makeProvider()
        let otherContext = try CloudKitAccountScopeContext(
            containerIdentifier: "iCloud.com.example.other",
            teamIdentifier: "TEAM123456",
            environment: .development
        )

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .developmentAudit(otherContext)
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .auditScopeMismatch)
        }
        XCTAssertEqual(fixture.identitySource.callCount, 0)
        XCTAssertEqual(fixture.secretStore.callCount, 0)
    }

    func testDevelopmentOnlyAuditRejectsProductionBeforeAnyProbe() async throws {
        let context = try CloudKitAccountScopeContext(
            containerIdentifier: "iCloud.com.example.daypost",
            teamIdentifier: "TEAM123456",
            environment: .production
        )
        let source = AccountIdentitySourceProbe(identity: "identity")
        let store = AccountSecretStoreProbe(secret: Data(repeating: 0x22, count: 32))
        let provider = CloudKitAccountFingerprintProvider(
            context: context,
            identitySource: source,
            secretStore: store
        )

        await XCTAssertThrowsErrorAsync(
            try await provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .developmentAudit(context)
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitAccountIdentityError,
                .productionForbiddenInDevelopmentAudit
            )
        }
        XCTAssertEqual(source.callCount, 0)
        XCTAssertEqual(store.callCount, 0)
    }

    func testUnauthorizedLiveFactoryDoesNotConstructContainerOrReadKeychain() throws {
        let context = try developmentContext()
        let factory = AccountIdentitySourceFactoryProbe(
            source: AccountIdentitySourceProbe(identity: "identity")
        )
        let store = AccountSecretStoreProbe(
            secret: Data(repeating: 0x23, count: 32)
        )

        XCTAssertThrowsError(
            try CloudKitAccountFingerprintProvider.liveDevelopmentAudit(
                context: context,
                authorization: .denied,
                identitySourceFactory: factory,
                secretStore: store
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .probeNotAuthorized)
        }
        XCTAssertEqual(factory.callCount, 0)
        XCTAssertEqual(store.callCount, 0)
    }

    func testMissingOrWhitespaceScopeFieldsFailClosed() throws {
        for fields in [
            ("", "TEAM123456"),
            ("   ", "TEAM123456"),
            ("iCloud.com.example.daypost", ""),
            ("iCloud.com.example.daypost", "  "),
        ] {
            XCTAssertThrowsError(
                try CloudKitAccountScopeContext(
                    containerIdentifier: fields.0,
                    teamIdentifier: fields.1,
                    environment: .development
                )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitAccountIdentityError,
                    .invalidScopeConfiguration
                )
            }
        }
    }

    func testOversizedScopeFieldsFailBeforeAnyUInt32LengthConversion() throws {
        for fields in [
            (String(repeating: "c", count: 1_025), "TEAM123456"),
            ("iCloud.com.example.daypost", String(repeating: "t", count: 1_025)),
        ] {
            XCTAssertThrowsError(
                try CloudKitAccountScopeContext(
                    containerIdentifier: fields.0,
                    teamIdentifier: fields.1,
                    environment: .development
                )
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitAccountIdentityError,
                    .invalidScopeConfiguration
                )
            }
        }
    }

    func testMissingStableIdentityFailsClosedWithoutReadingSecret() async throws {
        let fixture = try makeProvider(identity: nil)

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .developmentAudit(fixture.context)
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .identityUnavailable)
        }
        XCTAssertEqual(fixture.identitySource.callCount, 1)
        XCTAssertEqual(fixture.secretStore.callCount, 0)
    }

    func testAccountStatusLikeAvailabilityCannotSubstituteForStableIdentity() async throws {
        let fixture = try makeProvider(identity: nil)

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(3),
                authorization: .developmentAudit(fixture.context)
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .identityUnavailable)
        }
    }

    func testStableIdentitySourceFailureIsSanitizedAndDoesNotReadSecret() async throws {
        let fixture = try makeProvider(identityError: SensitiveProbeError())

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .developmentAudit(fixture.context)
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .identityUnavailable)
            XCTAssertFalse(String(describing: error).contains("sensitive-identity"))
            XCTAssertFalse(String(reflecting: error).contains("sensitive-identity"))
        }
        XCTAssertEqual(fixture.secretStore.callCount, 0)
    }

    func testSecretMustBeExactly256Bits() async throws {
        for count in [0, 31, 33] {
            let fixture = try makeProvider(secret: Data(repeating: 0x44, count: count))

            await XCTAssertThrowsErrorAsync(
                try await fixture.provider.resolveSession(
                    generation: SyncAccountGeneration(1),
                    authorization: .developmentAudit(fixture.context)
                )
            ) { error in
                XCTAssertEqual(error as? CloudKitAccountIdentityError, .invalidSecretLength)
            }
        }
    }

    func testSecretStoreFailureIsSanitized() async throws {
        let fixture = try makeProvider(secretError: SensitiveProbeError())

        await XCTAssertThrowsErrorAsync(
            try await fixture.provider.resolveSession(
                generation: SyncAccountGeneration(1),
                authorization: .developmentAudit(fixture.context)
            )
        ) { error in
            XCTAssertEqual(error as? CloudKitAccountIdentityError, .secretUnavailable)
            XCTAssertFalse(String(describing: error).contains("sensitive-secret"))
            XCTAssertFalse(String(reflecting: error).contains("sensitive-secret"))
        }
    }

    func testIdentityAndSecretNeverAppearInDescriptionsDebugOrSessionEncoding() async throws {
        let identity = "very-sensitive-stable-user-record"
        let secret = Data("very-sensitive-secret-32-bytes!!".utf8)
        XCTAssertEqual(secret.count, 32)
        let fixture = try makeProvider(identity: identity, secret: secret)
        let session = try await fixture.provider.resolveSession(
            generation: SyncAccountGeneration(5),
            authorization: .developmentAudit(fixture.context)
        )
        let encoded = try JSONEncoder().encode(session)
        let output = [
            String(describing: try CloudKitStableAccountIdentity(recordName: identity)),
            String(reflecting: try CloudKitStableAccountIdentity(recordName: identity)),
            String(describing: fixture.context),
            String(reflecting: fixture.context),
            String(describing: CloudKitAccountProbeAuthorization.developmentAudit(fixture.context)),
            String(reflecting: CloudKitAccountProbeAuthorization.developmentAudit(fixture.context)),
            String(describing: fixture.provider),
            String(reflecting: fixture.provider),
            String(decoding: encoded, as: UTF8.self),
        ].joined(separator: "\n")

        XCTAssertFalse(output.contains(identity))
        XCTAssertFalse(output.contains(String(decoding: secret, as: UTF8.self)))
        XCTAssertFalse(output.contains(fixture.context.containerIdentifier))
        XCTAssertFalse(output.contains(fixture.context.teamIdentifier))
    }

    func testAccountFenceAndCallbackDescriptionsContainNoDigestOrCKRecordName() throws {
        let accountDigest = String(repeating: "a", count: 64)
        let componentDigest = String(repeating: "b", count: 64)
        let recordName = "forbidden-raw-ck-record-name"
        let generation = try SyncAccountGeneration(6)
        let session = try CloudKitAccountSessionFence(
            accountScopeDigest: accountDigest,
            generation: generation
        )
        let component = try SyncComponentID(
            kind: .eventEnvelope,
            logicalDigest: componentDigest
        )
        let binding = try SyncRecordBinding(
            component: component,
            opaqueRecordName: recordName,
            accountGeneration: generation
        )
        let lease = SyncAttemptLeaseToken(
            UUID(uuidString: "A6000000-0000-4000-8000-000000000001")!
        )
        let accepted = RemoteRecordResult(
            binding: binding,
            callbackAccountGeneration: generation,
            attempt: 1,
            leaseToken: lease,
            outcome: .success
        )
        let values: [Any] = [
            CloudKitAccountFenceError.invalidAccountScopeDigest,
            session,
            CloudKitAccountIdentityBindingState.bindingPrepared(session),
            CloudKitAccountIdentityBindingState.boundVerified(session),
            CloudKitAccountIdentityBindingState.detachedPreviouslyVerified(session),
            CloudKitAccountIdentityObservation.resolved(session),
            CloudKitAccountIdentityObservation.signedOut(
                nextGeneration: try SyncAccountGeneration(7)
            ),
            CloudKitAccountIdentityTransition.state(.boundVerified(session)),
            CloudKitAccountIdentityTransition.differentAccountRequiresSeparateScope(
                detachedPrior: .detachedPreviouslyVerified(session),
                candidate: try CloudKitAccountSessionFence(
                    accountScopeDigest: String(repeating: "c", count: 64),
                    generation: generation
                )
            ),
            CloudKitRecordCallbackDecision.accepted(accepted),
            CloudKitRecordCallbackDecision.rejectedRecordName(recordName),
            CloudKitRecordCallbackDecision.rejectedStaleGeneration(recordName),
            CloudKitRecordCallbackDecision.rejectedAccountScope(recordName),
            CloudKitRecordCallbackGate(currentSession: session),
        ]
        let output = values.flatMap {
            [String(describing: $0), String(reflecting: $0)]
        }.joined(separator: "\n")

        for forbidden in [
            accountDigest,
            componentDigest,
            recordName,
            lease.rawValue.uuidString,
        ] {
            XCTAssertFalse(output.contains(forbidden), "Leaked \(forbidden)")
        }
    }

    func testProviderRestartWithPersistentSecretReproducesFingerprint() async throws {
        let context = try developmentContext()
        let source = AccountIdentitySourceProbe(identity: "same-account")
        let persistentStore = AccountSecretStoreProbe(
            secret: Data(repeating: 0x66, count: 32)
        )
        let first = CloudKitAccountFingerprintProvider(
            context: context,
            identitySource: source,
            secretStore: persistentStore
        )
        let restarted = CloudKitAccountFingerprintProvider(
            context: context,
            identitySource: source,
            secretStore: persistentStore
        )

        let firstSession = try await first.resolveSession(
            generation: SyncAccountGeneration(1),
            authorization: .developmentAudit(context)
        )
        let restartedSession = try await restarted.resolveSession(
            generation: SyncAccountGeneration(2),
            authorization: .developmentAudit(context)
        )

        XCTAssertEqual(firstSession.accountScopeDigest, restartedSession.accountScopeDigest)
        XCTAssertNotEqual(firstSession.generation, restartedSession.generation)
    }

    func testSignOutDetachesPriorVerifiedScopeAndFencesOldGeneration() throws {
        let verified = try session(digestByte: "a", generation: 4)

        let transition = CloudKitAccountIdentityFenceMachine.transition(
            from: .boundVerified(verified),
            observation: .signedOut(nextGeneration: try SyncAccountGeneration(5))
        )

        let detached = try session(digestByte: "a", generation: 5)
        XCTAssertEqual(transition, .state(.detachedPreviouslyVerified(detached)))
        XCTAssertFalse(
            CloudKitAccountIdentityFenceMachine.acceptsAsyncResult(
                verified,
                in: .detachedPreviouslyVerified(detached)
            )
        )
    }

    func testTemporaryIdentityFailureKeepsPriorScopeDetachedAndBlocksRemoteResult() throws {
        let verified = try session(digestByte: "b", generation: 8)
        let detached = try session(digestByte: "b", generation: 9)

        let transition = CloudKitAccountIdentityFenceMachine.transition(
            from: .boundVerified(verified),
            observation: .temporarilyUnavailable(
                nextGeneration: try SyncAccountGeneration(9)
            )
        )

        XCTAssertEqual(transition, .state(.detachedPreviouslyVerified(detached)))
        XCTAssertFalse(
            CloudKitAccountIdentityFenceMachine.acceptsAsyncResult(
                verified,
                in: .detachedPreviouslyVerified(detached)
            )
        )
    }

    func testSameVerifiedAccountReconnectsAfterRestartWithNewGeneration() throws {
        let detached = try session(digestByte: "c", generation: 10)
        let resolved = try session(digestByte: "c", generation: 11)

        XCTAssertEqual(
            CloudKitAccountIdentityFenceMachine.transition(
                from: .detachedPreviouslyVerified(detached),
                observation: .resolved(resolved)
            ),
            .state(.boundVerified(resolved))
        )
        XCTAssertTrue(
            CloudKitAccountIdentityFenceMachine.acceptsAsyncResult(
                resolved,
                in: .boundVerified(resolved)
            )
        )
    }

    func testDifferentAccountDetachesPriorStoreAndRequiresSeparateScope() throws {
        let prior = try session(digestByte: "d", generation: 12)
        let different = try session(digestByte: "e", generation: 13)
        let detachedPrior = try session(digestByte: "d", generation: 13)

        XCTAssertEqual(
            CloudKitAccountIdentityFenceMachine.transition(
                from: .boundVerified(prior),
                observation: .resolved(different)
            ),
            .differentAccountRequiresSeparateScope(
                detachedPrior: .detachedPreviouslyVerified(detachedPrior),
                candidate: different
            )
        )
    }

    func testPreparedBindingCannotSilentlySwitchToDifferentAccount() throws {
        let prepared = try session(digestByte: "1", generation: 14)
        let different = try session(digestByte: "2", generation: 15)

        XCTAssertEqual(
            CloudKitAccountIdentityFenceMachine.transition(
                from: .bindingPrepared(prepared),
                observation: .resolved(different)
            ),
            .failClosed
        )
    }

    func testStaleResolutionCannotReconnectOrChangeAccount() throws {
        let current = try session(digestByte: "f", generation: 20)
        let staleSame = try session(digestByte: "f", generation: 19)
        let staleDifferent = try session(digestByte: "a", generation: 20)

        for resolved in [staleSame, staleDifferent] {
            XCTAssertEqual(
                CloudKitAccountIdentityFenceMachine.transition(
                    from: .detachedPreviouslyVerified(current),
                    observation: .resolved(resolved)
                ),
                .rejectedStaleGeneration
            )
        }
    }

    private func resolveDigest(
        container: String,
        team: String,
        identity: String
    ) async throws -> String {
        let fixture = try makeProvider(
            container: container,
            team: team,
            identity: identity
        )
        return try await fixture.provider.resolveSession(
            generation: SyncAccountGeneration(1),
            authorization: .developmentAudit(fixture.context)
        ).accountScopeDigest
    }

    private func makeProvider(
        container: String = "iCloud.com.example.daypost",
        team: String = "TEAM123456",
        identity: String? = "stable-user-record",
        identityError: Error? = nil,
        secret: Data = Data(repeating: 0x55, count: 32),
        secretError: Error? = nil
    ) throws -> AccountProviderFixture {
        let context = try CloudKitAccountScopeContext(
            containerIdentifier: container,
            teamIdentifier: team,
            environment: .development
        )
        let identitySource = AccountIdentitySourceProbe(
            identity: identity,
            error: identityError
        )
        let secretStore = AccountSecretStoreProbe(secret: secret, error: secretError)
        return AccountProviderFixture(
            context: context,
            identitySource: identitySource,
            secretStore: secretStore,
            provider: CloudKitAccountFingerprintProvider(
                context: context,
                identitySource: identitySource,
                secretStore: secretStore
            )
        )
    }

    private func developmentContext() throws -> CloudKitAccountScopeContext {
        try CloudKitAccountScopeContext(
            containerIdentifier: "iCloud.com.example.daypost",
            teamIdentifier: "TEAM123456",
            environment: .development
        )
    }

    private func session(
        digestByte: Character,
        generation: UInt64
    ) throws -> CloudKitAccountSessionFence {
        try CloudKitAccountSessionFence(
            accountScopeDigest: String(repeating: String(digestByte), count: 64),
            generation: SyncAccountGeneration(generation)
        )
    }
}

private struct AccountProviderFixture {
    let context: CloudKitAccountScopeContext
    let identitySource: AccountIdentitySourceProbe
    let secretStore: AccountSecretStoreProbe
    let provider: CloudKitAccountFingerprintProvider
}

private final class AccountIdentitySourceProbe: CloudKitStableAccountIdentitySource,
    @unchecked Sendable {
    private let lock = NSLock()
    private let identity: String?
    private let error: Error?
    private var calls = 0

    init(identity: String?, error: Error? = nil) {
        self.identity = identity
        self.error = error
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func stableAccountIdentity() async throws -> CloudKitStableAccountIdentity? {
        lock.withLock { calls += 1 }
        if let error {
            throw error
        }
        guard let identity else {
            return nil
        }
        return try CloudKitStableAccountIdentity(recordName: identity)
    }
}

private final class AccountSecretStoreProbe: CloudKitAccountSecretStore,
    @unchecked Sendable {
    private let lock = NSLock()
    private let secret: Data
    private let error: Error?
    private var calls = 0

    init(secret: Data, error: Error? = nil) {
        self.secret = secret
        self.error = error
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func loadOrCreateSecret() throws -> Data {
        lock.withLock { calls += 1 }
        if let error {
            throw error
        }
        return secret
    }
}

private final class AccountIdentitySourceFactoryProbe:
    CloudKitStableAccountIdentitySourceFactory, @unchecked Sendable {
    private let lock = NSLock()
    private let source: any CloudKitStableAccountIdentitySource
    private var calls = 0

    init(source: any CloudKitStableAccountIdentitySource) {
        self.source = source
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func makeIdentitySource(
        containerIdentifier: String
    ) throws -> any CloudKitStableAccountIdentitySource {
        lock.withLock { calls += 1 }
        return source
    }
}

private struct SensitiveProbeError: Error, CustomStringConvertible,
    CustomDebugStringConvertible {
    var description: String { "sensitive-identity sensitive-secret" }
    var debugDescription: String { description }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
