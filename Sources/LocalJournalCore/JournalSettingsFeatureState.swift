import Foundation

public enum JournalFolderHealth: Equatable, Sendable {
    case notChecked
    case checking
    case writable(Date)
    case readOnly(String, Date)
    case failed(String, Date)

    public var isWritable: Bool {
        if case .writable = self { return true }
        return false
    }

    public var title: String {
        switch self {
        case .notChecked:
            return "Not checked"
        case .checking:
            return "Checking..."
        case .writable:
            return "Writable"
        case .readOnly:
            return "Read-only"
        case .failed:
            return "Needs attention"
        }
    }

    public var detail: String {
        switch self {
        case .notChecked:
            return "Tap Check to verify this folder can save journal files."
        case .checking:
            return "Verifying journal folder access."
        case .writable(let date):
            return "Checked \(date.formatted(date: .omitted, time: .shortened))"
        case .readOnly(let message, let date),
             .failed(let message, let date):
            return "\(message) • \(date.formatted(date: .omitted, time: .shortened))"
        }
    }
}

public struct JournalSettingsFeatureState: Equatable, Sendable {
    public var externalRootPath: String
    public var externalBackupPath: String
    public var isScanningExternalMedia: Bool
    public var isBackingUpJournal: Bool
    public var journalFolderHealth: JournalFolderHealth

    public init(
        externalRootPath: String = "",
        externalBackupPath: String = "",
        isScanningExternalMedia: Bool = false,
        isBackingUpJournal: Bool = false,
        journalFolderHealth: JournalFolderHealth = .notChecked
    ) {
        self.externalRootPath = externalRootPath
        self.externalBackupPath = externalBackupPath
        self.isScanningExternalMedia = isScanningExternalMedia
        self.isBackingUpJournal = isBackingUpJournal
        self.journalFolderHealth = journalFolderHealth
    }

    public mutating func reduce(_ action: JournalSettingsFeatureAction) {
        switch action {
        case .setExternalRootPath(let path):
            externalRootPath = path
        case .setExternalBackupPath(let path):
            externalBackupPath = path
        case .setScanningExternalMedia(let isScanning):
            isScanningExternalMedia = isScanning
        case .setBackingUpJournal(let isBackingUp):
            isBackingUpJournal = isBackingUp
        case .setJournalFolderHealth(let health):
            journalFolderHealth = health
        }
    }
}

public enum JournalSettingsFeatureAction: Equatable, Sendable {
    case setExternalRootPath(String)
    case setExternalBackupPath(String)
    case setScanningExternalMedia(Bool)
    case setBackingUpJournal(Bool)
    case setJournalFolderHealth(JournalFolderHealth)
}
