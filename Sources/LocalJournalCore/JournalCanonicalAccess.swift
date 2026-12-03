import Darwin
import Foundation

public enum JournalDescriptorRootIdentityError: Error, Equatable, Sendable {
    case unavailableOrUnsafeRoot
}

public extension JournalRootID {
    /// Returns a path- and bookmark-independent identity for the exact root
    /// directory opened by the descriptor-anchored filesystem adapter.
    ///
    /// The input is a fixed-width, versioned encoding of device, inode, and
    /// filesystem ID. The raw values are immediately domain-separated and
    /// SHA-256 hashed by `JournalRootID`; none are retained or persisted. A
    /// missing root, non-directory, final/ancestor symlink, or identity race is
    /// rejected without exposing the path in the public error.
    static func descriptorAnchored(at rootURL: URL) throws -> JournalRootID {
        do {
            let fileSystem = try POSIXJournalFileSystem(rootURL: rootURL)
            guard try fileSystem.itemType(at: rootURL) == .directory,
                  let identity = fileSystem.rootIdentity else {
                throw JournalDescriptorRootIdentityError.unavailableOrUnsafeRoot
            }
            return JournalRootID(fileSystemRootIdentity: identity)
        } catch {
            throw JournalDescriptorRootIdentityError.unavailableOrUnsafeRoot
        }
    }

    /// Deterministic opaque identity for an already validated descriptor root.
    init(fileSystemRootIdentity identity: JournalFileSystemRootIdentity) {
        var material = Data("LocalJournalDescriptorRootIdentityV2\0".utf8)
        Self.append(identity.volumeDevice, to: &material)
        Self.append(identity.inode, to: &material)
        Self.append(identity.fileSystemIDHigh, to: &material)
        Self.append(identity.fileSystemIDLow, to: &material)
        Self.append(identity.birthTimeSeconds, to: &material)
        Self.append(identity.birthTimeNanoseconds, to: &material)
        Self.append(identity.generation, to: &material)
        self.init(identityMaterial: material)
    }

    private static func append<Integer: FixedWidthInteger>(
        _ value: Integer,
        to data: inout Data
    ) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}

/// A privacy-safe description of one canonical journal access. URLs are used
/// only at the file-coordination boundary and are never retained in failures or
/// diagnostics.
public struct JournalCanonicalAccessIntent: Equatable, Sendable {
    public enum Access: Equatable, Hashable, Sendable {
        case read
        case write(WritePurpose)
    }

    public enum WritePurpose: Equatable, Hashable, Sendable {
        /// Changes descendants of an existing canonical directory. This is
        /// used for first-entry or move destination namespace creation.
        case namespace
        /// Creates a canonical item which is expected not to exist yet.
        case create
        /// Updates a canonical derived item which may or may not exist.
        case createOrReplace
        /// Replaces the contents of an existing canonical item.
        case replace
        /// Coordinates the source side of a canonical move.
        case moveSource
        /// Deletes an existing canonical item.
        case delete
    }

    public var url: URL
    public var access: Access

    public init(url: URL, access: Access) {
        self.url = url.standardizedFileURL
        self.access = access
    }
}

/// Exact canonical intent plan for one repository operation. Plans contain no
/// app-local recovery or lock URL.
struct JournalCanonicalAccessPlan: Equatable, Sendable {
    let intents: [JournalCanonicalAccessIntent]

    static func snapshot(rootURL: URL) -> JournalCanonicalAccessPlan {
        JournalCanonicalAccessPlan(
            intents: [JournalCanonicalAccessIntent(url: rootURL, access: .read)]
        )
    }

    static func recovery(rootURL: URL) -> JournalCanonicalAccessPlan {
        JournalCanonicalAccessPlan(
            intents: [
                JournalCanonicalAccessIntent(
                    url: rootURL,
                    access: .write(.namespace)
                ),
            ]
        )
    }

