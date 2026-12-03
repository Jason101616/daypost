import Darwin
import Foundation

// Darwin also exposes a `flock` structure, which hides the C function from
// Swift name lookup. Bind the two-argument POSIX symbol explicitly.
@_silgen_name("flock")
private func journalRepositoryFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Filesystem identity for a validated journal root.
///
/// Device and inode make aliases converge within one mounted filesystem. No
/// journal path or device display name is retained in this identity.
package struct JournalRepositoryRootIdentity: Hashable, Sendable {
    let volumeDevice: UInt64
    let inode: UInt64
    let fileSystemIDHigh: UInt32
    let fileSystemIDLow: UInt32
    let birthTimeSeconds: Int64
    let birthTimeNanoseconds: Int64
    let generation: UInt32

    package init(
        volumeDevice: UInt64,
        inode: UInt64,
        fileSystemIDHigh: UInt32,
        fileSystemIDLow: UInt32,
        birthTimeSeconds: Int64,
        birthTimeNanoseconds: Int64,
        generation: UInt32
    ) {
        self.volumeDevice = volumeDevice
        self.inode = inode
        self.fileSystemIDHigh = fileSystemIDHigh
        self.fileSystemIDLow = fileSystemIDLow
        self.birthTimeSeconds = birthTimeSeconds
        self.birthTimeNanoseconds = birthTimeNanoseconds
        self.generation = generation
    }
}

/// Filesystem identity of the app-local repository support directory.
struct JournalRepositorySupportIdentity: Hashable, Sendable {
    let volumeDevice: UInt64
    let inode: UInt64
    let fileSystemIDHigh: UInt32
    let fileSystemIDLow: UInt32
    let birthTimeSeconds: Int64
    let birthTimeNanoseconds: Int64
    let generation: UInt32

    init(
        volumeDevice: UInt64,
        inode: UInt64,
        fileSystemIDHigh: UInt32,
        fileSystemIDLow: UInt32,
        birthTimeSeconds: Int64,
        birthTimeNanoseconds: Int64,
        generation: UInt32
    ) {
        self.volumeDevice = volumeDevice
        self.inode = inode
        self.fileSystemIDHigh = fileSystemIDHigh
        self.fileSystemIDLow = fileSystemIDLow
        self.birthTimeSeconds = birthTimeSeconds
        self.birthTimeNanoseconds = birthTimeNanoseconds
        self.generation = generation
    }
}

enum JournalRepositoryLockError: Error, LocalizedError, Sendable {
    case invalidRootURL(String)
    case unsafeItem(path: String, expected: String, actual: JournalFileSystemItemType)
    case identityChanged(path: String)
    case unsupportedLinkCount(path: String, count: UInt64)
    case supportLocationConflict
    case forkedProcess(expectedPID: Int32, actualPID: Int32)
    case posix(operation: String, path: String, code: Int32)
    case unavailableAfterIndeterminateRelease
    case cutoverLeaseActive
    case cutoverLeaseAlreadyActive
    case cutoverLeaseOwnershipMismatch
    case authorityFenceConflict
    case legacyAuthorityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidRootURL(let value):
            return "Journal repository root is not an absolute file URL: \(value)"
        case let .unsafeItem(path, expected, actual):
            return "Expected \(expected) at \(path), found \(actual.rawValue)."
        case .identityChanged(let path):
            return "Journal repository lock identity changed while opening \(path)."
        case let .unsupportedLinkCount(path, count):
            return "Journal repository lock at \(path) has unsafe link count \(count)."
        case .supportLocationConflict:
            return "The same journal root was opened with a different recovery support directory."
        case let .forkedProcess(expectedPID, actualPID):
            return "Repository lock belongs to process \(expectedPID), not forked process \(actualPID)."
        case let .posix(operation, path, code):
            return "\(operation) failed for \(path) (POSIX error \(code))."
        case .unavailableAfterIndeterminateRelease:
            return "The repository lock outcome is indeterminate; relaunch before continuing."
        case .cutoverLeaseActive:
            return "Managed cutover holds the repository lock; legacy access is unavailable."
        case .cutoverLeaseAlreadyActive:
            return "A managed cutover lease is already active for this repository."
        case .cutoverLeaseOwnershipMismatch:
            return "The managed cutover lease is not owned by this operation."
        case .authorityFenceConflict:
            return "The same journal root was opened with a different durable authority fence."
        case .legacyAuthorityUnavailable:
            return "Durable high-water no longer authorizes legacy journal writes."
        }
    }
}

/// The protected accessor ran, but the kernel lock could not be proven released.
/// The error is intentionally content-free: callers must reconcile the logical
/// operation instead of reporting terminal failure, and this process must not
/// attempt another operation through the poisoned lock state.
struct JournalRepositoryLockOutcomeIndeterminate: Error, Equatable, Sendable {}

