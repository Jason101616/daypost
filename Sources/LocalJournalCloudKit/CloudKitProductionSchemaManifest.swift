import CryptoKit
import Foundation
import LocalJournalCore

public enum CloudKitProductionSchemaDatabase: String, Codable, Sendable {
    case privateDatabase = "private"
}

public struct CloudKitProductionSchemaScope:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let containerIdentifier: String
    public let database: CloudKitProductionSchemaDatabase
    public let zoneName: String

    public init(
        containerIdentifier: String,
        database: CloudKitProductionSchemaDatabase,
        zoneName: String
    ) {
        self.containerIdentifier = containerIdentifier
        self.database = database
        self.zoneName = zoneName
    }
}

public struct CloudKitProductionSchemaAppVersion:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let version: String
    public let build: Int

    public init(version: String, build: Int) {
        self.version = version
        self.build = build
    }
}

public enum CloudKitProductionSchemaFieldType:
    String,
    Codable,
    CaseIterable,
    Sendable
{
    case int64
    case string
    case bytes
}

public enum CloudKitProductionSchemaFieldStorage:
    String,
    Codable,
    CaseIterable,
    Sendable
{
    case clear
    case encrypted
}

public enum CloudKitProductionSchemaCustomIndex:
    String,
    Codable,
    CaseIterable,
    Sendable
{
    case queryable
    case searchable
    case sortable
}

public struct CloudKitProductionSchemaField:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let name: String
    public let type: CloudKitProductionSchemaFieldType
    public let storage: CloudKitProductionSchemaFieldStorage
    public let customIndexes: [CloudKitProductionSchemaCustomIndex]

    public init(
        name: String,
        type: CloudKitProductionSchemaFieldType,
        storage: CloudKitProductionSchemaFieldStorage,
        customIndexes: [CloudKitProductionSchemaCustomIndex]
    ) {
        self.name = name
        self.type = type
        self.storage = storage
        self.customIndexes = customIndexes
    }
}

public struct CloudKitProductionSchemaRecordType:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let name: String
    public let fields: [CloudKitProductionSchemaField]

    public init(name: String, fields: [CloudKitProductionSchemaField]) {
        self.name = name
        self.fields = fields
    }
}

public enum CloudKitProductionSchemaEvidenceStatus:
    String,
    Codable,
    Sendable
{
    case pending
    case observed
}

public struct CloudKitProductionSchemaDevelopmentMeasuredLimits:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let status: CloudKitProductionSchemaEvidenceStatus
    public let maximumPayloadByteCount: Int?
    public let maximumChunkByteCount: Int?

    public init(
        status: CloudKitProductionSchemaEvidenceStatus,
        maximumPayloadByteCount: Int?,
        maximumChunkByteCount: Int?
    ) {
        self.status = status
        self.maximumPayloadByteCount = maximumPayloadByteCount
        self.maximumChunkByteCount = maximumChunkByteCount
    }

    public static let pending = Self(
        status: .pending,
        maximumPayloadByteCount: nil,
        maximumChunkByteCount: nil
    )
}

public struct CloudKitProductionSchemaDashboardGeneration:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let status: CloudKitProductionSchemaEvidenceStatus
    public let generationIdentifier: String?

    public init(
        status: CloudKitProductionSchemaEvidenceStatus,
        generationIdentifier: String?
    ) {
        self.status = status
        self.generationIdentifier = generationIdentifier
    }

    public static let pending = Self(
        status: .pending,
        generationIdentifier: nil
    )
}

public enum CloudKitProductionSchemaPendingRequirement:
    String,
    Codable,
    Equatable,
    Sendable
{
    case developmentMeasuredLimits
    case dashboardGeneration
}

public enum CloudKitProductionSchemaProductionReadiness:
    Equatable,
    Sendable
{
    case refused(pending: [CloudKitProductionSchemaPendingRequirement])
    case externalReviewRequired
}

