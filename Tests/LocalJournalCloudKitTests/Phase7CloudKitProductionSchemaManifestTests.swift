import CloudKit
import Foundation
import LocalJournalCore
import XCTest
@testable import LocalJournalCloudKit

final class Phase7CloudKitProductionSchemaManifestTests: XCTestCase {
    func testCheckedInMachineManifestExactlyMatchesCodecBoundDesiredSchema()
        throws
    {
        let data = try Data(contentsOf: machineManifestURL())
        let decoded = try CloudKitProductionSchemaManifestValidator()
            .validateMachineManifest(data)

        XCTAssertEqual(
            try CloudKitProductionSchemaManifestValidator().validate(decoded),
            .localJournalManagedV1
        )
        XCTAssertEqual(decoded, .localJournalManagedV1)
    }

    func testMachineManifestDigestRejectsUnknownAndDuplicateKeysAtEveryLevel()
        throws
    {
        let canonicalBytes = try Data(contentsOf: machineManifestURL())
        let canonicalText = try XCTUnwrap(
            String(data: canonicalBytes, encoding: .utf8)
        )
        let replacements: [(String, String)] = [
            (
                "{\n  \"formatVersion\": 1,",
                "{\n  \"unknownTop\": true,\n  \"formatVersion\": 1,"
            ),
            (
                "\"formatVersion\": 1,",
                "\"formatVersion\": 1,\n  \"formatVersion\": 999,"
            ),
            (
                "\"scope\": {\n    \"containerIdentifier\"",
                "\"scope\": {\n    \"unknownScope\": true,\n"
                    + "    \"containerIdentifier\""
            ),
            (
                "\"containerIdentifier\": "
                    + "\"iCloud.com.example.daypost\",",
                "\"containerIdentifier\": "
                    + "\"iCloud.com.example.daypost\",\n"
                    + "    \"containerIdentifier\": \"iCloud.other\","
            ),
            (
                "\"developmentMeasuredLimits\": {\n    \"status\": "
                    + "\"pending\"",
                "\"developmentMeasuredLimits\": {\n"
                    + "    \"unknownEvidence\": true,\n"
                    + "    \"status\": \"pending\""
            ),
            (
                "\"developmentMeasuredLimits\": {\n    \"status\": "
                    + "\"pending\"",
                "\"developmentMeasuredLimits\": {\n"
                    + "    \"status\": \"pending\",\n"
                    + "    \"status\": \"observed\""
            ),
            (
                "\"name\": \"LJEventChunkV1\",\n      \"fields\"",
                "\"name\": \"LJEventChunkV1\",\n"
                    + "      \"unknownRecordType\": true,\n"
                    + "      \"fields\""
            ),
            (
                "\"name\": \"LJEventChunkV1\",\n      \"fields\"",
                "\"name\": \"LJEventChunkV1\",\n"
                    + "      \"name\": \"LJOtherV1\",\n"
                    + "      \"fields\""
            ),
            (
                "{\"name\": \"schemaVersion\", \"type\": \"int64\"",
                "{\"unknownField\": true, \"name\": \"schemaVersion\", "
                    + "\"type\": \"int64\""
            ),
            (
                "{\"name\": \"schemaVersion\", \"type\": \"int64\"",
                "{\"name\": \"schemaVersion\", \"name\": \"other\", "
                    + "\"type\": \"int64\""
            ),
        ]

        for (needle, replacement) in replacements {
            let mutated = replacingFirst(
                needle,
                with: replacement,
                in: canonicalText
            )
            XCTAssertNotEqual(mutated, canonicalText)
            XCTAssertThrowsError(
                try CloudKitProductionSchemaManifestValidator()
                    .validateMachineManifest(Data(mutated.utf8))
            ) { error in
                XCTAssertEqual(
                    error as? CloudKitProductionSchemaManifestError,
                    .machineManifestDigestMismatch
                )
            }
        }
    }

