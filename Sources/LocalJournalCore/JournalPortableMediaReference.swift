import CryptoKit
import Foundation

public enum JournalPortableMediaError: Error, Equatable, Sendable {
    case invalidIdentifier
    case invalidDigest
    case invalidMetadata
    case oversizedPayload
}

/// Opaque media identity that is safe to replicate. It is deliberately not a
/// PhotoKit identifier, path, filename, bookmark, or device identifier.
public struct JournalPortableMediaID:
    Hashable,
    Codable,
    Sendable,
    Comparable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) throws {
        let normalized = rawValue.lowercased()
        guard JournalPortableMediaCodec.isDigest(normalized) else {
            throw JournalPortableMediaError.invalidIdentifier
        }
        self.rawValue = normalized
    }

    public var description: String { rawValue }

    public static func < (
        lhs: JournalPortableMediaID,
        rhs: JournalPortableMediaID
    ) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(rawValue: container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Identical frozen legacy evidence maps to the same opaque ID on every
    /// device. Callers must supply the exact canonical legacy media-item bytes;
    /// this method never accepts or derives identity from a path or bookmark.
    public static func deterministicLegacy(
        journalNamespaceID: String,
        entryID: EntryID,
        canonicalLegacyMediaItemBytes: Data
    ) throws -> Self {
        let namespace = journalNamespaceID.lowercased()
        guard JournalPortableMediaCodec.isDigest(namespace),
              !canonicalLegacyMediaItemBytes.isEmpty,
              canonicalLegacyMediaItemBytes.count
                <= JournalPortableMediaReference.maximumCanonicalBytes else {
            throw JournalPortableMediaError.invalidMetadata
        }
        var material = Data()
        JournalPortableMediaCodec.append(namespace, to: &material)
        JournalPortableMediaCodec.append(entryID.description, to: &material)
        JournalPortableMediaCodec.append(
            canonicalLegacyMediaItemBytes,
            to: &material
        )
        return try Self(
            rawValue: JournalPortableMediaCodec.digest(
                domain: "LocalJournal.PortableMedia.LegacyIdentity.v1",
                data: material
            )
        )
    }
}

public enum JournalPortableMediaKind: String, Codable, Sendable {
    case image
    case video
    case audio
    case unknown
}

public struct JournalPortableMediaLocation: Codable, Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    fileprivate var isValid: Bool {
        latitude.isFinite
            && longitude.isFinite
            && (-90 ... 90).contains(latitude)
            && (-180 ... 180).contains(longitude)
    }
}

/// Privacy-reviewed portable media metadata. Device-local bindings live in a
/// separate table and cannot be represented by this type, so encoding an event
/// cannot accidentally include PhotoKit IDs, paths, bookmarks, availability,
/// or origin-device details.
public struct JournalPortableMediaReference: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumCanonicalBytes = 64 * 1024

    public let schemaVersion: Int
    public let portableMediaID: JournalPortableMediaID
    public let kind: JournalPortableMediaKind
    public let captureDateMilliseconds: Int64?
    public let durationMilliseconds: Int64?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let location: JournalPortableMediaLocation?
    public let managedBlobContentHash: String?

    public init(
        id: JournalPortableMediaID,
        kind: JournalPortableMediaKind,
        captureDateMilliseconds: Int64? = nil,
        durationMilliseconds: Int64? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        location: JournalPortableMediaLocation? = nil,
        managedBlobContentHash: String? = nil
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.portableMediaID = id
        self.kind = kind
        self.captureDateMilliseconds = captureDateMilliseconds
        self.durationMilliseconds = durationMilliseconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.location = location
        self.managedBlobContentHash = managedBlobContentHash?.lowercased()
        try validate()
    }

    public func canonicalJSONData() throws -> Data {
        try validate()
        let data = try JournalPortableMediaCodec.encode(self)
        guard data.count <= Self.maximumCanonicalBytes else {
            throw JournalPortableMediaError.oversizedPayload
        }
        return data
    }

    public static func decodeCanonicalJSONData(
        _ data: Data
    ) throws -> JournalPortableMediaReference {
        guard !data.isEmpty, data.count <= maximumCanonicalBytes else {
            throw JournalPortableMediaError.oversizedPayload
        }
        let value: Self
        do {
            value = try JSONDecoder().decode(Self.self, from: data)
        } catch let error as JournalPortableMediaError {
            throw error
        } catch {
            throw JournalPortableMediaError.invalidMetadata
        }
        try value.validate()
        guard try value.canonicalJSONData() == data else {
            throw JournalPortableMediaError.invalidMetadata
        }
        return value
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion,
              captureDateMilliseconds.map({ $0 >= 0 }) ?? true,
              durationMilliseconds.map({ $0 >= 0 }) ?? true,
              pixelWidth.map({ (1 ... 1_000_000).contains($0) }) ?? true,
              pixelHeight.map({ (1 ... 1_000_000).contains($0) }) ?? true,
              location?.isValid ?? true else {
            throw JournalPortableMediaError.invalidMetadata
        }
        if let managedBlobContentHash {
            guard JournalPortableMediaCodec.isDigest(managedBlobContentHash) else {
                throw JournalPortableMediaError.invalidDigest
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case portableMediaID
        case kind
        case captureDateMilliseconds
        case durationMilliseconds
        case pixelWidth
        case pixelHeight
        case location
        case managedBlobContentHash
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.portableMediaID = try container.decode(
            JournalPortableMediaID.self,
            forKey: .portableMediaID
        )
        self.kind = try container.decode(
            JournalPortableMediaKind.self,
            forKey: .kind
        )
        self.captureDateMilliseconds = try container.decodeIfPresent(
            Int64.self,
            forKey: .captureDateMilliseconds
        )
        self.durationMilliseconds = try container.decodeIfPresent(
            Int64.self,
            forKey: .durationMilliseconds
        )
        self.pixelWidth = try container.decodeIfPresent(
            Int.self,
            forKey: .pixelWidth
        )
        self.pixelHeight = try container.decodeIfPresent(
            Int.self,
            forKey: .pixelHeight
        )
        self.location = try container.decodeIfPresent(
            JournalPortableMediaLocation.self,
            forKey: .location
        )
        self.managedBlobContentHash = try container.decodeIfPresent(
            String.self,
            forKey: .managedBlobContentHash
        )?.lowercased()
        try validate()
    }
}

enum JournalPortableMediaCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    static func append(_ value: String, to data: inout Data) {
        append(Data(value.utf8), to: &data)
    }

    static func append(_ value: Data, to data: inout Data) {
        var count = UInt64(value.count).bigEndian
        Swift.withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(value)
    }
}
