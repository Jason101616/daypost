import CloudKit
import CryptoKit
import Foundation
import LocalJournalCore
import Security

import LocalJournalCloudKit
public enum CloudKitAccountEnvironment: String, Equatable, Sendable {
    case development
    case production
}

public enum CloudKitAccountIdentityError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case invalidScopeConfiguration
    case invalidStableIdentity
    case probeNotAuthorized
    case auditScopeMismatch
    case productionForbiddenInDevelopmentAudit
    case identityUnavailable
    case secretUnavailable
    case invalidSecretLength

    public var description: String {
        "CloudKitAccountIdentityError(redacted)"
    }

    public var debugDescription: String { description }
}

/// Exact non-user scope supplied by the audited caller. It deliberately does
/// not accept an Apple Account status or an externally prepared digest.
public struct CloudKitAccountScopeContext: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let containerIdentifier: String
    public let teamIdentifier: String
    public let environment: CloudKitAccountEnvironment

    public init(
        containerIdentifier: String,
        teamIdentifier: String,
        environment: CloudKitAccountEnvironment
    ) throws {
        guard Self.isExactNonempty(containerIdentifier),
              Self.isExactNonempty(teamIdentifier) else {
            throw CloudKitAccountIdentityError.invalidScopeConfiguration
        }
        self.containerIdentifier = containerIdentifier
        self.teamIdentifier = teamIdentifier
        self.environment = environment
    }

    public var description: String {
        "CloudKitAccountScopeContext(redacted)"
    }

    public var debugDescription: String { description }

    private static func isExactNonempty(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 1_024
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains("\0")
    }
}

/// Explicit authorization value for the Phase 6 Development audit. The
/// provider compares the full scope before it is allowed to touch either the
/// CloudKit identity source or the app-local secret store.
public enum CloudKitAccountProbeAuthorization: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case denied
    case developmentAudit(CloudKitAccountScopeContext)

    public var description: String {
        "CloudKitAccountProbeAuthorization(redacted)"
    }

    public var debugDescription: String { description }
}

/// Opaque wrapper around the current SDK's stable per-container record name.
/// It is intentionally not Codable and has no public raw-value accessor.
public struct CloudKitStableAccountIdentity: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let canonicalBytes: Data

    public init(recordName: String) throws {
        guard !recordName.isEmpty,
              recordName == recordName.trimmingCharacters(
                in: .whitespacesAndNewlines
              ),
              recordName.utf8.count <= 1_024,
              !recordName.unicodeScalars.contains("\0") else {
            throw CloudKitAccountIdentityError.invalidStableIdentity
        }
        canonicalBytes = Data(recordName.utf8)
    }

    public var description: String {
        "CloudKitStableAccountIdentity(redacted)"
    }

    public var debugDescription: String { description }
}

public protocol CloudKitStableAccountIdentitySource: Sendable {
    func stableAccountIdentity() async throws -> CloudKitStableAccountIdentity?
}

public enum CloudKitDevelopmentAuditAccountWitnessError: Error, Equatable,
    Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case invalidAuthorizedScope
    case identityUnavailable
    case identityMismatch

    public var description: String {
        "CloudKitDevelopmentAuditAccountWitnessError(redacted)"
    }

    public var debugDescription: String { description }
}

/// Exact operator-approved identity scope for one Development audit. Optional
/// fields intentionally fail closed when the read-only preflight did not prove
/// every required value. Stable identities remain opaque and non-Codable.
public struct CloudKitDevelopmentAuditAccountWitnessConfiguration: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let expectedContainerIdentifier: String?
    fileprivate let expectedEnvironment: CloudKitAuditEnvironment?
    fileprivate let expectedDatabaseScope: CloudKitAuditDatabaseScope?
    fileprivate let expectedAccountAlias: String?
    fileprivate let expectedTeamIdentifier: String?
    fileprivate let expectedQAIdentity: CloudKitStableAccountIdentity?
    fileprivate let authorizedMacIdentity: CloudKitStableAccountIdentity?
    fileprivate let authorizedIPhoneIdentity: CloudKitStableAccountIdentity?

    public init(
        expectedContainerIdentifier: String?,
        expectedEnvironment: CloudKitAuditEnvironment?,
        expectedDatabaseScope: CloudKitAuditDatabaseScope?,
        expectedAccountAlias: String?,
        expectedTeamIdentifier: String?,
        expectedQAIdentity: CloudKitStableAccountIdentity?,
        authorizedMacIdentity: CloudKitStableAccountIdentity?,
        authorizedIPhoneIdentity: CloudKitStableAccountIdentity?
    ) {
        self.expectedContainerIdentifier = expectedContainerIdentifier
        self.expectedEnvironment = expectedEnvironment
        self.expectedDatabaseScope = expectedDatabaseScope
        self.expectedAccountAlias = expectedAccountAlias
        self.expectedTeamIdentifier = expectedTeamIdentifier
        self.expectedQAIdentity = expectedQAIdentity
        self.authorizedMacIdentity = authorizedMacIdentity
        self.authorizedIPhoneIdentity = authorizedIPhoneIdentity
    }

    public var description: String {
        "CloudKitDevelopmentAuditAccountWitnessConfiguration(redacted)"
    }

    public var debugDescription: String { description }
}

