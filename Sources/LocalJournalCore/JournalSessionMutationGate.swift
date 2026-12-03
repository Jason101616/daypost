import Foundation

/// Session-scoped admission and drain barrier for app-level mutations. Closing
/// admission is immediate; a root transition then waits until every admitted
/// operation (including pending reconciliation) has released its token.
@MainActor
public final class JournalSessionMutationGate {
    public enum DrainWaitOutcome: Equatable, Sendable {
        case drained
        case cancelled
        case timedOut
    }

    public struct Admission: Hashable, Sendable {
        fileprivate let id: UUID
        public let session: JournalRepositorySessionID
    }

    public struct Transition: Hashable, Sendable {
        fileprivate let id: UUID
        public let previousSession: JournalRepositorySessionID?
    }

    private var currentSession: JournalRepositorySessionID?
    private var admissionIsOpen: Bool
    private var activeTransitionID: UUID?
    private var activeAdmissionIDs: Set<UUID> = []
    private struct DrainWaiter {
        var transitionID: UUID?
        var continuation: CheckedContinuation<DrainWaitOutcome, Never>
        var timeoutTask: Task<Void, Never>?
    }
    private var drainWaiters: [UUID: DrainWaiter] = [:]

    public init(currentSession: JournalRepositorySessionID?) {
        self.currentSession = currentSession
        self.admissionIsOpen = currentSession != nil
    }

    public func acquire(for session: JournalRepositorySessionID) -> Admission? {
        guard admissionIsOpen, currentSession == session else { return nil }
        let admission = Admission(id: UUID(), session: session)
        activeAdmissionIDs.insert(admission.id)
        return admission
    }

    public func release(_ admission: Admission) {
        guard activeAdmissionIDs.remove(admission.id) != nil else { return }
        resumeDrainWaitersIfNeeded()
    }

    /// Supersedes any earlier transition token. This lets overlapping A→B and
    /// A→C candidates share the closed gate without a stale B failure reopening
    /// admission while C is still loading.
    public func closeAdmission(
        for expectedSession: JournalRepositorySessionID?
    ) -> Transition? {
        guard currentSession == expectedSession else { return nil }
        if let activeTransitionID {
            resumeDrainWaiters(for: activeTransitionID, with: .cancelled)
        }
        admissionIsOpen = false
        let transition = Transition(id: UUID(), previousSession: expectedSession)
        activeTransitionID = transition.id
        return transition
    }

    public func waitUntilDrained() async {
        _ = await waitUntilDrained(transitionID: nil, timeout: nil)
    }

    public func waitUntilDrained(
        for transition: Transition,
        timeout: Duration
    ) async -> DrainWaitOutcome {
        guard activeTransitionID == transition.id else { return .cancelled }
        return await waitUntilDrained(transitionID: transition.id, timeout: timeout)
    }

    /// Must be checked immediately after a drain suspension and before any
    /// candidate validation begins. Task scheduling order is not request order;
    /// only the newest transition ID may claim the drained gate.
    public func claimAfterDrain(_ transition: Transition) -> Bool {
        activeTransitionID == transition.id && activeAdmissionIDs.isEmpty
    }

    @discardableResult
    public func finishTransition(
        _ transition: Transition,
        currentSession: JournalRepositorySessionID?
    ) -> Bool {
        guard transition.id == activeTransitionID,
              activeAdmissionIDs.isEmpty
        else { return false }
        self.currentSession = currentSession
        admissionIsOpen = currentSession != nil
        activeTransitionID = nil
        resumeDrainWaiters(for: transition.id, with: .cancelled)
        return true
    }

    /// Abandons only the current transition token. When requested, the exact
    /// previous session is reopened even if admitted work is still unwinding;
    /// a stale transition can never reopen a newer closed gate.
    @discardableResult
    public func cancelTransition(
        _ transition: Transition,
        reopenPreviousSession: Bool = true
    ) -> Bool {
        guard transition.id == activeTransitionID else { return false }
        activeTransitionID = nil
        if reopenPreviousSession {
            currentSession = transition.previousSession
            admissionIsOpen = transition.previousSession != nil
        } else {
            admissionIsOpen = false
        }
        resumeDrainWaiters(for: transition.id, with: .cancelled)
        return true
    }

    public func invalidate() {
        resumeAllDrainWaiters(with: .cancelled)
        activeTransitionID = nil
        currentSession = nil
        admissionIsOpen = false
    }

    public func snapshot() -> (session: JournalRepositorySessionID?, isOpen: Bool, activeCount: Int) {
        (currentSession, admissionIsOpen, activeAdmissionIDs.count)
    }

    private func resumeDrainWaitersIfNeeded() {
        guard activeAdmissionIDs.isEmpty else { return }
        resumeAllDrainWaiters(with: .drained)
    }

    private func waitUntilDrained(
        transitionID: UUID?,
        timeout: Duration?
    ) async -> DrainWaitOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard !activeAdmissionIDs.isEmpty else { return .drained }
        if let transitionID, activeTransitionID != transitionID {
            return .cancelled
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                if activeAdmissionIDs.isEmpty {
                    continuation.resume(returning: .drained)
                    return
                }
                if let transitionID, activeTransitionID != transitionID {
                    continuation.resume(returning: .cancelled)
                    return
                }

                drainWaiters[waiterID] = DrainWaiter(
                    transitionID: transitionID,
                    continuation: continuation,
                    timeoutTask: nil
                )
                if let timeout {
                    let timeoutTask = Task { @MainActor [weak self] in
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        self?.resumeDrainWaiter(waiterID, with: .timedOut)
                    }
                    drainWaiters[waiterID]?.timeoutTask = timeoutTask
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeDrainWaiter(waiterID, with: .cancelled)
            }
        }
    }

    private func resumeDrainWaiter(_ id: UUID, with outcome: DrainWaitOutcome) {
        guard let waiter = drainWaiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(returning: outcome)
    }

    private func resumeDrainWaiters(for transitionID: UUID, with outcome: DrainWaitOutcome) {
        let ids = drainWaiters.compactMap { id, waiter in
            waiter.transitionID == transitionID ? id : nil
        }
        for id in ids {
            resumeDrainWaiter(id, with: outcome)
        }
    }

    private func resumeAllDrainWaiters(with outcome: DrainWaitOutcome) {
        let ids = Array(drainWaiters.keys)
        for id in ids {
            resumeDrainWaiter(id, with: outcome)
        }
    }
}
