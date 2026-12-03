import CryptoKit
import Foundation

public enum CloudKitManifestKind: UInt8, Equatable, Sendable {
    case operation = 1
    case purge = 2
}

public struct CloudKitManifestBounds: Equatable, Sendable {
    public let maximumPageEncodedByteCount: Int
    public let maximumPageCount: Int
    public let maximumTotalMemberCount: Int
    public let maximumMemberByteCount: Int

    public init(
        maximumPageEncodedByteCount: Int,
        maximumPageCount: Int,
        maximumTotalMemberCount: Int,
        maximumMemberByteCount: Int
    ) {
        precondition(maximumPageEncodedByteCount > 0)
        precondition(maximumPageCount > 0)
        precondition(maximumTotalMemberCount >= 0)
        precondition(maximumMemberByteCount >= 0)
        self.maximumPageEncodedByteCount = maximumPageEncodedByteCount
        self.maximumPageCount = maximumPageCount
        self.maximumTotalMemberCount = maximumTotalMemberCount
        self.maximumMemberByteCount = maximumMemberByteCount
    }
}

public struct CloudKitEventChunkBounds: Equatable, Sendable {
    public let maximumChunkByteCount: Int
    public let maximumChunkCount: Int
    public let maximumEventByteCount: Int

    public init(
        maximumChunkByteCount: Int,
        maximumChunkCount: Int,
        maximumEventByteCount: Int
    ) {
        precondition(maximumChunkByteCount > 0)
        precondition(maximumChunkCount > 0)
        precondition(maximumEventByteCount >= 0)
        self.maximumChunkByteCount = maximumChunkByteCount
        self.maximumChunkCount = maximumChunkCount
        self.maximumEventByteCount = maximumEventByteCount
    }
}

public struct CloudKitManifestRoot: Equatable, Sendable {
    public let kind: CloudKitManifestKind
    public let semanticDigest: String
    public let totalMemberCount: Int
    public let pageCount: Int
    public let pageContentRootDigest: String
    public let logicalDigest: String

    public init(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        totalMemberCount: Int,
        pageCount: Int,
        pageContentRootDigest: String,
        logicalDigest: String
    ) {
        self.kind = kind
        self.semanticDigest = semanticDigest
        self.totalMemberCount = totalMemberCount
        self.pageCount = pageCount
        self.pageContentRootDigest = pageContentRootDigest
        self.logicalDigest = logicalDigest
    }
}

public struct CloudKitManifestPage: Equatable, Sendable {
    public let kind: CloudKitManifestKind
    public let semanticDigest: String
    public let ordinal: Int
    public let pageCount: Int
    public let members: [Data]
    public let contentDigest: String
    public let addressLogicalDigest: String
    public let encodedByteCount: Int

    public init(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        ordinal: Int,
        pageCount: Int,
        members: [Data],
        contentDigest: String,
        addressLogicalDigest: String,
        encodedByteCount: Int
    ) {
        self.kind = kind
        self.semanticDigest = semanticDigest
        self.ordinal = ordinal
        self.pageCount = pageCount
        self.members = members
        self.contentDigest = contentDigest
        self.addressLogicalDigest = addressLogicalDigest
        self.encodedByteCount = encodedByteCount
    }
}

public struct CloudKitPagedManifest: Equatable, Sendable {
    public let root: CloudKitManifestRoot
    public let pages: [CloudKitManifestPage]

    public init(root: CloudKitManifestRoot, pages: [CloudKitManifestPage]) {
        self.root = root
        self.pages = pages
    }
}

public struct CloudKitEventChunkManifest: Equatable, Sendable {
    public let canonicalByteCount: Int
    public let chunkCount: Int
    public let eventDigest: String
    public let chunkContentRootDigest: String
    public let logicalDigest: String

    public init(
        canonicalByteCount: Int,
        chunkCount: Int,
        eventDigest: String,
        chunkContentRootDigest: String,
        logicalDigest: String
    ) {
        self.canonicalByteCount = canonicalByteCount
        self.chunkCount = chunkCount
        self.eventDigest = eventDigest
        self.chunkContentRootDigest = chunkContentRootDigest
        self.logicalDigest = logicalDigest
    }
}

public struct CloudKitEventChunk: Equatable, Sendable {
    public let ordinal: Int
    public let chunkCount: Int
    public let bytes: Data
    public let contentDigest: String
    public let addressLogicalDigest: String