public struct CloudKitProductionDesiredSchemaManifest:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let formatVersion: Int
    public let scope: CloudKitProductionSchemaScope
    public let codecSchemaVersion: Int
    public let minimumReader: CloudKitProductionSchemaAppVersion
    public let minimumWriter: CloudKitProductionSchemaAppVersion
    public let developmentMeasuredLimits:
        CloudKitProductionSchemaDevelopmentMeasuredLimits
    public let dashboardGeneration: CloudKitProductionSchemaDashboardGeneration
    public let recordTypes: [CloudKitProductionSchemaRecordType]

    public init(
        formatVersion: Int,
        scope: CloudKitProductionSchemaScope,
        codecSchemaVersion: Int,
        minimumReader: CloudKitProductionSchemaAppVersion,
        minimumWriter: CloudKitProductionSchemaAppVersion,
        developmentMeasuredLimits:
            CloudKitProductionSchemaDevelopmentMeasuredLimits,
        dashboardGeneration: CloudKitProductionSchemaDashboardGeneration,
        recordTypes: [CloudKitProductionSchemaRecordType]
    ) {
        self.formatVersion = formatVersion
        self.scope = scope
        self.codecSchemaVersion = codecSchemaVersion
        self.minimumReader = minimumReader
        self.minimumWriter = minimumWriter
        self.developmentMeasuredLimits = developmentMeasuredLimits
        self.dashboardGeneration = dashboardGeneration
        self.recordTypes = recordTypes
    }

    public var productionReadiness:
        CloudKitProductionSchemaProductionReadiness
    {
        var pending: [CloudKitProductionSchemaPendingRequirement] = []
        if developmentMeasuredLimits.status != .observed
            || developmentMeasuredLimits.maximumPayloadByteCount
                .map({ $0 > 0 }) != true
            || developmentMeasuredLimits.maximumChunkByteCount
                .map({ $0 > 0 }) != true
        {
            pending.append(.developmentMeasuredLimits)
        }
        if dashboardGeneration.status != .observed
            || dashboardGeneration.generationIdentifier
                .map({
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                }) != true
        {
            pending.append(.dashboardGeneration)
        }
        guard pending.isEmpty else {
            return .refused(pending: pending)
        }
        return .externalReviewRequired
    }

    public static let localJournalManagedV1: Self = {
        let fields: [CloudKitProductionSchemaField] = [
            .init(
                name: "schemaVersion",
                type: .int64,
                storage: .clear,
                customIndexes: []
            ),
            .init(
                name: "payloadByteCount",
                type: .int64,
                storage: .clear,
                customIndexes: []
            ),
            .init(
                name: "logicalDigest",
                type: .string,
                storage: .encrypted,
                customIndexes: []
            ),
            .init(
                name: "payload",
                type: .bytes,
                storage: .encrypted,
                customIndexes: []
            ),
            .init(
                name: "payloadSHA256",
                type: .string,
                storage: .encrypted,
                customIndexes: []
            ),
        ]
        let names = SyncComponentKind.allCases.map { kind -> String in
            do {
                return try CloudKitRecordCodec.recordType(for: kind)
            } catch {
                preconditionFailure("codec record type mapping must be total")
            }
        }.sorted()
        return Self(
            formatVersion: 1,
            scope: .init(
                containerIdentifier: DaypostIdentity.iCloudContainer,
                database: .privateDatabase,
                zoneName: CloudKitRecordCodec.managedZoneName
            ),
            codecSchemaVersion: CloudKitRecordCodec.currentSchemaVersion,
            minimumReader: .init(version: "1.0", build: 76),
            minimumWriter: .init(version: "1.0", build: 76),
            developmentMeasuredLimits: .pending,
            dashboardGeneration: .pending,
            recordTypes: names.map {
                .init(name: $0, fields: fields)
            }
        )
    }()
}

public enum CloudKitProductionSchemaManifestError: Error, Equatable, Sendable {
    case desiredManifestDrift
    case machineManifestDigestMismatch
}

public struct CloudKitProductionSchemaManifestValidator: Sendable {
    public static let machineManifestSHA256 =
        "90bc88809d91903861ba9711bf0e0c3ab50638bc41c0c0222d912497172ef610"

    public init() {}

    public func validateMachineManifest(
        _ data: Data
    ) throws -> CloudKitProductionDesiredSchemaManifest {
        let digest = SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
        guard digest == Self.machineManifestSHA256 else {
            throw CloudKitProductionSchemaManifestError
                .machineManifestDigestMismatch
        }
        let manifest = try JSONDecoder().decode(
            CloudKitProductionDesiredSchemaManifest.self,
            from: data
        )
        return try validate(manifest)
    }

    public func validate(
        _ manifest: CloudKitProductionDesiredSchemaManifest
    ) throws -> CloudKitProductionDesiredSchemaManifest {
        guard manifest == .localJournalManagedV1 else {
            throw CloudKitProductionSchemaManifestError.desiredManifestDrift
        }
        return manifest
    }
}

public enum CloudKitProductionSchemaPriorKnowledge:
    String,
    Codable,
    Equatable,
    Sendable
{
    case unknown
    case complete
}

public struct CloudKitProductionSchemaPriorSnapshot:
    Codable,
    Equatable,
    Sendable
{
    public let knowledge: CloudKitProductionSchemaPriorKnowledge
    public let scope: CloudKitProductionSchemaScope
    public let recordTypes: [CloudKitProductionSchemaRecordType]

    public init(
        knowledge: CloudKitProductionSchemaPriorKnowledge,
        scope: CloudKitProductionSchemaScope,
        recordTypes: [CloudKitProductionSchemaRecordType]
    ) {
        self.knowledge = knowledge
        self.scope = scope
        self.recordTypes = recordTypes
    }
}

