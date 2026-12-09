import Foundation

/// How a freshly built day may change what is already saved.
public enum FootprintWriteOrigin: Sendable {
    /// Built without being asked (photo backfill): never revives a deleted
    /// day and never replaces a stronger source.
    case automatic
    /// A file the user chose to import: may refill a deleted day.
    case userImport
    /// Rebuilt from this device's own fixes.
    case recording
}

public enum FootprintWriteOutcome: Equatable, Sendable {
    case written
    case unchanged
    case keptStronger
    case keptDeleted
}

/// Day files live in `footprints/YYYY/MM/` beside `entries/`. They are not
/// inside `entries/` because released builds report any unfamiliar JSON
/// there as a damaged entry.
public final class FootprintStore: @unchecked Sendable {
    public static let directoryName = "footprints"
    private static let suffix = ".footprint.json"

    public let rootURL: URL
    private let cacheDirectory: URL
    /// Routes from Apple Health, laid over the saved days when read.
    public let workouts: FootprintWorkoutStore
    private let fileManager = FileManager.default
    private let lock = NSLock()

    public init(rootURL: URL, cacheDirectory: URL = FootprintPointDatabase.directory) {
        self.rootURL = rootURL
        self.cacheDirectory = cacheDirectory
        workouts = FootprintWorkoutStore(rootURL: rootURL, directory: cacheDirectory)
    }

    public func url(forDay date: String) -> URL {
        rootURL
            .appendingPathComponent(Self.directoryName, isDirectory: true)
            .appendingPathComponent(String(date.prefix(4)), isDirectory: true)
            .appendingPathComponent(String(date.dropFirst(5).prefix(2)), isDirectory: true)
            .appendingPathComponent(date + Self.suffix)
    }

