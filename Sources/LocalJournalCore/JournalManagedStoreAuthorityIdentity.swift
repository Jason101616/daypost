import Foundation

package enum JournalManagedLocalAuthorityMode: Int, Equatable, Sendable {
    case legacyFilePrimary = 0
    case managedLocalPrimary = 1

    package init(sqliteCode: Int) throws {
        guard let value = Self(rawValue: sqliteCode) else {
            throw JournalManagedStoreError.invalidStoreIdentity
        }
        self = value
    }

    package var sqliteCode: Int { rawValue }
}

package struct JournalManagedStoreAuthorityIdentity: Equatable, Sendable {
    package let namespaceID: String
    package let localStoreID: String
    package let migrationEpochDigest: String
    package let authorityMode: JournalManagedLocalAuthorityMode
}

public enum JournalManagedCommandIOFault: Equatable, Sendable {
    case diskFull
}
