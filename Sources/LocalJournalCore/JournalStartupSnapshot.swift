import Foundation

public struct JournalStartupSnapshot: Sendable {
    public var activeEntries: [JournalEntry]
    public var trashEntries: [JournalEntry]
    public var templates: [JournalTemplate]
    public var locationNames: [JournalLocationName]
    public var accessoryLoadWarnings: [String]

    public init(
        activeEntries: [JournalEntry],
        trashEntries: [JournalEntry],
        templates: [JournalTemplate],
        locationNames: [JournalLocationName],
        accessoryLoadWarnings: [String] = []
    ) {
        self.activeEntries = activeEntries
        self.trashEntries = trashEntries
        self.templates = templates
        self.locationNames = locationNames
        self.accessoryLoadWarnings = accessoryLoadWarnings
    }
}

public enum JournalStartupLoader {
    public static func load(from store: JournalStore) throws -> JournalStartupSnapshot {
        let activeEntries = try store.loadEntries()
        let trashEntries = try store.loadTrashEntries()
        var warnings: [String] = []

        let templates: [JournalTemplate]
        do {
            templates = try store.loadTemplates()
        } catch {
            templates = []
            warnings.append("Templates unavailable: \(Self.shortMessage(for: error))")
        }

        let locationNames: [JournalLocationName]
        do {
            locationNames = try store.loadLocationNames()
        } catch {
            locationNames = []
            warnings.append("Named places unavailable: \(Self.shortMessage(for: error))")
        }

        return JournalStartupSnapshot(
            activeEntries: activeEntries,
            trashEntries: trashEntries,
            templates: templates,
            locationNames: locationNames,
            accessoryLoadWarnings: warnings
        )
    }

    private static func shortMessage(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
            if let path = nsError.userInfo[NSFilePathErrorKey] as? String {
                return "\(URL(fileURLWithPath: path).lastPathComponent) (\(nsError.domain) \(nsError.code))"
            }
            return "\(nsError.domain) \(nsError.code)"
        }
        if let description = (error as? LocalizedError)?.errorDescription, !description.isEmpty {
            return description
        }
        return "\(nsError.domain) \(nsError.code)"
    }
}