    static func mutation(
        rootURL: URL,
        operation: JournalRepositoryOperation,
        capabilityReadIntents: [JournalCanonicalAccessIntent] = []
    ) -> JournalCanonicalAccessPlan {
        // Current CAS validation enumerates the canonical snapshot while under
        // the writer lock. Coordinate that read/write namespace for every
        // mutation, then add exact pair/index intents for File Provider intent
        // coverage and correct move/delete semantics.
        var intents: [JournalCanonicalAccessIntent] = [
            namespaceIntent(rootURL: rootURL),
        ]
        switch operation {
        case .create(let command):
            intents += pairIntents(
                rootURL: rootURL,
                locator: command.locator,
                access: .write(.create)
            )
        case .save(let command):
            intents += pairIntents(
                rootURL: rootURL,
                locator: command.expectedRevision.locator,
                access: .write(.replace)
            )
        case .setStarred(let command):
            intents += pairIntents(
                rootURL: rootURL,
                locator: command.expectedRevision.locator,
                access: .write(.replace)
            )
        case .media(let command):
            intents += pairIntents(
                rootURL: rootURL,
                locator: command.expectedRevision.locator,
                access: .write(.replace)
            )
        case .lifecycle(let command):
            switch command.action {
            case .move(let target):
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: command.expectedRevision.locator,
                    access: .write(.moveSource)
                )
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: target,
                    access: .write(.create)
                )
            case .moveToTrash, .restoreFromTrash:
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: command.expectedRevision.locator,
                    access: .write(.replace)
                )
            case .deletePermanently:
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: command.expectedRevision.locator,
                    access: .write(.delete)
                )
            }
        case .batch(let command):
            let purpose: JournalCanonicalAccessIntent.WritePurpose =
                command.action == .deletePermanently ? .delete : .replace
            for target in command.targets.sorted(by: {
                $0.entryID.description < $1.entryID.description
            }) {
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: target.expectedRevision.locator,
                    access: .write(purpose)
                )
            }
        case .resolveBranchConflict(let command):
            for locator in command.expectedLocators {
                let purpose: JournalCanonicalAccessIntent.WritePurpose
                switch command.resolution {
                case .snapshot(let content) where content.locator == locator:
                    purpose = .createOrReplace
                case .snapshot, .tombstone:
                    purpose = .delete
                }
                intents += pairIntents(
                    rootURL: rootURL,
                    locator: locator,
                    access: .write(purpose)
                )
            }
        }
        intents += legacyIndexIntents(rootURL: rootURL)
        // A live writer fence reads capability state below the same root. The
        // mutation namespace write already coordinates that URL, so emitting a
        // second read intent for it is both redundant and rejected by some
        // File Provider implementations. Additional fence intents are reads by
        // contract; the writer validates that contract before building a plan.
        var coordinatedPaths = Set(intents.map { $0.url.standardizedFileURL.path })
        for intent in capabilityReadIntents {
            let path = intent.url.standardizedFileURL.path
            guard coordinatedPaths.insert(path).inserted else { continue }
            intents.append(intent)
        }
        return JournalCanonicalAccessPlan(intents: intents)
    }

    private static func namespaceIntent(
        rootURL: URL
    ) -> JournalCanonicalAccessIntent {
        JournalCanonicalAccessIntent(
            url: rootURL,
            access: .write(.namespace)
        )
    }

    private static func pairIntents(
        rootURL: URL,
        locator: StorageLocator,
        access: JournalCanonicalAccessIntent.Access
    ) -> [JournalCanonicalAccessIntent] {
        let parts = locator.dateString.split(separator: "-")
        let month = rootURL.appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
        let base = month.appendingPathComponent(locator.storageBasename)
        return [
            JournalCanonicalAccessIntent(
                url: base.appendingPathExtension("md"),
                access: access
            ),
            JournalCanonicalAccessIntent(
                url: base.appendingPathExtension("json"),
                access: access
            ),
        ]
    }

    private static func legacyIndexIntents(
        rootURL: URL
    ) -> [JournalCanonicalAccessIntent] {
        ["entries-index.json", "trashed-entries-index.json"].map { filename in
            JournalCanonicalAccessIntent(
                url: rootURL.appendingPathComponent(filename),
                access: .write(.createOrReplace)
            )
        }
    }
}