public enum CloudKitProductionSchemaAdditiveDiffError:
    Error,
    Equatable,
    Sendable
{
    case unknownPrior
    case malformedPrior
    case scopeDrift
    case recordTypeRemoved(String)
    case fieldRemoved(recordType: String, field: String)
    case fieldTypeChanged(recordType: String, field: String)
    case fieldStorageChanged(recordType: String, field: String)
    case encryptionDowngrade(recordType: String, field: String)
    case indexWeakened(
        recordType: String,
        field: String,
        index: CloudKitProductionSchemaCustomIndex
    )
}

public struct CloudKitProductionSchemaAdditiveReview:
    Equatable,
    Sendable
{
    public let localReviewDigest: String
    public let addedRecordTypes: [String]
    public let addedFields: [String]
    public let addedIndexes: [String]
    public let productionReadiness:
        CloudKitProductionSchemaProductionReadiness

    fileprivate init(
        localReviewDigest: String,
        addedRecordTypes: [String],
        addedFields: [String],
        addedIndexes: [String],
        productionReadiness: CloudKitProductionSchemaProductionReadiness
    ) {
        self.localReviewDigest = localReviewDigest
        self.addedRecordTypes = addedRecordTypes
        self.addedFields = addedFields
        self.addedIndexes = addedIndexes
        self.productionReadiness = productionReadiness
    }
}

public struct CloudKitProductionSchemaAdditiveDiffVerifier: Sendable {
    private let validateDesiredManifest: Bool

    public init() {
        self.validateDesiredManifest = true
    }

    init(validateDesiredManifest: Bool) {
        self.validateDesiredManifest = validateDesiredManifest
    }

    public func review(
        prior: CloudKitProductionSchemaPriorSnapshot,
        desired: CloudKitProductionDesiredSchemaManifest
    ) throws -> CloudKitProductionSchemaAdditiveReview {
        if validateDesiredManifest {
            _ = try CloudKitProductionSchemaManifestValidator()
                .validate(desired)
        }
        guard prior.knowledge == .complete else {
            throw CloudKitProductionSchemaAdditiveDiffError.unknownPrior
        }
        guard prior.scope == desired.scope else {
            throw CloudKitProductionSchemaAdditiveDiffError.scopeDrift
        }
        try validatePrior(prior.recordTypes)

        let desiredTypes = Dictionary(
            uniqueKeysWithValues: desired.recordTypes.map { ($0.name, $0) }
        )
        let priorTypes = Dictionary(
            uniqueKeysWithValues: prior.recordTypes.map { ($0.name, $0) }
        )

        for priorType in prior.recordTypes.sorted(by: { $0.name < $1.name }) {
            guard let desiredType = desiredTypes[priorType.name] else {
                throw CloudKitProductionSchemaAdditiveDiffError
                    .recordTypeRemoved(priorType.name)
            }
            let desiredFields = Dictionary(
                uniqueKeysWithValues: desiredType.fields.map { ($0.name, $0) }
            )
            for priorField in priorType.fields.sorted(by: { $0.name < $1.name }) {
                guard let desiredField = desiredFields[priorField.name] else {
                    throw CloudKitProductionSchemaAdditiveDiffError.fieldRemoved(
                        recordType: priorType.name,
                        field: priorField.name
                    )
                }
                guard priorField.type == desiredField.type else {
                    throw CloudKitProductionSchemaAdditiveDiffError
                        .fieldTypeChanged(
                            recordType: priorType.name,
                            field: priorField.name
                        )
                }
                if priorField.storage == .encrypted,
                   desiredField.storage == .clear {
                    throw CloudKitProductionSchemaAdditiveDiffError
                        .encryptionDowngrade(
                            recordType: priorType.name,
                            field: priorField.name
                        )
                }
                guard priorField.storage == desiredField.storage else {
                    throw CloudKitProductionSchemaAdditiveDiffError
                        .fieldStorageChanged(
                            recordType: priorType.name,
                            field: priorField.name
                        )
                }
                for index in priorField.customIndexes.sorted(
                    by: { $0.rawValue < $1.rawValue }
                ) where !desiredField.customIndexes.contains(index) {
                    throw CloudKitProductionSchemaAdditiveDiffError.indexWeakened(
                        recordType: priorType.name,
                        field: priorField.name,
                        index: index
                    )
                }
            }
        }

        let addedRecordTypes = desired.recordTypes
            .map(\.name)
            .filter { priorTypes[$0] == nil }
            .sorted()
        var addedFields: [String] = []
        var addedIndexes: [String] = []
        for desiredType in desired.recordTypes.sorted(by: { $0.name < $1.name }) {
            guard let priorType = priorTypes[desiredType.name] else {
                continue
            }
            let priorFields = Dictionary(
                uniqueKeysWithValues: priorType.fields.map { ($0.name, $0) }
            )
            for desiredField in desiredType.fields.sorted(
                by: { $0.name < $1.name }
            ) {
                guard let priorField = priorFields[desiredField.name] else {
                    addedFields.append(
                        "\(desiredType.name).\(desiredField.name)"
                    )
                    continue
                }
                for index in desiredField.customIndexes.sorted(
                    by: { $0.rawValue < $1.rawValue }
                ) where !priorField.customIndexes.contains(index) {
                    addedIndexes.append(
                        "\(desiredType.name).\(desiredField.name).\(index.rawValue)"
                    )
                }
            }
        }

        return CloudKitProductionSchemaAdditiveReview(
            localReviewDigest: localReviewDigest(
                prior: prior,
                desired: desired
            ),
            addedRecordTypes: addedRecordTypes,
            addedFields: addedFields.sorted(),
            addedIndexes: addedIndexes.sorted(),
            productionReadiness: desired.productionReadiness
        )
    }

