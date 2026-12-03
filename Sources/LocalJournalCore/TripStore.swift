import Foundation

public enum TripStoreError: Error, Equatable, Sendable {
    case rootUnavailable
    case invalidID
    case notFound
    case newerSchema(Int)
}

extension TripStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .rootUnavailable: "The journal folder is not available right now."
        case .invalidID: "This trip has an invalid identifier."
        case .notFound: "This trip no longer exists."
        case .newerSchema: "This trip was saved by a newer version of Daypost. Update to open it."
        }
    }
}

/// Trip files live in `trips/` beside `entries/` and `footprints/`, so they
/// follow the journal into iCloud Drive and its backups. Reads merge any
/// iCloud conflict copies; every write is a change applied to the newest copy
/// under a file coordinator.
public struct TripStore: Sendable {
    public static let directoryName = "trips"
    private static let suffix = ".trip.json"

    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public struct Listing: Equatable, Sendable {
        /// Newest start date first; undated trips lead.
        public var trips: [Trip]
        /// Files that exist but cannot be read yet: still downloading,
        /// damaged, or from a newer version.
        public var unreadableCount: Int
    }

    private var directory: URL {
        rootURL.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    public func url(for id: String) -> URL {
        directory.appendingPathComponent(id + Self.suffix)
    }

    public func list() -> Listing {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var ids = Set<String>()
        for var name in files {
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                name = String(name.dropFirst().dropLast(".icloud".count))
            }
            guard name.hasSuffix(Self.suffix) else { continue }
            let id = String(name.dropLast(Self.suffix.count))
            if Self.isID(id) { ids.insert(id) }
        }
        var trips: [Trip] = []
        var unreadable = 0
        for id in ids {
            do {
                if let trip = try trip(id) { trips.append(trip) }
            } catch {
                unreadable += 1
            }
        }
        trips.sort { a, b in
            switch (a.startDate, b.startDate) {
            case (nil, nil): a.createdAt > b.createdAt
            case (nil, _): true
            case (_, nil): false
            case let (x?, y?): x == y ? a.createdAt > b.createdAt : x > y
            }
        }
        return Listing(trips: trips, unreadableCount: unreadable)
    }

    /// Nil when there is no such trip or it was deleted.
    public func trip(_ id: String) throws -> Trip? {
        guard Self.isID(id) else { throw TripStoreError.invalidID }
        let trip = try read(url(for: id)).trip
        return trip?.deletedAt == nil ? trip : nil
    }

    public func create(_ trip: Trip) throws {
        try write(trip.id) { existing in existing.map { Trip.merged($0, trip) } ?? trip }
    }

    /// Applies `change` to the newest saved copy, so an edit made while
    /// another device's change was arriving does not overwrite it.
    @discardableResult
    public func update(_ id: String, now: Date = Date(), _ change: (inout Trip) -> Void) throws -> Trip {
        try write(id) { existing in
            guard var trip = existing, trip.deletedAt == nil else { throw TripStoreError.notFound }
            let before = trip
            change(&trip)
            if trip != before {
                trip.updatedAt = now
                trip.schemaVersion = Trip.currentSchemaVersion
            }
            return trip
        }
    }

    public func delete(_ id: String, now: Date = Date()) throws {
        try write(id) { existing in
            guard var trip = existing else { throw TripStoreError.notFound }
            trip.title = ""
            trip.city = ""
            trip.cityCoordinate = nil
            trip.startDate = nil
            trip.days = []
            trip.toPlan = []
            trip.removedStopIDs = []
            trip.deletedAt = now
            trip.updatedAt = now
            return trip
        }
    }

    // MARK: Saved places

    private var savedURL: URL { directory.appendingPathComponent("saved-places.json") }

    public func savedPlaces() throws -> TripSavedPlaces {
        try read(savedURL, decode: Self.decodeSaved, merge: TripSavedPlaces.merged).value ?? TripSavedPlaces()
    }

    @discardableResult
    public func updateSavedPlaces(
        now: Date = Date(), _ change: (inout TripSavedPlaces) -> Void
    ) throws -> TripSavedPlaces {
        try write(savedURL, decode: Self.decodeSaved, merge: TripSavedPlaces.merged) { existing in
            var saved = existing ?? TripSavedPlaces()
            let before = saved
            change(&saved)
            if saved != before { saved.updatedAt = now }
            return saved
        }
    }

    // MARK: Files

    private static func isID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private func read(_ url: URL) throws -> (trip: Trip?, conflicts: [NSFileVersion]) {
        let result = try read(url, decode: Self.decode, merge: Trip.merged)
        return (result.value, result.conflicts)
    }

    @discardableResult
    private func write(_ id: String, _ change: (Trip?) throws -> Trip) throws -> Trip {
        guard Self.isID(id) else { throw TripStoreError.invalidID }
        return try write(url(for: id), decode: Self.decode, merge: Trip.merged, change)
    }

    private func read<Value>(
        _ url: URL, decode: (Data) throws -> Value, merge: (Value, Value) -> Value
    ) throws -> (value: Value?, conflicts: [NSFileVersion]) {
        let manager = FileManager.default
        var value: Value?
        if manager.fileExists(atPath: url.path) {
            value = try decode(Data(contentsOf: url))
        } else if manager.fileExists(atPath: JournalStore.iCloudPlaceholderURL(for: url).path) {
            try? manager.startDownloadingUbiquitousItem(at: url)
            throw JournalRootDocumentError.notYetDownloaded
        }
        var conflicts: [NSFileVersion] = []
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            guard let data = try? Data(contentsOf: version.url),
                  let other = try? decode(data) else { continue }
            value = value.map { merge($0, other) } ?? other
            conflicts.append(version)
        }
        return (value, conflicts)
    }

    private func write<Value: Codable & Equatable>(
        _ target: URL,
        decode: (Data) throws -> Value,
        merge: (Value, Value) -> Value,
        _ change: (Value?) throws -> Value
    ) throws -> Value {
        let manager = FileManager.default
        guard manager.fileExists(atPath: rootURL.path) else { throw TripStoreError.rootUnavailable }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var coordinationError: NSError?
        var result: Result<Value, Error>?
        NSFileCoordinator().coordinate(
            writingItemAt: target, options: .forMerging, error: &coordinationError
        ) { writingURL in
            result = Result {
                let current = try read(writingURL, decode: decode, merge: merge)
                let next = try change(current.value)
                if next != current.value || !current.conflicts.isEmpty {
                    try Self.encoder.encode(next).write(to: writingURL, options: .atomic)
                }
                for version in current.conflicts {
                    version.isResolved = true
                    try? version.remove()
                }
                return next
            }
        }
        if let result { return try result.get() }
        throw coordinationError ?? TripStoreError.rootUnavailable
    }

    private static let lock = NSLock()

    private static func decodeSaved(_ data: Data) throws -> TripSavedPlaces {
        let saved = try decoder.decode(TripSavedPlaces.self, from: data)
        guard saved.schemaVersion <= TripSavedPlaces().schemaVersion else {
            throw TripStoreError.newerSchema(saved.schemaVersion)
        }
        return saved
    }

    private static func decode(_ data: Data) throws -> Trip {
        struct Header: Decodable { var schemaVersion: Int }
        let version = try decoder.decode(Header.self, from: data).schemaVersion
        guard version <= Trip.currentSchemaVersion else { throw TripStoreError.newerSchema(version) }
        return try decoder.decode(Trip.self, from: data)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
