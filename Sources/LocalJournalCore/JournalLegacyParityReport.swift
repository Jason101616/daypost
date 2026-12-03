import CryptoKit
import Foundation

/// Closed semantic dimensions from foundation plan section 19.4. Raw values
/// are opaque on purpose so encoded evidence does not expose field names.
public enum JournalLegacyParityDimension: String, CaseIterable, Codable, Sendable,
    CustomStringConvertible {
    case completeLogicalEntryIDSets = "d01"
    case lifecycleSets = "d02"
    case visibleRootTopology = "d03"
    case sourceManagedEventMappings = "d04"
    case exactTitleBodyBytes = "d05"
    case journalDayExportLocatorTransform = "d06"
    case sourcePairManagedTransformDigests = "d07"
    case legacyRevisionResolution = "d08"
    case starPinHideMediaStableKeyState = "d09"
    case createdAtProvenance = "d10"
    case operationMembershipSemantics = "d11"
    case conflictCanonicalDivergenceState = "d12"
    case timelineOrdering = "d13"
    case searchResultSets = "d14"

    public var description: String { rawValue }
}

public enum JournalLegacyApprovedTranslationContract: String, Codable, Sendable,
    CustomStringConvertible {
    case managedExportLocatorV1 = "t01"
    case sourcePairToCanonicalManagedV1 = "t02"
    case legacyRevisionToManagedHeadV1 = "t03"

    fileprivate var dimension: JournalLegacyParityDimension {
        switch self {
        case .managedExportLocatorV1:
            return .journalDayExportLocatorTransform
        case .sourcePairToCanonicalManagedV1:
            return .sourcePairManagedTransformDigests
        case .legacyRevisionToManagedHeadV1:
            return .legacyRevisionResolution
        }
    }

    public var description: String { rawValue }
}

public enum JournalLegacyParityMeasurementStatus: Equatable, Codable, Sendable,
    CustomStringConvertible {
    case exact
    case approvedTranslation(contract: JournalLegacyApprovedTranslationContract)
    case unexplainedMismatch

    public var description: String {
        switch self {
        case .exact: return "exact"
        case .approvedTranslation: return "approved"
        case .unexplainedMismatch: return "no-go"
        }
    }
}

public enum JournalLegacyParityError: Error, Equatable, Sendable {
    case invalidCount
    case invalidDigest
    case invalidExactStatus
    case invalidApprovedTranslation
    case invalidUnexplainedMismatch
    case incompleteDimensions
    case duplicateDimension
    case reportDigestMismatch
    case fingerprintDigestMismatch
    case contextDigestMismatch
    case receiptDigestMismatch
    case invalidSchemaVersion
}

public struct JournalLegacyParityMeasurement: Equatable, Codable, Sendable,
    CustomStringConvertible {
    public let dimension: JournalLegacyParityDimension
    public let sourceCount: Int
    public let targetCount: Int
    public let sourceDigest: String
    public let targetDigest: String
    public let status: JournalLegacyParityMeasurementStatus

    public init(
        dimension: JournalLegacyParityDimension,
        sourceCount: Int,
        targetCount: Int,
        sourceDigest: String,
        targetDigest: String,
        status: JournalLegacyParityMeasurementStatus
    ) throws {
        guard sourceCount >= 0, targetCount >= 0 else {
            throw JournalLegacyParityError.invalidCount
        }
        guard JournalLegacyParityCodec.isDigest(sourceDigest),
              JournalLegacyParityCodec.isDigest(targetDigest) else {
            throw JournalLegacyParityError.invalidDigest
        }
        switch status {
        case .exact:
            guard sourceCount == targetCount,
                  sourceDigest == targetDigest else {
                throw JournalLegacyParityError.invalidExactStatus
            }
        case .approvedTranslation(let contract):
            guard contract.dimension == dimension,
                  sourceDigest != targetDigest else {
                throw JournalLegacyParityError.invalidApprovedTranslation
            }
        case .unexplainedMismatch:
            guard sourceCount != targetCount || sourceDigest != targetDigest else {
                throw JournalLegacyParityError.invalidUnexplainedMismatch
            }
        }
        self.dimension = dimension
        self.sourceCount = sourceCount
        self.targetCount = targetCount
        self.sourceDigest = sourceDigest
        self.targetDigest = targetDigest
        self.status = status
    }

    public var description: String {
        let statusCode: String
        switch status {
        case .exact: statusCode = "exact"
        case .approvedTranslation: statusCode = "approved"
        case .unexplainedMismatch: statusCode = "no-go"
        }
        return "JournalLegacyParityMeasurement(dimension:\(dimension.rawValue),status:\(statusCode))"
    }

    private enum CodingKeys: String, CodingKey {
        case dimension = "d"
        case sourceCount = "sc"
        case targetCount = "tc"
        case sourceDigest = "sd"
        case targetDigest = "td"
        case status = "s"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            dimension: container.decode(
                JournalLegacyParityDimension.self,
                forKey: .dimension
            ),
            sourceCount: container.decode(Int.self, forKey: .sourceCount),
            targetCount: container.decode(Int.self, forKey: .targetCount),
            sourceDigest: container.decode(String.self, forKey: .sourceDigest),
            targetDigest: container.decode(String.self, forKey: .targetDigest),
            status: container.decode(
                JournalLegacyParityMeasurementStatus.self,
                forKey: .status
            )
        )
    }
}

