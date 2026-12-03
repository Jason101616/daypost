import CryptoKit
import Foundation
import LocalJournalCore

import LocalJournalCloudKit
public enum CloudKitDevelopmentAuditFixedLaneVerifierError: Error, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible
{
    case invalidScope
    case accountWitnessRejected
    case backendFailure
    case partialInventory
    case duplicateEvidence
    case foreignEvidence
    case namespaceMissing
    case namespaceMismatch
    case dedicatedZoneNotEmpty
    case fixtureCollision
    case accountGenerationDrift
    case baselineChanged
    case namespaceChanged
    case staleWitness
    case expectedMaterialMismatch

    public var description: String {
        let category: String
        switch self {
        case .invalidScope: category = "invalid-scope"
        case .accountWitnessRejected: category = "account-witness-rejected"
        case .backendFailure: category = "backend-failure"
        case .partialInventory: category = "partial-inventory"
        case .duplicateEvidence: category = "duplicate-evidence"
        case .foreignEvidence: category = "foreign-evidence"
        case .namespaceMissing: category = "namespace-missing"
        case .namespaceMismatch: category = "namespace-mismatch"
        case .dedicatedZoneNotEmpty: category = "dedicated-zone-not-empty"
        case .fixtureCollision: category = "fixture-collision"
        case .accountGenerationDrift:
            category = "account-generation-drift"
        case .baselineChanged: category = "baseline-changed"
        case .namespaceChanged: category = "namespace-changed"
        case .staleWitness: category = "stale-witness"
        case .expectedMaterialMismatch:
            category = "expected-material-mismatch"
        }
        return "CloudKitDevelopmentAuditFixedLaneVerifierError(\(category))"
    }

    public var debugDescription: String { description }
}

/// Explicit fixed-lane policy. Phase 6 permits witness issuance only for the
/// dedicated-empty QA topology with one exact, server-observed LJNamespaceV1.
public enum CloudKitDevelopmentAuditFixedLanePolicy: String, Codable, Equatable,
    Sendable
{
    /// The dedicated QA zone contains only LJNamespaceV1 before this run.
    case dedicatedEmptyQA
    /// Retained for decoding compatibility and rejected by request validation.
    case preservePreexistingManagedQA
}

/// Content-free, verifier-owned metadata for one exact run record. Keeping
/// this DTO in the verifier boundary avoids depending on command orchestration
/// or mutation transport.
public struct CloudKitDevelopmentAuditFixedLaneFixture: Equatable, Comparable,
    Sendable
{
    public let recordName: String
    public let recordType: String
    public let syntheticOwnerMarker: String

    public init(
        recordName: String,
        recordType: String,
        syntheticOwnerMarker: String
    ) {
        self.recordName = recordName
        self.recordType = recordType
        self.syntheticOwnerMarker = syntheticOwnerMarker
    }

    public static func < (
        lhs: CloudKitDevelopmentAuditFixedLaneFixture,
        rhs: CloudKitDevelopmentAuditFixedLaneFixture
    ) -> Bool {
        if lhs.recordName != rhs.recordName {
            return lhs.recordName < rhs.recordName
        }
        if lhs.recordType != rhs.recordType {
            return lhs.recordType < rhs.recordType
        }
        return lhs.syntheticOwnerMarker < rhs.syntheticOwnerMarker
    }
}

public struct CloudKitDevelopmentAuditFixedLaneZoneInventoryItem: Equatable,
    Sendable
{
    public let zoneName: String
    public let ownerName: String

    public init(zoneName: String, ownerName: String) {
        self.zoneName = zoneName
        self.ownerName = ownerName
    }
}

public struct CloudKitDevelopmentAuditFixedLaneRecordInventoryItem: Equatable,
    Sendable
{
    public let zoneName: String
    public let ownerName: String
    public let recordName: String
    public let recordType: String
    public let changeTag: String
    public let taskOwnershipMarker: String?

    public init(
        zoneName: String,
        ownerName: String,
        recordName: String,
        recordType: String,
        changeTag: String,
        taskOwnershipMarker: String?
    ) {
        self.zoneName = zoneName
        self.ownerName = ownerName
        self.recordName = recordName
        self.recordType = recordType
        self.changeTag = changeTag
        self.taskOwnershipMarker = taskOwnershipMarker
    }
}