/// Root-scoped, process-aware exclusive lock for canonical journal mutations.
///
/// The durable anchor is `<recoveryRoot>/repository.lock`; the journal root is
/// never mutated to establish locking. The lock file is intentionally never
/// removed or replaced. One descriptor per root remains open for the lifetime
/// of this process so independent instances share both a recursive process-local
/// gate and one kernel `flock` identity. A second app-local support directory
/// for the same journal root is rejected within the process, preventing two
/// in-process instances from bypassing each other's kernel lock.
///
/// `withLock` is synchronous by design: callers must not suspend while holding
/// it and must not make a contended call from `MainActor`. A repository actor is
/// the intended owner. Task cancellation does not interrupt a thread blocked in
/// `flock`; cancellation is checked again immediately after acquisition, before
/// the operation is allowed to enter.
///
/// `flock` coordinates only processes using the same mounted filesystem. It is
/// not an iCloud cross-device lock or a substitute for revision-aware conflict
/// detection. Forking while Swift concurrency is active is unsupported. File
/// descriptors are `O_CLOEXEC`; a post-fork pre-exec use fails closed by PID.
package final class JournalRepositoryLock: @unchecked Sendable {
    package final class CutoverLease: @unchecked Sendable {
        package let rootURL: URL
        package let rootIdentity: JournalRepositoryRootIdentity
        package let recoveryRootURL: URL
        let supportIdentity: JournalRepositorySupportIdentity
        let lockFileURL: URL
        fileprivate let authorityHighWaterLedger:
            JournalManagedAuthorityHighWaterLedger?
        private let authorityRootID: JournalRootID

        private enum Ownership: Equatable {
            case preflight
            case transferred
            case releasing
            case released
            case poisoned
        }

        private let leaseID: UUID
        private let sharedState: SharedState
        private let ownershipLock = NSLock()
        private var ownership = Ownership.preflight

        fileprivate init(
            leaseID: UUID,
            rootURL: URL,
            rootIdentity: JournalRepositoryRootIdentity,
            recoveryRootURL: URL,
            supportIdentity: JournalRepositorySupportIdentity,
            lockFileURL: URL,
            authorityHighWaterLedger: JournalManagedAuthorityHighWaterLedger?,
            authorityRootID: JournalRootID,
            sharedState: SharedState
        ) {
            self.leaseID = leaseID
            self.rootURL = rootURL
            self.rootIdentity = rootIdentity
            self.recoveryRootURL = recoveryRootURL
            self.supportIdentity = supportIdentity
            self.lockFileURL = lockFileURL
            self.authorityHighWaterLedger = authorityHighWaterLedger
            self.authorityRootID = authorityRootID
            self.sharedState = sharedState
        }

        deinit {
            poisonAfterAbandonedOperation()
        }

        /// Marks an unresolved held lease indeterminate immediately. This is
        /// deliberately explicit instead of depending on the last ARC owner;
        /// verifier proofs may retain the same opaque lease after their
        /// coordinating object has already been abandoned.
        package func poisonAfterAbandonedOperation() {
            let mustPoison = ownershipLock.withLock {
                switch ownership {
                case .preflight, .transferred, .releasing:
                    ownership = .poisoned
                    return true
                case .released, .poisoned:
                    return false
                }
            }
            if mustPoison {
                sharedState.abandonCutoverLease(leaseID: leaseID)
            }
        }

        package func transferToCapability() throws {
            try ownershipLock.withLock {
                switch ownership {
                case .preflight:
                    ownership = .transferred
                case .transferred:
                    return
                case .releasing, .released, .poisoned:
                    throw JournalRepositoryLockError
                        .cutoverLeaseOwnershipMismatch
                }
            }
        }

        package func releaseAfterPreflightFailure() throws {
            try release(expected: .preflight)
        }

        package func releaseAfterManagedCommit() throws {
            try release(expected: .transferred)
        }

        package func isBound(
            to ledger: JournalManagedAuthorityHighWaterLedger,
            rootID: JournalRootID
        ) -> Bool {
            authorityHighWaterLedger === ledger
                && authorityHighWaterLedger?.boundRootID == rootID
        }

        package func revalidateAnchor() throws {
            try sharedState.revalidateCutoverLease(leaseID: leaseID) {
                try JournalRepositoryLock.validateAnchor(
                    rootURL: rootURL,
                    expectedRootIdentity: rootIdentity,
                    recoveryRootURL: recoveryRootURL,
                    expectedSupportIdentity: supportIdentity,
                    expectedLockIdentity: sharedState.lockIdentity
                )
            }
        }

        /// Revalidates both the exact authority fence binding and the current
        /// durable legacy-authority high-water state while this lease remains
        /// the active writer owner.
        package func revalidateHeldLegacyAuthority(
            authorityRootID expectedRootID: JournalRootID
        ) throws {
            guard authorityRootID == expectedRootID,
                  authorityHighWaterLedger?.boundRootID
                    == expectedRootID else {
                throw JournalRepositoryLockError.authorityFenceConflict
            }
            try sharedState.revalidateCutoverLease(leaseID: leaseID) {
                try JournalRepositoryLock.validateAnchor(
                    rootURL: rootURL,
                    expectedRootIdentity: rootIdentity,
                    recoveryRootURL: recoveryRootURL,
                    expectedSupportIdentity: supportIdentity,
                    expectedLockIdentity: sharedState.lockIdentity
                )
                try sharedState.requireLegacyAuthority()
            }
        }

        private func release(expected: Ownership) throws {
            let shouldRelease = try ownershipLock.withLock {
                if ownership == .released {
                    return false
                }
                guard ownership == expected else {
                    throw JournalRepositoryLockError
                        .cutoverLeaseOwnershipMismatch
                }
                ownership = .releasing
                return true
            }
            guard shouldRelease else { return }
            do {
                try sharedState.releaseCutoverLease(leaseID: leaseID)
                ownershipLock.withLock {
                    ownership = .released
                }
            } catch {
                ownershipLock.withLock {
                    ownership = .poisoned
                }
                throw error
            }
        }
    }

    package let rootURL: URL
    let rootIdentity: JournalRepositoryRootIdentity
    package let recoveryRootURL: URL
    let supportIdentity: JournalRepositorySupportIdentity
    package let lockFileURL: URL

    private let lockIdentity: FileIdentity
    private let sharedState: SharedState
    private let authorityHighWaterLedger:
        JournalManagedAuthorityHighWaterLedger?

    init(
        rootURL: URL,
        recoveryRootURL: URL,
        authorityHighWaterLedger: JournalManagedAuthorityHighWaterLedger? = nil,
        beforeUnlock: (@Sendable () throws -> Void)? = nil
    ) throws {
        let opened = try Self.openAnchor(
            rootURL: rootURL,
            recoveryRootURL: recoveryRootURL
        )
        let registration: LockRegistry.Registration
        do {
            registration = try LockRegistry.shared.register(
                rootIdentity: opened.rootIdentity,
                supportIdentity: opened.supportIdentity,
                lockIdentity: opened.lockIdentity,
                descriptor: opened.lockDescriptor,
                diagnosticPath: opened.lockFileURL.path,
                authorityHighWaterLedger: authorityHighWaterLedger,
                beforeUnlock: beforeUnlock
            )
        } catch {
            _ = Darwin.close(opened.lockDescriptor)
            throw error
        }
        if !registration.acceptedDescriptor {
            _ = Darwin.close(opened.lockDescriptor)
        }

        self.rootURL = opened.canonicalRootURL
        self.rootIdentity = opened.rootIdentity
        self.recoveryRootURL = opened.canonicalRecoveryRootURL
        self.supportIdentity = opened.supportIdentity
        self.lockFileURL = opened.lockFileURL
        self.lockIdentity = opened.lockIdentity
        self.sharedState = registration.state
        self.authorityHighWaterLedger = registration.state
            .authorityHighWaterLedger
    }

    /// Executes a non-suspending repository operation under the root lock.
    /// Nested calls through any instance for the same root are recursive on the
    /// same thread. Ordinary exit paths, including thrown `CancellationError`,
    /// release the outermost kernel lock. If release cannot be proven, the
    /// shared state is poisoned and all later calls fail before their body.
    package func withLock<T>(_ operation: () throws -> T) throws -> T {
        try Task.checkCancellation()
        return try sharedState.withExclusiveLock {
            try Task.checkCancellation()
            try Self.validateAnchor(
                rootURL: rootURL,
                expectedRootIdentity: rootIdentity,
                recoveryRootURL: recoveryRootURL,
                expectedSupportIdentity: supportIdentity,
                expectedLockIdentity: lockIdentity
            )
            try sharedState.requireLegacyAuthority()
            try Task.checkCancellation()
            return try operation()
        }
    }

    /// Acquires one process-shared managed cutover lease. The recursive
    /// process-local gate is held only while the kernel flock and lease state
    /// change; the returned non-Codable token owns the flock across async
    /// preflight work without retaining an NSRecursiveLock.
    package func acquireCutoverLease(
        authorityRootID: JournalRootID
    ) throws -> CutoverLease {
        guard hasDurableAuthorityFence(for: authorityRootID) else {
            throw JournalRepositoryLockError.authorityFenceConflict
        }
        let leaseID = UUID()
        try sharedState.acquireCutoverLease(leaseID: leaseID) {
            try Self.validateAnchor(
                rootURL: rootURL,
                expectedRootIdentity: rootIdentity,
                recoveryRootURL: recoveryRootURL,
                expectedSupportIdentity: supportIdentity,
                expectedLockIdentity: lockIdentity
            )
            try sharedState.requireLegacyAuthority()
        }
        return CutoverLease(
            leaseID: leaseID,
            rootURL: rootURL,
            rootIdentity: rootIdentity,
            recoveryRootURL: recoveryRootURL,
            supportIdentity: supportIdentity,
            lockFileURL: lockFileURL,
            authorityHighWaterLedger: authorityHighWaterLedger,
            authorityRootID: authorityRootID,
            sharedState: sharedState
        )
    }

    package func hasDurableAuthorityFence(for rootID: JournalRootID) -> Bool {
        authorityHighWaterLedger?.boundRootID == rootID
    }
}

