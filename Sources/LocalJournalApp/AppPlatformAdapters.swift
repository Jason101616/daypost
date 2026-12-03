import Foundation
import LocalJournalCore
import Network

#if canImport(Darwin)
import Darwin
#endif

/// Reports, on the main actor, whether the device has no network path at
/// all. Uploads cannot make progress then, and the safety answer says
/// "Offline" instead of promising an upload.
final class JournalNetworkPathMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @MainActor @Sendable (_ isOffline: Bool) -> Void) {
        monitor.pathUpdateHandler = { path in
            let isOffline = path.status == .unsatisfied
            Task { @MainActor in onChange(isOffline) }
        }
        monitor.start(queue: DispatchQueue(label: "LocalJournal.network-path"))
    }

    deinit {
        monitor.cancel()
    }
}

enum JournalRootDefaultsIntent: Sendable {
    case preserve
    case customBookmark
    case appDefault
    case resetToDefault
}

struct ConfiguredJournalRoot: Sendable {
    var url: URL
    var bookmarkData: Data?
    var bookmarkIsStale: Bool
}

final class AppJournalPreferences {
    private enum Key {
        static let journalRootBookmark = "JournalRootBookmark"
        static let journalRootPath = "JournalRootPath"
        static let journalRootConfirmedByApp = "JournalRootConfirmedByApp"
        static let lastVerifiedICloudIdentityFingerprint =
            "LastVerifiedICloudIdentityFingerprint"
        static let externalMediaRoot = "ExternalMediaRoot"
        static let externalBackupRoot = "ExternalBackupRoot"
        static let externalBackupRootBookmark = "ExternalBackupRootBookmark"
        static let journalBrowseMode = "JournalBrowseMode"
        static let locationSurfacesEnabled = "LocationSurfacesEnabled"
        static let journalScope = "LocalJournal.journalScope"
        static let lastConfirmedProtectedAt = "LocalJournal.lastConfirmedProtectedAt"
        static let pendingJournalAssignments = "LocalJournal.pendingJournalAssignments"
        static let pendingJournalAssignmentRecords =
            "LocalJournal.pendingJournalAssignmentRecords"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var journalBrowseMode: JournalBrowseMode {
        guard let rawValue = defaults.string(forKey: Key.journalBrowseMode) else {
            return .timeline
        }
        return JournalBrowseMode(rawValue: rawValue) ?? .timeline
    }

    func setJournalBrowseMode(_ mode: JournalBrowseMode) {
        defaults.set(mode.rawValue, forKey: Key.journalBrowseMode)
    }

    /// The journal this device is browsing (issue #8).
    var journalScope: JournalScope {
        JournalScope(storageValue: defaults.string(forKey: Key.journalScope))
    }

    func setJournalScope(_ scope: JournalScope) {
        defaults.set(scope.storageValue, forKey: Key.journalScope)
    }

    /// When every journal file was last confirmed to be in iCloud (issue #4).
    var lastConfirmedProtectedAt: Date? {
        defaults.object(forKey: Key.lastConfirmedProtectedAt) as? Date
    }

    func setLastConfirmedProtectedAt(_ date: Date) {
        defaults.set(date, forKey: Key.lastConfirmedProtectedAt)
    }

    /// Entry → journal choices made while the journal folder was read-only,
    /// each with when and in which folder it was made.
    var pendingJournalAssignments: [JournalPendingAssignment] {
        var records: [JournalPendingAssignment] = []
        if let data = defaults.data(forKey: Key.pendingJournalAssignmentRecords),
           let decoded = try? JSONDecoder().decode(
               [JournalPendingAssignment].self,
               from: data
           ) {
            records = decoded
        }
        // Builds 81-83 kept only key → journal, with no time or folder.
        if let legacy = defaults.dictionary(
            forKey: Key.pendingJournalAssignments
        ) as? [String: String] {
            records += legacy.sorted { $0.key < $1.key }.map {
                JournalPendingAssignment(
                    membershipKey: $0.key,
                    journalID: $0.value,
                    chosenAt: .distantPast,
                    rootScope: nil
                )
            }
        }
        return records
    }

    func setPendingJournalAssignments(_ records: [JournalPendingAssignment]) {
        defaults.removeObject(forKey: Key.pendingJournalAssignments)
        if records.isEmpty {
            defaults.removeObject(forKey: Key.pendingJournalAssignmentRecords)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Key.pendingJournalAssignmentRecords)
        }
    }

