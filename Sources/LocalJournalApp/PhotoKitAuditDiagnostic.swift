#if LOCALJOURNAL_PHOTOKIT_AUDIT
import Darwin
import CryptoKit
import Foundation
import LocalJournalCore
import Photos

private enum PhotoKitAuditExclusiveClone {
    private enum CloneError: Error {
        case invalidSource
        case destinationAlreadyExists
        case inspectionFailed(code: Int32)
        case copyFailed
    }

    static func copyExclusively(
        from sourceURL: URL,
        to destinationURL: URL,
        fileManager: FileManager
    ) throws {
        let sourceStatus = try status(of: sourceURL)
        guard (sourceStatus.st_mode & S_IFMT) == S_IFDIR else {
            throw CloneError.invalidSource
        }

        do {
            _ = try status(of: destinationURL)
            throw CloneError.destinationAlreadyExists
        } catch CloneError.inspectionFailed(let code) where code == ENOENT {
            // A broken symlink is not absent under lstat and remains protected.
        }

        do {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
        } catch {
            throw CloneError.copyFailed
        }
    }

    private static func status(of url: URL) throws -> stat {
        var information = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &information)
        }
        guard result == 0 else {
            throw CloneError.inspectionFailed(code: errno)
        }
        return information
    }
}

enum PhotoKitAuditDiagnostic {
    private static let allowedBundleIdentifier = DaypostIdentity.bundleIdentifier("LocalJournalICloudAudit")
    private static let auditDirectoryName = "LocalJournalPhotoAudit"
    private static let ownerFilename = "photo-audit-owner.json"
    private static let journalDirectoryName = "journal"
    private static let maximumJournalReferenceSampleCount = 120
    private static let maximumThumbnailSampleCount = 24
    private static let minimumWarmSampleCount = 10
    private static let thumbnailTargetSize = CGSize(width: 420, height: 420)

    private enum Action: String {
        case status
        case authorize
        case read
        case clone
        case cleanup
    }

    private struct Owner: Codable, Equatable {
        var schemaVersion: Int
        var runID: UUID
        var bundleIdentifier: String
    }

    private struct Payload: Codable {
        var ok: Bool
        var action: String
        var platform: String
        var bundleIdentifier: String
        var runDigest: String
        var permissionState: String
        var authorizationRequested: Bool
        var networkAccessAllowed: Bool
        var dataGateExecuted: Bool
        var photosVisibleAssetCount: Int
        var photosVisiblePhotoCount: Int
        var photosVisibleVideoCount: Int
        var journalEntryCount: Int
        var journalMediaReferenceCount: Int
        var journalPhotoKitReferenceCount: Int
        var journalSampledReferenceCount: Int
        var journalExactResolvedCount: Int
        var journalMetadataResolvedCount: Int
        var journalUnresolvedCount: Int
        var ambiguousJournalMetadataGroupCount: Int
        var ambiguousJournalReferenceCount: Int
        var thumbnailSampleCount: Int
        var localThumbnailSuccessCount: Int
        var localThumbnailUnavailableCount: Int
        var networkThumbnailAttemptCount: Int
        var networkThumbnailRecoveredCount: Int
        var viewportSuccessWithinTwoSecondsCount: Int
        var viewportSuccessWithinTwoSecondsPercent: Double
        var viewportLatencyP95Milliseconds: Double
        var warmThumbnailSuccessCount: Int
        var warmThumbnailLatencyP95Milliseconds: Double
        var warmThumbnailBudgetEvaluated: Bool
        var warmThumbnailUnder100Milliseconds: Bool
        var qualityEvaluatedCount: Int
        var qualityPassCount: Int
        var minimumReturnedPixelEdge: Int
        var photosMutationAttempted: Bool
        var realJournalMutationAttempted: Bool
        var elapsedMilliseconds: Double
    }

    private struct ThumbnailResult: Sendable {
        var succeeded: Bool
        var elapsedMilliseconds: Double
        var minimumPixelEdge: Int?
    }

