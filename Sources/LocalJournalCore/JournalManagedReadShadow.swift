import CryptoKit
import Foundation

public enum JournalManagedReadShadowAuthority: String, Codable, Sendable {
    case fileJournalRepository
}

public enum JournalManagedReadShadowDimension: String, CaseIterable, Codable,
    Sendable {
    case timeline
    case entry
    case trash
    case conflict
    case search
}

public enum JournalManagedReadShadowMode: String, Codable, Sendable {
    case legacyFilePrimaryManagedReadShadow
}

public enum JournalManagedReadShadowMigrationState: String, Codable, Sendable {
    case notStarted
    case shadowImporting
    case shadowImportComplete
    case blocked
}

public enum JournalManagedReadShadowLocalSaveState: String, Codable, Sendable {
    case fileRepositoryDurable
    case unavailable
}

public enum JournalManagedReadShadowRemoteProtectionState: String, Codable,
    Sendable {
    case notEnabled
    case unavailable
    case pending
    case verified
}

public struct JournalManagedReadShadowOperationalState: Equatable, Sendable {
    public let migration: JournalManagedReadShadowMigrationState
    public let localSave: JournalManagedReadShadowLocalSaveState
    public let remoteProtection: JournalManagedReadShadowRemoteProtectionState

    public init(
        migration: JournalManagedReadShadowMigrationState,
        localSave: JournalManagedReadShadowLocalSaveState,
        remoteProtection: JournalManagedReadShadowRemoteProtectionState
    ) {
        self.migration = migration
        self.localSave = localSave
        self.remoteProtection = remoteProtection
    }
}

public struct JournalManagedReadShadowSearchProbe: Equatable, Sendable {
    public let query: String
    public let authoritativeMatches: [EntryID]

    public init(query: String, authoritativeMatches: [EntryID]) {
        self.query = query
        self.authoritativeMatches = authoritativeMatches
    }
}

public struct JournalManagedReadShadowDiagnostic: Equatable, Codable, Sendable {
    public let mode: JournalManagedReadShadowMode
    public let migration: JournalManagedReadShadowMigrationState
    public let localSave: JournalManagedReadShadowLocalSaveState
    public let remoteProtection: JournalManagedReadShadowRemoteProtectionState
}

public struct JournalManagedReadShadowMeasurement: Equatable, Codable, Sendable {
    public let dimension: JournalManagedReadShadowDimension
    public let sourceCount: Int
    public let managedCount: Int
    public let mismatchCount: Int
    public let sourceDigest: String
    public let managedDigest: String
}

public struct JournalManagedReadShadowReport: Equatable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let authority: JournalManagedReadShadowAuthority
    public let isComparisonOnly: Bool
    public let measurements: [JournalManagedReadShadowMeasurement]
    public let diagnostic: JournalManagedReadShadowDiagnostic
    public let reportDigest: String

    public var isExact: Bool {
        measurements.allSatisfy { $0.mismatchCount == 0 }
    }

    public func measurement(
        for dimension: JournalManagedReadShadowDimension
    ) -> JournalManagedReadShadowMeasurement? {
        measurements.first { $0.dimension == dimension }
    }
}

/// Comparison-only bridge used while FileJournalRepository remains the sole
/// production authority. The type deliberately exposes no mutation method.
public struct JournalManagedReadShadow: Sendable {
    public static let productionAuthority: JournalManagedReadShadowAuthority =
        .fileJournalRepository
    public static let allowsManagedWrites = false

    private let store: JournalManagedStore

    public init(store: JournalManagedStore) {
        self.store = store
    }

    public func evaluate(
        authoritativeFileSnapshot: JournalSnapshot,
        searchProbes: [JournalManagedReadShadowSearchProbe],
        operationalState: JournalManagedReadShadowOperationalState
    ) async throws -> JournalManagedReadShadowReport {
        let managed = try await managedProjectionRecords()
        let sourceActive = authoritativeFileSnapshot.active.map {
            sourceRecord($0, lifecycle: 0)
        }
        let sourceTrash = authoritativeFileSnapshot.trash.map {
            sourceRecord($0, lifecycle: 1)
        }
        let managedActive = managed.filter {
            $0.lifecycle == 0 && $0.conflict == 0
        }
        let managedTrash = managed.filter {
            $0.lifecycle == 1 && $0.conflict == 0
        }

        var measurements: [JournalManagedReadShadowMeasurement] = []
        measurements.append(
            measurement(
                .timeline,
                source: timelineRecords(sourceActive),
                managed: timelineRecords(managedActive)
            )
        )
        measurements.append(
            measurement(
                .entry,
                source: sourceActive + sourceTrash,
                managed: managed
            )
        )
        measurements.append(
            measurement(
                .trash,
                source: sourceTrash,
                managed: managedTrash
            )
        )

        let sourceConflicts = Set(
            authoritativeFileSnapshot.issues.compactMap { issue in
                issue.kind == .conflictCopyDetected
                    ? issue.entryID?.description
                    : nil
            }
        ).sorted().map { ShadowRecord(key: $0, value: "conflict") }
        let managedConflicts = managed.filter { $0.conflict != 0 }.map {
            ShadowRecord(key: $0.key, value: "conflict")
        }
        measurements.append(
            measurement(
                .conflict,
                source: sourceConflicts,
                managed: managedConflicts
            )
        )

        var sourceSearch: [ShadowRecord] = []
        var managedSearch: [ShadowRecord] = []
        for (offset, probe) in searchProbes.enumerated() {
            let probeKey = digest(
                domain: "LocalJournal.ManagedReadShadow.SearchProbe.v1",
                records: [String(offset), probe.query]
            )
            sourceSearch.append(contentsOf: probe.authoritativeMatches.map {
                ShadowRecord(key: "\(probeKey)|\($0.description)", value: "match")
            })
            let results = try await store.searchManagedProjections(
                probe.query,
                limit: 1_000
            )
            managedSearch.append(contentsOf: results.map {
                ShadowRecord(key: "\(probeKey)|\($0.entryID)", value: "match")
            })
        }
        measurements.append(
            measurement(
                .search,
                source: sourceSearch,
                managed: managedSearch
            )
        )

        measurements.sort { $0.dimension.rawValue < $1.dimension.rawValue }
        let diagnostic = JournalManagedReadShadowDiagnostic(
            mode: .legacyFilePrimaryManagedReadShadow,
            migration: operationalState.migration,
            localSave: operationalState.localSave,
            remoteProtection: operationalState.remoteProtection
        )
        let reportDigest = digest(
            domain: "LocalJournal.ManagedReadShadow.Report.v1",
            records: measurements.map {
                [
                    $0.dimension.rawValue,
                    String($0.sourceCount),
                    String($0.managedCount),
                    String($0.mismatchCount),
                    $0.sourceDigest,
                    $0.managedDigest,
                ].joined(separator: "|")
            } + [
                diagnostic.mode.rawValue,
                diagnostic.migration.rawValue,
                diagnostic.localSave.rawValue,
                diagnostic.remoteProtection.rawValue,
            ]
        )
        return JournalManagedReadShadowReport(
            schemaVersion: JournalManagedReadShadowReport.currentSchemaVersion,
            authority: Self.productionAuthority,
            isComparisonOnly: true,
            measurements: measurements,
            diagnostic: diagnostic,
            reportDigest: reportDigest
        )
    }