public struct JournalLegacyParityReport: Equatable, Codable, Sendable,
    CustomStringConvertible {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let measurements: [JournalLegacyParityMeasurement]
    public let reportDigest: String

    public init<S: Sequence>(measurements: S) throws
    where S.Element == JournalLegacyParityMeasurement {
        let values = Array(measurements)
        let dimensions = values.map(\.dimension)
        guard Set(dimensions).count == dimensions.count else {
            throw JournalLegacyParityError.duplicateDimension
        }
        guard Set(dimensions) == Set(JournalLegacyParityDimension.allCases) else {
            throw JournalLegacyParityError.incompleteDimensions
        }
        let sorted = values.sorted { $0.dimension.rawValue < $1.dimension.rawValue }
        schemaVersion = Self.currentSchemaVersion
        self.measurements = sorted
        reportDigest = try JournalLegacyParityCodec.digest(
            domain: "LocalJournal.LegacyParityReport.v1",
            value: DigestPayload(
                schemaVersion: Self.currentSchemaVersion,
                measurements: sorted
            )
        )
    }

    public var exactCount: Int {
        measurements.count { if case .exact = $0.status { true } else { false } }
    }

    public var approvedTranslationCount: Int {
        measurements.count {
            if case .approvedTranslation = $0.status { true } else { false }
        }
    }

    public var unexplainedMismatchCount: Int {
        measurements.count {
            if case .unexplainedMismatch = $0.status { true } else { false }
        }
    }

    public var description: String {
        "JournalLegacyParityReport(dimensions:\(measurements.count),exact:\(exactCount),approved:\(approvedTranslationCount),noGo:\(unexplainedMismatchCount))"
    }

    private struct DigestPayload: Codable {
        let schemaVersion: Int
        let measurements: [JournalLegacyParityMeasurement]
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "v"
        case measurements = "m"
        case reportDigest = "rd"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else {
            throw JournalLegacyParityError.invalidSchemaVersion
        }
        let measurements = try container.decode(
            [JournalLegacyParityMeasurement].self,
            forKey: .measurements
        )
        let suppliedDigest = try container.decode(String.self, forKey: .reportDigest)
        try self.init(measurements: measurements)
        guard suppliedDigest == reportDigest else {
            throw JournalLegacyParityError.reportDigestMismatch
        }
    }
}

