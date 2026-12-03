public enum JournalPendingReconciliationTransitionDisposition:
    Equatable,
    Sendable
{
    case suppress
    case recover
}

public enum JournalPendingReconciliationRootTransitionFence {
    public static func disposition(
        expectedRootSession: JournalRootSessionIdentity,
        currentRootSession: JournalRootSessionIdentity?,
        expectedRepositorySession: JournalRepositorySessionID,
        currentRepositorySession: JournalRepositorySessionID?,
        admissionGateSession: JournalRepositorySessionID?,
        admissionIsOpen: Bool
    ) -> JournalPendingReconciliationTransitionDisposition {
        guard currentRootSession == expectedRootSession,
              currentRepositorySession == expectedRepositorySession,
              admissionGateSession == expectedRepositorySession,
              admissionIsOpen
        else { return .suppress }
        return .recover
    }
}