/// Defense in depth at the repository boundary. Even an injected or buggy
/// coordinator cannot redirect the accessor to a different root or relative
/// item. Calling `itemType` also revalidates the retained root descriptor.
func validateCoordinatedCanonicalAccess(
    requested: [JournalCanonicalAccessIntent],
    updated: [JournalCanonicalAccessIntent],
    rootURL: URL,
    fileSystem: any JournalFileSystem
) throws {
    guard requested.count == updated.count else {
        throw JournalCanonicalAccessFailure(reason: .staleRoot)
    }
    let root = rootURL.standardizedFileURL
    let rootIsDirectory: Bool
    do {
        rootIsDirectory = try fileSystem.itemType(at: root) == .directory
    } catch {
        throw JournalCanonicalAccessFailure(reason: .staleRoot)
    }
    guard rootIsDirectory else {
        throw JournalCanonicalAccessFailure(reason: .staleRoot)
    }
    let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
    for (original, coordinated) in zip(requested, updated) {
        let originalURL = original.url.standardizedFileURL
        let updatedURL = coordinated.url.standardizedFileURL
        guard original.access == coordinated.access,
              updatedURL.isFileURL,
              (updatedURL.path == root.path || updatedURL.path.hasPrefix(prefix)),
              updatedURL.path == originalURL.path else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
    }
}

/// Redacted failures from the canonical coordination boundary. This type has
/// no path, filename, title, body, device-name, or underlying-error field.
public struct JournalCanonicalAccessFailure: Error, LocalizedError, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case temporarilyUnavailable
        case permissionDenied
        case cancelled
        case staleRoot
    }

    public let reason: Reason

    public init(reason: Reason) {
        self.reason = reason
    }

    public var errorDescription: String? {
        switch reason {
        case .temporarilyUnavailable:
            return "Journal data is temporarily unavailable. Please try again."
        case .permissionDenied:
            return "Journal access was denied. Check the selected folder permission."
        case .cancelled:
            return "Journal access was cancelled before it began."
        case .staleRoot:
            return "The selected journal location changed and must be reopened."
        }
    }

    /// A retryable, content-free diagnostic suitable for repository/UI state.
    public var diagnosticIssue: JournalIssue {
        let kind: JournalIssue.Kind
        switch reason {
        case .permissionDenied:
            kind = .permissionDenied
        case .temporarilyUnavailable, .cancelled:
            kind = .temporarilyUnavailable
        case .staleRoot:
            kind = .rootIdentityChanged
        }
        return JournalIssue(entryID: nil, kind: kind, component: .root)
    }
}

/// Injection boundary around canonical journal access. Implementations must
/// grant all intents before invoking `accessor`. The repository deliberately
/// acquires its root-scoped flock only inside this callback, establishing the
/// global ordering: file coordination -> repository lock -> CAS/transaction.
public protocol JournalCanonicalAccessCoordinating: Sendable {
    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value
}

/// Used only by the public compatibility reader and narrow unit-test seams.
/// Mutation-capable production repositories receive the NSFileCoordinator
/// implementation from `JournalRepositoryComposition`.
struct UncoordinatedJournalCanonicalAccess: JournalCanonicalAccessCoordinating {
    func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        do {
            try Task.checkCancellation()
        } catch {
            throw JournalCanonicalAccessFailure(reason: .cancelled)
        }
        return try accessor(intents)
    }
}