public struct JournalLegacySourceFingerprint: Equatable, Codable, Sendable,
    CustomStringConvertible {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let regularFileCount: Int
    public let directoryCount: Int
    public let totalByteCount: Int64
    public let canonicalListingDigest: String
    public let sourcePairSetDigest: String
    public let metadataDigest: String
    public let fingerprintDigest: String

    public init(
        regularFileCount: Int,
        directoryCount: Int,
        totalByteCount: Int64,
        canonicalListingDigest: String,
        sourcePairSetDigest: String,
        metadataDigest: String
    ) throws {
        guard regularFileCount >= 0,
              directoryCount >= 0,
              totalByteCount >= 0 else {
            throw JournalLegacyParityError.invalidCount
        }
        guard JournalLegacyParityCodec.isDigest(canonicalListingDigest),
              JournalLegacyParityCodec.isDigest(sourcePairSetDigest),
              JournalLegacyParityCodec.isDigest(metadataDigest) else {
            throw JournalLegacyParityError.invalidDigest
        }
        schemaVersion = Self.currentSchemaVersion
        self.regularFileCount = regularFileCount
        self.directoryCount = directoryCount
        self.totalByteCount = totalByteCount
        self.canonicalListingDigest = canonicalListingDigest
        self.sourcePairSetDigest = sourcePairSetDigest
        self.metadataDigest = metadataDigest
        fingerprintDigest = try JournalLegacyParityCodec.digest(
            domain: "LocalJournal.LegacySourceFingerprint.v1",
            value: DigestPayload(
                schemaVersion: Self.currentSchemaVersion,
                regularFileCount: regularFileCount,
                directoryCount: directoryCount,
                totalByteCount: totalByteCount,
                canonicalListingDigest: canonicalListingDigest,
                sourcePairSetDigest: sourcePairSetDigest,
                metadataDigest: metadataDigest
            )
        )
    }

    public var description: String {
        "JournalLegacySourceFingerprint(files:\(regularFileCount),directories:\(directoryCount),bytes:\(totalByteCount))"
    }

    private struct DigestPayload: Codable {
        let schemaVersion: Int
        let regularFileCount: Int
        let directoryCount: Int
        let totalByteCount: Int64
        let canonicalListingDigest: String
        let sourcePairSetDigest: String
        let metadataDigest: String
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "v"
        case regularFileCount = "fc"
        case directoryCount = "dc"
        case totalByteCount = "bc"
        case canonicalListingDigest = "ld"
        case sourcePairSetDigest = "pd"
        case metadataDigest = "md"
        case fingerprintDigest = "fd"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else {
            throw JournalLegacyParityError.invalidSchemaVersion
        }
        let suppliedDigest = try container.decode(
            String.self,
            forKey: .fingerprintDigest
        )
        try self.init(
            regularFileCount: container.decode(Int.self, forKey: .regularFileCount),
            directoryCount: container.decode(Int.self, forKey: .directoryCount),
            totalByteCount: container.decode(Int64.self, forKey: .totalByteCount),
            canonicalListingDigest: container.decode(
                String.self,
                forKey: .canonicalListingDigest
            ),
            sourcePairSetDigest: container.decode(
                String.self,
                forKey: .sourcePairSetDigest
            ),
            metadataDigest: container.decode(String.self, forKey: .metadataDigest)
        )
        guard suppliedDigest == fingerprintDigest else {
            throw JournalLegacyParityError.fingerprintDigestMismatch
        }
    }
}

public struct JournalLegacyParityScanContext: Equatable, Codable, Sendable,
    CustomStringConvertible {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let namespaceID: String
    public let migrationEpochDigest: String
    public let frozenManifestDigest: String
    public let managedTargetIntegrityGeneration: Int64
    public let contextDigest: String

    public init(
        namespaceID: String,
        migrationEpochDigest: String,
        frozenManifestDigest: String,
        managedTargetIntegrityGeneration: Int64
    ) throws {
        guard JournalLegacyParityCodec.isDigest(namespaceID),
              JournalLegacyParityCodec.isDigest(migrationEpochDigest),
              JournalLegacyParityCodec.isDigest(frozenManifestDigest) else {
            throw JournalLegacyParityError.invalidDigest
        }
        guard managedTargetIntegrityGeneration > 0 else {
            throw JournalLegacyParityError.invalidCount
        }
        schemaVersion = Self.currentSchemaVersion
        self.namespaceID = namespaceID
        self.migrationEpochDigest = migrationEpochDigest
        self.frozenManifestDigest = frozenManifestDigest
        self.managedTargetIntegrityGeneration = managedTargetIntegrityGeneration
        contextDigest = try JournalLegacyParityCodec.digest(
            domain: "LocalJournal.LegacyParityScanContext.v1",
            value: DigestPayload(
                schemaVersion: Self.currentSchemaVersion,
                namespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                frozenManifestDigest: frozenManifestDigest,
                managedTargetIntegrityGeneration: managedTargetIntegrityGeneration
            )
        )
    }

    public var description: String {
        "JournalLegacyParityScanContext(generation:\(managedTargetIntegrityGeneration))"
    }

    private struct DigestPayload: Codable {
        let schemaVersion: Int
        let namespaceID: String
        let migrationEpochDigest: String
        let frozenManifestDigest: String
        let managedTargetIntegrityGeneration: Int64
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "v"
        case namespaceID = "n"
        case migrationEpochDigest = "e"
        case frozenManifestDigest = "m"
        case managedTargetIntegrityGeneration = "g"
        case contextDigest = "cd"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else {
            throw JournalLegacyParityError.invalidSchemaVersion
        }
        let suppliedDigest = try container.decode(String.self, forKey: .contextDigest)
        try self.init(
            namespaceID: container.decode(String.self, forKey: .namespaceID),
            migrationEpochDigest: container.decode(
                String.self,
                forKey: .migrationEpochDigest
            ),
            frozenManifestDigest: container.decode(
                String.self,
                forKey: .frozenManifestDigest
            ),
            managedTargetIntegrityGeneration: container.decode(
                Int64.self,
                forKey: .managedTargetIntegrityGeneration
            )
        )
        guard suppliedDigest == contextDigest else {
            throw JournalLegacyParityError.contextDigestMismatch
        }
    }
}