    /// Every day file, including deleted-day markers and files iCloud has not
    /// downloaded yet.
    public func recordDates() -> [String] {
        let directory = rootURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var dates = Set<String>()
        for case let url as URL in enumerator {
            var name = url.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                name = String(name.dropFirst().dropLast(".icloud".count))
            }
            guard name.hasSuffix(Self.suffix) else { continue }
            let date = String(name.dropLast(Self.suffix.count))
            if Self.isDate(date) { dates.insert(date) }
        }
        dates.formUnion(workouts.days().keys)
        return dates.sorted()
    }

    public func record(_ date: String) throws -> FootprintDay? {
        try read(url(forDay: date)).day
    }

    @discardableResult
    public func write(
        _ incoming: FootprintDay,
        origin: FootprintWriteOrigin,
        now: Date = Date()
    ) throws -> FootprintWriteOutcome {
        var outcome = FootprintWriteOutcome.written
        try update(date: incoming.date) { existing in
            let (next, result) = Self.apply(incoming, over: existing, origin: origin, now: now)
            outcome = result
            return next
        }
        return outcome
    }

    /// What writing `incoming` over `existing` would do; nil day means the
    /// file stays as it is.
    static func apply(
        _ incoming: FootprintDay,
        over existing: FootprintDay?,
        origin: FootprintWriteOrigin,
        now: Date = Date()
    ) -> (FootprintDay?, FootprintWriteOutcome) {
        var next = incoming
        if let existing {
            if existing.deletedAt != nil {
                if origin == .automatic { return (nil, .keptDeleted) }
                if origin == .recording { next.clearedBefore = existing.deletedAt }
            } else {
                // A rebuild from this device's own fixes always applies: a day
                // it wrote earlier must not outrank what it knows now.
                if origin != .recording,
                   let old = existing.strongestSource, let new = incoming.strongestSource, new < old {
                    return (nil, .keptStronger)
                }
                next.removedStayIDs = Array(Set(existing.removedStayIDs + incoming.removedStayIDs)).sorted()
                next.uncalibratedStayIDs = existing.uncalibratedStayIDs
                next.clearedBefore = existing.clearedBefore
                next.cuts = existing.cuts
                next.excludedSeconds = existing.excludedSeconds
            }
        }
        next.stays.removeAll { next.removedStayIDs.contains($0.id) }
        next.applyArrivalOverrides()
        next.applyCuts()
        if let existing, existing.deletedAt == nil {
            // Files keep whole seconds, so compare what would be saved.
            let saved = asSaved(next)
            let before = asSaved(existing)
            if before.stays == saved.stays, before.trips == saved.trips,
               before.removedStayIDs == saved.removedStayIDs, before.cuts == saved.cuts {
                return (nil, .unchanged)
            }
        }
        next.updatedAt = now
        return (next, .written)
    }

    private static func asSaved(_ day: FootprintDay) -> FootprintDay {
        (try? decoder.decode(FootprintDay.self, from: encoder.encode(day))) ?? day
    }

    /// Every saved day that is readable right now, oldest first.
    public func allDays() -> [FootprintDay] {
        dayDates().compactMap { try? day($0) }
    }

    // MARK: Summaries

    private struct CachedDay: Codable {
        var modified: Double
        var size: Int
        var day: FootprintDay
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var caches: [String: [String: CachedDay]] = [:]

    /// Every readable day record, deletion markers included, for totals over
    /// years of days. Only files that changed since last time are opened; the
    /// rest come from a copy kept on this device, which can always be rebuilt.
    public func summaryRecords() -> [String: FootprintDay] {
        Self.cacheLock.lock()
        defer { Self.cacheLock.unlock() }
        let name = FootprintPointDatabase.defaultURL(journalRootURL: rootURL)
            .deletingPathExtension().lastPathComponent
        let url = cacheDirectory.appendingPathComponent(name + ".days.json")
        let cached = Self.caches[url.path]
            ?? (try? JSONDecoder().decode([String: CachedDay].self, from: Data(contentsOf: url)))
            ?? [:]
        var next: [String: CachedDay] = [:]
        var changed: [(date: String, modified: Double, size: Int)] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let directory = rootURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        let files = fileManager.enumerator(at: directory, includingPropertiesForKeys: keys)
        while let file = files?.nextObject() as? URL {
            var filename = file.lastPathComponent
            let isPlaceholder = filename.hasPrefix(".") && filename.hasSuffix(".icloud")
            if isPlaceholder { filename = String(filename.dropFirst().dropLast(".icloud".count)) }
            guard filename.hasSuffix(Self.suffix) else { continue }
            let date = String(filename.dropLast(Self.suffix.count))
            guard Self.isDate(date) else { continue }
            if isPlaceholder {
                try? fileManager.startDownloadingUbiquitousItem(at: self.url(forDay: date))
                if next[date] == nil { next[date] = cached[date] }
                continue
            }
            let values = try? file.resourceValues(forKeys: Set(keys))
            let modified = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            let size = values?.fileSize ?? 0
            if let entry = cached[date], entry.modified == modified, entry.size == size {
                next[date] = entry
            } else {
                changed.append((date, modified, size))
            }
        }
        if !changed.isEmpty {
            // Each read also asks iCloud about conflicts, which is mostly waiting.
            let results = NSLock()
            DispatchQueue.concurrentPerform(iterations: changed.count) { index in
                let file = changed[index]
                let day = try? record(file.date)
                results.lock()
                defer { results.unlock() }
                if let day {
                    next[file.date] = CachedDay(modified: file.modified, size: file.size, day: day)
                } else {
                    next[file.date] = cached[file.date]
                }
            }
        }
        Self.caches[url.path] = next
        if !changed.isEmpty || next.count != cached.count, let data = try? JSONEncoder().encode(next) {
            try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        return next.mapValues(\.day)
    }

    /// Asks iCloud for every day file: the backup needs them all on this
    /// device, and so do place histories. A no-op for local journals.
    public func requestDownloads() {
        for date in recordDates() {
            try? fileManager.startDownloadingUbiquitousItem(at: url(forDay: date))
        }
    }

    // MARK: Files

    static func merged(_ a: FootprintDay, _ b: FootprintDay) -> FootprintDay {
        var winner = a.updatedAt >= b.updatedAt ? a : b
        if winner.deletedAt == nil {
            winner.removedStayIDs = Array(Set(a.removedStayIDs + b.removedStayIDs)).sorted()
            winner.stays.removeAll { winner.removedStayIDs.contains($0.id) }
            let other = a.updatedAt >= b.updatedAt ? b : a
            let missing = (other.cuts ?? []).filter { cut in !(winner.cuts ?? []).contains { $0.id == cut.id } }
            if !missing.isEmpty { winner.cuts = (winner.cuts ?? []) + missing }
            let seconds = Set((a.excludedSeconds ?? []) + (b.excludedSeconds ?? []))
            winner.excludedSeconds = seconds.isEmpty ? nil : seconds.sorted()
            winner.applyCuts()
        }
        return winner
    }

    private static func isDate(_ value: String) -> Bool {
        value.count == 10 && DateFormatting.day(from: value) != nil
    }

    private func read(_ url: URL) throws -> (day: FootprintDay?, conflicts: [NSFileVersion]) {
        var day: FootprintDay?
        if fileManager.fileExists(atPath: url.path) {
            day = try Self.decoder.decode(FootprintDay.self, from: Data(contentsOf: url))
        } else if fileManager.fileExists(atPath: JournalStore.iCloudPlaceholderURL(for: url).path) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
            throw JournalRootDocumentError.notYetDownloaded
        }
        // Days saved before gaps were left open may join photos far apart.
        if let saved = day {
            day?.trips.removeAll { $0.joinsDistantFixes(savedBy: saved.parser) }
        }
        if let day, day.schemaVersion > FootprintDay.currentSchemaVersion {
            throw FootprintStoreError.newerSchema(day.schemaVersion)
        }
        var conflicts: [NSFileVersion] = []
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            guard let data = try? Data(contentsOf: version.url),
                  let other = try? Self.decoder.decode(FootprintDay.self, from: data),
                  other.schemaVersion <= FootprintDay.currentSchemaVersion else { continue }
            day = day.map { Self.merged($0, other) } ?? other
            conflicts.append(version)
        }
        return (day, conflicts)
    }

    func update(date: String, _ change: (FootprintDay?) throws -> FootprintDay?) throws {
        guard Self.isDate(date) else { throw FootprintStoreError.invalidDate }
        guard fileManager.fileExists(atPath: rootURL.path) else { throw FootprintStoreError.rootUnavailable }
        lock.lock()
        defer { lock.unlock() }
        let target = url(forDay: date)
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(
            writingItemAt: target, options: .forMerging, error: &coordinationError
        ) { writingURL in
            do {
                let current = try read(writingURL)
                guard let next = try change(current.day) else { return }
                try Self.encoder.encode(next).write(to: writingURL, options: .atomic)
                for version in current.conflicts {
                    version.isResolved = true
                    try? version.remove()
                }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        if let coordinationError { throw coordinationError }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

public enum FootprintStoreError: Error, Equatable {
    case invalidDate
    case rootUnavailable
    case newerSchema(Int)
}

/// Place names share `location-names.json`. Footprint keys carry a prefix and
/// finer coordinates than the media clusters; a name the user typed (`fpu:`)
/// always beats a looked-up one (`fp:`).
public enum FootprintPlaceNames {
    public static let reuseRadius = 80.0

    public static func key(for coordinate: FootprintCoordinate, userNamed: Bool) -> String {
        String(format: "%@:%.4f,%.4f", userNamed ? "fpu" : "fp", coordinate.latitude, coordinate.longitude)
    }

    /// A leading house number, bare or written "No. 85–99".
    private static let houseNumber = #"^(?:[Nn][Oo]\.\s*)?\d[\d\-–~]*(?:,\s*|\s+)"#

    /// A reverse-geocoded name that is really a street address.
    public static func looksLikeAddress(_ name: String) -> Bool {
        name.range(of: houseNumber, options: .regularExpression) != nil
    }

    /// The most recognisable thing to call a spot: a named area, a point of
    /// interest right there, a real name, the neighbourhood, and only then
    /// the address, without its house number.
    public static func preferred(
        areas: [String] = [],
        pointsOfInterest: [(name: String, distance: Double)] = [],
        name: String?,
        neighbourhood: String? = nil,
        address: String? = nil
    ) -> String? {
        if let area = areas.first(where: { !$0.isEmpty }) { return area }
        if let nearest = pointsOfInterest.filter({ $0.distance <= pointOfInterestRadius })
            .min(by: { $0.distance < $1.distance }) {
            return nearest.name
        }
        if let name, !name.isEmpty, !looksLikeAddress(name) { return name }
        if let neighbourhood, !neighbourhood.isEmpty { return neighbourhood }
        guard let street = [name, address].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        let stripped = street.replacingOccurrences(
            of: houseNumber, with: "", options: .regularExpression
        )
        return stripped.isEmpty ? street : stripped
    }

    public static let pointOfInterestRadius = 60.0

    public static func parse(_ key: String) -> (coordinate: FootprintCoordinate, userNamed: Bool)? {
        let parts = key.split(separator: ":")
        guard parts.count == 2, parts[0] == "fp" || parts[0] == "fpu" else { return nil }
        let numbers = parts[1].split(separator: ",").compactMap { Double($0) }
        guard numbers.count == 2 else { return nil }
        return (FootprintCoordinate(latitude: numbers[0], longitude: numbers[1]), parts[0] == "fpu")
    }

    public static func match(
        _ coordinate: FootprintCoordinate,
        in names: [JournalLocationName],
        radius: Double = reuseRadius
    ) -> (name: JournalLocationName, userNamed: Bool)? {
        var best: (name: JournalLocationName, userNamed: Bool, distance: Double)?
        for name in names {
            guard let parsed = parse(name.clusterKey) else { continue }
            let distance = parsed.coordinate.distance(to: coordinate)
            guard distance <= radius else { continue }
            if let current = best,
               (current.userNamed && !parsed.userNamed)
                || (current.userNamed == parsed.userNamed && current.distance <= distance) {
                continue
            }
            best = (name, parsed.userNamed, distance)
        }
        return best.map { ($0.name, $0.userNamed) }
    }
}
