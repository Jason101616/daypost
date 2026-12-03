import Foundation

/// Redacted, typed diagnostics safe to surface in logs and UI. The type has no
/// fields capable of carrying a journal title, body, media filename, or path.
public struct JournalIssue: Error, Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case invalidMarkdownEncoding
        case malformedRevisionMarker
        case malformedSidecar
        case missingMarkdown
        case missingSidecar
        case identityMismatch
        case revisionMismatch
        case unsupportedSidecarSchema
        case duplicateLogicalEntryID
        case conflictCopyDetected
        case unrecognizedJournalData
        case transactionRecoveryRequired
        case temporarilyUnavailable
        case permissionDenied
        case rootIdentityChanged
        case corruptIndex
        /// The entry's files do not match its recorded revision history. The
        /// snapshot shows the last authenticated version; writes stay closed.
        case canonicalDivergence
        /// Two devices edited the entry offline; it needs an explicit merge.
        case branchConflict
        /// Another device's change to this entry is still arriving.
        case syncPending
    }

    public enum Component: String, Codable, Sendable {
        case markdown
        case sidecar
        case identity
        case revision
        case transaction
        case root
        case index
    }

    public var entryID: EntryID?
    public var kind: Kind
    public var component: Component

    public var id: String {
        "\(entryID?.description ?? "journal"):\(component.rawValue):\(kind.rawValue)"
    }

    public init(entryID: EntryID?, kind: Kind, component: Component) {
        self.entryID = entryID
        self.kind = kind
        self.component = component
    }

    public var isRetryable: Bool {
        switch kind {
        case .temporarilyUnavailable,
             .permissionDenied,
             .rootIdentityChanged,
             .transactionRecoveryRequired,
             .syncPending:
            return true
        default:
            return false
        }
    }
}

public struct JournalSnapshot: Equatable, Sendable {
    public var active: [VersionedEntry]
    public var trash: [VersionedEntry]
    public var issues: [JournalIssue]

    public init(
        active: [VersionedEntry],
        trash: [VersionedEntry],
        issues: [JournalIssue] = []
    ) {
        self.active = active
        self.trash = trash
        self.issues = issues
    }
}

public enum JournalDiagnosticDecoder {
    public static func markdown(
        _ data: Data,
        entryID: EntryID?,
        expectedRevision: PersistedRevision? = nil,
        expectedBodyDigest: String? = nil,
        expectedMarkerEntryID: EntryID? = nil
    ) -> Result<DecodedJournalMarkdown, JournalIssue> {
        do {
            return .success(
                try JournalMarkdownCodec.decode(
                    data,
                    expectedEntryID: expectedMarkerEntryID,
                    expectedRevision: expectedRevision,
                    expectedBodyDigest: expectedBodyDigest
                )
            )
        } catch let error as JournalMarkdownCodecError {
            let kind: JournalIssue.Kind
            let component: JournalIssue.Component
            switch error {
            case .invalidUTF8:
                kind = .invalidMarkdownEncoding
                component = .markdown
            case .malformedRevisionMarker:
                kind = .malformedRevisionMarker
                component = .markdown
            case .entryIDMismatch:
                kind = .identityMismatch
                component = .identity
            case .missingRevisionMarker,
                 .revisionMismatch,
                 .bodyDigestMismatch,
                 .legacyRevisionCannotBeEncoded:
                kind = .revisionMismatch
                component = .revision
            }
            return .failure(
                JournalIssue(entryID: entryID, kind: kind, component: component)
            )
        } catch {
            return .failure(
                JournalIssue(
                    entryID: entryID,
                    kind: .invalidMarkdownEncoding,
                    component: .markdown
                )
            )
        }
    }

    public static func sidecar(
        _ data: Data,
        entryID: EntryID?
    ) -> Result<JournalSidecar, JournalIssue> {
        guard let payload = try? JSONSerialization.jsonObject(with: data),
              let object = payload as? [String: Any]
        else {
            return .failure(
                JournalIssue(
                    entryID: entryID,
                    kind: .malformedSidecar,
                    component: .sidecar
                )
            )
        }

        if let schemaVersion = object["schemaVersion"] as? Int,
           schemaVersion > JournalSidecar.latestSupportedSchemaVersion {
            return .failure(
                JournalIssue(
                    entryID: entryID,
                    kind: .unsupportedSidecarSchema,
                    component: .sidecar
                )
            )
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let sidecar = try decoder.decode(JournalSidecar.self, from: data)
            if !sidecar.revision.isLegacy && !sidecar.revision.isVersioned {
                return .failure(
                    JournalIssue(
                        entryID: entryID,
                        kind: .revisionMismatch,
                        component: .revision
                    )
                )
            }
            if let markdownBodyDigest = sidecar.markdownBodyDigest,
               sidecar.revision.isVersioned,
               markdownBodyDigest != sidecar.revision.observedDigest {
                return .failure(
                    JournalIssue(
                        entryID: entryID,
                        kind: .revisionMismatch,
                        component: .revision
                    )
                )
            }
            return .success(sidecar)
        } catch let error as JournalSidecarCodingError {
            let kind: JournalIssue.Kind
            let component: JournalIssue.Component
            switch error {
            case .unsupportedSchemaVersion:
                kind = .unsupportedSidecarSchema
                component = .sidecar
            case .incompleteVersionedFields, .revisionDigestMismatch:
                kind = .revisionMismatch
                component = .revision
            }
            return .failure(
                JournalIssue(entryID: entryID, kind: kind, component: component)
            )
        } catch JournalIdentityError.invalidRevision,
                JournalIdentityError.invalidRevisionDigest {
            return .failure(
                JournalIssue(
                    entryID: entryID,
                    kind: .revisionMismatch,
                    component: .revision
                )
            )
        } catch {
            return .failure(
                JournalIssue(
                    entryID: entryID,
                    kind: .malformedSidecar,
                    component: .sidecar
                )
            )
        }
    }
}