public struct JournalLegacyParityScanReceipt: Equatable, Codable, Sendable,
    CustomStringConvertible {
    public let namespaceID: String
    public let migrationEpochDigest: String
    public let frozenManifestDigest: String
    public let managedTargetIntegrityGeneration: Int64
    public let contextDigest: String
    public let sourceFingerprintDigest: String
    public let reportDigest: String
    public let receiptDigest: String

    public init(
        context: JournalLegacyParityScanContext,
        sourceFingerprint: JournalLegacySourceFingerprint,
        report: JournalLegacyParityReport
    ) throws {
        namespaceID = context.namespaceID
        migrationEpochDigest = context.migrationEpochDigest
        frozenManifestDigest = context.frozenManifestDigest
        managedTargetIntegrityGeneration = context.managedTargetIntegrityGeneration
        contextDigest = context.contextDigest
        sourceFingerprintDigest = sourceFingerprint.fingerprintDigest
        reportDigest = report.reportDigest
        receiptDigest = try JournalLegacyParityCodec.digest(
            domain: "LocalJournal.LegacyParityScanReceipt.v1",
            value: DigestPayload(
                namespaceID: context.namespaceID,
                migrationEpochDigest: context.migrationEpochDigest,
                frozenManifestDigest: context.frozenManifestDigest,
                managedTargetIntegrityGeneration:
                    context.managedTargetIntegrityGeneration,
                contextDigest: context.contextDigest,
                sourceFingerprintDigest: sourceFingerprint.fingerprintDigest,
                reportDigest: report.reportDigest
            )
        )
    }

    public var description: String {
        "JournalLegacyParityScanReceipt(generation:\(managedTargetIntegrityGeneration),contentFree:true)"
    }

    private struct DigestPayload: Codable {
        let namespaceID: String
        let migrationEpochDigest: String
        let frozenManifestDigest: String
        let managedTargetIntegrityGeneration: Int64
        let contextDigest: String
        let sourceFingerprintDigest: String
        let reportDigest: String
    }

    private enum CodingKeys: String, CodingKey {
        case namespaceID = "n"
        case migrationEpochDigest = "e"
        case frozenManifestDigest = "m"
        case managedTargetIntegrityGeneration = "g"
        case contextDigest = "cd"
        case sourceFingerprintDigest = "fd"
        case reportDigest = "rd"
        case receiptDigest = "xd"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let namespaceID = try container.decode(String.self, forKey: .namespaceID)
        let migrationEpochDigest = try container.decode(
            String.self,
            forKey: .migrationEpochDigest
        )
        let frozenManifestDigest = try container.decode(
            String.self,
            forKey: .frozenManifestDigest
        )
        let generation = try container.decode(
            Int64.self,
            forKey: .managedTargetIntegrityGeneration
        )
        let contextDigest = try container.decode(String.self, forKey: .contextDigest)
        let fingerprint = try container.decode(
            String.self,
            forKey: .sourceFingerprintDigest
        )
        let report = try container.decode(String.self, forKey: .reportDigest)
        let suppliedReceiptDigest = try container.decode(
            String.self,
            forKey: .receiptDigest
        )
        guard JournalLegacyParityCodec.isDigest(namespaceID),
              JournalLegacyParityCodec.isDigest(migrationEpochDigest),
              JournalLegacyParityCodec.isDigest(frozenManifestDigest),
              generation > 0,
              JournalLegacyParityCodec.isDigest(contextDigest),
              JournalLegacyParityCodec.isDigest(fingerprint),
              JournalLegacyParityCodec.isDigest(report) else {
            throw JournalLegacyParityError.invalidDigest
        }
        let context = try JournalLegacyParityScanContext(
            namespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            frozenManifestDigest: frozenManifestDigest,
            managedTargetIntegrityGeneration: generation
        )
        guard context.contextDigest == contextDigest else {
            throw JournalLegacyParityError.contextDigestMismatch
        }
        let expectedReceiptDigest = try JournalLegacyParityCodec.digest(
            domain: "LocalJournal.LegacyParityScanReceipt.v1",
            value: DigestPayload(
                namespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                frozenManifestDigest: frozenManifestDigest,
                managedTargetIntegrityGeneration: generation,
                contextDigest: contextDigest,
                sourceFingerprintDigest: fingerprint,
                reportDigest: report
            )
        )
        guard suppliedReceiptDigest == expectedReceiptDigest else {
            throw JournalLegacyParityError.receiptDigestMismatch
        }
        self.namespaceID = namespaceID
        self.migrationEpochDigest = migrationEpochDigest
        self.frozenManifestDigest = frozenManifestDigest
        managedTargetIntegrityGeneration = generation
        self.contextDigest = contextDigest
        sourceFingerprintDigest = fingerprint
        reportDigest = report
        receiptDigest = suppliedReceiptDigest
    }
}

