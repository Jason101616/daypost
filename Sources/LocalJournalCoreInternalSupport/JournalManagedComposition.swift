import Foundation
import LocalJournalCore

enum JournalManagedCompositionError: Error, Equatable, Sendable {
    case cutoverBindingMismatch
    case cutoverCapabilityNotCommitted
    case invalidSessionGeneration
}

struct JournalManagedCompositionFuses: Equatable, Sendable {
    let cloudEventPublishEnabled: Bool
    let cloudEventFetchEnabled: Bool
    let cloudDraftPublishEnabled: Bool

    static let phaseFiveLocalOnly = Self(
        cloudEventPublishEnabled: false,
        cloudEventFetchEnabled: false,
        cloudDraftPublishEnabled: false
    )
}

/// Internal-only Phase 5 composition for task-owned fixtures. The shipping
/// application does not reference this type and remains file authoritative.
struct JournalManagedComposition: Sendable {
    let session: JournalRepositorySession
    let fuses: JournalManagedCompositionFuses

    static func fixtureOnly(
        databaseURL: URL,
        writerEvidence: JournalManagedWriterEvidence,
        consumedCutoverCapability: JournalManagedAuthorityCutoverCapability,
        sessionGeneration: UInt64
    ) async throws -> Self {
        let binding = consumedCutoverCapability.binding
        let normalizedDatabaseURL = databaseURL.standardizedFileURL
        guard normalizedDatabaseURL == binding.databaseURL.standardizedFileURL else {
            throw JournalManagedCompositionError.cutoverBindingMismatch
        }
        guard sessionGeneration > 0 else {
            throw JournalManagedCompositionError.invalidSessionGeneration
        }

        let store: JournalManagedStore
        do {
            store = try await JournalManagedStore.open(at: normalizedDatabaseURL)
        } catch {
            throw JournalManagedCompositionError.cutoverCapabilityNotCommitted
        }
        do {
            let identity = try await store.authorityIdentity()
            guard identity.namespaceID == binding.namespaceID,
                  identity.localStoreID == binding.localStoreID,
                  identity.migrationEpochDigest == binding.migrationEpochDigest else {
                await store.close()
                throw JournalManagedCompositionError.cutoverBindingMismatch
            }
            guard identity.authorityMode == .managedLocalPrimary else {
                await store.close()
                throw JournalManagedCompositionError.cutoverCapabilityNotCommitted
            }
        } catch let error as JournalManagedCompositionError {
            throw error
        } catch {
            await store.close()
            throw JournalManagedCompositionError.cutoverCapabilityNotCommitted
        }

        let repository = SQLiteJournalRepository(
            store: store,
            writerEvidence: writerEvidence
        )
        let id = try JournalRepositorySessionID(
            mode: .managed,
            opaqueScopeDigest: binding.namespaceID,
            repositoryInstanceID: UUID(),
            generation: sessionGeneration
        )
        let namespace = try JournalRepositoryNamespace(
            opaqueDigest: binding.namespaceID,
            legacyRootID: nil
        )
        return Self(
            session: JournalRepositorySession(
                repository: repository,
                id: id,
                namespace: namespace,
                capabilities: [.read, .write, .managedCanonicalWrites],
                migrationStatus: .constant(.complete),
                syncStatus: .constant(.localOnly)
            ),
            fuses: .phaseFiveLocalOnly
        )
    }
}