    public init(
        ordinal: Int,
        chunkCount: Int,
        bytes: Data,
        contentDigest: String,
        addressLogicalDigest: String
    ) {
        self.ordinal = ordinal
        self.chunkCount = chunkCount
        self.bytes = bytes
        self.contentDigest = contentDigest
        self.addressLogicalDigest = addressLogicalDigest
    }
}

public struct CloudKitChunkedEvent: Equatable, Sendable {
    public let manifest: CloudKitEventChunkManifest
    public let chunks: [CloudKitEventChunk]

    public init(
        manifest: CloudKitEventChunkManifest,
        chunks: [CloudKitEventChunk]
    ) {
        self.manifest = manifest
        self.chunks = chunks
    }
}

extension CloudKitManifestRoot: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitManifestRoot(members: \(totalMemberCount), pages: \(pageCount))"
    }

    public var debugDescription: String { description }
}

extension CloudKitManifestPage: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitManifestPage(ordinal: \(ordinal), pages: \(pageCount), members: \(members.count), encodedBytes: \(encodedByteCount))"
    }

    public var debugDescription: String { description }
}

extension CloudKitPagedManifest: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitPagedManifest(members: \(root.totalMemberCount), pages: \(pages.count))"
    }

    public var debugDescription: String { description }
}

extension CloudKitEventChunkManifest: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitEventChunkManifest(bytes: \(canonicalByteCount), chunks: \(chunkCount))"
    }

    public var debugDescription: String { description }
}

extension CloudKitEventChunk: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitEventChunk(ordinal: \(ordinal), chunks: \(chunkCount), bytes: \(bytes.count))"
    }

    public var debugDescription: String { description }
}

extension CloudKitChunkedEvent: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        "CloudKitChunkedEvent(bytes: \(manifest.canonicalByteCount), chunks: \(chunks.count))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitPagingCodecError: Error, Equatable, Sendable {
    case invalidDigest(field: String)
    case invalidCount(field: String)
    case memberCountExceedsLimit(advertised: Int, limit: Int)
    case memberByteCountExceedsLimit(advertised: Int, limit: Int)
    case pageCountExceedsLimit(advertised: Int, limit: Int)
    case pageCannotFitBound(limit: Int)
    case pageEncodedByteCountExceedsLimit(advertised: Int, limit: Int)
    case pageEncodedByteCountMismatch(ordinal: Int, advertised: Int, actual: Int)
    case missingPage(ordinal: Int)
    case duplicatePage(ordinal: Int)
    case pageOrdinalOutOfRange(ordinal: Int, pageCount: Int)
    case manifestKindMismatch(ordinal: Int)
    case semanticDigestMismatch(ordinal: Int)
    case wrongPageTotal(ordinal: Int, advertised: Int, expected: Int)
    case pageDigestMismatch(ordinal: Int)
    case pageAddressDigestMismatch(ordinal: Int)
    case totalMemberCountMismatch(advertised: Int, actual: Int)
    case pageContentRootDigestMismatch
    case manifestLogicalDigestMismatch
    case eventByteCountExceedsLimit(advertised: Int, limit: Int)
    case chunkCountExceedsLimit(advertised: Int, limit: Int)
    case chunkByteCountExceedsLimit(ordinal: Int, advertised: Int, limit: Int)
    case missingChunk(ordinal: Int)
    case duplicateChunk(ordinal: Int)
    case chunkOrdinalOutOfRange(ordinal: Int, chunkCount: Int)
    case wrongChunkTotal(ordinal: Int, advertised: Int, expected: Int)
    case chunkDigestMismatch(ordinal: Int)
    case chunkAddressDigestMismatch(ordinal: Int)
    case totalEventByteCountMismatch(advertised: Int, actual: Int)
    case eventDigestMismatch
    case chunkContentRootDigestMismatch
    case eventManifestLogicalDigestMismatch
}