/// Opaque proof minted only after the verifier resolves the current stable
/// per-container account identity and matches the complete approved scope.
/// Callers cannot construct, encode, or inspect its binding bytes.
public struct CloudKitDevelopmentAuditAccountWitness: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let binding: Data

    fileprivate init(binding: Data) {
        self.binding = binding
    }

    public var description: String {
        "CloudKitDevelopmentAuditAccountWitness(verified)"
    }

    public var debugDescription: String { description }
}

/// Local fail-closed verifier. Its identity source is injected so tests and
/// preflight code need not construct CKContainer or touch CloudKit.
public struct CloudKitDevelopmentAuditAccountWitnessVerifier: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private static let domainSeparator =
        Data("LocalJournal.CloudKitDevelopmentAuditAccountWitness.v1".utf8)

    private let configuration:
        CloudKitDevelopmentAuditAccountWitnessConfiguration
    private let identitySource: any CloudKitStableAccountIdentitySource

    public init(
        configuration:
            CloudKitDevelopmentAuditAccountWitnessConfiguration,
        identitySource: any CloudKitStableAccountIdentitySource
    ) {
        self.configuration = configuration
        self.identitySource = identitySource
    }

    public func issueWitness(
        authorization: CloudKitDevelopmentAuditAuthorization,
        platform: CloudKitDevelopmentAuditPlatform
    ) async throws -> CloudKitDevelopmentAuditAccountWitness {
        guard let expectedContainer =
                configuration.expectedContainerIdentifier,
              expectedContainer == authorization.containerIdentifier,
              configuration.expectedEnvironment?.rawValue
                == CloudKitAuditEnvironment.development.rawValue,
              configuration.expectedDatabaseScope?.rawValue
                == CloudKitAuditDatabaseScope.privateDatabase.rawValue,
              let expectedAlias = configuration.expectedAccountAlias,
              expectedAlias == authorization.accountAlias,
              let expectedTeam = configuration.expectedTeamIdentifier,
              expectedTeam == authorization.teamIdentifier,
              let expectedIdentity = configuration.expectedQAIdentity,
              let macIdentity = configuration.authorizedMacIdentity,
              let iPhoneIdentity = configuration.authorizedIPhoneIdentity,
              expectedIdentity.canonicalBytes == macIdentity.canonicalBytes,
              expectedIdentity.canonicalBytes
                == iPhoneIdentity.canonicalBytes else {
            throw CloudKitDevelopmentAuditAccountWitnessError
                .invalidAuthorizedScope
        }

        let observedIdentity: CloudKitStableAccountIdentity
        do {
            guard let identity =
                    try await identitySource.stableAccountIdentity() else {
                throw CloudKitDevelopmentAuditAccountWitnessError
                    .identityUnavailable
            }
            observedIdentity = identity
        } catch let error
            as CloudKitDevelopmentAuditAccountWitnessError {
            throw error
        } catch {
            throw CloudKitDevelopmentAuditAccountWitnessError
                .identityUnavailable
        }

        let platformIdentity: CloudKitStableAccountIdentity
        switch platform {
        case .macOS:
            platformIdentity = macIdentity
        case .iPhone:
            platformIdentity = iPhoneIdentity
        }
        guard observedIdentity.canonicalBytes
                == expectedIdentity.canonicalBytes,
              observedIdentity.canonicalBytes
                == platformIdentity.canonicalBytes else {
            throw CloudKitDevelopmentAuditAccountWitnessError.identityMismatch
        }

        let material = Self.lengthPrefixed([
            Self.domainSeparator,
            Data(expectedContainer.utf8),
            Data(CloudKitAuditEnvironment.development.rawValue.utf8),
            Data(CloudKitAuditDatabaseScope.privateDatabase.rawValue.utf8),
            Data(expectedAlias.utf8),
            Data(expectedTeam.utf8),
            Data(authorization.deviceIdentifier.utf8),
            Data(authorization.runID.uuidString.utf8),
            Data(authorization.zoneName.utf8),
            Data(authorization.taskOwnershipMarker.utf8),
            Data(platform.rawValue.utf8),
            expectedIdentity.canonicalBytes,
            macIdentity.canonicalBytes,
            iPhoneIdentity.canonicalBytes,
        ])
        return CloudKitDevelopmentAuditAccountWitness(
            binding: Data(SHA256.hash(data: material))
        )
    }

    public var description: String {
        "CloudKitDevelopmentAuditAccountWitnessVerifier(redacted)"
    }

    public var debugDescription: String { description }

    private static func lengthPrefixed(_ fields: [Data]) -> Data {
        var result = Data()
        for field in fields {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(field)
        }
        return result
    }
}