/// `isComplete` is independent of `nextCursor` so a backend cannot silently
/// turn an interrupted page into an apparent terminal page.
public struct CloudKitDevelopmentAuditFixedLaneZoneInventoryPage: Equatable,
    Sendable
{
    public let items: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem]
    public let accountGeneration: String
    public let nextCursor: String?
    public let isComplete: Bool

    public init(
        items: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem],
        accountGeneration: String,
        nextCursor: String?,
        isComplete: Bool
    ) {
        self.items = items
        self.accountGeneration = accountGeneration
        self.nextCursor = nextCursor
        self.isComplete = isComplete
    }
}

public struct CloudKitDevelopmentAuditFixedLaneRecordInventoryPage: Equatable,
    Sendable
{
    public let items: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]
    public let accountGeneration: String
    public let nextCursor: String?
    public let isComplete: Bool

    public init(
        items: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem],
        accountGeneration: String,
        nextCursor: String?,
        isComplete: Bool
    ) {
        self.items = items
        self.accountGeneration = accountGeneration
        self.nextCursor = nextCursor
        self.isComplete = isComplete
    }
}

/// Independent exact-ID observation. Inventory presence alone never proves the
/// immutable namespace survived.
public enum CloudKitDevelopmentAuditFixedLaneNamespaceObservation: Equatable,
    Sendable
{
    case absent(
        zoneName: String,
        ownerName: String,
        accountGeneration: String
    )
    case present(
        CloudKitDevelopmentAuditFixedLaneRecordInventoryItem,
        accountGeneration: String
    )
}

/// Read-only, injected boundary. It contains no save/delete, container factory,
/// broad cleanup, or whole-zone mutation method.
public protocol CloudKitDevelopmentAuditFixedLaneReadOnlyBackend: Sendable {
    func fetchCustomZoneInventoryPage(
        after cursor: String?
    ) async throws -> CloudKitDevelopmentAuditFixedLaneZoneInventoryPage

    func fetchRecordInventoryPage(
        inZone zoneName: String,
        after cursor: String?
    ) async throws -> CloudKitDevelopmentAuditFixedLaneRecordInventoryPage

    func fetchExactNamespaceRecord(
        named recordName: String,
        inZone zoneName: String
    ) async throws -> CloudKitDevelopmentAuditFixedLaneNamespaceObservation
}

struct CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint:
    Equatable, Sendable
{
    let kind: SyncComponentKind
    let opaqueRecordName: String
    let logicalDigest: String
    let payloadSHA256: String

    init(material: CloudKitRecordMaterial) {
        kind = material.component.kind
        opaqueRecordName = material.opaqueRecordName
        logicalDigest = material.component.logicalDigest
        payloadSHA256 = SHA256.hash(data: material.payload)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public struct CloudKitDevelopmentAuditFixedLaneRequest: Sendable {
    public let authorization: CloudKitDevelopmentAuditAuthorization
    public let platform: CloudKitDevelopmentAuditPlatform
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let fixtureManifestDigest: String
    public let fixtures: [CloudKitDevelopmentAuditFixedLaneFixture]
    public let policy: CloudKitDevelopmentAuditFixedLanePolicy
    let expectedFixtureFingerprint:
        CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint

    public init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        platform: CloudKitDevelopmentAuditPlatform,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        fixtureManifestDigest: String,
        fixtures: [CloudKitDevelopmentAuditFixedLaneFixture],
        policy: CloudKitDevelopmentAuditFixedLanePolicy,
        expectedFixtureMaterial: CloudKitRecordMaterial
    ) {
        self.authorization = authorization
        self.platform = platform
        self.environment = environment
        self.databaseScope = databaseScope
        self.fixtureManifestDigest = fixtureManifestDigest
        self.fixtures = fixtures
        self.policy = policy
        expectedFixtureFingerprint = .init(material: expectedFixtureMaterial)
    }

    init(
        authorization: CloudKitDevelopmentAuditAuthorization,
        platform: CloudKitDevelopmentAuditPlatform,
        environment: CloudKitAuditEnvironment,
        databaseScope: CloudKitAuditDatabaseScope,
        fixtureManifestDigest: String,
        fixtures: [CloudKitDevelopmentAuditFixedLaneFixture],
        policy: CloudKitDevelopmentAuditFixedLanePolicy,
        expectedFixtureFingerprint:
            CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint
    ) {
        self.authorization = authorization
        self.platform = platform
        self.environment = environment
        self.databaseScope = databaseScope
        self.fixtureManifestDigest = fixtureManifestDigest
        self.fixtures = fixtures
        self.policy = policy
        self.expectedFixtureFingerprint = expectedFixtureFingerprint
    }
}

/// Opaque, non-Codable capability. The exact verifier used at issuance is
/// retained privately so finalization must re-probe the same identity source
/// and approved configuration rather than accepting a substituted verifier.
public final class CloudKitDevelopmentAuditFixedLaneWitness: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    fileprivate let token: UUID
    fileprivate let retainedAccountWitnessVerifier:
        CloudKitDevelopmentAuditAccountWitnessVerifier

    fileprivate init(
        token: UUID,
        retainedAccountWitnessVerifier:
            CloudKitDevelopmentAuditAccountWitnessVerifier
    ) {
        self.token = token
        self.retainedAccountWitnessVerifier = retainedAccountWitnessVerifier
    }

    public var description: String {
        "CloudKitDevelopmentAuditFixedLaneWitness(verified)"
    }

    public var debugDescription: String { description }
}