    private struct AuditFailure: Error {
        var stage: String
        var exitCode: Int32 = 2
    }

    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_PHOTOKIT_AUDIT"] == "1"
    }

    static func runIfRequested() async -> Int32? {
        guard isRequested else { return nil }
        let startedAt = DispatchTime.now().uptimeNanoseconds

        do {
            let environment = ProcessInfo.processInfo.environment
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
            guard bundleIdentifier == allowedBundleIdentifier else {
                throw AuditFailure(stage: "bundle-allowlist")
            }
            guard let rawAction = environment["LOCALJOURNAL_PHOTOKIT_AUDIT_ACTION"],
                  let action = Action(rawValue: rawAction),
                  let rawRunID = environment["LOCALJOURNAL_PHOTOKIT_AUDIT_RUN_ID"],
                  let runID = UUID(uuidString: rawRunID),
                  rawRunID == runID.uuidString
            else {
                throw AuditFailure(stage: "request-contract")
            }

            let library = PhotoKitMediaLibrary()
            let allowAuthorizationRequest = environment[
                "LOCALJOURNAL_PHOTOKIT_AUDIT_ALLOW_AUTHORIZATION_REQUEST"
            ] == "1"
            let allowNetworkAccess = environment[
                "LOCALJOURNAL_PHOTOKIT_AUDIT_ALLOW_NETWORK_ACCESS"
            ] == "1"
            var authorizationRequested = false
            var permission = library.authorizationState()

            if action == .authorize {
                guard allowAuthorizationRequest else {
                    throw AuditFailure(stage: "authorization-opt-in")
                }
                authorizationRequested = permission == .notDetermined
                permission = await library.requestAuthorization(timeoutSeconds: 120)
            } else {
                guard !allowAuthorizationRequest else {
                    throw AuditFailure(stage: "authorization-action-boundary")
                }
            }

            if action == .cleanup {
                try removeOwnedCloneIfPresent(runID: runID)
                emit(emptyPayload(
                    action: action,
                    runID: runID,
                    permission: permission,
                    authorizationRequested: false,
                    elapsedMilliseconds: elapsedMilliseconds(since: startedAt)
                ))
                return 0
            }

            if action == .clone {
                #if os(macOS)
                var cleanupRequired = false
                defer {
                    if cleanupRequired {
                        try? removeOwnedClone(runID: runID)
                    }
                }
                try prepareOwnedCloneFromProduction(runID: runID)
                cleanupRequired = true
                _ = try validateOwnedClone(runID: runID)
                try removeOwnedClone(runID: runID)
                cleanupRequired = false
                emit(emptyPayload(
                    action: action,
                    runID: runID,
                    permission: permission,
                    authorizationRequested: false,
                    elapsedMilliseconds: elapsedMilliseconds(since: startedAt)
                ))
                return 0
                #else
                throw AuditFailure(stage: "clone-platform")
                #endif
            }

            if action != .read {
                emit(emptyPayload(
                    action: action,
                    runID: runID,
                    permission: permission,
                    authorizationRequested: authorizationRequested,
                    elapsedMilliseconds: elapsedMilliseconds(since: startedAt)
                ))
                return 0
            }

            guard permission.canRead else {
                throw AuditFailure(stage: "authorization-not-readable", exitCode: 5)
            }

            // Bind the system PhotoKit store before creating any clone. A
            // broken or unavailable system Photos library can block its first
            // fetch for many seconds; failing here leaves no task data behind.
            let visibleCounts = visibleAssetCounts()

            let selfSeedClone = environment[
                "LOCALJOURNAL_PHOTOKIT_AUDIT_SELF_SEED_CLONE"
            ] == "1"
            var selfSeedCleanupRequired = false
            defer {
                if selfSeedCleanupRequired {
                    try? removeOwnedClone(runID: runID)
                }
            }
            if selfSeedClone {
                #if os(macOS)
                try prepareOwnedCloneFromProduction(runID: runID)
                selfSeedCleanupRequired = true
                #else
                throw AuditFailure(stage: "self-seed-platform")
                #endif
            }

            let ownedRoot = try validateOwnedClone(runID: runID)
            let journalRoot = ownedRoot.appendingPathComponent(
                journalDirectoryName,
                isDirectory: true
            )
            let store = JournalStore(rootURL: journalRoot, deviceName: "photo-audit")
            let entries = try store.loadEntries() + store.loadTrashEntries()
            let allReferences = entries.flatMap { $0.sidecar.mediaRefs }
            let photoKitReferences = allReferences.filter {
                $0.externalPath == nil && $0.mediaType != .unknown
            }
            let uniqueReferences = uniqueMediaReferences(photoKitReferences)
            let sampledReferences = boundedReferenceSample(uniqueReferences)
            let ambiguity = ambiguousMetadataCounts(in: uniqueReferences)

            var exactResolvedCount = 0
            var metadataResolvedCount = 0
            var unresolvedCount = 0
            var resolvedAssets: [PHAsset] = []
            var seenLocalIdentifiers: Set<String> = []

            for reference in sampledReferences {
                let exactIdentifier = library.resolveLocalIdentifier(for: reference)
                let asset = library.fetchAsset(for: reference)
                guard let asset else {
                    unresolvedCount += 1
                    continue
                }
                if exactIdentifier == nil {
                    metadataResolvedCount += 1
                } else {
                    exactResolvedCount += 1
                }
                if seenLocalIdentifiers.insert(asset.localIdentifier).inserted {
                    resolvedAssets.append(asset)
                }
            }

            if resolvedAssets.count < maximumThumbnailSampleCount {
                appendFallbackAssets(
                    to: &resolvedAssets,
                    seenLocalIdentifiers: &seenLocalIdentifiers,
                    maximumCount: maximumThumbnailSampleCount
                )
            }
            let thumbnailAssets = Array(
                resolvedAssets.prefix(maximumThumbnailSampleCount)
            )

            var viewportResults: [ThumbnailResult] = []
            var qualityResults: [ThumbnailResult] = []
            var networkAttemptCount = 0
            var networkRecoveredCount = 0
            for asset in thumbnailAssets {
                let viewport = await viewportThumbnail(
                    for: asset,
                    networkAccessAllowed: false,
                    timeoutSeconds: 2
                )
                viewportResults.append(viewport)

                let localQuality = await qualityThumbnail(
                    for: asset,
                    networkAccessAllowed: false,
                    timeoutSeconds: 2
                )
                guard !localQuality.succeeded && allowNetworkAccess else {
                    qualityResults.append(localQuality)
                    continue
                }

                networkAttemptCount += 1
                let networkQuality = await qualityThumbnail(
                    for: asset,
                    networkAccessAllowed: true,
                    timeoutSeconds: 8
                )
                qualityResults.append(networkQuality)
                if networkQuality.succeeded {
                    networkRecoveredCount += 1
                }
            }

            let qualitySuccessfulAssets = zip(thumbnailAssets, qualityResults)
                .compactMap { asset, result in result.succeeded ? asset : nil }
            var warmResults: [ThumbnailResult] = []
            for asset in qualitySuccessfulAssets {
                warmResults.append(await qualityThumbnail(
                    for: asset,
                    networkAccessAllowed: false,
                    timeoutSeconds: 2
                ))
            }

            let viewportSuccessCount = viewportResults.filter {
                $0.succeeded && $0.elapsedMilliseconds <= 2_000
            }.count
            let viewportSuccessPercent = viewportResults.isEmpty
                ? 0
                : (Double(viewportSuccessCount) / Double(viewportResults.count)) * 100
            let localSuccessCount = viewportResults.filter(\.succeeded).count
            let warmSuccesses = warmResults.filter(\.succeeded)
            let warmP95 = percentile95(
                warmSuccesses.map(\.elapsedMilliseconds)
            )
            let warmBudgetEvaluated = warmSuccesses.count >= minimumWarmSampleCount
            let qualityEdges = qualityResults.compactMap { result in
                result.succeeded ? result.minimumPixelEdge : nil
            }
            let qualityPassCount = qualityEdges.filter { $0 >= 180 }.count

            if selfSeedClone {
                try removeOwnedClone(runID: runID)
                selfSeedCleanupRequired = false
            }

            emit(Payload(
                ok: true,
                action: action.rawValue,
                platform: platformName,
                bundleIdentifier: bundleIdentifier,
                runDigest: sha256(runID.uuidString),
                permissionState: permission.rawValue,
                authorizationRequested: false,
                networkAccessAllowed: allowNetworkAccess,
                dataGateExecuted: true,
                photosVisibleAssetCount: visibleCounts.all,
                photosVisiblePhotoCount: visibleCounts.photos,
                photosVisibleVideoCount: visibleCounts.videos,
                journalEntryCount: entries.count,
                journalMediaReferenceCount: allReferences.count,
                journalPhotoKitReferenceCount: uniqueReferences.count,
                journalSampledReferenceCount: sampledReferences.count,
                journalExactResolvedCount: exactResolvedCount,
                journalMetadataResolvedCount: metadataResolvedCount,
                journalUnresolvedCount: unresolvedCount,
                ambiguousJournalMetadataGroupCount: ambiguity.groups,
                ambiguousJournalReferenceCount: ambiguity.references,
                thumbnailSampleCount: viewportResults.count,
                localThumbnailSuccessCount: localSuccessCount,
                localThumbnailUnavailableCount: viewportResults.count - localSuccessCount,
                networkThumbnailAttemptCount: networkAttemptCount,
                networkThumbnailRecoveredCount: networkRecoveredCount,
                viewportSuccessWithinTwoSecondsCount: viewportSuccessCount,
                viewportSuccessWithinTwoSecondsPercent: viewportSuccessPercent,
                viewportLatencyP95Milliseconds: percentile95(
                    viewportResults.filter(\.succeeded).map(\.elapsedMilliseconds)
                ) ?? 0,
                warmThumbnailSuccessCount: warmSuccesses.count,
                warmThumbnailLatencyP95Milliseconds: warmP95 ?? 0,
                warmThumbnailBudgetEvaluated: warmBudgetEvaluated,
                warmThumbnailUnder100Milliseconds: warmBudgetEvaluated
                    && (warmP95 ?? .infinity) < 100,
                qualityEvaluatedCount: qualityEdges.count,
                qualityPassCount: qualityPassCount,
                minimumReturnedPixelEdge: qualityEdges.min() ?? 0,
                photosMutationAttempted: false,
                realJournalMutationAttempted: false,
                elapsedMilliseconds: elapsedMilliseconds(since: startedAt)
            ))
            return 0
        } catch let failure as AuditFailure {
            fputs(
                "LOCALJOURNAL_PHOTOKIT_AUDIT_ERROR stage=\(failure.stage)\n",
                stderr
            )
            fflush(stderr)
            return failure.exitCode
        } catch {
            fputs("LOCALJOURNAL_PHOTOKIT_AUDIT_ERROR stage=unexpected\n", stderr)
            fflush(stderr)
            return 2
        }
    }

    private static func emptyPayload(
        action: Action,
        runID: UUID,
        permission: PhotoPermissionState,
        authorizationRequested: Bool,
        elapsedMilliseconds: Double
    ) -> Payload {
        Payload(
            ok: true,
            action: action.rawValue,
            platform: platformName,
            bundleIdentifier: allowedBundleIdentifier,
            runDigest: sha256(runID.uuidString),
            permissionState: permission.rawValue,
            authorizationRequested: authorizationRequested,
            networkAccessAllowed: false,
            dataGateExecuted: false,
            photosVisibleAssetCount: 0,
            photosVisiblePhotoCount: 0,
            photosVisibleVideoCount: 0,
            journalEntryCount: 0,
            journalMediaReferenceCount: 0,
            journalPhotoKitReferenceCount: 0,
            journalSampledReferenceCount: 0,
            journalExactResolvedCount: 0,
            journalMetadataResolvedCount: 0,
            journalUnresolvedCount: 0,
            ambiguousJournalMetadataGroupCount: 0,
            ambiguousJournalReferenceCount: 0,
            thumbnailSampleCount: 0,
            localThumbnailSuccessCount: 0,
            localThumbnailUnavailableCount: 0,
            networkThumbnailAttemptCount: 0,
            networkThumbnailRecoveredCount: 0,
            viewportSuccessWithinTwoSecondsCount: 0,
            viewportSuccessWithinTwoSecondsPercent: 0,
            viewportLatencyP95Milliseconds: 0,
            warmThumbnailSuccessCount: 0,
            warmThumbnailLatencyP95Milliseconds: 0,
            warmThumbnailBudgetEvaluated: false,
            warmThumbnailUnder100Milliseconds: false,
            qualityEvaluatedCount: 0,
            qualityPassCount: 0,
            minimumReturnedPixelEdge: 0,
            photosMutationAttempted: false,
            realJournalMutationAttempted: false,
            elapsedMilliseconds: elapsedMilliseconds
        )
    }

    private static func validateOwnedClone(runID: UUID) throws -> URL {
        guard let documentsRoot = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            throw AuditFailure(stage: "documents-unavailable")
        }
        let auditParent = documentsRoot.appendingPathComponent(
            auditDirectoryName,
            isDirectory: true
        )
        let ownedRoot = auditParent.appendingPathComponent(
            runID.uuidString,
            isDirectory: true
        )
        let journalRoot = ownedRoot.appendingPathComponent(
            journalDirectoryName,
            isDirectory: true
        )
        guard ownedRoot.deletingLastPathComponent() == auditParent,
              auditParent.deletingLastPathComponent() == documentsRoot,
              journalRoot.deletingLastPathComponent() == ownedRoot
        else {
            throw AuditFailure(stage: "root-boundary")
        }

        let ownerURL = ownedRoot.appendingPathComponent(ownerFilename)
        let ownerData = try Data(contentsOf: ownerURL)
        let observedOwner = try JSONDecoder().decode(Owner.self, from: ownerData)
        let expectedOwner = Owner(
            schemaVersion: 1,
            runID: runID,
            bundleIdentifier: allowedBundleIdentifier
        )
        guard observedOwner == expectedOwner else {
            throw AuditFailure(stage: "ownership-marker")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: journalRoot.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw AuditFailure(stage: "clone-unavailable")
        }
        return ownedRoot
    }

    #if os(macOS)
    private static func prepareOwnedCloneFromProduction(runID: UUID) throws {
        let fileManager = FileManager.default
        let ownedRoot = try ownedCloneRoot(runID: runID, fileManager: fileManager)
        let auditParent = ownedRoot.deletingLastPathComponent()
        guard !fileManager.fileExists(atPath: ownedRoot.path) else {
            throw AuditFailure(stage: "self-seed-root-exists")
        }

        let sourceRoot = JournalStore.appICloudRootURL(fileManager: fileManager)
            ?? JournalStore.macAppICloudRootFallbackURL(fileManager: fileManager)
        guard JournalStore.isAppICloudContainerRoot(
            sourceRoot,
            fileManager: fileManager
        ) else {
            throw AuditFailure(stage: "self-seed-source-boundary")
        }
        let sourceDigestBefore = try treeDigest(
            at: sourceRoot,
            fileManager: fileManager
        )

        try fileManager.createDirectory(
            at: auditParent,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: ownedRoot,
            withIntermediateDirectories: false
        )
        do {
            let owner = Owner(
                schemaVersion: 1,
                runID: runID,
                bundleIdentifier: allowedBundleIdentifier
            )
            let ownerData = try JSONEncoder().encode(owner)
            try ownerData.write(
                to: ownedRoot.appendingPathComponent(ownerFilename),
                options: .atomic
            )
            let journalRoot = ownedRoot.appendingPathComponent(
                journalDirectoryName,
                isDirectory: true
            )
            try PhotoKitAuditExclusiveClone.copyExclusively(
                from: sourceRoot,
                to: journalRoot,
                fileManager: fileManager
            )
            let cloneDigest = try treeDigest(
                at: journalRoot,
                fileManager: fileManager
            )
            let sourceDigestAfter = try treeDigest(
                at: sourceRoot,
                fileManager: fileManager
            )
            guard sourceDigestBefore == cloneDigest,
                  sourceDigestBefore == sourceDigestAfter
            else {
                throw AuditFailure(stage: "self-seed-digest")
            }
        } catch {
            try? removeOwnedClone(runID: runID)
            throw error
        }
    }
    #endif

    private static func removeOwnedClone(runID: UUID) throws {
        let fileManager = FileManager.default
        let ownedRoot = try ownedCloneRoot(runID: runID, fileManager: fileManager)
        let ownerURL = ownedRoot.appendingPathComponent(ownerFilename)
        let ownerData = try Data(contentsOf: ownerURL)
        let owner = try JSONDecoder().decode(Owner.self, from: ownerData)
        guard owner == Owner(
            schemaVersion: 1,
            runID: runID,
            bundleIdentifier: allowedBundleIdentifier
        ) else {
            throw AuditFailure(stage: "self-seed-cleanup-owner")
        }
        try fileManager.removeItem(at: ownedRoot)
        let auditParent = ownedRoot.deletingLastPathComponent()
        if (try? fileManager.contentsOfDirectory(atPath: auditParent.path).isEmpty) == true {
            try? fileManager.removeItem(at: auditParent)
        }
    }

    private static func removeOwnedCloneIfPresent(runID: UUID) throws {
        let fileManager = FileManager.default
        let ownedRoot = try ownedCloneRoot(runID: runID, fileManager: fileManager)
        guard fileManager.fileExists(atPath: ownedRoot.path) else { return }
        try removeOwnedClone(runID: runID)
    }

    private static func ownedCloneRoot(
        runID: UUID,
        fileManager: FileManager
    ) throws -> URL {
        guard let documentsRoot = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            throw AuditFailure(stage: "documents-unavailable")
        }
        let auditParent = documentsRoot.appendingPathComponent(
            auditDirectoryName,
            isDirectory: true
        )
        let ownedRoot = auditParent.appendingPathComponent(
            runID.uuidString,
            isDirectory: true
        )
        guard ownedRoot.deletingLastPathComponent() == auditParent,
              auditParent.deletingLastPathComponent() == documentsRoot
        else {
            throw AuditFailure(stage: "root-boundary")
        }
        return ownedRoot
    }

    private static func treeDigest(
        at root: URL,
        fileManager: FileManager
    ) throws -> Data {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
        ]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            throw AuditFailure(stage: "self-seed-enumeration")
        }
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath + "/"
        var items: [(path: String, url: URL, directory: Bool)] = []
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else {
                throw AuditFailure(stage: "self-seed-enumeration-boundary")
            }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true,
                  values.isDirectory == true || values.isRegularFile == true
            else {
                throw AuditFailure(stage: "self-seed-item-type")
            }
            items.append((
                String(path.dropFirst(prefix.count)),
                url,
                values.isDirectory == true
            ))
        }
        items.sort { $0.path < $1.path }
        var hasher = SHA256()
        for item in items {
            let typeMarker: [UInt8] = item.directory ? [0x44] : [0x46]
            hasher.update(data: Data(typeMarker))
            let pathData = Data(item.path.utf8)
            Swift.withUnsafeBytes(of: UInt64(pathData.count).bigEndian) {
                hasher.update(data: Data($0))
            }
            hasher.update(data: pathData)
            if !item.directory {
                let data = try Data(contentsOf: item.url, options: .mappedIfSafe)
                Swift.withUnsafeBytes(of: UInt64(data.count).bigEndian) {
                    hasher.update(data: Data($0))
                }
                hasher.update(data: Data(SHA256.hash(data: data)))
            }
        }
        return Data(hasher.finalize())
    }

    private static func uniqueMediaReferences(_ refs: [MediaRef]) -> [MediaRef] {
        var seen: Set<String> = []
        return refs.filter { seen.insert($0.stableKey).inserted }
    }

    private static func boundedReferenceSample(_ refs: [MediaRef]) -> [MediaRef] {
        let videos = refs.filter { $0.mediaType == .video }
        let photos = refs.filter { $0.mediaType == .photo }
        let videoLimit = min(30, maximumJournalReferenceSampleCount)
        var sample = Array(videos.prefix(videoLimit))
        sample.append(contentsOf: photos.prefix(
            maximumJournalReferenceSampleCount - sample.count
        ))
        if sample.count < maximumJournalReferenceSampleCount {
            let included = Set(sample.map(\.stableKey))
            sample.append(contentsOf: refs.lazy.filter {
                !included.contains($0.stableKey)
            }.prefix(maximumJournalReferenceSampleCount - sample.count))
        }
        return sample
    }

    private static func ambiguousMetadataCounts(
        in refs: [MediaRef]
    ) -> (groups: Int, references: Int) {
        var groups: [String: Int] = [:]
        for ref in refs {
            let creationSecond = ref.creationDate.map {
                Int($0.timeIntervalSince1970.rounded())
            } ?? -1
            let key = [
                ref.mediaType.rawValue,
                String(creationSecond),
                String(ref.pixelWidth ?? -1),
                String(ref.pixelHeight ?? -1),
                String(Int((ref.duration ?? -1).rounded())),
                ref.filename?.lowercased() ?? "",
            ].joined(separator: "|")
            groups[key, default: 0] += 1
        }
        let ambiguous = groups.values.filter { $0 > 1 }
        return (ambiguous.count, ambiguous.reduce(0, +))
    }

    private static func visibleAssetCounts() -> (
        all: Int,
        photos: Int,
        videos: Int
    ) {
        (
            PHAsset.fetchAssets(with: nil).count,
            PHAsset.fetchAssets(with: .image, options: nil).count,
            PHAsset.fetchAssets(with: .video, options: nil).count
        )
    }

    private static func appendFallbackAssets(
        to assets: inout [PHAsset],
        seenLocalIdentifiers: inout Set<String>,
        maximumCount: Int
    ) {
        var appendedAssets: [PHAsset] = []
        var observedIdentifiers = seenLocalIdentifiers
        let remainingCount = max(0, maximumCount - assets.count)
        guard remainingCount > 0 else { return }
        let options = PHFetchOptions()
        options.sortDescriptors = [
            NSSortDescriptor(key: "creationDate", ascending: false),
        ]
        let result = PHAsset.fetchAssets(with: options)
        result.enumerateObjects { asset, _, stop in
            guard appendedAssets.count < remainingCount else {
                stop.pointee = true
                return
            }
            guard asset.mediaType == .image || asset.mediaType == .video else {
                return
            }
            if observedIdentifiers.insert(asset.localIdentifier).inserted {
                appendedAssets.append(asset)
            }
        }
        assets.append(contentsOf: appendedAssets)
        seenLocalIdentifiers = observedIdentifiers
    }

    private static func viewportThumbnail(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval
    ) async -> ThumbnailResult {
        await thumbnail(
            for: asset,
            networkAccessAllowed: networkAccessAllowed,
            timeoutSeconds: timeoutSeconds,
            deliveryMode: .fastFormat,
            resizeMode: .fast
        )
    }

    private static func qualityThumbnail(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval
    ) async -> ThumbnailResult {
        await thumbnail(
            for: asset,
            networkAccessAllowed: networkAccessAllowed,
            timeoutSeconds: timeoutSeconds,
            deliveryMode: .highQualityFormat,
            resizeMode: .exact
        )
    }

    private static func thumbnail(
        for asset: PHAsset,
        networkAccessAllowed: Bool,
        timeoutSeconds: TimeInterval,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        resizeMode: PHImageRequestOptionsResizeMode
    ) async -> ThumbnailResult {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let loaded = await PhotoKitPreviewLoader.image(
            for: asset,
            targetSize: thumbnailTargetSize,
            contentMode: .aspectFill,
            deliveryMode: deliveryMode,
            resizeMode: resizeMode,
            isNetworkAccessAllowed: networkAccessAllowed,
            timeoutSeconds: timeoutSeconds
        ).value
        return ThumbnailResult(
            succeeded: loaded != nil,
            elapsedMilliseconds: elapsedMilliseconds(since: startedAt),
            minimumPixelEdge: loaded.flatMap(minimumPixelEdge)
        )
    }

    private static func minimumPixelEdge(_ image: PlatformImage) -> Int? {
        #if os(macOS)
        let edges = image.representations.compactMap { representation -> Int? in
            let edge = min(representation.pixelsWide, representation.pixelsHigh)
            return edge > 0 ? edge : nil
        }
        return edges.max()
        #else
        let width = Int((image.size.width * image.scale).rounded())
        let height = Int((image.size.height * image.scale).rounded())
        let edge = min(width, height)
        return edge > 0 ? edge : nil
        #endif
    }

    private static func percentile95(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let index = max(
            0,
            min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
        )
        return sorted[index]
    }

    private static func elapsedMilliseconds(since startedAt: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static var platformName: String {
        #if os(macOS)
        "macOS"
        #else
        "iPhone"
        #endif
    }

    private static func emit(_ payload: Payload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8)
        else { return }
        print("LOCALJOURNAL_PHOTOKIT_AUDIT_BEGIN")
        print(json)
        print("LOCALJOURNAL_PHOTOKIT_AUDIT_END")
        fflush(stdout)
    }
}
#endif