extension CloudKitPagingCodecError: CustomStringConvertible,
    CustomDebugStringConvertible {
    public var description: String {
        let name: String
        switch self {
        case .invalidDigest: name = "invalidDigest"
        case .invalidCount: name = "invalidCount"
        case .memberCountExceedsLimit: name = "memberCountExceedsLimit"
        case .memberByteCountExceedsLimit: name = "memberByteCountExceedsLimit"
        case .pageCountExceedsLimit: name = "pageCountExceedsLimit"
        case .pageCannotFitBound: name = "pageCannotFitBound"
        case .pageEncodedByteCountExceedsLimit:
            name = "pageEncodedByteCountExceedsLimit"
        case .pageEncodedByteCountMismatch:
            name = "pageEncodedByteCountMismatch"
        case .missingPage: name = "missingPage"
        case .duplicatePage: name = "duplicatePage"
        case .pageOrdinalOutOfRange: name = "pageOrdinalOutOfRange"
        case .manifestKindMismatch: name = "manifestKindMismatch"
        case .semanticDigestMismatch: name = "semanticDigestMismatch"
        case .wrongPageTotal: name = "wrongPageTotal"
        case .pageDigestMismatch: name = "pageDigestMismatch"
        case .pageAddressDigestMismatch: name = "pageAddressDigestMismatch"
        case .totalMemberCountMismatch: name = "totalMemberCountMismatch"
        case .pageContentRootDigestMismatch:
            name = "pageContentRootDigestMismatch"
        case .manifestLogicalDigestMismatch:
            name = "manifestLogicalDigestMismatch"
        case .eventByteCountExceedsLimit: name = "eventByteCountExceedsLimit"
        case .chunkCountExceedsLimit: name = "chunkCountExceedsLimit"
        case .chunkByteCountExceedsLimit:
            name = "chunkByteCountExceedsLimit"
        case .missingChunk: name = "missingChunk"
        case .duplicateChunk: name = "duplicateChunk"
        case .chunkOrdinalOutOfRange: name = "chunkOrdinalOutOfRange"
        case .wrongChunkTotal: name = "wrongChunkTotal"
        case .chunkDigestMismatch: name = "chunkDigestMismatch"
        case .chunkAddressDigestMismatch: name = "chunkAddressDigestMismatch"
        case .totalEventByteCountMismatch:
            name = "totalEventByteCountMismatch"
        case .eventDigestMismatch: name = "eventDigestMismatch"
        case .chunkContentRootDigestMismatch:
            name = "chunkContentRootDigestMismatch"
        case .eventManifestLogicalDigestMismatch:
            name = "eventManifestLogicalDigestMismatch"
        }
        return "CloudKitPagingCodecError.\(name)"
    }

    public var debugDescription: String { description }
}

/// A pure, deterministic codec for bounded operation/purge manifests and event
/// chunks. It constructs no CloudKit container, database, record, or service.
public struct CloudKitPagingCodec: Sendable {
    public let manifestBounds: CloudKitManifestBounds
    public let eventBounds: CloudKitEventChunkBounds

    public init(
        manifestBounds: CloudKitManifestBounds,
        eventBounds: CloudKitEventChunkBounds
    ) {
        self.manifestBounds = manifestBounds
        self.eventBounds = eventBounds
    }