/// Read-only proof of one final, exact Development fixed-lane observation.
///
/// This value is intentionally non-Codable and has no public initializer. It
/// binds the exact account/scope and dedicated-empty namespace metadata. Its
/// fixtureManifestDigest and expected-fixture fingerprint are caller/request-
/// frozen inputs, not server-verified evidence. The fake inventory does not
/// observe or prove actual canonical namespace content.
/// This value grants no save, delete, cleanup, command, or factory capability.
public struct CloudKitDevelopmentAuditFixedLaneCanonicalScopeProof: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let containerIdentifier: String
    public let environment: CloudKitAuditEnvironment
    public let databaseScope: CloudKitAuditDatabaseScope
    public let accountAlias: String
    public let teamIdentifier: String
    public let deviceIdentifier: String
    public let platform: CloudKitDevelopmentAuditPlatform
    public let runID: UUID
    public let zoneName: String
    public let taskOwnershipMarker: String
    public let fixtureManifestDigest: String
    public let policy: CloudKitDevelopmentAuditFixedLanePolicy
    public let accountGeneration: String
    public let zoneOwnerName: String
    public let namespaceRecordName: String
    public let namespaceRecordType: String
    public let namespaceChangeTag: String
    public let expectedFixtureKind: SyncComponentKind
    public let expectedFixtureOpaqueRecordName: String
    public let expectedFixtureLogicalDigest: String
    public let expectedFixturePayloadSHA256: String

    fileprivate init(
        request: CloudKitDevelopmentAuditFixedLaneRequest,
        accountGeneration: String,
        namespace: CloudKitDevelopmentAuditFixedLaneRecordInventoryItem,
        expectedFixtureFingerprint:
            CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint
    ) {
        let authorization = request.authorization
        containerIdentifier = authorization.containerIdentifier
        environment = request.environment
        databaseScope = request.databaseScope
        accountAlias = authorization.accountAlias
        teamIdentifier = authorization.teamIdentifier
        deviceIdentifier = authorization.deviceIdentifier
        platform = request.platform
        runID = authorization.runID
        zoneName = authorization.zoneName
        taskOwnershipMarker = authorization.taskOwnershipMarker
        fixtureManifestDigest = request.fixtureManifestDigest
        policy = request.policy
        self.accountGeneration = accountGeneration
        zoneOwnerName = namespace.ownerName
        namespaceRecordName = namespace.recordName
        namespaceRecordType = namespace.recordType
        namespaceChangeTag = namespace.changeTag
        expectedFixtureKind = expectedFixtureFingerprint.kind
        expectedFixtureOpaqueRecordName =
            expectedFixtureFingerprint.opaqueRecordName
        expectedFixtureLogicalDigest =
            expectedFixtureFingerprint.logicalDigest
        expectedFixturePayloadSHA256 =
            expectedFixtureFingerprint.payloadSHA256
    }

    public var description: String {
        "CloudKitDevelopmentAuditFixedLaneCanonicalScopeProof(verified)"
    }

    public var debugDescription: String { description }
}