    func testDesiredSchemaBindsAllElevenCodecTypesToExactFieldContracts()
        throws
    {
        let manifest = CloudKitProductionDesiredSchemaManifest
            .localJournalManagedV1
        let expectedTypes = try Set(
            SyncComponentKind.allCases.map(CloudKitRecordCodec.recordType(for:))
        )

        XCTAssertEqual(manifest.recordTypes.count, 11)
        XCTAssertEqual(Set(manifest.recordTypes.map(\.name)), expectedTypes)
        XCTAssertEqual(manifest.minimumReader, .init(version: "1.0", build: 76))
        XCTAssertEqual(manifest.minimumWriter, .init(version: "1.0", build: 76))

        let expectedFields: Set<CloudKitProductionSchemaField> = [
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
        for recordType in manifest.recordTypes {
            XCTAssertEqual(Set(recordType.fields), expectedFields)
        }
    }

    func testDesiredFieldsMatchActualCodecClearEncryptedAndValueTypes()
        throws
    {
        let codec = CloudKitRecordCodec(maximumPayloadByteCount: 32)
        for kind in SyncComponentKind.allCases {
            let component = try SyncComponentID(
                kind: kind,
                logicalDigest: String(repeating: "a", count: 64)
            )
            let record = try codec.encode(
                .init(
                    component: component,
                    opaqueRecordName: "lj1_schemafixture",
                    payload: Data([0x01, 0x02])
                )
            )
            let recordType = try XCTUnwrap(
                canonical.recordTypes.first { $0.name == record.recordType }
            )
            let encryptedKeys = Set(record.encryptedValues.allKeys())
            let clearKeys = Set(record.allKeys()).subtracting(encryptedKeys)

            XCTAssertEqual(
                clearKeys,
                Set(recordType.fields.filter { $0.storage == .clear }.map(\.name))
            )
            XCTAssertEqual(
                encryptedKeys,
                Set(
                    recordType.fields.filter { $0.storage == .encrypted }
                        .map(\.name)
                )
            )
            for field in recordType.fields {
                let value = field.storage == .encrypted
                    ? record.encryptedValues[field.name]
                    : record[field.name]
                switch field.type {
                case .int64:
                    XCTAssertTrue(value is NSNumber)
                case .string:
                    XCTAssertTrue(value is String)
                case .bytes:
                    XCTAssertTrue(value is Data)
                }
            }
        }
    }

    func testScopeCodecVersionAndPendingEvidenceAreExplicitAndFailClosed() {
        let manifest = CloudKitProductionDesiredSchemaManifest
            .localJournalManagedV1

        XCTAssertEqual(
            manifest.scope,
            .init(
                containerIdentifier: "iCloud.com.example.daypost",
                database: .privateDatabase,
                zoneName: "LocalJournalManagedV1"
            )
        )
        XCTAssertEqual(manifest.codecSchemaVersion, 1)
        XCTAssertEqual(manifest.developmentMeasuredLimits, .pending)
        XCTAssertEqual(manifest.dashboardGeneration, .pending)
        XCTAssertEqual(
            manifest.productionReadiness,
            .refused(
                pending: [.developmentMeasuredLimits, .dashboardGeneration]
            )
        )
    }

    func testInvalidObservedOrPopulatedPendingEvidenceNeverPassesReadiness() {
        let validLimits = CloudKitProductionSchemaDevelopmentMeasuredLimits(
            status: .observed,
            maximumPayloadByteCount: 1,
            maximumChunkByteCount: 1
        )
        let validDashboard = CloudKitProductionSchemaDashboardGeneration(
            status: .observed,
            generationIdentifier: "content-free-generation"
        )
        let samples: [(
            CloudKitProductionSchemaDevelopmentMeasuredLimits,
            CloudKitProductionSchemaDashboardGeneration,
            [CloudKitProductionSchemaPendingRequirement]
        )] = [
            (
                .init(
                    status: .observed,
                    maximumPayloadByteCount: nil,
                    maximumChunkByteCount: 1
                ),
                validDashboard,
                [.developmentMeasuredLimits]
            ),
            (
                .init(
                    status: .observed,
                    maximumPayloadByteCount: 0,
                    maximumChunkByteCount: 1
                ),
                validDashboard,
                [.developmentMeasuredLimits]
            ),
            (
                .init(
                    status: .pending,
                    maximumPayloadByteCount: 1,
                    maximumChunkByteCount: 1
                ),
                validDashboard,
                [.developmentMeasuredLimits]
            ),
            (
                validLimits,
                .init(
                    status: .observed,
                    generationIdentifier: nil
                ),
                [.dashboardGeneration]
            ),
            (
                validLimits,
                .init(
                    status: .observed,
                    generationIdentifier: "   "
                ),
                [.dashboardGeneration]
            ),
            (
                validLimits,
                .init(
                    status: .pending,
                    generationIdentifier: "content-free-generation"
                ),
                [.dashboardGeneration]
            ),
        ]

        for (limits, dashboard, expectedPending) in samples {
            let manifest = replacing(
                canonical,
                developmentMeasuredLimits: limits,
                dashboardGeneration: dashboard
            )
            XCTAssertEqual(
                manifest.productionReadiness,
                .refused(pending: expectedPending)
            )
        }

        XCTAssertEqual(
            replacing(
                canonical,
                developmentMeasuredLimits: validLimits,
                dashboardGeneration: validDashboard
            ).productionReadiness,
            .externalReviewRequired
        )
    }

    func testValidatorRejectsAnyCodecBoundDesiredManifestDrift() {
        let desired = CloudKitProductionDesiredSchemaManifest
            .localJournalManagedV1
        let missingType = replacing(
            desired,
            recordTypes: Array(desired.recordTypes.dropLast())
        )

        XCTAssertThrowsError(
            try CloudKitProductionSchemaManifestValidator()
                .validate(missingType)
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionSchemaManifestError,
                .desiredManifestDrift
            )
        }
    }