    public func makeManifest(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        members: [Data]
    ) throws -> CloudKitPagedManifest {
        try Self.requireDigest(semanticDigest, field: "semanticDigest")
        guard members.count <= manifestBounds.maximumTotalMemberCount else {
            throw CloudKitPagingCodecError.memberCountExceedsLimit(
                advertised: members.count,
                limit: manifestBounds.maximumTotalMemberCount
            )
        }
        for member in members {
            guard member.count <= manifestBounds.maximumMemberByteCount else {
                throw CloudKitPagingCodecError.memberByteCountExceedsLimit(
                    advertised: member.count,
                    limit: manifestBounds.maximumMemberByteCount
                )
            }
        }

        let orderedMembers = members.sorted { lhs, rhs in
            lhs.lexicographicallyPrecedes(rhs)
        }
        let provisionalPageCount = 1
        let emptyPageBytes = Self.manifestPageBytes(
            kind: kind,
            semanticDigest: semanticDigest,
            ordinal: 0,
            pageCount: provisionalPageCount,
            members: []
        ).count
        guard emptyPageBytes <= manifestBounds.maximumPageEncodedByteCount else {
            throw CloudKitPagingCodecError.pageCannotFitBound(
                limit: manifestBounds.maximumPageEncodedByteCount
            )
        }

        var memberPages: [[Data]] = [[]]
        for member in orderedMembers {
            let pageIndex = memberPages.count - 1
            var candidate = memberPages[pageIndex]
            candidate.append(member)
            let candidateSize = Self.manifestPageBytes(
                kind: kind,
                semanticDigest: semanticDigest,
                ordinal: pageIndex,
                pageCount: provisionalPageCount,
                members: candidate
            ).count
            if candidateSize <= manifestBounds.maximumPageEncodedByteCount {
                memberPages[pageIndex] = candidate
                continue
            }

            guard !memberPages[pageIndex].isEmpty else {
                throw CloudKitPagingCodecError.pageCannotFitBound(
                    limit: manifestBounds.maximumPageEncodedByteCount
                )
            }
            memberPages.append([member])
            let singleSize = Self.manifestPageBytes(
                kind: kind,
                semanticDigest: semanticDigest,
                ordinal: memberPages.count - 1,
                pageCount: provisionalPageCount,
                members: [member]
            ).count
            guard singleSize <= manifestBounds.maximumPageEncodedByteCount else {
                throw CloudKitPagingCodecError.pageCannotFitBound(
                    limit: manifestBounds.maximumPageEncodedByteCount
                )
            }
        }

        guard memberPages.count <= manifestBounds.maximumPageCount else {
            throw CloudKitPagingCodecError.pageCountExceedsLimit(
                advertised: memberPages.count,
                limit: manifestBounds.maximumPageCount
            )
        }

        let pageCount = memberPages.count
        let pageMaterials = memberPages.enumerated().map { ordinal, pageMembers in
            let bytes = Self.manifestPageBytes(
                kind: kind,
                semanticDigest: semanticDigest,
                ordinal: ordinal,
                pageCount: pageCount,
                members: pageMembers
            )
            return (members: pageMembers, bytes: bytes, digest: Self.digest(bytes))
        }
        let pageContentRootDigest = Self.pageContentRootDigest(
            kind: kind,
            semanticDigest: semanticDigest,
            totalMemberCount: orderedMembers.count,
            pageDigests: pageMaterials.map(\.digest)
        )
        let logicalDigest = Self.manifestLogicalDigest(
            kind: kind,
            semanticDigest: semanticDigest,
            totalMemberCount: orderedMembers.count,
            pageCount: pageCount,
            pageContentRootDigest: pageContentRootDigest
        )
        let root = CloudKitManifestRoot(
            kind: kind,
            semanticDigest: semanticDigest,
            totalMemberCount: orderedMembers.count,
            pageCount: pageCount,
            pageContentRootDigest: pageContentRootDigest,
            logicalDigest: logicalDigest
        )
        let pages = pageMaterials.enumerated().map { ordinal, material in
            CloudKitManifestPage(
                kind: kind,
                semanticDigest: semanticDigest,
                ordinal: ordinal,
                pageCount: pageCount,
                members: material.members,
                contentDigest: material.digest,
                addressLogicalDigest: Self.pageAddressLogicalDigest(
                    kind: kind,
                    rootLogicalDigest: logicalDigest,
                    ordinal: ordinal
                ),
                encodedByteCount: material.bytes.count
            )
        }
        return CloudKitPagedManifest(root: root, pages: pages)
    }

