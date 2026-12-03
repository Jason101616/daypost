import CryptoKit
import Foundation

public enum JournalMarkdownCodecError: Error, Equatable, Sendable {
    case invalidUTF8
    case malformedRevisionMarker
    case legacyRevisionCannotBeEncoded
    case missingRevisionMarker
    case entryIDMismatch
    case revisionMismatch
    case bodyDigestMismatch
}

public struct DecodedJournalMarkdown: Equatable, Sendable {
    public var body: String
    public var bodyData: Data
    public var markerEntryID: EntryID?
    public var revision: PersistedRevision?
    public var bodyDigest: String

    public var isLegacy: Bool { revision == nil }

    public init(
        body: String,
        bodyData: Data,
        markerEntryID: EntryID?,
        revision: PersistedRevision?,
        bodyDigest: String
    ) {
        self.body = body
        self.bodyData = bodyData
        self.markerEntryID = markerEntryID
        self.revision = revision
        self.bodyDigest = bodyDigest
    }
}

public enum JournalMarkdownCodec {
    private static let reservedMarkerPrefix = "<!-- localjournal:revision:"
    public static let markerPrefix = "<!-- localjournal:revision:v1:"
    public static let markerSuffix = " -->"

    private struct MarkerPayload: Codable, Equatable, Sendable {
        var entryID: EntryID
        var revision: PersistedRevision
    }

    public static func bodyDigest(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func bodyDigest(for body: String) -> String {
        bodyDigest(for: Data(body.utf8))
    }

    public static func markerLine(
        entryID: EntryID,
        revision: PersistedRevision
    ) throws -> String {
        guard revision.isVersioned else {
            throw JournalMarkdownCodecError.legacyRevisionCannotBeEncoded
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(
            MarkerPayload(entryID: entryID, revision: revision)
        )
        return markerPrefix + payload.base64EncodedString() + markerSuffix
    }

    public static func encode(
        body: String,
        entryID: EntryID,
        revision: PersistedRevision
    ) throws -> Data {
        try encode(bodyData: Data(body.utf8), entryID: entryID, revision: revision)
    }

    public static func encode(
        bodyData: Data,
        entryID: EntryID,
        revision: PersistedRevision
    ) throws -> Data {
        guard String(data: bodyData, encoding: .utf8) != nil else {
            throw JournalMarkdownCodecError.invalidUTF8
        }
        guard bodyDigest(for: bodyData) == revision.observedDigest else {
            throw JournalMarkdownCodecError.bodyDigestMismatch
        }
        let marker = try markerLine(entryID: entryID, revision: revision)
        var encoded = Data(marker.utf8)
        encoded.append(0x0A)
        encoded.append(bodyData)
        return encoded
    }

    /// Validates a legacy body while returning its bytes unchanged. This is the
    /// compatibility path used before a revisioned writer is enabled.
    public static func encodeLegacyBody(_ bodyData: Data) throws -> Data {
        guard String(data: bodyData, encoding: .utf8) != nil else {
            throw JournalMarkdownCodecError.invalidUTF8
        }
        return bodyData
    }

    public static func decode(
        _ data: Data,
        expectedEntryID: EntryID? = nil,
        expectedRevision: PersistedRevision? = nil,
        expectedBodyDigest: String? = nil
    ) throws -> DecodedJournalMarkdown {
        let marker = try decodeMarkerIfPresent(from: data)
        // A deletion pulse left behind by a crash on another device is
        // protocol text, never an entry body (even under a legacy sidecar,
        // which carries no marker or digest to catch it).
        guard marker != nil || !data.starts(
            with: Data(
                FoundationUbiquitousCommittedMutationPublisher
                    .deletionPulseHeader.utf8
            )
        ) else {
            throw JournalMarkdownCodecError.revisionMismatch
        }
        let bodyData = marker?.bodyData ?? data
        guard let body = String(data: bodyData, encoding: .utf8) else {
            throw JournalMarkdownCodecError.invalidUTF8
        }
        let digest = bodyDigest(for: bodyData)

        if let marker {
            guard marker.payload.revision.observedDigest == digest else {
                throw JournalMarkdownCodecError.bodyDigestMismatch
            }
        }
        if let expectedBodyDigest,
           !expectedBodyDigest.isEmpty,
           expectedBodyDigest.lowercased() != digest {
            throw JournalMarkdownCodecError.bodyDigestMismatch
        }
        if let expectedEntryID,
           let markerEntryID = marker?.payload.entryID,
           markerEntryID != expectedEntryID {
            throw JournalMarkdownCodecError.entryIDMismatch
        }
        if let expectedRevision {
            if expectedRevision.isLegacy {
                guard marker == nil else {
                    throw JournalMarkdownCodecError.revisionMismatch
                }
            } else {
                guard let marker else {
                    throw JournalMarkdownCodecError.missingRevisionMarker
                }
                guard marker.payload.revision == expectedRevision else {
                    throw JournalMarkdownCodecError.revisionMismatch
                }
                if let expectedEntryID, marker.payload.entryID != expectedEntryID {
                    throw JournalMarkdownCodecError.entryIDMismatch
                }
            }
        }

        return DecodedJournalMarkdown(
            body: body,
            bodyData: bodyData,
            markerEntryID: marker?.payload.entryID,
            revision: marker?.payload.revision,
            bodyDigest: digest
        )
    }

    private static func decodeMarkerIfPresent(
        from data: Data
    ) throws -> (payload: MarkerPayload, bodyData: Data)? {
        let prefixData = Data(markerPrefix.utf8)
        guard data.starts(with: prefixData) else {
            if data.starts(with: Data(reservedMarkerPrefix.utf8)) {
                throw JournalMarkdownCodecError.malformedRevisionMarker
            }
            return nil
        }
        guard let newlineIndex = data.firstIndex(of: 0x0A) else {
            throw JournalMarkdownCodecError.malformedRevisionMarker
        }

        let lineData = Data(data[..<newlineIndex])
        guard let line = String(data: lineData, encoding: .utf8),
              line.hasPrefix(markerPrefix),
              line.hasSuffix(markerSuffix)
        else {
            throw JournalMarkdownCodecError.malformedRevisionMarker
        }

        let payloadStart = line.index(line.startIndex, offsetBy: markerPrefix.count)
        let payloadEnd = line.index(line.endIndex, offsetBy: -markerSuffix.count)
        let encodedPayload = String(line[payloadStart..<payloadEnd])
        guard !encodedPayload.isEmpty,
              let payloadData = Data(base64Encoded: encodedPayload),
              let payload = try? JSONDecoder().decode(MarkerPayload.self, from: payloadData),
              payload.revision.isVersioned
        else {
            throw JournalMarkdownCodecError.malformedRevisionMarker
        }

        let bodyStart = data.index(after: newlineIndex)
        return (payload, Data(data[bodyStart...]))
    }
}