    func testUnknownPriorIsRejectedBeforeDiffReview() {
        XCTAssertThrowsError(
            try CloudKitProductionSchemaAdditiveDiffVerifier().review(
                prior: .init(
                    knowledge: .unknown,
                    scope: canonical.scope,
                    recordTypes: canonical.recordTypes
                ),
                desired: canonical
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionSchemaAdditiveDiffError,
                .unknownPrior
            )
        }
    }

    func testScopeDriftIsRejected() {
        let driftedScope = CloudKitProductionSchemaScope(
            containerIdentifier: canonical.scope.containerIdentifier,
            database: canonical.scope.database,
            zoneName: "OtherZone"
        )

        assertDiffRejected(
            prior: .init(
                knowledge: .complete,
                scope: driftedScope,
                recordTypes: canonical.recordTypes
            ),
            expected: .scopeDrift
        )
    }

    func testRecordTypeRemovalOrRenameIsRejected() throws {
        let renamed = CloudKitProductionSchemaRecordType(
            name: "LJFormerNamespaceV1",
            fields: try XCTUnwrap(
                canonical.recordTypes.first(where: { $0.name == "LJNamespaceV1" })
            ).fields
        )
        assertDiffRejected(
            prior: .init(
                knowledge: .complete,
                scope: canonical.scope,
                recordTypes: canonical.recordTypes + [renamed]
            ),
            expected: .recordTypeRemoved("LJFormerNamespaceV1")
        )
    }

    func testFieldRemovalOrRenameIsRejected() throws {
        let namespace = try XCTUnwrap(
            canonical.recordTypes.first(where: { $0.name == "LJNamespaceV1" })
        )
        let formerField = CloudKitProductionSchemaField(
            name: "formerPayload",
            type: .bytes,
            storage: .encrypted,
            customIndexes: []
        )
        let prior = replacing(
            canonical,
            recordTypes: replacing(
                canonical.recordTypes,
                recordTypeNamed: namespace.name,
                with: .init(
                    name: namespace.name,
                    fields: namespace.fields + [formerField]
                )
            )
        )

        assertDiffRejected(
            prior: completePrior(prior),
            expected: .fieldRemoved(
                recordType: namespace.name,
                field: formerField.name
            )
        )
    }

    func testFieldTypeChangeIsRejected() throws {
        let prior = try replacingCanonicalField(
            recordType: "LJEventEnvelopeV1",
            field: "payload",
            type: .string
        )
        assertDiffRejected(
            prior: completePrior(prior),
            expected: .fieldTypeChanged(
                recordType: "LJEventEnvelopeV1",
                field: "payload"
            )
        )
    }

    func testStorageChangeIsRejected() throws {
        let prior = try replacingCanonicalField(
            recordType: "LJOperationV1",
            field: "logicalDigest",
            storage: .clear
        )
        assertDiffRejected(
            prior: completePrior(prior),
            expected: .fieldStorageChanged(
                recordType: "LJOperationV1",
                field: "logicalDigest"
            )
        )
    }