private extension JournalRepositoryLock {
    struct FileIdentity: Equatable, Sendable {
        var volumeDevice: UInt64
        var inode: UInt64
        var birthTimeSeconds: Int64
        var birthTimeNanoseconds: Int64
        var generation: UInt32

        init(_ information: stat) {
            self.volumeDevice = UInt64(bitPattern: Int64(information.st_dev))
            self.inode = UInt64(information.st_ino)
            self.birthTimeSeconds = Int64(information.st_birthtimespec.tv_sec)
            self.birthTimeNanoseconds = Int64(information.st_birthtimespec.tv_nsec)
            self.generation = UInt32(information.st_gen)
        }
    }

    struct FileSystemIdentity: Equatable, Sendable {
        var high: UInt32
        var low: UInt32
    }

    struct OpenedAnchor {
        var canonicalRootURL: URL
        var rootIdentity: JournalRepositoryRootIdentity
        var canonicalRecoveryRootURL: URL
        var supportIdentity: JournalRepositorySupportIdentity
        var lockFileURL: URL
        var lockIdentity: FileIdentity
        var lockDescriptor: Int32
    }

    final class SharedState: @unchecked Sendable {
        let descriptor: Int32
        let supportIdentity: JournalRepositorySupportIdentity
        let lockIdentity: FileIdentity
        let ownerPID: Int32
        let diagnosticPath: String
        let authorityHighWaterLedger:
            JournalManagedAuthorityHighWaterLedger?