    public func assemble<S: Sequence>(
        root: CloudKitManifestRoot,
        pages: S
    ) throws -> [Data] where S.Element == CloudKitManifestPage {
        guard root.totalMemberCount >= 0 else {
            throw CloudKitPagingCodecError.invalidCount(field: "totalMemberCount")
        }
        guard root.pageCount > 0 else {
            throw CloudKitPagingCodecError.invalidCount(field: "pageCount")
        }
        guard root.totalMemberCount <= manifestBounds.maximumTotalMemberCount else {
            throw CloudKitPagingCodecError.memberCountExceedsLimit(
                advertised: root.totalMemberCount,
                limit: manifestBounds.maximumTotalMemberCount
            )
        }
        guard root.pageCount <= manifestBounds.maximumPageCount else {
            throw CloudKitPagingCodecError.pageCountExceedsLimit(
                advertised: root.pageCount,
                limit: manifestBounds.maximumPageCount
            )
        }
        try Self.requireDigest(root.semanticDigest, field: "semanticDigest")
        try Self.requireDigest(
            root.pageContentRootDigest,
            field: "pageContentRootDigest"
        )
        try Self.requireDigest(root.logicalDigest, field: "logicalDigest")

        var pagesByOrdinal: [Int: CloudKitManifestPage] = [:]
        pagesByOrdinal.reserveCapacity(min(root.pageCount, manifestBounds.maximumPageCount))
        for page in pages {
            guard page.ordinal >= 0, page.ordinal < root.pageCount else {
                throw CloudKitPagingCodecError.pageOrdinalOutOfRange(
                    ordinal: page.ordinal,
                    pageCount: root.pageCount
                )
            }
            guard pagesByOrdinal[page.ordinal] == nil else {
                throw CloudKitPagingCodecError.duplicatePage(ordinal: page.ordinal)
            }
            pagesByOrdinal[page.ordinal] = page
        }
        for ordinal in 0..<root.pageCount where pagesByOrdinal[ordinal] == nil {
            throw CloudKitPagingCodecError.missingPage(ordinal: ordinal)
        }

        var orderedMembers: [Data] = []
        orderedMembers.reserveCapacity(root.totalMemberCount)
        var pageDigests: [String] = []
        pageDigests.reserveCapacity(root.pageCount)
        var validatedMemberCount = 0
        for ordinal in 0..<root.pageCount {
            let page = pagesByOrdinal[ordinal]!
            guard page.kind == root.kind else {
                throw CloudKitPagingCodecError.manifestKindMismatch(ordinal: ordinal)
            }
            guard page.semanticDigest == root.semanticDigest else {
                throw CloudKitPagingCodecError.semanticDigestMismatch(ordinal: ordinal)
            }
            guard page.pageCount == root.pageCount else {
                throw CloudKitPagingCodecError.wrongPageTotal(
                    ordinal: ordinal,
                    advertised: page.pageCount,
                    expected: root.pageCount
                )
            }
            let (candidateMemberCount, memberCountOverflow) =
                validatedMemberCount.addingReportingOverflow(
                    page.members.count
                )
            guard !memberCountOverflow,
                  candidateMemberCount <= manifestBounds.maximumTotalMemberCount else {
                throw CloudKitPagingCodecError.memberCountExceedsLimit(
                    advertised: memberCountOverflow ? Int.max : candidateMemberCount,
                    limit: manifestBounds.maximumTotalMemberCount
                )
            }
            validatedMemberCount = candidateMemberCount
            for member in page.members {
                guard member.count <= manifestBounds.maximumMemberByteCount else {
                    throw CloudKitPagingCodecError.memberByteCountExceedsLimit(
                        advertised: member.count,
                        limit: manifestBounds.maximumMemberByteCount
                    )
                }
            }
            let estimatedByteCount = Self.manifestPageEncodedByteCount(
                members: page.members
            )
            guard estimatedByteCount <= manifestBounds.maximumPageEncodedByteCount else {
                throw CloudKitPagingCodecError.pageEncodedByteCountExceedsLimit(
                    advertised: estimatedByteCount,
                    limit: manifestBounds.maximumPageEncodedByteCount
                )
            }
            let encoded = Self.manifestPageBytes(
                kind: page.kind,
                semanticDigest: page.semanticDigest,
                ordinal: page.ordinal,
                pageCount: page.pageCount,
                members: page.members
            )
            guard page.encodedByteCount <= manifestBounds.maximumPageEncodedByteCount else {
                throw CloudKitPagingCodecError.pageEncodedByteCountExceedsLimit(
                    advertised: page.encodedByteCount,
                    limit: manifestBounds.maximumPageEncodedByteCount
                )
            }
            guard encoded.count <= manifestBounds.maximumPageEncodedByteCount else {
                throw CloudKitPagingCodecError.pageEncodedByteCountExceedsLimit(
                    advertised: encoded.count,
                    limit: manifestBounds.maximumPageEncodedByteCount
                )
            }
            guard page.encodedByteCount == encoded.count else {
                throw CloudKitPagingCodecError.pageEncodedByteCountMismatch(
                    ordinal: ordinal,
                    advertised: page.encodedByteCount,
                    actual: encoded.count
                )
            }
            let digest = Self.digest(encoded)
            guard page.contentDigest == digest else {
                throw CloudKitPagingCodecError.pageDigestMismatch(ordinal: ordinal)
            }
            let addressDigest = Self.pageAddressLogicalDigest(
                kind: root.kind,
                rootLogicalDigest: root.logicalDigest,
                ordinal: ordinal
            )
            guard page.addressLogicalDigest == addressDigest else {
                throw CloudKitPagingCodecError.pageAddressDigestMismatch(
                    ordinal: ordinal
                )
            }
            pageDigests.append(digest)
            orderedMembers.append(contentsOf: page.members)
            guard orderedMembers.count <= root.totalMemberCount else {
                throw CloudKitPagingCodecError.totalMemberCountMismatch(
                    advertised: root.totalMemberCount,
                    actual: orderedMembers.count
                )
            }
        }
        guard orderedMembers.count == root.totalMemberCount else {
            throw CloudKitPagingCodecError.totalMemberCountMismatch(
                advertised: root.totalMemberCount,
                actual: orderedMembers.count
            )
        }
        let pageRoot = Self.pageContentRootDigest(
            kind: root.kind,
            semanticDigest: root.semanticDigest,
            totalMemberCount: root.totalMemberCount,
            pageDigests: pageDigests
        )
        guard pageRoot == root.pageContentRootDigest else {
            throw CloudKitPagingCodecError.pageContentRootDigestMismatch
        }
        let logicalDigest = Self.manifestLogicalDigest(
            kind: root.kind,
            semanticDigest: root.semanticDigest,
            totalMemberCount: root.totalMemberCount,
            pageCount: root.pageCount,
            pageContentRootDigest: root.pageContentRootDigest
        )
        guard logicalDigest == root.logicalDigest else {
            throw CloudKitPagingCodecError.manifestLogicalDigestMismatch
        }
        return orderedMembers
    }