/// Local fake-compatible verifier for the Phase 6 fixed lane. Each revalidation
/// consumes its input generation before making any async call. A failed or
/// cancelled revalidation therefore cannot leave the old capability reusable.
public actor CloudKitDevelopmentAuditFixedLaneVerifier {
    public static let currentUserOwnerName = "__defaultOwner__"

    private static let maximumPageCount = 1_024
    private static let maximumIdentityByteCount = 512
    private static let namespaceName =
        CloudKitDevelopmentAuditZoneCoordinator.fixedNamespaceRecordName
    private static let fixedZoneName =
        CloudKitDevelopmentAuditZoneCoordinator.fixedManagedZoneName

    private let backend: any CloudKitDevelopmentAuditFixedLaneReadOnlyBackend
    private var states: [UUID: WitnessState] = [:]

    public init(
        backend: any CloudKitDevelopmentAuditFixedLaneReadOnlyBackend
    ) {
        self.backend = backend
    }

    public func issueWitness(
        request: CloudKitDevelopmentAuditFixedLaneRequest,
        accountWitnessVerifier: CloudKitDevelopmentAuditAccountWitnessVerifier
    ) async throws -> CloudKitDevelopmentAuditFixedLaneWitness {
        let normalizedFixtures = try Self.validate(request)

        do {
            _ = try await accountWitnessVerifier.issueWitness(
                authorization: request.authorization,
                platform: request.platform
            )
        } catch {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountWitnessRejected
        }

        let snapshot = try await observe(
            request: request,
            fixtures: normalizedFixtures,
            allowsRunOverlay: false
        )
        let token = UUID()
        states[token] = WitnessState(
            request: request,
            fixtures: normalizedFixtures,
            expectedFixtureFingerprint:
                request.expectedFixtureFingerprint,
            accountGeneration: snapshot.accountGeneration,
            zoneInventoryDigest: snapshot.zoneInventoryDigest,
            baselineDigest: snapshot.baselineDigest,
            namespaceFingerprint: snapshot.namespaceFingerprint
        )
        return CloudKitDevelopmentAuditFixedLaneWitness(
            token: token,
            retainedAccountWitnessVerifier: accountWitnessVerifier
        )
    }

    /// Consumes `witness` first, then performs a fresh complete observation.
    /// Exact current-run records are the only overlay removed before comparing
    /// the frozen baseline.
    public func revalidate(
        _ witness: CloudKitDevelopmentAuditFixedLaneWitness
    ) async throws -> CloudKitDevelopmentAuditFixedLaneWitness {
        guard let prior = states.removeValue(forKey: witness.token) else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.staleWitness
        }

        let current = try await observe(
            request: prior.request,
            fixtures: prior.fixtures,
            allowsRunOverlay: true
        )
        guard current.accountGeneration == prior.accountGeneration else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        guard current.zoneInventoryDigest == prior.zoneInventoryDigest else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.baselineChanged
        }
        guard current.namespaceFingerprint == prior.namespaceFingerprint else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.namespaceChanged
        }
        guard current.baselineDigest == prior.baselineDigest else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.baselineChanged
        }

        let successorToken = UUID()
        states[successorToken] = prior
        return CloudKitDevelopmentAuditFixedLaneWitness(
            token: successorToken,
            retainedAccountWitnessVerifier:
                witness.retainedAccountWitnessVerifier
        )
    }

    /// Permanently consumes `witness` before the first validation or await,
    /// re-probes through the exact verifier retained at issuance, then performs
    /// a complete final read-only dedicated-empty observation whose last
    /// backend hop is the exact LJNamespaceV1 fetch.
    public func finalizeReadOnlyCanonicalScope(
        _ witness: CloudKitDevelopmentAuditFixedLaneWitness,
        expectedFixtureMaterial: CloudKitRecordMaterial
    ) async throws
        -> CloudKitDevelopmentAuditFixedLaneCanonicalScopeProof
    {
        guard let prior = states.removeValue(forKey: witness.token) else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.staleWitness
        }

        do {
            _ = try await witness.retainedAccountWitnessVerifier.issueWitness(
                authorization: prior.request.authorization,
                platform: prior.request.platform
            )
        } catch {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountWitnessRejected
        }

        let finalFingerprint =
            CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint(
                material: expectedFixtureMaterial
            )
        guard finalFingerprint == prior.expectedFixtureFingerprint else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .expectedMaterialMismatch
        }
        let current = try await observe(
            request: prior.request,
            fixtures: prior.fixtures,
            allowsRunOverlay: false
        )
        guard current.accountGeneration == prior.accountGeneration else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        guard current.zoneInventoryDigest == prior.zoneInventoryDigest else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.baselineChanged
        }
        guard current.namespaceFingerprint == prior.namespaceFingerprint else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.namespaceChanged
        }
        guard current.baselineDigest == prior.baselineDigest else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.baselineChanged
        }
        return CloudKitDevelopmentAuditFixedLaneCanonicalScopeProof(
            request: prior.request,
            accountGeneration: current.accountGeneration,
            namespace: current.namespace,
            expectedFixtureFingerprint: prior.expectedFixtureFingerprint
        )
    }

    private func observe(
        request: CloudKitDevelopmentAuditFixedLaneRequest,
        fixtures: [CloudKitDevelopmentAuditFixedLaneFixture],
        allowsRunOverlay: Bool
    ) async throws -> ObservationSnapshot {
        let zones = try await fetchZones()
        let records = try await fetchRecords(zoneName: Self.fixedZoneName)

        guard zones.accountGeneration == records.accountGeneration else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        try Self.requireExactZoneInventory(zones.items)

        let fixtureByName = Dictionary(uniqueKeysWithValues: fixtures.map {
            ($0.recordName, $0)
        })
        var seenNames = Set<String>()
        var baseline: [
            CloudKitDevelopmentAuditFixedLaneRecordInventoryItem
        ] = []
        var inventoryNamespace:
            CloudKitDevelopmentAuditFixedLaneRecordInventoryItem?

        for record in records.items {
            guard seenNames.insert(record.recordName).inserted else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .duplicateEvidence
            }
            guard record.zoneName == Self.fixedZoneName,
                  record.ownerName == Self.currentUserOwnerName else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .foreignEvidence
            }
            try Self.requireExactIdentity(record.recordName)
            try Self.requireExactIdentity(record.recordType)

            if record.recordName == Self.namespaceName {
                try Self.requireNamespace(record)
                inventoryNamespace = record
                baseline.append(record)
                continue
            }
            try Self.requireExactIdentity(record.changeTag)
            if let fixture = fixtureByName[record.recordName] {
                guard allowsRunOverlay,
                      record.recordType == fixture.recordType,
                      record.taskOwnershipMarker
                        == request.authorization.taskOwnershipMarker,
                      fixture.syntheticOwnerMarker
                        == request.authorization.taskOwnershipMarker else {
                    throw CloudKitDevelopmentAuditFixedLaneVerifierError
                        .fixtureCollision
                }
                continue
            }
            guard record.taskOwnershipMarker == nil else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .foreignEvidence
            }
            baseline.append(record)
        }

        guard let inventoryNamespace else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.namespaceMissing
        }
        let exact: CloudKitDevelopmentAuditFixedLaneNamespaceObservation
        do {
            exact = try await backend.fetchExactNamespaceRecord(
                named: Self.namespaceName,
                inZone: Self.fixedZoneName
            )
        } catch {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.backendFailure
        }
        let exactNamespace: CloudKitDevelopmentAuditFixedLaneRecordInventoryItem
        let exactGeneration: String
        switch exact {
        case .absent(let zoneName, let ownerName, let accountGeneration):
            guard zoneName == Self.fixedZoneName,
                  ownerName == Self.currentUserOwnerName else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .foreignEvidence
            }
            guard accountGeneration == records.accountGeneration else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .accountGenerationDrift
            }
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.namespaceMissing
        case .present(let record, let accountGeneration):
            exactNamespace = record
            exactGeneration = accountGeneration
        }
        guard exactGeneration == records.accountGeneration else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        try Self.requireNamespace(exactNamespace)
        guard exactNamespace == inventoryNamespace else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .namespaceMismatch
        }

        if request.policy == .dedicatedEmptyQA,
           baseline.count != 1 || baseline[0].recordName != Self.namespaceName {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .dedicatedZoneNotEmpty
        }

        return ObservationSnapshot(
            accountGeneration: records.accountGeneration,
            zoneInventoryDigest: Self.zoneDigest(zones.items),
            baselineDigest: Self.recordDigest(baseline),
            namespaceFingerprint: Self.recordDigest([exactNamespace]),
            namespace: exactNamespace
        )
    }

    private func fetchZones() async throws -> ZoneInventory {
        var cursor: String?
        var seenCursors = Set<String>()
        var items: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem] = []
        var accountGeneration: String?

        for _ in 0 ..< Self.maximumPageCount {
            let page: CloudKitDevelopmentAuditFixedLaneZoneInventoryPage
            do {
                page = try await backend.fetchCustomZoneInventoryPage(
                    after: cursor
                )
            } catch {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .backendFailure
            }
            try Self.mergeGeneration(
                page.accountGeneration,
                into: &accountGeneration
            )
            items.append(contentsOf: page.items)
            if page.isComplete {
                guard page.nextCursor == nil else {
                    throw CloudKitDevelopmentAuditFixedLaneVerifierError
                        .partialInventory
                }
                return ZoneInventory(
                    items: items,
                    accountGeneration: accountGeneration!
                )
            }
            guard let next = page.nextCursor,
                  Self.isExactIdentity(next),
                  seenCursors.insert(next).inserted else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .partialInventory
            }
            cursor = next
        }
        throw CloudKitDevelopmentAuditFixedLaneVerifierError.partialInventory
    }

    private func fetchRecords(zoneName: String) async throws -> RecordInventory {
        var cursor: String?
        var seenCursors = Set<String>()
        var items: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem] = []
        var accountGeneration: String?

        for _ in 0 ..< Self.maximumPageCount {
            let page: CloudKitDevelopmentAuditFixedLaneRecordInventoryPage
            do {
                page = try await backend.fetchRecordInventoryPage(
                    inZone: zoneName,
                    after: cursor
                )
            } catch {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .backendFailure
            }
            try Self.mergeGeneration(
                page.accountGeneration,
                into: &accountGeneration
            )
            items.append(contentsOf: page.items)
            if page.isComplete {
                guard page.nextCursor == nil else {
                    throw CloudKitDevelopmentAuditFixedLaneVerifierError
                        .partialInventory
                }
                return RecordInventory(
                    items: items,
                    accountGeneration: accountGeneration!
                )
            }
            guard let next = page.nextCursor,
                  Self.isExactIdentity(next),
                  seenCursors.insert(next).inserted else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError
                    .partialInventory
            }
            cursor = next
        }
        throw CloudKitDevelopmentAuditFixedLaneVerifierError.partialInventory
    }

    private static func validate(
        _ request: CloudKitDevelopmentAuditFixedLaneRequest
    ) throws -> [CloudKitDevelopmentAuditFixedLaneFixture] {
        let authorization = request.authorization
        let expectedOwner =
            "localjournal.task-owned.\(authorization.runID.uuidString)"
        guard request.policy == .dedicatedEmptyQA,
              request.environment == .development,
              request.databaseScope == .privateDatabase,
              !authorization.isPerRunZone,
              authorization.containerIdentifier
                == CloudKitDevelopmentAuditZoneCoordinator
                    .expectedContainerIdentifier,
              authorization.zoneName == fixedZoneName,
              authorization.taskOwnershipMarker == expectedOwner,
              isExactIdentity(authorization.accountAlias),
              isExactIdentity(authorization.teamIdentifier),
              isExactIdentity(authorization.deviceIdentifier),
              isLowercaseSHA256(request.fixtureManifestDigest),
              !request.fixtures.isEmpty else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.invalidScope
        }

        let names = request.fixtures.map(\.recordName)
        guard Set(names).count == names.count else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.invalidScope
        }
        let allowedTypes: Set<String>
        do {
            allowedTypes = try CloudKitDevelopmentAuditZoneCoordinator
                .currentCodecCleanupRecordTypes()
        } catch {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.invalidScope
        }
        for fixture in request.fixtures {
            guard isExactIdentity(fixture.recordName),
                  isExactIdentity(fixture.recordType),
                  fixture.recordName != namespaceName,
                  fixture.recordType != namespaceName,
                  fixture.syntheticOwnerMarker == expectedOwner,
                  allowedTypes.contains(fixture.recordType) else {
                throw CloudKitDevelopmentAuditFixedLaneVerifierError.invalidScope
            }
        }
        guard expectedFingerprintMatchesFixture(
            request.expectedFixtureFingerprint,
            fixtures: request.fixtures
        ) else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.invalidScope
        }
        return request.fixtures.sorted()
    }

    private static func requireExactZoneInventory(
        _ zones: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem]
    ) throws {
        let keys = zones.map { "\($0.ownerName)\u{0}\($0.zoneName)" }
        guard Set(keys).count == keys.count else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .duplicateEvidence
        }
        guard zones.count == 1,
              zones[0].zoneName == fixedZoneName,
              zones[0].ownerName == currentUserOwnerName else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.foreignEvidence
        }
    }

    private static func requireNamespace(
        _ record: CloudKitDevelopmentAuditFixedLaneRecordInventoryItem
    ) throws {
        guard record.zoneName == fixedZoneName,
              record.ownerName == currentUserOwnerName else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.foreignEvidence
        }
        guard record.recordName == namespaceName,
              record.recordType == namespaceName,
              isExactIdentity(record.changeTag),
              record.taskOwnershipMarker == nil else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .namespaceMismatch
        }
    }

    private static func expectedFingerprintMatchesFixture(
        _ fingerprint:
            CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint,
        fixtures: [CloudKitDevelopmentAuditFixedLaneFixture]
    ) -> Bool {
        guard let recordType = try? CloudKitRecordCodec.recordType(
            for: fingerprint.kind
        ) else {
            return false
        }
        return fixtures.contains(where: {
            $0.recordName == fingerprint.opaqueRecordName
                && $0.recordType == recordType
        })
    }

    private static func mergeGeneration(
        _ candidate: String,
        into current: inout String?
    ) throws {
        guard isLowercaseSHA256(candidate) else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        if let current, current != candidate {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError
                .accountGenerationDrift
        }
        current = candidate
    }

    private static func requireExactIdentity(_ value: String) throws {
        guard isExactIdentity(value) else {
            throw CloudKitDevelopmentAuditFixedLaneVerifierError.foreignEvidence
        }
    }

    private static func isExactIdentity(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumIdentityByteCount
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains("\0")
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { byte in
                (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
            }
    }

    private static func zoneDigest(
        _ zones: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem]
    ) -> String {
        let fields = zones
            .sorted {
                ($0.ownerName, $0.zoneName) < ($1.ownerName, $1.zoneName)
            }
            .flatMap { [$0.ownerName, $0.zoneName] }
        return digest(
            domain: "LocalJournal.CloudKitDevelopmentAudit.FixedZones.v1",
            fields: fields
        )
    }

    private static func recordDigest(
        _ records: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]
    ) -> String {
        let fields = records
            .sorted {
                ($0.recordName, $0.recordType, $0.changeTag)
                    < ($1.recordName, $1.recordType, $1.changeTag)
            }
            .flatMap {
                [
                    $0.zoneName,
                    $0.ownerName,
                    $0.recordName,
                    $0.recordType,
                    $0.changeTag,
                    $0.taskOwnershipMarker ?? "",
                ]
            }
        return digest(
            domain: "LocalJournal.CloudKitDevelopmentAudit.FixedRecords.v1",
            fields: fields
        )
    }

    private static func digest(domain: String, fields: [String]) -> String {
        var data = Data(domain.utf8)
        data.append(0)
        for field in fields {
            let bytes = Data(field.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private struct ZoneInventory {
    let items: [CloudKitDevelopmentAuditFixedLaneZoneInventoryItem]
    let accountGeneration: String
}

private struct RecordInventory {
    let items: [CloudKitDevelopmentAuditFixedLaneRecordInventoryItem]
    let accountGeneration: String
}

private struct ObservationSnapshot {
    let accountGeneration: String
    let zoneInventoryDigest: String
    let baselineDigest: String
    let namespaceFingerprint: String
    let namespace: CloudKitDevelopmentAuditFixedLaneRecordInventoryItem
}

private struct WitnessState {
    let request: CloudKitDevelopmentAuditFixedLaneRequest
    let fixtures: [CloudKitDevelopmentAuditFixedLaneFixture]
    let expectedFixtureFingerprint:
        CloudKitDevelopmentAuditFixedLaneExpectedFixtureFingerprint
    let accountGeneration: String
    let zoneInventoryDigest: String
    let baselineDigest: String
    let namespaceFingerprint: String
}