    var locationSurfacesEnabled: Bool {
        guard defaults.object(forKey: Key.locationSurfacesEnabled) != nil else {
            return true
        }
        return defaults.bool(forKey: Key.locationSurfacesEnabled)
    }

    func setLocationSurfacesEnabled(_ isEnabled: Bool) {
        defaults.set(isEnabled, forKey: Key.locationSurfacesEnabled)
    }

    var externalMediaRootPath: String {
        defaults.string(forKey: Key.externalMediaRoot) ?? ""
    }

    func setExternalMediaRootPath(_ path: String) {
        defaults.set(path, forKey: Key.externalMediaRoot)
    }

    var externalBackupRootPath: String {
        defaults.string(forKey: Key.externalBackupRoot) ?? ""
    }

    func setExternalBackupRootPath(_ path: String) {
        defaults.set(path, forKey: Key.externalBackupRoot)
    }

    func configuredExternalBackupRoot() -> ConfiguredJournalRoot? {
        if let bookmark = defaults.data(forKey: Key.externalBackupRootBookmark),
           let configured = try? resolveExternalBackupRootBookmark(bookmark) {
            return configured
        }
        guard let path = defaults.string(forKey: Key.externalBackupRoot),
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return ConfiguredJournalRoot(
            url: URL(fileURLWithPath: path, isDirectory: true),
            bookmarkData: nil,
            bookmarkIsStale: false
        )
    }

    func makeExternalBackupRootBookmark(for url: URL) throws -> Data {
        try Self.makeJournalRootBookmark(for: url)
    }

    func resolveExternalBackupRootBookmark(
        _ bookmark: Data
    ) throws -> ConfiguredJournalRoot {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return ConfiguredJournalRoot(
            url: url,
            bookmarkData: bookmark,
            bookmarkIsStale: isStale
        )
    }

    func applyExternalBackupRoot(url: URL, bookmarkData: Data) {
        defaults.set(url.path, forKey: Key.externalBackupRoot)
        defaults.set(bookmarkData, forKey: Key.externalBackupRootBookmark)
        defaults.synchronize()
    }

    func configuredJournalRoot() -> ConfiguredJournalRoot? {
        let environment = ProcessInfo.processInfo.environment
        #if UI_TEST_SUPPORT
        if let testRootSuffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
           !testRootSuffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let documents = JournalStore.isolatedUITestDocumentsRootURL(
               environment: environment
           ) {
            return ConfiguredJournalRoot(
                url: documents.appendingPathComponent(
                    "LocalJournalUITests-\(testRootSuffix)",
                    isDirectory: true
                ),
                bookmarkData: nil,
                bookmarkIsStale: false
            )
        }
        #endif
        if let overridePath = environment["LOCALJOURNAL_ROOT_OVERRIDE"],
           !overridePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ConfiguredJournalRoot(
                url: URL(fileURLWithPath: overridePath, isDirectory: true),
                bookmarkData: nil,
                bookmarkIsStale: false
            )
        }
        if let bookmark = defaults.data(forKey: Key.journalRootBookmark) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return ConfiguredJournalRoot(
                    url: url,
                    bookmarkData: bookmark,
                    bookmarkIsStale: isStale
                )
            }
        }
        return defaults.string(forKey: Key.journalRootPath).map {
            ConfiguredJournalRoot(
                url: URL(fileURLWithPath: $0, isDirectory: true),
                bookmarkData: nil,
                bookmarkIsStale: false
            )
        }
    }

    var journalRootWasConfirmedByApp: Bool {
        defaults.bool(forKey: Key.journalRootConfirmedByApp)
    }

    /// A folder the user chose (a security-scoped bookmark), as opposed to
    /// LocalJournal's own default root.
    var hasCustomJournalRoot: Bool {
        defaults.data(forKey: Key.journalRootBookmark) != nil
    }

    var lastVerifiedICloudIdentityFingerprint: String? {
        defaults.string(forKey: Key.lastVerifiedICloudIdentityFingerprint)
    }

    func setLastVerifiedICloudIdentityFingerprint(_ fingerprint: String) {
        defaults.set(
            fingerprint,
            forKey: Key.lastVerifiedICloudIdentityFingerprint
        )
        defaults.synchronize()
    }

    func makeJournalRootBookmark(for url: URL) throws -> Data {
        try Self.makeJournalRootBookmark(for: url)
    }

    nonisolated static func makeJournalRootBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: bookmarkCreationOptions,
            includingResourceValuesForKeys: [
                .fileResourceIdentifierKey,
                .volumeIdentifierKey,
            ],
            relativeTo: nil
        )
    }

    func applyJournalRoot(
        intent: JournalRootDefaultsIntent,
        url: URL,
        bookmarkData: Data?
    ) {
        switch intent {
        case .preserve:
            return
        case .customBookmark:
            guard let bookmarkData else { return }
            defaults.set(bookmarkData, forKey: Key.journalRootBookmark)
            defaults.set(url.path, forKey: Key.journalRootPath)
            defaults.set(true, forKey: Key.journalRootConfirmedByApp)
        case .appDefault:
            persistDefaultJournalRoot(url)
        case .resetToDefault:
            defaults.removeObject(forKey: Key.journalRootBookmark)
            defaults.removeObject(forKey: Key.journalRootPath)
            defaults.removeObject(forKey: Key.journalRootConfirmedByApp)
        }
        defaults.synchronize()
    }

    func sanitizeLegacyJournalRootIfNeeded() {
        #if os(macOS)
        guard let storedPath = defaults.string(forKey: Key.journalRootPath) else {
            return
        }
        let storedURL = URL(fileURLWithPath: storedPath, isDirectory: true)
        let shouldNormalize = JournalStore.isLegacyVisibleICloudDriveRoot(storedURL)
            || JournalStore.isStaleAppICloudContainerRoot(storedURL)
        guard shouldNormalize else { return }
        let appICloudRoot = JournalStore.appICloudRootURL()
            ?? JournalStore.macAppICloudRootFallbackURL()
        persistDefaultJournalRoot(appICloudRoot)
        #endif
    }

    private func persistDefaultJournalRoot(_ url: URL) {
        defaults.set(url.path, forKey: Key.journalRootPath)
        defaults.removeObject(forKey: Key.journalRootBookmark)
        defaults.set(true, forKey: Key.journalRootConfirmedByApp)
        defaults.synchronize()
    }

    nonisolated private static var bookmarkCreationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        return [.withSecurityScope]
        #else
        return []
        #endif
    }

    private var bookmarkResolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        return [.withSecurityScope]
        #else
        return []
        #endif
    }
}