    func testEncryptionDowngradeIsRejectedSeparately() throws {
        let prior = try replacingCanonicalField(
            recordType: "LJMediaBlobV1",
            field: "payload",
            storage: .encrypted
        )
        let clearDesired = try replacingCanonicalField(
            recordType: "LJMediaBlobV1",
            field: "payload",
            storage: .clear
        )

        XCTAssertThrowsError(
            try CloudKitProductionSchemaAdditiveDiffVerifier(
                validateDesiredManifest: false
            ).review(
                prior: completePrior(prior),
                desired: clearDesired
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionSchemaAdditiveDiffError,
                .encryptionDowngrade(
                    recordType: "LJMediaBlobV1",
                    field: "payload"
                )
            )
        }
    }

    func testIndexWeakeningIsRejected() throws {
        let prior = try replacingCanonicalField(
            recordType: "LJPurgeFenceV1",
            field: "schemaVersion",
            customIndexes: [.queryable]
        )
        assertDiffRejected(
            prior: completePrior(prior),
            expected: .indexWeakened(
                recordType: "LJPurgeFenceV1",
                field: "schemaVersion",
                index: .queryable
            )
        )
    }

    func testAdditionsYieldOnlyDeterministicLocalReviewDigestAndRemainNoGo()
        throws
    {
        let priorTypes = canonical.recordTypes.filter {
            $0.name != "LJMediaBlobV1"
        }
        let verifier = CloudKitProductionSchemaAdditiveDiffVerifier()
        let first = try verifier.review(
            prior: .init(
                knowledge: .complete,
                scope: canonical.scope,
                recordTypes: priorTypes
            ),
            desired: canonical
        )
        let second = try verifier.review(
            prior: .init(
                knowledge: .complete,
                scope: canonical.scope,
                recordTypes: priorTypes
            ),
            desired: canonical
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.addedRecordTypes, ["LJMediaBlobV1"])
        XCTAssertTrue(first.addedFields.isEmpty)
        XCTAssertTrue(first.addedIndexes.isEmpty)
        XCTAssertTrue(isSHA256(first.localReviewDigest))
        XCTAssertEqual(
            first.localReviewDigest,
            "effe38abd67c324dc2274172f2b561cde295d8d7721103bfe42ff7db59bcfcdb"
        )
        XCTAssertEqual(first.productionReadiness, canonical.productionReadiness)
    }

    func testLocalReviewDigestIsInvariantToRecordFieldAndIndexPermutation()
        throws
    {
        let indexed = try replacingCanonicalField(
            recordType: "LJEventChunkV1",
            field: "schemaVersion",
            customIndexes: [.queryable, .searchable, .sortable]
        )
        let permuted = replacingBoundValues(
            indexed,
            recordTypes: indexed.recordTypes.reversed().map { recordType in
                .init(
                    name: recordType.name,
                    fields: recordType.fields.reversed().map { field in
                        .init(
                            name: field.name,
                            type: field.type,
                            storage: field.storage,
                            customIndexes: field.customIndexes.reversed()
                        )
                    }
                )
            }
        )
        let verifier = CloudKitProductionSchemaAdditiveDiffVerifier(
            validateDesiredManifest: false
        )

        let orderedReview = try verifier.review(
            prior: completePrior(indexed),
            desired: indexed
        )
        let permutedReview = try verifier.review(
            prior: completePrior(permuted),
            desired: permuted
        )

        XCTAssertEqual(
            orderedReview.localReviewDigest,
            permutedReview.localReviewDigest
        )
    }

