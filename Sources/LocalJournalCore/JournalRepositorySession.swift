import Foundation

public enum JournalRepositoryMode: String, Codable, Equatable, Sendable {
    case legacyFile
    case document
    case managed
}

public enum JournalRepositorySessionIdentityError: Error, Equatable, Sendable {
    case invalidScopeDigest
    case invalidGeneration
}

/// Stable value identity for one concrete repository instance. A root may stay
/// unchanged while its repository actor is replaced, so stale-work fencing
/// must include both the instance UUID and a monotonic composition generation.
public struct JournalRepositorySessionID:
    Hashable,
    Codable,
    Sendable,
    CustomStringConvertible
{
    public let mode: JournalRepositoryMode
    public let opaqueScopeDigest: String
    public let repositoryInstanceID: UUID
    public let generation: UInt64

    public init(
        mode: JournalRepositoryMode,
        opaqueScopeDigest: String,
        repositoryInstanceID: UUID,
        generation: UInt64
    ) throws {
        let digest = opaqueScopeDigest.lowercased()
        guard Self.isDigest(digest) else {
            throw JournalRepositorySessionIdentityError.invalidScopeDigest
        }
        guard generation > 0 else {
            throw JournalRepositorySessionIdentityError.invalidGeneration
        }
        self.mode = mode
        self.opaqueScopeDigest = digest
        self.repositoryInstanceID = repositoryInstanceID
        self.generation = generation
    }

    public var description: String {
        "\(mode.rawValue)-session:\(opaqueScopeDigest.prefix(12))-g\(generation)"
    }

    /// The journal this session reads, without the repository instance that
    /// currently serves it. A writer swap keeps it; another root does not.
    public var readScope: JournalRepositoryReadScope {
        JournalRepositoryReadScope(
            mode: mode,
            opaqueScopeDigest: opaqueScopeDigest
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            mode: container.decode(JournalRepositoryMode.self, forKey: .mode),
            opaqueScopeDigest: container.decode(String.self, forKey: .opaqueScopeDigest),
            repositoryInstanceID: container.decode(UUID.self, forKey: .repositoryInstanceID),
            generation: container.decode(UInt64.self, forKey: .generation)
        )
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

/// Identity of the journal a repository session reads. Work that only observes
/// the journal's files (the iCloud receive stream) must be fenced by this, not
/// by the full session ID: `replacingRepository` mints a new ID on every writer
/// activation or read-only downgrade, and fencing a long-lived stream on that
/// ID silently drops everything it delivers afterwards.
public struct JournalRepositoryReadScope: Hashable, Sendable {
    public let mode: JournalRepositoryMode
    public let opaqueScopeDigest: String
}

/// Content-free repository namespace descriptor. Legacy sessions retain only
/// the already-opaque root identity; managed sessions will later use a
/// namespace digest without exposing a filesystem path or account identifier.
public struct JournalRepositoryNamespace: Hashable, Codable, Sendable {
    public let opaqueDigest: String
    public let legacyRootID: JournalRootID?

    public init(opaqueDigest: String, legacyRootID: JournalRootID?) throws {
        let normalized = opaqueDigest.lowercased()
        guard normalized.count == 64,
              normalized.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "0123456789abcdef").contains($0)
              }) else {
            throw JournalRepositorySessionIdentityError.invalidScopeDigest
        }
        self.opaqueDigest = normalized
        self.legacyRootID = legacyRootID
    }
}

public struct JournalRepositoryCapabilities: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let read = Self(rawValue: 1 << 0)
    public static let write = Self(rawValue: 1 << 1)
    public static let legacyFileProjection = Self(rawValue: 1 << 2)
    public static let managedCanonicalWrites = Self(rawValue: 1 << 3)
    public static let sync = Self(rawValue: 1 << 4)
}

public enum JournalRepositoryMigrationStatus: Equatable, Sendable {
    case notRequired
    case available
    case preparing
    case complete
    case blocked
}

public enum JournalRepositorySyncStatus: Equatable, Sendable {
    case unavailable
    case localOnly
    case connecting
    case ready
    case paused
}

/// Re-creatable status stream carried by repository composition. It has no
/// transport dependency and can therefore be supplied by legacy, local-only,
/// fake, or future managed/cloud compositions alike.
public struct JournalRepositoryStatusStream<Status: Sendable>: Sendable {
    private let makeStream: @Sendable () -> AsyncStream<Status>

    public init(_ makeStream: @escaping @Sendable () -> AsyncStream<Status>) {
        self.makeStream = makeStream
    }

    public func stream() -> AsyncStream<Status> {
        makeStream()
    }

    public static func constant(_ status: Status) -> Self {
        Self {
            AsyncStream { continuation in
                continuation.yield(status)
                continuation.finish()
            }
        }
    }
}

/// Protocol-oriented application composition. `JournalAppModel` owns this
/// value rather than a concrete file actor; Phase 1 still constructs only the
/// legacy `FileJournalRepository` implementation in production.
public struct JournalRepositorySession: Sendable {
    public let repository: any JournalRepository
    /// Mutation policy is composed from the exact repository actor retained by
    /// this session. Keeping the pair inside one value prevents a reader from
    /// one repository instance being combined with a writer from another.
    public let mutations: JournalRepositoryMutationService
    public let id: JournalRepositorySessionID
    public let namespace: JournalRepositoryNamespace
    public let capabilities: JournalRepositoryCapabilities
    public let migrationStatus:
        JournalRepositoryStatusStream<JournalRepositoryMigrationStatus>
    public let syncStatus: JournalRepositoryStatusStream<JournalRepositorySyncStatus>

    public var mode: JournalRepositoryMode { id.mode }

    public init(
        repository: any JournalRepository,
        id: JournalRepositorySessionID,
        namespace: JournalRepositoryNamespace,
        capabilities: JournalRepositoryCapabilities,
        migrationStatus:
            JournalRepositoryStatusStream<JournalRepositoryMigrationStatus>,
        syncStatus: JournalRepositoryStatusStream<JournalRepositorySyncStatus>
    ) {
        precondition(
            id.opaqueScopeDigest == namespace.opaqueDigest,
            "Repository session and namespace must share one opaque scope."
        )
        self.repository = repository
        self.mutations = JournalRepositoryMutationService(repository: repository)
        self.id = id
        self.namespace = namespace
        self.capabilities = capabilities
        self.migrationStatus = migrationStatus
        self.syncStatus = syncStatus
    }

    /// Creates a new concrete repository session for the same logical
    /// namespace. Callers must first close and drain their mutation admission
    /// gate; the rotated UUID and strictly increasing generation then fence
    /// every callback or admission captured from the prior actor instance.
    public func replacingRepository(
        _ repository: any JournalRepository,
        repositoryInstanceID: UUID = UUID(),
        generation: UInt64,
        capabilities: JournalRepositoryCapabilities
    ) throws -> JournalRepositorySession {
        guard generation > id.generation else {
            throw JournalRepositorySessionIdentityError.invalidGeneration
        }
        let replacementID = try JournalRepositorySessionID(
            mode: id.mode,
            opaqueScopeDigest: id.opaqueScopeDigest,
            repositoryInstanceID: repositoryInstanceID,
            generation: generation
        )
        return JournalRepositorySession(
            repository: repository,
            id: replacementID,
            namespace: namespace,
            capabilities: capabilities,
            migrationStatus: migrationStatus,
            syncStatus: syncStatus
        )
    }
}