    public func makeEventChunks(
        canonicalBytes: Data
    ) throws -> CloudKitChunkedEvent {
        guard canonicalBytes.count <= eventBounds.maximumEventByteCount else {
            throw CloudKitPagingCodecError.eventByteCountExceedsLimit(
                advertised: canonicalBytes.count,
                limit: eventBounds.maximumEventByteCount
            )
        }
        let chunkCount = max(
            1,
            (canonicalBytes.count + eventBounds.maximumChunkByteCount - 1)
                / eventBounds.maximumChunkByteCount
        )
        guard chunkCount <= eventBounds.maximumChunkCount else {
            throw CloudKitPagingCodecError.chunkCountExceedsLimit(
                advertised: chunkCount,
                limit: eventBounds.maximumChunkCount
            )
        }

        let rawChunks: [Data]
        if canonicalBytes.isEmpty {
            rawChunks = [Data()]
        } else {
            rawChunks = stride(
                from: 0,
                to: canonicalBytes.count,
                by: eventBounds.maximumChunkByteCount
            ).map { offset in
                let end = min(
                    offset + eventBounds.maximumChunkByteCount,
                    canonicalBytes.count
                )
                return Data(canonicalBytes[offset..<end])
            }
        }
        let chunkDigests = rawChunks.enumerated().map { ordinal, bytes in
            Self.eventChunkContentDigest(
                ordinal: ordinal,
                chunkCount: chunkCount,
                bytes: bytes
            )
        }
        let eventDigest = Self.digest(canonicalBytes)
        let chunkRoot = Self.chunkContentRootDigest(
            canonicalByteCount: canonicalBytes.count,
            eventDigest: eventDigest,
            chunkDigests: chunkDigests
        )
        let logicalDigest = Self.eventManifestLogicalDigest(
            canonicalByteCount: canonicalBytes.count,
            chunkCount: chunkCount,
            eventDigest: eventDigest,
            chunkContentRootDigest: chunkRoot
        )
        let manifest = CloudKitEventChunkManifest(
            canonicalByteCount: canonicalBytes.count,
            chunkCount: chunkCount,
            eventDigest: eventDigest,
            chunkContentRootDigest: chunkRoot,
            logicalDigest: logicalDigest
        )
        let chunks = rawChunks.enumerated().map { ordinal, bytes in
            CloudKitEventChunk(
                ordinal: ordinal,
                chunkCount: chunkCount,
                bytes: bytes,
                contentDigest: chunkDigests[ordinal],
                addressLogicalDigest: Self.chunkAddressLogicalDigest(
                    manifestLogicalDigest: logicalDigest,
                    ordinal: ordinal
                )
            )
        }
        return CloudKitChunkedEvent(manifest: manifest, chunks: chunks)
    }