        private let recursiveLock = NSRecursiveLock()
        private var recursionDepth = 0
        private var releaseIsIndeterminate = false
        private var activeCutoverLeaseID: UUID?
        private let beforeUnlock: (@Sendable () throws -> Void)?

        init(
            descriptor: Int32,
            supportIdentity: JournalRepositorySupportIdentity,
            lockIdentity: FileIdentity,
            diagnosticPath: String,
            authorityHighWaterLedger: JournalManagedAuthorityHighWaterLedger?,
            beforeUnlock: (@Sendable () throws -> Void)?
        ) {
            self.descriptor = descriptor
            self.supportIdentity = supportIdentity
            self.lockIdentity = lockIdentity
            self.ownerPID = getpid()
            self.diagnosticPath = diagnosticPath
            self.authorityHighWaterLedger = authorityHighWaterLedger
            self.beforeUnlock = beforeUnlock
            recursiveLock.name = "LocalJournal.RepositoryLock:\(diagnosticPath)"
        }

        func withExclusiveLock<T>(_ operation: () throws -> T) throws -> T {
            let currentPID = getpid()
            guard currentPID == ownerPID else {
                throw JournalRepositoryLockError.forkedProcess(
                    expectedPID: ownerPID,
                    actualPID: currentPID
                )
            }

            recursiveLock.lock()
            guard !releaseIsIndeterminate else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError.unavailableAfterIndeterminateRelease
            }
            guard activeCutoverLeaseID == nil else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError.cutoverLeaseActive
            }
            let isOutermost = recursionDepth == 0
            if isOutermost {
                do {
                    try Self.performFlock(
                        descriptor: descriptor,
                        operation: LOCK_EX,
                        diagnosticPath: diagnosticPath
                    )
                } catch {
                    recursiveLock.unlock()
                    throw error
                }
            }

            recursionDepth += 1
            let result: Result<T, Error>
            do {
                result = .success(try operation())
            } catch {
                result = .failure(error)
            }
            recursionDepth -= 1

            var releaseFailed = false
            if isOutermost {
                do {
                    try beforeUnlock?()
                    try Self.performFlock(
                        descriptor: descriptor,
                        operation: LOCK_UN,
                        diagnosticPath: diagnosticPath
                    )
                } catch {
                    releaseFailed = true
                }
            }
            if releaseFailed {
                // We cannot know whether the kernel retained or released the
                // flock. Poison the process-shared state before exposing the
                // indeterminate outcome. Future callers fail before their body
                // instead of pretending it is safe to continue.
                releaseIsIndeterminate = true
            }
            recursiveLock.unlock()

