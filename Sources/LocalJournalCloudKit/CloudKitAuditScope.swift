/// Environment identity shared by production QA validation and the isolated
/// Development audit support module. This value performs no service access.
public enum CloudKitAuditEnvironment: String, Sendable {
    case development
    case production
}

/// Database scope identity shared by production and non-product validators.
public enum CloudKitAuditDatabaseScope: String, Sendable {
    case privateDatabase
    case publicDatabase
    case sharedDatabase
}