    public func assembleEvent<S: Sequence>(
        manifest: CloudKitEventChunkManifest,
        chunks: S
    ) throws -> Data where S.Element == CloudKitEventChunk {
        guard manifest.canonicalByteCount >= 0 else {
            throw CloudKitPagingCodecError.invalidCount(field: "canonicalByteCount")
        }
        guard manifest.chunkCount > 0 else {
            throw CloudKitPagingCodecError.invalidCount(field: "chunkCount")
        }
        guard manifest.canonicalByteCount <= eventBounds.maximumEventByteCount else {
            throw CloudKitPagingCodecError.eventByteCountExceedsLimit(
                advertised: manifest.canonicalByteCount,
                limit: eventBounds.maximumEventByteCount
            )
        }
        guard manifest.chunkCount <= eventBounds.maximumChunkCount else {
            throw CloudKitPagingCodecError.chunkCountExceedsLimit(
                advertised: manifest.chunkCount,
                limit: eventBounds.maximumChunkCount
            )
        }
        try Self.requireDigest(manifest.eventDigest, field: "eventDigest")
        try Self.requireDigest(
            manifest.chunkContentRootDigest,
            field: "chunkContentRootDigest"
        )
        try Self.requireDigest(manifest.logicalDigest, field: "logicalDigest")

        var chunksByOrdinal: [Int: CloudKitEventChunk] = [:]
        chunksByOrdinal.reserveCapacity(
            min(manifest.chunkCount, eventBounds.maximumChunkCount)
        )
        for chunk in chunks {
            guard chunk.ordinal >= 0, chunk.ordinal < manifest.chunkCount else {
                throw CloudKitPagingCodecError.chunkOrdinalOutOfRange(
                    ordinal: chunk.ordinal,
                    chunkCount: manifest.chunkCount
                )
            }
            guard chunksByOrdinal[chunk.ordinal] == nil else {
                throw CloudKitPagingCodecError.duplicateChunk(
                    ordinal: chunk.ordinal
                )
            }
            chunksByOrdinal[chunk.ordinal] = chunk
        }
        for ordinal in 0..<manifest.chunkCount
        where chunksByOrdinal[ordinal] == nil {
            throw CloudKitPagingCodecError.missingChunk(ordinal: ordinal)
        }

        var totalByteCount = 0
        var chunkDigests: [String] = []
        chunkDigests.reserveCapacity(manifest.chunkCount)
        for ordinal in 0..<manifest.chunkCount {
            let chunk = chunksByOrdinal[ordinal]!
            guard chunk.chunkCount == manifest.chunkCount else {
                throw CloudKitPagingCodecError.wrongChunkTotal(
                    ordinal: ordinal,
                    advertised: chunk.chunkCount,
                    expected: manifest.chunkCount
                )
            }
            guard chunk.bytes.count <= eventBounds.maximumChunkByteCount else {
                throw CloudKitPagingCodecError.chunkByteCountExceedsLimit(
                    ordinal: ordinal,
                    advertised: chunk.bytes.count,
                    limit: eventBounds.maximumChunkByteCount
                )
            }
            let digest = Self.eventChunkContentDigest(
                ordinal: ordinal,
                chunkCount: manifest.chunkCount,
                bytes: chunk.bytes
            )
            guard chunk.contentDigest == digest else {
                throw CloudKitPagingCodecError.chunkDigestMismatch(ordinal: ordinal)
            }
            let addressDigest = Self.chunkAddressLogicalDigest(
                manifestLogicalDigest: manifest.logicalDigest,
                ordinal: ordinal
            )
            guard chunk.addressLogicalDigest == addressDigest else {
                throw CloudKitPagingCodecError.chunkAddressDigestMismatch(
                    ordinal: ordinal
                )
            }
            let (newTotal, overflow) = totalByteCount.addingReportingOverflow(
                chunk.bytes.count
            )
            guard !overflow, newTotal <= eventBounds.maximumEventByteCount else {
                throw CloudKitPagingCodecError.eventByteCountExceedsLimit(
                    advertised: newTotal,
                    limit: eventBounds.maximumEventByteCount
                )
            }
            totalByteCount = newTotal
            chunkDigests.append(digest)
        }
        guard totalByteCount == manifest.canonicalByteCount else {
            throw CloudKitPagingCodecError.totalEventByteCountMismatch(
                advertised: manifest.canonicalByteCount,
                actual: totalByteCount
            )
        }

        var canonicalBytes = Data()
        canonicalBytes.reserveCapacity(totalByteCount)
        for ordinal in 0..<manifest.chunkCount {
            canonicalBytes.append(chunksByOrdinal[ordinal]!.bytes)
        }
        guard Self.digest(canonicalBytes) == manifest.eventDigest else {
            throw CloudKitPagingCodecError.eventDigestMismatch
        }
        let chunkRoot = Self.chunkContentRootDigest(
            canonicalByteCount: manifest.canonicalByteCount,
            eventDigest: manifest.eventDigest,
            chunkDigests: chunkDigests
        )
        guard chunkRoot == manifest.chunkContentRootDigest else {
            throw CloudKitPagingCodecError.chunkContentRootDigestMismatch
        }
        let logicalDigest = Self.eventManifestLogicalDigest(
            canonicalByteCount: manifest.canonicalByteCount,
            chunkCount: manifest.chunkCount,
            eventDigest: manifest.eventDigest,
            chunkContentRootDigest: manifest.chunkContentRootDigest
        )
        guard logicalDigest == manifest.logicalDigest else {
            throw CloudKitPagingCodecError.eventManifestLogicalDigestMismatch
        }
        return canonicalBytes
    }

    private static func manifestPageBytes(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        ordinal: Int,
        pageCount: Int,
        members: [Data]
    ) -> Data {
        var data = Data("LocalJournal.CloudKit.ManifestPage.v1".utf8)
        data.append(kind.rawValue)
        data.append(hexBytes(semanticDigest))
        data.appendUInt64(UInt64(ordinal))
        data.appendUInt64(UInt64(pageCount))
        data.appendUInt64(UInt64(members.count))
        for member in members {
            data.appendUInt64(UInt64(member.count))
            data.append(member)
        }
        return data
    }