    func testLocalReviewDigestMutatesForEveryBoundValueCategory() throws {
        let verifier = CloudKitProductionSchemaAdditiveDiffVerifier(
            validateDesiredManifest: false
        )
        func digest(
            _ desired: CloudKitProductionDesiredSchemaManifest,
            priorRecordTypes: [CloudKitProductionSchemaRecordType] = []
        ) throws -> String {
            try verifier.review(
                prior: .init(
                    knowledge: .complete,
                    scope: desired.scope,
                    recordTypes: priorRecordTypes
                ),
                desired: desired
            ).localReviewDigest
        }

        let baseline = try digest(canonical)
        let changedScope = CloudKitProductionSchemaScope(
            containerIdentifier: canonical.scope.containerIdentifier,
            database: canonical.scope.database,
            zoneName: "LocalJournalManagedV2"
        )
        let changedFieldName = try replacingCanonicalField(
            recordType: "LJEventChunkV1",
            field: "payloadSHA256",
            replacementName: "payloadDigest"
        )
        let mutations: [CloudKitProductionDesiredSchemaManifest] = [
            replacingBoundValues(canonical, formatVersion: 2),
            replacingBoundValues(canonical, scope: changedScope),
            replacingBoundValues(canonical, codecSchemaVersion: 2),
            replacingBoundValues(
                canonical,
                minimumReader: .init(version: "1.1", build: 76)
            ),
            replacingBoundValues(
                canonical,
                minimumReader: .init(version: "1.0", build: 77)
            ),
            replacingBoundValues(
                canonical,
                minimumWriter: .init(version: "1.1", build: 76)
            ),
            replacingBoundValues(
                canonical,
                minimumWriter: .init(version: "1.0", build: 77)
            ),
            replacingBoundValues(
                canonical,
                developmentMeasuredLimits: .init(
                    status: .observed,
                    maximumPayloadByteCount: 1,
                    maximumChunkByteCount: 2
                )
            ),
            replacingBoundValues(
                canonical,
                dashboardGeneration: .init(
                    status: .observed,
                    generationIdentifier: "local-review-generation"
                )
            ),
            replacingBoundValues(
                canonical,
                recordTypes: Array(canonical.recordTypes.dropLast())
            ),
            changedFieldName,
            try replacingCanonicalField(
                recordType: "LJEventChunkV1",
                field: "payload",
                type: .string
            ),
            try replacingCanonicalField(
                recordType: "LJEventChunkV1",
                field: "payload",
                storage: .clear
            ),
            try replacingCanonicalField(
                recordType: "LJEventChunkV1",
                field: "schemaVersion",
                customIndexes: [.queryable]
            ),
        ]

        for mutation in mutations {
            XCTAssertNotEqual(try digest(mutation), baseline)
        }
        XCTAssertNotEqual(
            try digest(
                canonical,
                priorRecordTypes: [try XCTUnwrap(canonical.recordTypes.first)]
            ),
            baseline
        )
    }

    func testSchemaPreparationSourceHasNoCloudKitServiceOrDeploymentReceipt()
        throws
    {
        let source = try String(
            contentsOf: repositoryRoot()
                .appendingPathComponent("Sources/LocalJournalCloudKit")
                .appendingPathComponent(
                    "CloudKitProductionSchemaManifest.swift"
                ),
            encoding: .utf8
        )

        XCTAssertFalse(source.contains("import CloudKit"))
        XCTAssertFalse(source.contains("CKContainer"))
        XCTAssertFalse(source.contains("CKDatabase"))
        XCTAssertFalse(source.contains("CKRecord"))
        XCTAssertFalse(source.contains("CloudKitProductionSchemaDeploymentReceipt"))
        XCTAssertFalse(source.contains("deploy"))
        XCTAssertFalse(source.contains("Production ready"))
    }

    private var canonical: CloudKitProductionDesiredSchemaManifest {
        .localJournalManagedV1
    }

    private func completePrior(
        _ manifest: CloudKitProductionDesiredSchemaManifest
    ) -> CloudKitProductionSchemaPriorSnapshot {
        .init(
            knowledge: .complete,
            scope: manifest.scope,
            recordTypes: manifest.recordTypes
        )
    }