enum AppDeviceIdentityAdapter {
    private static let persistentIDKey = "LocalJournalDeviceID"

    static func configureCore(defaults: UserDefaults = .standard) {
        let existing = defaults.string(forKey: persistentIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier: String
        if let existing, !existing.isEmpty {
            identifier = existing
        } else {
            identifier = UUID().uuidString
            defaults.set(identifier, forKey: persistentIDKey)
        }

        precondition(
            DeviceIdentity.configure(
                id: identifier,
                displayName: currentDeviceDisplayName
            ),
            "Device identity must be configured before domain models are constructed"
        )
    }

    private static var currentDeviceDisplayName: String {
        #if UI_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_DEVICE_NAME_LOOKUP"
        ] == "1" {
            return "Isolated Test Device"
        }
        #endif

        // ProcessInfo.hostName delegates to NSHost and can perform a blocking
        // reverse-DNS lookup. On a physical iPhone without a resolvable host,
        // that can hold the main thread until the process-launch watchdog
        // terminates the app. gethostname(2) reads the local kernel value and
        // never waits for DNS.
        var hostNameBuffer = [CChar](repeating: 0, count: 256)
        let hostNameStatus = hostNameBuffer.withUnsafeMutableBufferPointer {
            guard let baseAddress = $0.baseAddress else { return Int32(-1) }
            return gethostname(baseAddress, $0.count)
        }
        if hostNameStatus == 0 {
            let endIndex = hostNameBuffer.firstIndex(of: 0)
                ?? hostNameBuffer.endIndex
            let hostNameBytes = hostNameBuffer[..<endIndex].map {
                UInt8(bitPattern: $0)
            }
            let localHostName = String(decoding: hostNameBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !localHostName.isEmpty {
                return localHostName
            }
        }

        let environment = ProcessInfo.processInfo.environment
        if let computerName = environment["COMPUTERNAME"], !computerName.isEmpty {
            return computerName
        }
        if let hostName = environment["HOSTNAME"], !hostName.isEmpty {
            return hostName
        }
        if let userName = environment["USER"], !userName.isEmpty {
            return "\(userName)'s Mac"
        }
        return "Local Device"
    }
}