            if releaseFailed {
                switch result {
                case .success:
                    // The body completed, but callers cannot safely treat an
                    // unlock failure as an ordinary terminal infrastructure
                    // error. Reconcile the logical operation instead.
                    throw JournalRepositoryLockOutcomeIndeterminate()
                case .failure(let original):
                    // Preserve the body's typed semantics. In particular,
                    // operationOutcomePending must remain pending, while a
                    // proven pre-mutation validation failure stays terminal.
                    throw original
                }
            }
            return try result.get()
        }

        func acquireCutoverLease(
            leaseID: UUID,
            validate: () throws -> Void
        ) throws {
            let currentPID = getpid()
            guard currentPID == ownerPID else {
                throw JournalRepositoryLockError.forkedProcess(
                    expectedPID: ownerPID,
                    actualPID: currentPID
                )
            }

            recursiveLock.lock()
            guard !releaseIsIndeterminate else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError
                    .unavailableAfterIndeterminateRelease
            }
            guard activeCutoverLeaseID == nil, recursionDepth == 0 else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError.cutoverLeaseAlreadyActive
            }

            var didAcquireKernelLock = false
            do {
                try Self.performFlock(
                    descriptor: descriptor,
                    operation: LOCK_EX,
                    diagnosticPath: diagnosticPath
                )
                didAcquireKernelLock = true
                try validate()
                activeCutoverLeaseID = leaseID
                recursiveLock.unlock()
            } catch {
                let original = error
                if didAcquireKernelLock {
                    do {
                        try beforeUnlock?()
                        try Self.performFlock(
                            descriptor: descriptor,
                            operation: LOCK_UN,
                            diagnosticPath: diagnosticPath
                        )
                    } catch {
                        releaseIsIndeterminate = true
                        recursiveLock.unlock()
                        throw JournalRepositoryLockOutcomeIndeterminate()
                    }
                }
                recursiveLock.unlock()
                throw original
            }
        }

        func releaseCutoverLease(leaseID: UUID) throws {
            let currentPID = getpid()
            guard currentPID == ownerPID else {
                throw JournalRepositoryLockError.forkedProcess(
                    expectedPID: ownerPID,
                    actualPID: currentPID
                )
            }

            recursiveLock.lock()
            guard !releaseIsIndeterminate else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError
                    .unavailableAfterIndeterminateRelease
            }
            guard activeCutoverLeaseID == leaseID else {
                recursiveLock.unlock()
                throw JournalRepositoryLockError.cutoverLeaseOwnershipMismatch
            }
            do {
                try beforeUnlock?()
                try Self.performFlock(
                    descriptor: descriptor,
                    operation: LOCK_UN,
                    diagnosticPath: diagnosticPath
                )
                activeCutoverLeaseID = nil
                recursiveLock.unlock()
            } catch {
                releaseIsIndeterminate = true
                recursiveLock.unlock()
                throw JournalRepositoryLockOutcomeIndeterminate()
            }
        }

        func abandonCutoverLease(leaseID: UUID) {
            recursiveLock.lock()
            if activeCutoverLeaseID == leaseID {
                releaseIsIndeterminate = true
            }
            recursiveLock.unlock()
        }

        func revalidateCutoverLease(
            leaseID: UUID,
            validate: () throws -> Void
        ) throws {
            let currentPID = getpid()
            guard currentPID == ownerPID else {
                throw JournalRepositoryLockError.forkedProcess(
                    expectedPID: ownerPID,
                    actualPID: currentPID
                )
            }
            recursiveLock.lock()
            defer { recursiveLock.unlock() }
            guard !releaseIsIndeterminate else {
                throw JournalRepositoryLockError
                    .unavailableAfterIndeterminateRelease
            }
            guard activeCutoverLeaseID == leaseID else {
                throw JournalRepositoryLockError.cutoverLeaseOwnershipMismatch
            }
            try validate()
        }

        func requireLegacyAuthority() throws {
            guard let authorityHighWaterLedger else { return }
            do {
                guard try authorityHighWaterLedger.load()?.state
                        == .legacyFileConfirmed else {
                    throw JournalRepositoryLockError
                        .legacyAuthorityUnavailable
                }
            } catch is JournalRepositoryLockError {
                throw JournalRepositoryLockError.legacyAuthorityUnavailable
            } catch {
                throw JournalRepositoryLockError.legacyAuthorityUnavailable
            }
        }

        private static func performFlock(
            descriptor: Int32,
            operation: Int32,
            diagnosticPath: String
        ) throws {
            while true {
                if journalRepositoryFlock(descriptor, operation) == 0 {
                    return
                }
                let code = errno
                if code == EINTR {
                    continue
                }
                throw JournalRepositoryLockError.posix(
                    operation: operation == LOCK_UN ? "flock unlock" : "flock exclusive",
                    path: diagnosticPath,
                    code: code
                )
            }
        }
    }

    final class LockRegistry: @unchecked Sendable {
        struct Registration {
            var state: SharedState
            var acceptedDescriptor: Bool
        }

        static let shared = LockRegistry()

        private let lock = NSLock()
        private var states: [JournalRepositoryRootIdentity: SharedState] = [:]

        func register(
            rootIdentity: JournalRepositoryRootIdentity,
            supportIdentity: JournalRepositorySupportIdentity,
            lockIdentity: FileIdentity,
            descriptor: Int32,
            diagnosticPath: String,
            authorityHighWaterLedger: JournalManagedAuthorityHighWaterLedger?,
            beforeUnlock: (@Sendable () throws -> Void)?
        ) throws -> Registration {
            try lock.withLock {
                if let existing = states[rootIdentity] {
                    let currentPID = getpid()
                    guard existing.ownerPID == currentPID else {
                        throw JournalRepositoryLockError.forkedProcess(
                            expectedPID: existing.ownerPID,
                            actualPID: currentPID
                        )
                    }
                    guard existing.lockIdentity == lockIdentity else {
                        if existing.supportIdentity != supportIdentity {
                            throw JournalRepositoryLockError.supportLocationConflict
                        }
                        throw JournalRepositoryLockError.identityChanged(path: diagnosticPath)
                    }
                    guard existing.supportIdentity == supportIdentity else {
                        throw JournalRepositoryLockError.supportLocationConflict
                    }
                    guard Self.sameAuthorityFence(
                        existing.authorityHighWaterLedger,
                        authorityHighWaterLedger
                    ) else {
                        throw JournalRepositoryLockError.authorityFenceConflict
                    }
                    return Registration(state: existing, acceptedDescriptor: false)
                }

                let created = SharedState(
                    descriptor: descriptor,
                    supportIdentity: supportIdentity,
                    lockIdentity: lockIdentity,
                    diagnosticPath: diagnosticPath,
                    authorityHighWaterLedger: authorityHighWaterLedger,
                    beforeUnlock: beforeUnlock
                )
                states[rootIdentity] = created
                return Registration(state: created, acceptedDescriptor: true)
            }
        }

        private static func sameAuthorityFence(
            _ lhs: JournalManagedAuthorityHighWaterLedger?,
            _ rhs: JournalManagedAuthorityHighWaterLedger?
        ) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil):
                return true
            case let (lhs?, rhs?):
                return lhs === rhs
            default:
                return false
            }
        }
    }

    static func openAnchor(
        rootURL suppliedRootURL: URL,
        recoveryRootURL suppliedRecoveryRootURL: URL
    ) throws -> OpenedAnchor {
        guard suppliedRootURL.isFileURL else {
            throw JournalRepositoryLockError.invalidRootURL(suppliedRootURL.absoluteString)
        }
        guard suppliedRecoveryRootURL.isFileURL else {
            throw JournalRepositoryLockError.invalidRootURL(
                suppliedRecoveryRootURL.absoluteString
            )
        }
        let standardizedRootURL = suppliedRootURL.standardizedFileURL
        let standardizedRecoveryRootURL = suppliedRecoveryRootURL.standardizedFileURL
        guard standardizedRootURL.path.hasPrefix("/") else {
            throw JournalRepositoryLockError.invalidRootURL(standardizedRootURL.path)
        }
        guard standardizedRecoveryRootURL.path.hasPrefix("/") else {
            throw JournalRepositoryLockError.invalidRootURL(
                standardizedRecoveryRootURL.path
            )
        }

        let rootInspection = try inspectPath(standardizedRootURL)
        guard let rootInformation = rootInspection else {
            throw JournalRepositoryLockError.unsafeItem(
                path: standardizedRootURL.path,
                expected: "existing directory",
                actual: .missing
            )
        }
        guard itemType(rootInformation) == .directory else {
            throw JournalRepositoryLockError.unsafeItem(
                path: standardizedRootURL.path,
                expected: "directory without a final symlink",
                actual: itemType(rootInformation)
            )
        }

        let rootDescriptor = try openDirectory(
            at: standardizedRootURL,
            operation: "open journal root"
        )
        defer { _ = Darwin.close(rootDescriptor) }
        let openedRootInformation = try descriptorInformation(
            rootDescriptor,
            path: standardizedRootURL.path
        )
        guard itemType(openedRootInformation) == .directory,
              FileIdentity(openedRootInformation) == FileIdentity(rootInformation)
        else {
            throw JournalRepositoryLockError.identityChanged(path: standardizedRootURL.path)
        }

        let canonicalRootURL = try canonicalURL(
            fallback: standardizedRootURL,
            expectedIdentity: FileIdentity(openedRootInformation)
        )
        let rootFileSystemIdentity = try descriptorFileSystemIdentity(
            rootDescriptor,
            path: standardizedRootURL.path
        )
        let rootIdentity = JournalRepositoryRootIdentity(
            volumeDevice: FileIdentity(openedRootInformation).volumeDevice,
            inode: FileIdentity(openedRootInformation).inode,
            fileSystemIDHigh: rootFileSystemIdentity.high,
            fileSystemIDLow: rootFileSystemIdentity.low,
            birthTimeSeconds: FileIdentity(openedRootInformation).birthTimeSeconds,
            birthTimeNanoseconds: FileIdentity(openedRootInformation).birthTimeNanoseconds,
            generation: FileIdentity(openedRootInformation).generation
        )

        let recoveryInspection = try inspectPath(standardizedRecoveryRootURL)
        guard let recoveryInformation = recoveryInspection else {
            throw JournalRepositoryLockError.unsafeItem(
                path: standardizedRecoveryRootURL.path,
                expected: "existing app-local recovery directory",
                actual: .missing
            )
        }
        guard itemType(recoveryInformation) == .directory else {
            throw JournalRepositoryLockError.unsafeItem(
                path: standardizedRecoveryRootURL.path,
                expected: "directory without a final symlink",
                actual: itemType(recoveryInformation)
            )
        }
        let recoveryDescriptor = try openDirectory(
            at: standardizedRecoveryRootURL,
            operation: "open repository recovery root"
        )
        defer { _ = Darwin.close(recoveryDescriptor) }
        let openedRecoveryInformation = try descriptorInformation(
            recoveryDescriptor,
            path: standardizedRecoveryRootURL.path
        )
        guard itemType(openedRecoveryInformation) == .directory,
              FileIdentity(openedRecoveryInformation) == FileIdentity(recoveryInformation)
        else {
            throw JournalRepositoryLockError.identityChanged(
                path: standardizedRecoveryRootURL.path
            )
        }
        let canonicalRecoveryRootURL = try canonicalURL(
            fallback: standardizedRecoveryRootURL,
            expectedIdentity: FileIdentity(openedRecoveryInformation)
        )
        let supportFileSystemIdentity = try descriptorFileSystemIdentity(
            recoveryDescriptor,
            path: standardizedRecoveryRootURL.path
        )
        let supportIdentity = JournalRepositorySupportIdentity(
            volumeDevice: FileIdentity(openedRecoveryInformation).volumeDevice,
            inode: FileIdentity(openedRecoveryInformation).inode,
            fileSystemIDHigh: supportFileSystemIdentity.high,
            fileSystemIDLow: supportFileSystemIdentity.low,
            birthTimeSeconds: FileIdentity(openedRecoveryInformation).birthTimeSeconds,
            birthTimeNanoseconds: FileIdentity(openedRecoveryInformation).birthTimeNanoseconds,
            generation: FileIdentity(openedRecoveryInformation).generation
        )

        let lockFileURL = canonicalRecoveryRootURL.appendingPathComponent("repository.lock")
        let lock = try openOrCreateLockFile(
            metadataDescriptor: recoveryDescriptor,
            lockFileURL: lockFileURL
        )
        return OpenedAnchor(
            canonicalRootURL: canonicalRootURL,
            rootIdentity: rootIdentity,
            canonicalRecoveryRootURL: canonicalRecoveryRootURL,
            supportIdentity: supportIdentity,
            lockFileURL: lockFileURL,
            lockIdentity: lock.identity,
            lockDescriptor: lock.descriptor
        )
    }

    static func validateAnchor(
        rootURL: URL,
        expectedRootIdentity: JournalRepositoryRootIdentity,
        recoveryRootURL: URL,
        expectedSupportIdentity: JournalRepositorySupportIdentity,
        expectedLockIdentity: FileIdentity
    ) throws {
        guard let rootInformation = try inspectPath(rootURL),
              itemType(rootInformation) == .directory
        else {
            throw JournalRepositoryLockError.identityChanged(path: rootURL.path)
        }
        let observedRootIdentity = FileIdentity(rootInformation)
        guard observedRootIdentity.volumeDevice == expectedRootIdentity.volumeDevice,
              observedRootIdentity.inode == expectedRootIdentity.inode,
              observedRootIdentity.birthTimeSeconds
                == expectedRootIdentity.birthTimeSeconds,
              observedRootIdentity.birthTimeNanoseconds
                == expectedRootIdentity.birthTimeNanoseconds,
              observedRootIdentity.generation == expectedRootIdentity.generation
        else {
            throw JournalRepositoryLockError.identityChanged(path: rootURL.path)
        }
        let rootDescriptor = try openDirectory(
            at: rootURL,
            operation: "reopen journal root"
        )
        defer { _ = Darwin.close(rootDescriptor) }
        let openedRootInformation = try descriptorInformation(
            rootDescriptor,
            path: rootURL.path
        )
        let openedRootFileSystemIdentity = try descriptorFileSystemIdentity(
            rootDescriptor,
            path: rootURL.path
        )
        guard FileIdentity(openedRootInformation) == observedRootIdentity,
              openedRootFileSystemIdentity.high == expectedRootIdentity.fileSystemIDHigh,
              openedRootFileSystemIdentity.low == expectedRootIdentity.fileSystemIDLow
        else {
            throw JournalRepositoryLockError.identityChanged(path: rootURL.path)
        }

        guard let supportInformation = try inspectPath(recoveryRootURL),
              itemType(supportInformation) == .directory,
              FileIdentity(supportInformation).volumeDevice == expectedSupportIdentity.volumeDevice,
              FileIdentity(supportInformation).inode == expectedSupportIdentity.inode
        else {
            throw JournalRepositoryLockError.identityChanged(path: recoveryRootURL.path)
        }
        let recoveryDescriptor = try openDirectory(
            at: recoveryRootURL,
            operation: "reopen repository recovery root"
        )
        defer { _ = Darwin.close(recoveryDescriptor) }
        let openedSupportInformation = try descriptorInformation(
            recoveryDescriptor,
            path: recoveryRootURL.path
        )
        let openedSupportFileSystemIdentity = try descriptorFileSystemIdentity(
            recoveryDescriptor,
            path: recoveryRootURL.path
        )
        let openedSupportIdentity = FileIdentity(openedSupportInformation)
        guard openedSupportIdentity.volumeDevice == expectedSupportIdentity.volumeDevice,
              openedSupportIdentity.inode == expectedSupportIdentity.inode,
              openedSupportIdentity.birthTimeSeconds
                == expectedSupportIdentity.birthTimeSeconds,
              openedSupportIdentity.birthTimeNanoseconds
                == expectedSupportIdentity.birthTimeNanoseconds,
              openedSupportIdentity.generation == expectedSupportIdentity.generation,
              openedSupportFileSystemIdentity.high == expectedSupportIdentity.fileSystemIDHigh,
              openedSupportFileSystemIdentity.low == expectedSupportIdentity.fileSystemIDLow
        else {
            throw JournalRepositoryLockError.identityChanged(path: recoveryRootURL.path)
        }

        let lockFileURL = recoveryRootURL.appendingPathComponent("repository.lock")
        guard let lockInformation = try inspectAt(
            parentDescriptor: recoveryDescriptor,
            name: "repository.lock",
            diagnosticPath: lockFileURL.path
        ), itemType(lockInformation) == .regularFile,
           FileIdentity(lockInformation) == expectedLockIdentity,
           UInt64(lockInformation.st_nlink) == 1
        else {
            throw JournalRepositoryLockError.identityChanged(path: lockFileURL.path)
        }
    }

    static func openOrCreateLockFile(
        metadataDescriptor: Int32,
        lockFileURL: URL
    ) throws -> (descriptor: Int32, identity: FileIdentity) {
        var inspected = try inspectAt(
            parentDescriptor: metadataDescriptor,
            name: "repository.lock",
            diagnosticPath: lockFileURL.path
        )
        var descriptor: Int32 = -1
        var created = false

        if inspected == nil {
            var capturedErrno: Int32 = 0
            descriptor = "repository.lock".withCString { name in
                let value = Darwin.openat(
                    metadataDescriptor,
                    name,
                    O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                    S_IRUSR | S_IWUSR
                )
                if value < 0 { capturedErrno = errno }
                return value
            }
            if descriptor >= 0 {
                created = true
            } else if capturedErrno == EEXIST {
                inspected = try inspectAt(
                    parentDescriptor: metadataDescriptor,
                    name: "repository.lock",
                    diagnosticPath: lockFileURL.path
                )
            } else {
                throw JournalRepositoryLockError.posix(
                    operation: "openat create lock file",
                    path: lockFileURL.path,
                    code: capturedErrno == 0 ? EIO : capturedErrno
                )
            }
        }

        if descriptor < 0 {
            guard let inspected else {
                throw JournalRepositoryLockError.identityChanged(path: lockFileURL.path)
            }
            try requireSafeLockFile(inspected, path: lockFileURL.path)
            descriptor = try openRegularFileAt(
                parentDescriptor: metadataDescriptor,
                name: "repository.lock",
                diagnosticPath: lockFileURL.path
            )
        }

        do {
            let opened = try descriptorInformation(descriptor, path: lockFileURL.path)
            try requireSafeLockFile(opened, path: lockFileURL.path)
            guard let pathInformation = try inspectAt(
                parentDescriptor: metadataDescriptor,
                name: "repository.lock",
                diagnosticPath: lockFileURL.path
            ), FileIdentity(pathInformation) == FileIdentity(opened)
            else {
                throw JournalRepositoryLockError.identityChanged(path: lockFileURL.path)
            }
            if let inspected, !created,
               FileIdentity(inspected) != FileIdentity(opened) {
                throw JournalRepositoryLockError.identityChanged(path: lockFileURL.path)
            }
            if created {
                try synchronize(descriptor: descriptor, path: lockFileURL.path)
                try synchronize(
                    descriptor: metadataDescriptor,
                    path: lockFileURL.deletingLastPathComponent().path
                )
            }
            return (descriptor, FileIdentity(opened))
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    static func requireSafeLockFile(_ information: stat, path: String) throws {
        guard itemType(information) == .regularFile else {
            throw JournalRepositoryLockError.unsafeItem(
                path: path,
                expected: "regular file without symbolic links",
                actual: itemType(information)
            )
        }
        let linkCount = UInt64(information.st_nlink)
        guard linkCount == 1 else {
            throw JournalRepositoryLockError.unsupportedLinkCount(
                path: path,
                count: linkCount
            )
        }
    }

    static func inspectPath(_ url: URL) throws -> stat? {
        var information = stat()
        var capturedErrno: Int32 = 0
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let result = Darwin.lstat(path, &information)
            if result != 0 { capturedErrno = errno }
            return result
        }
        if result == 0 { return information }
        if capturedErrno == ENOENT { return nil }
        throw JournalRepositoryLockError.posix(
            operation: "lstat",
            path: url.path,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }

    static func inspectAt(
        parentDescriptor: Int32,
        name: String,
        diagnosticPath: String
    ) throws -> stat? {
        var information = stat()
        var capturedErrno: Int32 = 0
        let result = name.withCString { namePointer in
            let result = Darwin.fstatat(
                parentDescriptor,
                namePointer,
                &information,
                AT_SYMLINK_NOFOLLOW
            )
            if result != 0 { capturedErrno = errno }
            return result
        }
        if result == 0 { return information }
        if capturedErrno == ENOENT { return nil }
        throw JournalRepositoryLockError.posix(
            operation: "fstatat",
            path: diagnosticPath,
            code: capturedErrno == 0 ? EIO : capturedErrno
        )
    }

    static func openDirectory(at url: URL, operation: String) throws -> Int32 {
        var capturedErrno: Int32 = 0
        let descriptor: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                capturedErrno = EINVAL
                return -1
            }
            let descriptor = Darwin.open(
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            if descriptor < 0 { capturedErrno = errno }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw JournalRepositoryLockError.posix(
                operation: operation,
                path: url.path,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        return descriptor
    }

    static func openDirectoryAt(
        parentDescriptor: Int32,
        name: String,
        diagnosticPath: String
    ) throws -> Int32 {
        var capturedErrno: Int32 = 0
        let descriptor = name.withCString { namePointer in
            let descriptor = Darwin.openat(
                parentDescriptor,
                namePointer,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            if descriptor < 0 { capturedErrno = errno }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw JournalRepositoryLockError.posix(
                operation: "openat directory",
                path: diagnosticPath,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        return descriptor
    }

    static func openRegularFileAt(
        parentDescriptor: Int32,
        name: String,
        diagnosticPath: String
    ) throws -> Int32 {
        var capturedErrno: Int32 = 0
        let descriptor = name.withCString { namePointer in
            let descriptor = Darwin.openat(
                parentDescriptor,
                namePointer,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW
            )
            if descriptor < 0 { capturedErrno = errno }
            return descriptor
        }
        guard descriptor >= 0 else {
            throw JournalRepositoryLockError.posix(
                operation: "openat lock file",
                path: diagnosticPath,
                code: capturedErrno == 0 ? EIO : capturedErrno
            )
        }
        return descriptor
    }

    static func descriptorInformation(_ descriptor: Int32, path: String) throws -> stat {
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            throw JournalRepositoryLockError.posix(
                operation: "fstat",
                path: path,
                code: errno
            )
        }
        return information
    }

    static func descriptorFileSystemIdentity(
        _ descriptor: Int32,
        path: String
    ) throws -> FileSystemIdentity {
        var fileSystem = statfs()
        guard Darwin.fstatfs(descriptor, &fileSystem) == 0 else {
            throw JournalRepositoryLockError.posix(
                operation: "fstatfs",
                path: path,
                code: errno
            )
        }
        return FileSystemIdentity(
            high: UInt32(bitPattern: fileSystem.f_fsid.val.0),
            low: UInt32(bitPattern: fileSystem.f_fsid.val.1)
        )
    }

    static func canonicalURL(
        fallback: URL,
        expectedIdentity: FileIdentity
    ) throws -> URL {
        let resolved = fallback.resolvingSymlinksInPath().standardizedFileURL
        guard let information = try inspectPath(resolved),
              itemType(information) == .directory,
              FileIdentity(information) == expectedIdentity
        else {
            throw JournalRepositoryLockError.identityChanged(path: fallback.path)
        }
        return resolved
    }

    static func synchronize(descriptor: Int32, path: String) throws {
        while true {
            if Darwin.fsync(descriptor) == 0 { return }
            let code = errno
            if code == EINTR { continue }
            throw JournalRepositoryLockError.posix(
                operation: "fsync",
                path: path,
                code: code
            )
        }
    }

    static func itemType(_ information: stat) -> JournalFileSystemItemType {
        switch information.st_mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        case S_IFIFO: return .fifo
        case S_IFSOCK: return .socket
        case S_IFCHR: return .characterDevice
        case S_IFBLK: return .blockDevice
        default: return .other
        }
    }
}