    private func assertDiffRejected(
        prior: CloudKitProductionSchemaPriorSnapshot,
        expected: CloudKitProductionSchemaAdditiveDiffError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try CloudKitProductionSchemaAdditiveDiffVerifier().review(
                prior: prior,
                desired: canonical
            ),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? CloudKitProductionSchemaAdditiveDiffError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private func replacingCanonicalField(
        recordType name: String,
        field fieldName: String,
        replacementName: String? = nil,
        type: CloudKitProductionSchemaFieldType? = nil,
        storage: CloudKitProductionSchemaFieldStorage? = nil,
        customIndexes: [CloudKitProductionSchemaCustomIndex]? = nil
    ) throws -> CloudKitProductionDesiredSchemaManifest {
        let recordType = try XCTUnwrap(
            canonical.recordTypes.first(where: { $0.name == name })
        )
        let field = try XCTUnwrap(
            recordType.fields.first(where: { $0.name == fieldName })
        )
        let replacement = CloudKitProductionSchemaField(
            name: replacementName ?? field.name,
            type: type ?? field.type,
            storage: storage ?? field.storage,
            customIndexes: customIndexes ?? field.customIndexes
        )
        let replacedRecord = CloudKitProductionSchemaRecordType(
            name: recordType.name,
            fields: recordType.fields.map {
                $0.name == fieldName ? replacement : $0
            }
        )
        return replacing(
            canonical,
            recordTypes: replacing(
                canonical.recordTypes,
                recordTypeNamed: name,
                with: replacedRecord
            )
        )
    }

    private func replacingBoundValues(
        _ manifest: CloudKitProductionDesiredSchemaManifest,
        formatVersion: Int? = nil,
        scope: CloudKitProductionSchemaScope? = nil,
        codecSchemaVersion: Int? = nil,
        minimumReader: CloudKitProductionSchemaAppVersion? = nil,
        minimumWriter: CloudKitProductionSchemaAppVersion? = nil,
        developmentMeasuredLimits:
            CloudKitProductionSchemaDevelopmentMeasuredLimits? = nil,
        dashboardGeneration: CloudKitProductionSchemaDashboardGeneration? = nil,
        recordTypes: [CloudKitProductionSchemaRecordType]? = nil
    ) -> CloudKitProductionDesiredSchemaManifest {
        .init(
            formatVersion: formatVersion ?? manifest.formatVersion,
            scope: scope ?? manifest.scope,
            codecSchemaVersion:
                codecSchemaVersion ?? manifest.codecSchemaVersion,
            minimumReader: minimumReader ?? manifest.minimumReader,
            minimumWriter: minimumWriter ?? manifest.minimumWriter,
            developmentMeasuredLimits:
                developmentMeasuredLimits
                    ?? manifest.developmentMeasuredLimits,
            dashboardGeneration:
                dashboardGeneration ?? manifest.dashboardGeneration,
            recordTypes: recordTypes ?? manifest.recordTypes
        )
    }

    private func replacing(
        _ manifest: CloudKitProductionDesiredSchemaManifest,
        recordTypes: [CloudKitProductionSchemaRecordType]
    ) -> CloudKitProductionDesiredSchemaManifest {
        .init(
            formatVersion: manifest.formatVersion,
            scope: manifest.scope,
            codecSchemaVersion: manifest.codecSchemaVersion,
            minimumReader: manifest.minimumReader,
            minimumWriter: manifest.minimumWriter,
            developmentMeasuredLimits: manifest.developmentMeasuredLimits,
            dashboardGeneration: manifest.dashboardGeneration,
            recordTypes: recordTypes
        )
    }

    private func replacing(
        _ manifest: CloudKitProductionDesiredSchemaManifest,
        developmentMeasuredLimits:
            CloudKitProductionSchemaDevelopmentMeasuredLimits,
        dashboardGeneration: CloudKitProductionSchemaDashboardGeneration
    ) -> CloudKitProductionDesiredSchemaManifest {
        .init(
            formatVersion: manifest.formatVersion,
            scope: manifest.scope,
            codecSchemaVersion: manifest.codecSchemaVersion,
            minimumReader: manifest.minimumReader,
            minimumWriter: manifest.minimumWriter,
            developmentMeasuredLimits: developmentMeasuredLimits,
            dashboardGeneration: dashboardGeneration,
            recordTypes: manifest.recordTypes
        )
    }

    private func replacing(
        _ recordTypes: [CloudKitProductionSchemaRecordType],
        recordTypeNamed name: String,
        with replacement: CloudKitProductionSchemaRecordType
    ) -> [CloudKitProductionSchemaRecordType] {
        recordTypes.map { $0.name == name ? replacement : $0 }
    }

    private func machineManifestURL() -> URL {
        repositoryRoot()
            .appendingPathComponent("CloudKitSchema")
            .appendingPathComponent("LocalJournalManagedSchemaIntentV1.json")
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private func replacingFirst(
        _ needle: String,
        with replacement: String,
        in value: String
    ) -> String {
        guard let range = value.range(of: needle) else { return value }
        var copy = value
        copy.replaceSubrange(range, with: replacement)
        return copy
    }
}