public protocol CloudKitAccountSecretStore: Sendable {
    func loadOrCreateSecret() throws -> Data
}

protocol CloudKitStableAccountIdentitySourceFactory: Sendable {
    func makeIdentitySource(
        containerIdentifier: String
    ) throws -> any CloudKitStableAccountIdentitySource
}

/// The only live CloudKit identity implementation. Constructing this source is
/// inert; userRecordID() runs only after CloudKitAccountFingerprintProvider has
/// accepted an exact Development audit authorization.
final class CloudKitContainerStableAccountIdentitySource:
    CloudKitStableAccountIdentitySource, @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private let container: CKContainer

    init(container: CKContainer) {
        self.container = container
    }

    func stableAccountIdentity() async throws
        -> CloudKitStableAccountIdentity? {
        let recordID = try await container.userRecordID()
        return try CloudKitStableAccountIdentity(recordName: recordID.recordName)
    }

    var description: String {
        "CloudKitContainerStableAccountIdentitySource(redacted)"
    }

    var debugDescription: String { description }
}

struct CloudKitContainerStableAccountIdentitySourceFactory:
    CloudKitStableAccountIdentitySourceFactory, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    init() {}

    func makeIdentitySource(
        containerIdentifier: String
    ) throws -> any CloudKitStableAccountIdentitySource {
        CloudKitContainerStableAccountIdentitySource(
            container: CKContainer(identifier: containerIdentifier)
        )
    }

    var description: String {
        "CloudKitContainerStableAccountIdentitySourceFactory(redacted)"
    }

    var debugDescription: String { description }
}

/// Persistent app-local 256-bit secret. ThisDeviceOnly prevents backup or
/// iCloud Keychain propagation; a restored/reinstalled store with a different
/// secret therefore derives a different scope and remains detached until an
/// explicit recovery/import workflow proves ownership.
final class CloudKitKeychainAccountSecretStore:
    CloudKitAccountSecretStore, @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private static let account = "local-device-secret"

    private let service: String

    init(
        service: String =
            "app.localjournal.cloudkit.account-scope-secret.v1"
    ) {
        self.service = service
    }

    func loadOrCreateSecret() throws -> Data {
        switch readSecret() {
        case .secret(let secret):
            guard secret.count == 32 else {
                throw CloudKitAccountIdentityError.invalidSecretLength
            }
            return secret
        case .failure(let status) where status == errSecItemNotFound:
            let secret = try generateSecret()
            let status = SecItemAdd(
                addQuery().merging([
                    kSecValueData as String: secret,
                    kSecAttrAccessible as String:
                        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]) { _, new in new } as CFDictionary,
                nil
            )
            if status == errSecSuccess {
                return secret
            }
            if status == errSecDuplicateItem,
               case .secret(let racedSecret) = readSecret(),
               racedSecret.count == 32 {
                return racedSecret
            }
            throw CloudKitAccountIdentityError.secretUnavailable
        case .failure:
            throw CloudKitAccountIdentityError.secretUnavailable
        }
    }

    var description: String {
        "CloudKitKeychainAccountSecretStore(redacted)"
    }

    var debugDescription: String { description }

    private enum SecretReadResult {
        case secret(Data)
        case failure(OSStatus)
    }

    private func readSecret() -> SecretReadResult {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            readQuery() as CFDictionary,
            &result
        )
        guard status == errSecSuccess else {
            return .failure(status)
        }
        guard let data = result as? Data else {
            return .failure(errSecDecode)
        }
        return .secret(data)
    }

    private func generateSecret() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
                == errSecSuccess else {
            throw CloudKitAccountIdentityError.secretUnavailable
        }
        return Data(bytes)
    }

    private func identityQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private func readQuery() -> [String: Any] {
        identityQuery().merging([
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]) { _, new in new }
    }

    private func addQuery() -> [String: Any] {
        identityQuery()
    }
}