/// Production canonical access backed by `NSFileCoordinator` and a retained,
/// descriptor-anchored root identity.
///
/// The coordinator may return updated intent URLs. LocalJournal rejects any
/// namespace change, even one which remains below the root, because CAS tokens
/// and transaction mutations name the original relative locations. Continuing
/// would coordinate one item while reading or writing another. Root or path
/// substitution therefore becomes a typed stale-root failure.
public final class NSFileCoordinatorJournalCanonicalAccess:
    JournalCanonicalAccessCoordinating,
    @unchecked Sendable
{
    private let rootURL: URL
    private let fileSystem: POSIXJournalFileSystem
    private let expectedRootIdentity: JournalFileSystemRootIdentity
    private let postAccessorValidation: (@Sendable () throws -> Void)?

    init(
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem,
        postAccessorValidation: (@Sendable () throws -> Void)? = nil
    ) throws {
        let standardizedRoot = rootURL.standardizedFileURL
        guard try fileSystem.itemType(at: standardizedRoot) == .directory,
              let rootIdentity = fileSystem.rootIdentity else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
        self.rootURL = standardizedRoot
        self.fileSystem = fileSystem
        self.expectedRootIdentity = rootIdentity
        self.postAccessorValidation = postAccessorValidation
    }

    public func coordinate<Value: Sendable>(
        intents: [JournalCanonicalAccessIntent],
        accessor: @escaping @Sendable ([JournalCanonicalAccessIntent]) throws -> Value
    ) async throws -> Value {
        do {
            try Task.checkCancellation()
        } catch {
            throw JournalCanonicalAccessFailure(reason: .cancelled)
        }
        let requested = try normalizedAndValidated(intents)
        try validateRootIdentity()

        let foundationBundle = try FoundationIntentBundle(
            requested: requested,
            rootURL: rootURL,
            fileSystem: fileSystem
        )
        let queue = OperationQueue()
        queue.name = "LocalJournal.CanonicalFileCoordination"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        let coordinator = FoundationCoordinatorBox(
            coordinator: NSFileCoordinator(filePresenter: nil)
        )
        let state = CoordinationState<Value>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                coordinator.coordinator.coordinate(
                    with: foundationBundle.intents,
                    queue: queue
                ) { [self] error in
                    if let error {
                        state.finishWaiting(
                            .failure(Self.redactedFailure(for: error))
                        )
                        return
                    }
                    guard state.beginAccess() else { return }

                    let result: Result<Value, Error>
                    do {
                        try validateUpdatedCoordination(
                            foundationBundle,
                            foundationIntents: foundationBundle.intents
                        )
                        try validateRootIdentity()
                        let value = try accessor(requested)
                        do {
                            try validateRootIdentity()
                            try postAccessorValidation?()
                        } catch {
                            // The accessor ran while at least one canonical
                            // write intent was granted. A stale/disconnected
                            // root discovered afterward cannot prove whether
                            // its transaction committed, so repository callers
                            // must reconcile instead of reporting terminal
                            // failure. Pre-access validation still uses the
                            // ordinary typed canonical failure path.
                            if requested.contains(where: Self.isWriteIntent) {
                                throw JournalTransactionError.operationOutcomePending
                            }
                            throw error
                        }
                        result = .success(value)
                    } catch let failure as JournalCanonicalAccessFailure {
                        result = .failure(failure)
                    } catch is CancellationError {
                        result = .failure(
                            JournalCanonicalAccessFailure(reason: .cancelled)
                        )
                    } catch {
                        result = .failure(error)
                    }
                    state.finishAccess(result)
                }
            }
        } onCancel: {
            state.cancelBeforeAccess()
            coordinator.coordinator.cancel()
        }
    }

    private func normalizedAndValidated(
        _ intents: [JournalCanonicalAccessIntent]
    ) throws -> [JournalCanonicalAccessIntent] {
        guard !intents.isEmpty else {
            throw JournalCanonicalAccessFailure(reason: .temporarilyUnavailable)
        }
        return try intents.map { intent in
            let normalized = JournalCanonicalAccessIntent(
                url: intent.url,
                access: intent.access
            )
            try validateInsideRoot(normalized.url)
            return normalized
        }
    }

    private func validateUpdatedCoordination(
        _ bundle: FoundationIntentBundle,
        foundationIntents: [NSFileAccessIntent]
    ) throws {
        guard bundle.coordinationTargets.count == foundationIntents.count else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
        for (target, foundation) in zip(
            bundle.coordinationTargets,
            foundationIntents
        ) {
            let updatedURL = foundation.url.standardizedFileURL
            try validateInsideRoot(updatedURL)
            guard updatedURL.path == target.url.path else {
                throw JournalCanonicalAccessFailure(reason: .staleRoot)
            }
        }
    }

    private func validateInsideRoot(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        guard standardized.isFileURL, standardized.path.hasPrefix("/") else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
        if standardized.path == rootURL.path { return }
        let prefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard standardized.path.hasPrefix(prefix) else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
    }

    private func validateRootIdentity() throws {
        do {
            guard try fileSystem.itemType(at: rootURL) == .directory,
                  fileSystem.rootIdentity == expectedRootIdentity else {
                throw JournalCanonicalAccessFailure(reason: .staleRoot)
            }
        } catch is JournalCanonicalAccessFailure {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        } catch {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
    }

    fileprivate static func foundationIntent(
        for intent: JournalCanonicalAccessIntent
    ) -> NSFileAccessIntent {
        switch intent.access {
        case .read:
            return .readingIntent(with: intent.url, options: .withoutChanges)
        case .write(let purpose):
            let options: NSFileCoordinator.WritingOptions
            switch purpose {
            case .namespace, .create, .createOrReplace:
                options = []
            case .replace:
                options = .forReplacing
            case .moveSource:
                options = .forMoving
            case .delete:
                options = .forDeleting
            }
            return .writingIntent(with: intent.url, options: options)
        }
    }

    private static func isWriteIntent(_ intent: JournalCanonicalAccessIntent) -> Bool {
        if case .write = intent.access { return true }
        return false
    }

    private static func redactedFailure(for error: Error) -> JournalCanonicalAccessFailure {
        if error is CancellationError {
            return JournalCanonicalAccessFailure(reason: .cancelled)
        }
        let cocoa = error as NSError
        if cocoa.domain == NSPOSIXErrorDomain,
           (cocoa.code == Int(EACCES) || cocoa.code == Int(EPERM)) {
            return JournalCanonicalAccessFailure(reason: .permissionDenied)
        }
        if cocoa.domain == NSURLErrorDomain,
           cocoa.code == NSURLErrorCancelled {
            return JournalCanonicalAccessFailure(reason: .cancelled)
        }
        if cocoa.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: cocoa.code) {
            case .userCancelled:
                return JournalCanonicalAccessFailure(reason: .cancelled)
            case .fileReadNoPermission, .fileWriteNoPermission:
                return JournalCanonicalAccessFailure(reason: .permissionDenied)
            default:
                break
            }
        }
        return JournalCanonicalAccessFailure(reason: .temporarilyUnavailable)
    }
}