    private static func manifestPageEncodedByteCount(
        members: [Data]
    ) -> Int {
        var count = Data("LocalJournal.CloudKit.ManifestPage.v1".utf8).count
            + 1 + 32 + (3 * MemoryLayout<UInt64>.size)
        for member in members {
            let (withLength, lengthOverflow) = count.addingReportingOverflow(
                MemoryLayout<UInt64>.size
            )
            let (withMember, memberOverflow) = withLength.addingReportingOverflow(
                member.count
            )
            if lengthOverflow || memberOverflow {
                return Int.max
            }
            count = withMember
        }
        return count
    }

    private static func pageContentRootDigest(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        totalMemberCount: Int,
        pageDigests: [String]
    ) -> String {
        var data = Data("LocalJournal.CloudKit.ManifestPageRoot.v1".utf8)
        data.append(kind.rawValue)
        data.append(hexBytes(semanticDigest))
        data.appendUInt64(UInt64(totalMemberCount))
        data.appendUInt64(UInt64(pageDigests.count))
        for digest in pageDigests {
            data.append(hexBytes(digest))
        }
        return digest(data)
    }

    private static func manifestLogicalDigest(
        kind: CloudKitManifestKind,
        semanticDigest: String,
        totalMemberCount: Int,
        pageCount: Int,
        pageContentRootDigest: String
    ) -> String {
        var data = Data("LocalJournal.CloudKit.ManifestRoot.v1".utf8)
        data.append(kind.rawValue)
        data.append(hexBytes(semanticDigest))
        data.appendUInt64(UInt64(totalMemberCount))
        data.appendUInt64(UInt64(pageCount))
        data.append(hexBytes(pageContentRootDigest))
        return digest(data)
    }

    private static func pageAddressLogicalDigest(
        kind: CloudKitManifestKind,
        rootLogicalDigest: String,
        ordinal: Int
    ) -> String {
        var data = Data("LocalJournal.CloudKit.ManifestPageAddress.v1".utf8)
        data.append(kind.rawValue)
        data.append(hexBytes(rootLogicalDigest))
        data.appendUInt64(UInt64(ordinal))
        return digest(data)
    }

    private static func eventChunkContentDigest(
        ordinal: Int,
        chunkCount: Int,
        bytes: Data
    ) -> String {
        var data = Data("LocalJournal.CloudKit.EventChunk.v1".utf8)
        data.appendUInt64(UInt64(ordinal))
        data.appendUInt64(UInt64(chunkCount))
        data.appendUInt64(UInt64(bytes.count))
        data.append(bytes)
        return digest(data)
    }

    private static func chunkContentRootDigest(
        canonicalByteCount: Int,
        eventDigest: String,
        chunkDigests: [String]
    ) -> String {
        var data = Data("LocalJournal.CloudKit.EventChunkRoot.v1".utf8)
        data.appendUInt64(UInt64(canonicalByteCount))
        data.append(hexBytes(eventDigest))
        data.appendUInt64(UInt64(chunkDigests.count))
        for digest in chunkDigests {
            data.append(hexBytes(digest))
        }
        return digest(data)
    }

    private static func eventManifestLogicalDigest(
        canonicalByteCount: Int,
        chunkCount: Int,
        eventDigest: String,
        chunkContentRootDigest: String
    ) -> String {
        var data = Data("LocalJournal.CloudKit.EventManifest.v1".utf8)
        data.appendUInt64(UInt64(canonicalByteCount))
        data.appendUInt64(UInt64(chunkCount))
        data.append(hexBytes(eventDigest))
        data.append(hexBytes(chunkContentRootDigest))
        return digest(data)
    }

    private static func chunkAddressLogicalDigest(
        manifestLogicalDigest: String,
        ordinal: Int
    ) -> String {
        var data = Data("LocalJournal.CloudKit.EventChunkAddress.v1".utf8)
        data.append(hexBytes(manifestLogicalDigest))
        data.appendUInt64(UInt64(ordinal))
        return digest(data)
    }

    private static func requireDigest(
        _ value: String,
        field: String
    ) throws {
        guard value.count == 64,
              value.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "0123456789abcdef").contains($0)
              }) else {
            throw CloudKitPagingCodecError.invalidDigest(field: field)
        }
    }

    private static func hexBytes(_ value: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            bytes.append(UInt8(value[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private extension Data {
    mutating func appendUInt64(_ value: UInt64) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes in
            append(contentsOf: bytes)
        }
    }
}