public enum JournalLegacyParityNoGo: Equatable, Codable, Sendable {
    case sourceFingerprintChanged
    case unexplainedMismatch(count: Int)
    case fixedPointNotEstablished
    case fixedPointChanged
    case receiptContextMismatch
}

public enum JournalLegacyParityGateStatus: Equatable, Codable, Sendable,
    CustomStringConvertible {
    case advanceEligible
    case noGo(JournalLegacyParityNoGo)

    public var description: String {
        switch self {
        case .advanceEligible:
            return "JournalLegacyParityGateStatus(advanceEligible)"
        case .noGo(.sourceFingerprintChanged):
            return "JournalLegacyParityGateStatus(noGo:sourceChanged)"
        case .noGo(.unexplainedMismatch(let count)):
            return "JournalLegacyParityGateStatus(noGo:mismatchCount:\(count))"
        case .noGo(.fixedPointNotEstablished):
            return "JournalLegacyParityGateStatus(noGo:fixedPointMissing)"
        case .noGo(.fixedPointChanged):
            return "JournalLegacyParityGateStatus(noGo:fixedPointChanged)"
        case .noGo(.receiptContextMismatch):
            return "JournalLegacyParityGateStatus(noGo:receiptContextMismatch)"
        }
    }
}

public enum JournalLegacyParityGate {
    public static func evaluate(
        report: JournalLegacyParityReport,
        context: JournalLegacyParityScanContext,
        sourceFingerprintBefore: JournalLegacySourceFingerprint,
        sourceFingerprintAfter: JournalLegacySourceFingerprint,
        previousScan: JournalLegacyParityScanReceipt?
    ) -> JournalLegacyParityGateStatus {
        guard sourceFingerprintBefore == sourceFingerprintAfter else {
            return .noGo(.sourceFingerprintChanged)
        }
        guard report.unexplainedMismatchCount == 0 else {
            return .noGo(
                .unexplainedMismatch(count: report.unexplainedMismatchCount)
            )
        }
        guard let previousScan else {
            return .noGo(.fixedPointNotEstablished)
        }
        guard previousScan.namespaceID == context.namespaceID,
              previousScan.migrationEpochDigest == context.migrationEpochDigest,
              previousScan.frozenManifestDigest == context.frozenManifestDigest,
              previousScan.managedTargetIntegrityGeneration
                == context.managedTargetIntegrityGeneration,
              previousScan.contextDigest == context.contextDigest else {
            return .noGo(.receiptContextMismatch)
        }
        guard previousScan.sourceFingerprintDigest
                == sourceFingerprintAfter.fingerprintDigest,
              previousScan.reportDigest == report.reportDigest else {
            return .noGo(.fixedPointChanged)
        }
        return .advanceEligible
    }
}

private enum JournalLegacyParityCodec {
    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    static func digest<T: Encodable>(domain: String, value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = Data(domain.utf8)
        bytes.append(0)
        bytes.append(try encoder.encode(value))
        return SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }
            .joined()
    }

}