public struct CloudKitAccountFingerprintProvider: Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private static let domainSeparator =
        Data("LocalJournal.AccountScopeFingerprint.v1".utf8)

    private let context: CloudKitAccountScopeContext
    private let identitySource: any CloudKitStableAccountIdentitySource
    private let secretStore: any CloudKitAccountSecretStore

    public init(
        context: CloudKitAccountScopeContext,
        identitySource: any CloudKitStableAccountIdentitySource,
        secretStore: any CloudKitAccountSecretStore
    ) {
        self.context = context
        self.identitySource = identitySource
        self.secretStore = secretStore
    }

    /// Creates the real dependencies without probing either one. The returned
    /// provider still requires an exact Development authorization at resolve.
    public static func liveDevelopmentAudit(
        context: CloudKitAccountScopeContext,
        authorization: CloudKitAccountProbeAuthorization
    ) throws -> Self {
        try validateDevelopmentAudit(
            context: context,
            authorization: authorization
        )
        return Self(
            context: context,
            identitySource: CloudKitContainerStableAccountIdentitySource(
                container: CKContainer(identifier: context.containerIdentifier)
            ),
            secretStore: CloudKitKeychainAccountSecretStore()
        )
    }

    /// Internal test seam proving the live source factory is not constructed
    /// until the same exact authorization gate has passed.
    static func liveDevelopmentAudit(
        context: CloudKitAccountScopeContext,
        authorization: CloudKitAccountProbeAuthorization,
        identitySourceFactory:
            any CloudKitStableAccountIdentitySourceFactory,
        secretStore: any CloudKitAccountSecretStore
    ) throws -> Self {
        try validateDevelopmentAudit(
            context: context,
            authorization: authorization
        )
        return Self(
            context: context,
            identitySource: try identitySourceFactory.makeIdentitySource(
                containerIdentifier: context.containerIdentifier
            ),
            secretStore: secretStore
        )
    }

    public func resolveSession(
        generation: SyncAccountGeneration,
        authorization: CloudKitAccountProbeAuthorization
    ) async throws -> CloudKitAccountSessionFence {
        try Self.validateDevelopmentAudit(
            context: context,
            authorization: authorization
        )

        let identity: CloudKitStableAccountIdentity
        do {
            guard let resolved = try await identitySource
                    .stableAccountIdentity() else {
                throw CloudKitAccountIdentityError.identityUnavailable
            }
            identity = resolved
        } catch let error as CloudKitAccountIdentityError {
            throw error
        } catch {
            throw CloudKitAccountIdentityError.identityUnavailable
        }

        let secret: Data
        do {
            secret = try secretStore.loadOrCreateSecret()
        } catch let error as CloudKitAccountIdentityError {
            throw error
        } catch {
            throw CloudKitAccountIdentityError.secretUnavailable
        }
        guard secret.count == 32 else {
            throw CloudKitAccountIdentityError.invalidSecretLength
        }

        let material = Self.lengthPrefixed([
            Self.domainSeparator,
            Data(context.containerIdentifier.utf8),
            Data(context.teamIdentifier.utf8),
            Data(context.environment.rawValue.utf8),
            identity.canonicalBytes,
        ])
        let authentication = HMAC<SHA256>.authenticationCode(
            for: material,
            using: SymmetricKey(data: secret)
        )
        let digest = authentication.map { String(format: "%02x", $0) }.joined()
        return try CloudKitAccountSessionFence(
            accountScopeDigest: digest,
            generation: generation
        )
    }

    public var description: String {
        "CloudKitAccountFingerprintProvider(redacted)"
    }

    public var debugDescription: String { description }

    private static func lengthPrefixed(_ fields: [Data]) -> Data {
        var result = Data()
        for field in fields {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(field)
        }
        return result
    }

    private static func validateDevelopmentAudit(
        context: CloudKitAccountScopeContext,
        authorization: CloudKitAccountProbeAuthorization
    ) throws {
        guard case .developmentAudit(let authorizedContext) = authorization else {
            throw CloudKitAccountIdentityError.probeNotAuthorized
        }
        guard authorizedContext == context else {
            throw CloudKitAccountIdentityError.auditScopeMismatch
        }
        guard context.environment == .development else {
            throw CloudKitAccountIdentityError
                .productionForbiddenInDevelopmentAudit
        }
    }
}