private final class FoundationIntentBundle: @unchecked Sendable {
    let coordinationTargets: [JournalCanonicalAccessIntent]
    let intents: [NSFileAccessIntent]

    init(
        requested: [JournalCanonicalAccessIntent],
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws {
        var targets: [JournalCanonicalAccessIntent] = []
        var seen: Set<CoordinationKey> = []
        for intent in requested {
            let target = try Self.coordinationTarget(
                for: intent,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
            let key = CoordinationKey(
                path: target.url.path,
                access: target.access
            )
            if seen.insert(key).inserted {
                targets.append(target)
            }
        }
        coordinationTargets = targets
        intents = targets.map(NSFileCoordinatorJournalCanonicalAccess.foundationIntent(for:))
    }

    private struct CoordinationKey: Hashable {
        var path: String
        var access: JournalCanonicalAccessIntent.Access
    }

    private static func coordinationTarget(
        for intent: JournalCanonicalAccessIntent,
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws -> JournalCanonicalAccessIntent {
        switch intent.access {
        case .write(.create):
            return try existingParentTarget(
                for: intent.url,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
        case .write(.createOrReplace):
            // The writer commits create-or-replace with an atomic rename in
            // the parent namespace. Coordinating the old file inode itself can
            // make NSFileCoordinator temporarily hide that namespace while
            // the accessor is trying to validate the retained root. Coordinate
            // the exact parent directory; CAS and the root lock still validate
            // the destination bytes and identity inside the accessor.
            return try existingParentTarget(
                for: intent.url,
                rootURL: rootURL,
                fileSystem: fileSystem
            )
        default:
            return intent
        }
    }

    private static func existingParentTarget(
        for targetURL: URL,
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem
    ) throws -> JournalCanonicalAccessIntent {
        let root = rootURL.standardizedFileURL
        let parent = targetURL.standardizedFileURL.deletingLastPathComponent()
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard parent.path == root.path || parent.path.hasPrefix(rootPrefix) else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
        let relativeParent = parent.path == root.path
            ? ""
            : String(parent.path.dropFirst(rootPrefix.count))
        var candidate = root
        var lastExistingDirectory = root
        for component in relativeParent.split(separator: "/") {
            candidate.appendPathComponent(String(component), isDirectory: true)
            switch try fileSystem.itemType(at: candidate) {
            case .directory:
                lastExistingDirectory = candidate
            case .missing:
                return JournalCanonicalAccessIntent(
                    url: lastExistingDirectory,
                    access: .write(.namespace)
                )
            default:
                throw JournalCanonicalAccessFailure(reason: .staleRoot)
            }
        }
        guard try fileSystem.itemType(at: root) == .directory else {
            throw JournalCanonicalAccessFailure(reason: .staleRoot)
        }
        return JournalCanonicalAccessIntent(
            url: lastExistingDirectory,
            access: .write(.namespace)
        )
    }
}

private final class FoundationCoordinatorBox: @unchecked Sendable {
    let coordinator: NSFileCoordinator

    init(coordinator: NSFileCoordinator) {
        self.coordinator = coordinator
    }
}

private final class CoordinationState<Value: Sendable>: @unchecked Sendable {
    private enum Phase: Equatable {
        case waiting
        case accessing
        case cancelled
        case completed
    }

    private let lock = NSLock()
    private var phase = Phase.waiting
    private var continuation: CheckedContinuation<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        let shouldResumeCancellation = lock.withLock { () -> Bool in
            switch phase {
            case .waiting:
                self.continuation = continuation
                return false
            case .cancelled:
                return true
            case .accessing, .completed:
                return true
            }
        }
        if shouldResumeCancellation {
            continuation.resume(
                throwing: JournalCanonicalAccessFailure(reason: .cancelled)
            )
            return false
        }
        return true
    }

    func beginAccess() -> Bool {
        lock.withLock {
            guard phase == .waiting else { return false }
            phase = .accessing
            return true
        }
    }

    func finishWaiting(_ result: Result<Value, Error>) {
        finish(result, expectedPhase: .waiting)
    }

    func finishAccess(_ result: Result<Value, Error>) {
        finish(result, expectedPhase: .accessing)
    }

    func cancelBeforeAccess() {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard phase == .waiting else { return nil }
            phase = .cancelled
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(
            throwing: JournalCanonicalAccessFailure(reason: .cancelled)
        )
    }

    private func finish(
        _ result: Result<Value, Error>,
        expectedPhase: Phase
    ) {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard phase == expectedPhase else { return nil }
            phase = .completed
            defer { self.continuation = nil }
            return self.continuation
        }
        guard let continuation else { return }
        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
