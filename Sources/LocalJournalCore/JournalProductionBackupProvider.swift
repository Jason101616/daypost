import Foundation

/// Bridges verified immutable backups to the production-writer activation
/// gate. A manual backup remains a valid restore point, but only a generation
/// captured for the controller's exact root/inventory requirement can satisfy
/// `JournalProductionBackupReadinessProviding`.
public actor JournalVerifiedProductionBackupProvider:
    JournalProductionBackupReadinessProviding
{
    public nonisolated let sourceRootURL: URL
    public nonisolated let rootID: JournalRootID

    private var destinationRootURL: URL?
    private var service: JournalBackupService?

    public static func production(
        sourceRootURL: URL,
        destinationRootURL: URL? = nil
    ) throws -> JournalVerifiedProductionBackupProvider {
        let source = sourceRootURL.standardizedFileURL
        let rootID = try JournalRootID.descriptorAnchored(at: source)
        let destination = destinationRootURL?.standardizedFileURL
        let service: JournalBackupService?
        if let destination {
            service = try JournalBackupService.production(
                sourceRootURL: source,
                destinationRootURL: destination
            )
        } else {
            service = nil
        }
        return JournalVerifiedProductionBackupProvider(
            sourceRootURL: source,
            rootID: rootID,
            destinationRootURL: destination,
            service: service
        )
    }

    private init(
        sourceRootURL: URL,
        rootID: JournalRootID,
        destinationRootURL: URL?,
        service: JournalBackupService?
    ) {
        self.sourceRootURL = sourceRootURL
        self.rootID = rootID
        self.destinationRootURL = destinationRootURL
        self.service = service
    }

    public func configureDestination(_ destinationRootURL: URL?) throws {
        guard let destinationRootURL else {
            self.destinationRootURL = nil
            service = nil
            return
        }
        let destination = destinationRootURL.standardizedFileURL
        service = try JournalBackupService.production(
            sourceRootURL: sourceRootURL,
            destinationRootURL: destination
        )
        self.destinationRootURL = destination
    }

    public func readiness(
        for requirement: JournalProductionBackupRequirement
    ) async -> JournalProductionBackupReadiness {
        guard requirement.rootID == rootID else { return .blocked(.wrongRoot) }
        guard let service else { return .blocked(.notConfigured) }
        do {
            guard let manifest = try await service.validateCurrentBackup() else {
                return .blocked(.notReady)
            }
            return readiness(manifest: manifest, requirement: requirement)
        } catch let error as JournalBackupError {
            return .blocked(Self.blocker(for: error))
        } catch {
            return .blocked(.unavailable)
        }
    }

    /// Captures a backup bound to the exact inspection requirement. The
    /// controller re-evaluates the requirement before activation, so any later
    /// source change turns this evidence into `.staleGeneration`.
    @discardableResult
    public func createBackup(
        for requirement: JournalProductionBackupRequirement
    ) async throws -> JournalBackupResult {
        guard requirement.rootID == rootID else {
            throw JournalBackupError.invalidConfiguration
        }
        guard let service else { throw JournalBackupError.destinationUnavailable }
        do {
            let result = try await service.createBackup(
                productionScanGeneration: requirement.scanGeneration.rawValue
            )
            let manifest = try await service.validateCurrentBackup()
            guard let manifest,
                  case .ready = readiness(
                    manifest: manifest,
                    requirement: requirement
                  ) else {
                throw JournalBackupError.verificationFailed
            }
            return result
        } catch JournalBackupError.operationOutcomePending {
            // The pointer may have committed before the caller observed an
            // interruption. Accept only a fully re-read generation bound to
            // this exact requirement; otherwise preserve the pending outcome.
            do {
                if let manifest = try await service.validateCurrentBackup(),
                   case .ready = readiness(
                    manifest: manifest,
                    requirement: requirement
                   ) {
                    return JournalBackupResult(
                        backupID: manifest.backupID,
                        fileCount: manifest.files.count,
                        totalBytes: manifest.totalBytes,
                        replacedPreviousPointer: true
                    )
                }
            } catch {}
            throw JournalBackupError.operationOutcomePending
        }
    }

    public func configuredDestinationURL() -> URL? { destinationRootURL }

    private func readiness(
        manifest: JournalBackupManifest,
        requirement: JournalProductionBackupRequirement
    ) -> JournalProductionBackupReadiness {
        guard manifest.sourceRootIdentityDigest == requirement.rootID.opaqueValue else {
            return .blocked(.wrongRoot)
        }
        guard manifest.productionScanGeneration
                == requirement.scanGeneration.rawValue else {
            return .blocked(
                manifest.productionScanGeneration == nil ? .notReady : .staleGeneration
            )
        }
        return .ready(
            JournalProductionBackupEvidence(
                backupID: manifest.backupID,
                rootID: requirement.rootID,
                scanGeneration: requirement.scanGeneration,
                completedAt: manifest.completedAt
            )
        )
    }

    private static func blocker(
        for error: JournalBackupError
    ) -> JournalProductionBackupBlocker {
        switch error {
        case .lastKnownGoodInvalid, .verificationFailed:
            return .verificationFailed
        case .invalidConfiguration:
            return .notConfigured
        case .sourceChanged:
            return .staleGeneration
        case .sourceUnavailable, .destinationUnavailable, .permissionDenied,
             .sourceNotDownloaded, .unsafeItem, .sizeLimitExceeded,
             .operationOutcomePending:
            return .unavailable
        }
    }
}