    private func validatePrior(
        _ recordTypes: [CloudKitProductionSchemaRecordType]
    ) throws {
        guard Set(recordTypes.map(\.name)).count == recordTypes.count,
              recordTypes.allSatisfy({ !$0.name.isEmpty }) else {
            throw CloudKitProductionSchemaAdditiveDiffError.malformedPrior
        }
        for recordType in recordTypes {
            guard Set(recordType.fields.map(\.name)).count
                    == recordType.fields.count,
                  recordType.fields.allSatisfy({ !$0.name.isEmpty }) else {
                throw CloudKitProductionSchemaAdditiveDiffError.malformedPrior
            }
            for field in recordType.fields {
                guard Set(field.customIndexes).count
                        == field.customIndexes.count else {
                    throw CloudKitProductionSchemaAdditiveDiffError
                        .malformedPrior
                }
            }
        }
    }

    private func localReviewDigest(
        prior: CloudKitProductionSchemaPriorSnapshot,
        desired: CloudKitProductionDesiredSchemaManifest
    ) -> String {
        var bytes = Data(
            "LocalJournal.CloudKit.ProductionSchemaLocalReview.v1".utf8
        )
        append(prior.knowledge.rawValue, to: &bytes)
        append(prior.scope, to: &bytes)
        append(prior.recordTypes, to: &bytes)
        append(String(desired.formatVersion), to: &bytes)
        append(desired.scope, to: &bytes)
        append(String(desired.codecSchemaVersion), to: &bytes)
        append(desired.minimumReader.version, to: &bytes)
        append(String(desired.minimumReader.build), to: &bytes)
        append(desired.minimumWriter.version, to: &bytes)
        append(String(desired.minimumWriter.build), to: &bytes)
        append(desired.developmentMeasuredLimits.status.rawValue, to: &bytes)
        append(
            desired.developmentMeasuredLimits.maximumPayloadByteCount
                .map(String.init) ?? "pending",
            to: &bytes
        )
        append(
            desired.developmentMeasuredLimits.maximumChunkByteCount
                .map(String.init) ?? "pending",
            to: &bytes
        )
        append(desired.dashboardGeneration.status.rawValue, to: &bytes)
        append(
            desired.dashboardGeneration.generationIdentifier ?? "pending",
            to: &bytes
        )
        append(desired.recordTypes, to: &bytes)
        return SHA256.hash(data: bytes).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private func append(
        _ scope: CloudKitProductionSchemaScope,
        to bytes: inout Data
    ) {
        append(scope.containerIdentifier, to: &bytes)
        append(scope.database.rawValue, to: &bytes)
        append(scope.zoneName, to: &bytes)
    }

    private func append(
        _ recordTypes: [CloudKitProductionSchemaRecordType],
        to bytes: inout Data
    ) {
        for recordType in recordTypes.sorted(by: { $0.name < $1.name }) {
            append(recordType.name, to: &bytes)
            for field in recordType.fields.sorted(by: { $0.name < $1.name }) {
                append(field.name, to: &bytes)
                append(field.type.rawValue, to: &bytes)
                append(field.storage.rawValue, to: &bytes)
                for index in field.customIndexes.sorted(
                    by: { $0.rawValue < $1.rawValue }
                ) {
                    append(index.rawValue, to: &bytes)
                }
            }
        }
    }

    private func append(_ value: String, to bytes: inout Data) {
        let valueBytes = Data(value.utf8)
        var count = UInt64(valueBytes.count).bigEndian
        withUnsafeBytes(of: &count) {
            bytes.append(contentsOf: $0)
        }
        bytes.append(valueBytes)
    }
}