    private func managedProjectionRecords() async throws -> [ShadowRecord] {
        var offset = 0
        var records: [ShadowRecord] = []
        while true {
            let window = try await store.projectionWindow(
                limit: 1_000,
                offset: offset
            )
            for summary in window.summaries {
                let body = try await store.projectionBody(entryID: summary.entryID)
                    ?? ""
                let day: String
                if let selected = summary.selectedEventHash,
                   let event = try await store.canonicalManagedEvent(
                       eventHash: selected
                   ),
                   case .snapshot(let snapshot) = event.payload {
                    day = snapshot.journalDay
                } else {
                    day = "none"
                }
                records.append(
                    ShadowRecord(
                        key: summary.entryID,
                        value: [
                            day,
                            summary.title,
                            body,
                            summary.isStarred ? "1" : "0",
                            String(summary.lifecycleState),
                            String(summary.conflictState),
                            String(summary.updatedAtMilliseconds),
                        ].joined(separator: "|"),
                        lifecycle: summary.lifecycleState,
                        conflict: summary.conflictState,
                        updatedAtMilliseconds: summary.updatedAtMilliseconds
                    )
                )
            }
            offset += window.summaries.count
            if offset >= window.totalMatchingCount || window.summaries.isEmpty {
                break
            }
        }
        return records
    }

    private func sourceRecord(
        _ entry: VersionedEntry,
        lifecycle: Int
    ) -> ShadowRecord {
        ShadowRecord(
            key: entry.id.description,
            value: [
                entry.locator.dateString,
                entry.entry.title,
                entry.entry.body,
                entry.entry.sidecar.isStarred ? "1" : "0",
                String(lifecycle),
                "0",
                String(
                    Int64(
                        (entry.entry.sidecar.updatedAt.timeIntervalSince1970 * 1_000)
                            .rounded()
                    )
                ),
            ].joined(separator: "|"),
            lifecycle: lifecycle,
            conflict: 0,
            updatedAtMilliseconds: Int64(
                (entry.entry.sidecar.updatedAt.timeIntervalSince1970 * 1_000)
                    .rounded()
            )
        )
    }

    private func timelineRecords(_ records: [ShadowRecord]) -> [ShadowRecord] {
        records.sorted {
            if $0.updatedAtMilliseconds != $1.updatedAtMilliseconds {
                return $0.updatedAtMilliseconds > $1.updatedAtMilliseconds
            }
            return $0.key < $1.key
        }
    }

    private func measurement(
        _ dimension: JournalManagedReadShadowDimension,
        source: [ShadowRecord],
        managed: [ShadowRecord]
    ) -> JournalManagedReadShadowMeasurement {
        let sourceValues = Dictionary(
            source.map { ($0.key, $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        let managedValues = Dictionary(
            managed.map { ($0.key, $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        let keys = Set(sourceValues.keys).union(managedValues.keys)
        let mismatches = keys.count {
            sourceValues[$0] != managedValues[$0]
        }
        return JournalManagedReadShadowMeasurement(
            dimension: dimension,
            sourceCount: source.count,
            managedCount: managed.count,
            mismatchCount: mismatches,
            sourceDigest: digest(
                domain: "LocalJournal.ManagedReadShadow.\(dimension.rawValue).v1",
                records: source.map(\.canonical).sorted()
            ),
            managedDigest: digest(
                domain: "LocalJournal.ManagedReadShadow.\(dimension.rawValue).v1",
                records: managed.map(\.canonical).sorted()
            )
        )
    }

    private func digest(domain: String, records: [String]) -> String {
        var data = Data(domain.utf8)
        data.append(0)
        for record in records {
            var count = UInt64(record.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(record.utf8))
        }
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private struct ShadowRecord {
    let key: String
    let value: String
    let lifecycle: Int
    let conflict: Int
    let updatedAtMilliseconds: Int64

    init(
        key: String,
        value: String,
        lifecycle: Int = -1,
        conflict: Int = -1,
        updatedAtMilliseconds: Int64 = 0
    ) {
        self.key = key
        self.value = value
        self.lifecycle = lifecycle
        self.conflict = conflict
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    var canonical: String { "\(key)|\(value)" }
}
