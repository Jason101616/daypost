import CryptoKit
import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyParityTests: XCTestCase {
    func testReportRequiresEveryNamedSemanticParityDimensionExactlyOnce() throws {
        let measurements = try JournalLegacyParityDimension.allCases.map {
            try exactMeasurement($0)
        }
        let report = try JournalLegacyParityReport(
            measurements: measurements.reversed()
        )

        XCTAssertEqual(
            report.measurements.map(\.dimension),
            JournalLegacyParityDimension.allCases.sorted {
                $0.rawValue < $1.rawValue
            }
        )
        XCTAssertEqual(report.measurements.count, 14)
        XCTAssertEqual(report.exactCount, 14)
        XCTAssertEqual(report.approvedTranslationCount, 0)
        XCTAssertEqual(report.unexplainedMismatchCount, 0)
        XCTAssertEqual(
            report.reportDigest,
            try JournalLegacyParityReport(
                measurements: measurements
            ).reportDigest
        )
    }

    func testReportRejectsMissingAndDuplicateDimensions() throws {
        let all = try JournalLegacyParityDimension.allCases.map(exactMeasurement)

        XCTAssertThrowsError(
            try JournalLegacyParityReport(measurements: Array(all.dropLast()))
        ) { error in
            XCTAssertEqual(error as? JournalLegacyParityError, .incompleteDimensions)
        }
        XCTAssertThrowsError(
            try JournalLegacyParityReport(measurements: all + [all[0]])
        ) { error in
            XCTAssertEqual(error as? JournalLegacyParityError, .duplicateDimension)
        }
    }

    func testExactMeasurementRejectsCountOrDigestDifference() throws {
        XCTAssertThrowsError(
            try JournalLegacyParityMeasurement(
                dimension: .exactTitleBodyBytes,
                sourceCount: 2,
                targetCount: 1,
                sourceDigest: digest("source"),
                targetDigest: digest("source"),
                status: .exact
            )
        ) { error in
            XCTAssertEqual(error as? JournalLegacyParityError, .invalidExactStatus)
        }
        XCTAssertThrowsError(
            try JournalLegacyParityMeasurement(
                dimension: .exactTitleBodyBytes,
                sourceCount: 1,
                targetCount: 1,
                sourceDigest: digest("source"),
                targetDigest: digest("target"),
                status: .exact
            )
        ) { error in
            XCTAssertEqual(error as? JournalLegacyParityError, .invalidExactStatus)
        }
    }

    func testUnexplainedMismatchIsAnExplicitNoGo() throws {
        var measurements = try JournalLegacyParityDimension.allCases.map(exactMeasurement)
        measurements[0] = try JournalLegacyParityMeasurement(
            dimension: measurements[0].dimension,
            sourceCount: 3,
            targetCount: 2,
            sourceDigest: digest("source-mismatch"),
            targetDigest: digest("target-mismatch"),
            status: .unexplainedMismatch
        )
        let report = try JournalLegacyParityReport(measurements: measurements)
        let fingerprint = try sourceFingerprint(seed: "same")
        let context = try scanContext(seed: "same")
        let receipt = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: fingerprint,
            report: report
        )

        XCTAssertEqual(
            JournalLegacyParityGate.evaluate(
                report: report,
                context: context,
                sourceFingerprintBefore: fingerprint,
                sourceFingerprintAfter: fingerprint,
                previousScan: receipt
            ),
            .noGo(.unexplainedMismatch(count: 1))
        )
    }

    func testApprovedTranslationAndRepeatedReceiptReachFixedPoint() throws {
        var measurements = try JournalLegacyParityDimension.allCases.map(exactMeasurement)
        let transformed = measurements[5]
        measurements[5] = try JournalLegacyParityMeasurement(
            dimension: transformed.dimension,
            sourceCount: transformed.sourceCount,
            targetCount: transformed.targetCount,
            sourceDigest: digest("legacy-locator"),
            targetDigest: digest("managed-locator"),
            status: .approvedTranslation(
                contract: .managedExportLocatorV1
            )
        )
        let report = try JournalLegacyParityReport(measurements: measurements)
        let fingerprint = try sourceFingerprint(seed: "fixed")
        let context = try scanContext(seed: "fixed")
        let previous = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: fingerprint,
            report: report
        )

        XCTAssertEqual(report.approvedTranslationCount, 1)
        XCTAssertEqual(
            JournalLegacyParityGate.evaluate(
                report: report,
                context: context,
                sourceFingerprintBefore: fingerprint,
                sourceFingerprintAfter: fingerprint,
                previousScan: previous
            ),
            .advanceEligible
        )
    }

    func testSourceFingerprintMustRemainExactlyUnchanged() throws {
        let report = try exactReport()
        let before = try sourceFingerprint(seed: "before")
        let after = try sourceFingerprint(seed: "after")
        let context = try scanContext(seed: "source-change")
        let previous = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: before,
            report: report
        )

        XCTAssertNotEqual(before, after)
        XCTAssertEqual(
            JournalLegacyParityGate.evaluate(
                report: report,
                context: context,
                sourceFingerprintBefore: before,
                sourceFingerprintAfter: after,
                previousScan: previous
            ),
            .noGo(.sourceFingerprintChanged)
        )
    }

    func testFirstScanAndChangedParityDigestAreNotFixedPoints() throws {
        let report = try exactReport()
        let fingerprint = try sourceFingerprint(seed: "fixed")
        let context = try scanContext(seed: "fixed")
        XCTAssertEqual(
            JournalLegacyParityGate.evaluate(
                report: report,
                context: context,
                sourceFingerprintBefore: fingerprint,
                sourceFingerprintAfter: fingerprint,
                previousScan: nil
            ),
            .noGo(.fixedPointNotEstablished)
        )

        let staleMeasurements = try JournalLegacyParityDimension.allCases.map {
            try JournalLegacyParityMeasurement(
                dimension: $0,
                sourceCount: 8,
                targetCount: 8,
                sourceDigest: digest("stale-\($0.rawValue)"),
                targetDigest: digest("stale-\($0.rawValue)"),
                status: .exact
            )
        }
        let stale = try JournalLegacyParityReport(measurements: staleMeasurements)
        XCTAssertEqual(
            JournalLegacyParityGate.evaluate(
                report: report,
                context: context,
                sourceFingerprintBefore: fingerprint,
                sourceFingerprintAfter: fingerprint,
                previousScan: try JournalLegacyParityScanReceipt(
                    context: context,
                    sourceFingerprint: fingerprint,
                    report: stale
                )
            ),
            .noGo(.fixedPointChanged)
        )
    }

    func testDescriptionsAndEncodingRemainContentFree() throws {
        let report = try exactReport()
        let fingerprint = try sourceFingerprint(seed: "content-free")
        let context = try scanContext(seed: "content-free")
        let receipt = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: fingerprint,
            report: report
        )
        let encoded = try JSONEncoder().encode(
            ContentFreeEnvelope(
                fingerprint: fingerprint,
                report: report,
                receipt: receipt,
                gate: .advanceEligible
            )
        )
        let encodedText = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        let descriptions = [
            String(describing: JournalLegacyParityDimension.exactTitleBodyBytes),
            String(
                describing: JournalLegacyParityMeasurementStatus
                    .approvedTranslation(
                        contract: .managedExportLocatorV1
                    )
            ),
            String(describing: context),
            String(describing: fingerprint),
            String(describing: report),
            String(describing: receipt),
            String(describing: JournalLegacyParityGateStatus.advanceEligible),
        ].joined(separator: "\n")

        for forbidden in [
            "Private title",
            "Private body",
            "/Users/person/Journal",
            "00000000-0000-4000-8000-000000000001",
            "entryID",
            "path",
            "title",
            "body",
        ] {
            XCTAssertFalse(encodedText.localizedCaseInsensitiveContains(forbidden))
            XCTAssertFalse(descriptions.localizedCaseInsensitiveContains(forbidden))
        }
        XCTAssertFalse(descriptions.contains(report.reportDigest))
        XCTAssertFalse(descriptions.contains(fingerprint.fingerprintDigest))
    }

    func testApprovedTranslationUsesClosedDimensionBoundContractRegistry() throws {
        XCTAssertThrowsError(
            try JournalLegacyParityMeasurement(
                dimension: .exactTitleBodyBytes,
                sourceCount: 1,
                targetCount: 1,
                sourceDigest: digest("legacy"),
                targetDigest: digest("managed"),
                status: .approvedTranslation(contract: .managedExportLocatorV1)
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyParityError,
                .invalidApprovedTranslation
            )
        }

        XCTAssertThrowsError(
            try JSONDecoder().decode(
                JournalLegacyApprovedTranslationContract.self,
                from: Data("\"unknown-contract\"".utf8)
            )
        )
    }

    func testReceiptRejectsReplayAcrossNamespaceEpochManifestOrTargetGeneration() throws {
        let report = try exactReport()
        let fingerprint = try sourceFingerprint(seed: "replay")
        let original = try scanContext(seed: "original")
        let receipt = try JournalLegacyParityScanReceipt(
            context: original,
            sourceFingerprint: fingerprint,
            report: report
        )
        let replayContexts = [
            try JournalLegacyParityScanContext(
                namespaceID: digest("other-namespace"),
                migrationEpochDigest: original.migrationEpochDigest,
                frozenManifestDigest: original.frozenManifestDigest,
                managedTargetIntegrityGeneration: original.managedTargetIntegrityGeneration
            ),
            try JournalLegacyParityScanContext(
                namespaceID: original.namespaceID,
                migrationEpochDigest: digest("other-epoch"),
                frozenManifestDigest: original.frozenManifestDigest,
                managedTargetIntegrityGeneration: original.managedTargetIntegrityGeneration
            ),
            try JournalLegacyParityScanContext(
                namespaceID: original.namespaceID,
                migrationEpochDigest: original.migrationEpochDigest,
                frozenManifestDigest: digest("other-manifest"),
                managedTargetIntegrityGeneration: original.managedTargetIntegrityGeneration
            ),
            try JournalLegacyParityScanContext(
                namespaceID: original.namespaceID,
                migrationEpochDigest: original.migrationEpochDigest,
                frozenManifestDigest: original.frozenManifestDigest,
                managedTargetIntegrityGeneration: original.managedTargetIntegrityGeneration + 1
            ),
        ]

        for replayContext in replayContexts {
            XCTAssertEqual(
                JournalLegacyParityGate.evaluate(
                    report: report,
                    context: replayContext,
                    sourceFingerprintBefore: fingerprint,
                    sourceFingerprintAfter: fingerprint,
                    previousScan: receipt
                ),
                .noGo(.receiptContextMismatch)
            )
        }
    }

    func testForgedReportAndReceiptDigestsFailDecode() throws {
        let report = try exactReport()
        var reportObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(report))
                as? [String: Any]
        )
        reportObject["rd"] = digest("forged-report")
        let forgedReport = try JSONSerialization.data(withJSONObject: reportObject)
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                JournalLegacyParityReport.self,
                from: forgedReport
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyParityError,
                .reportDigestMismatch
            )
        }

        let fingerprint = try sourceFingerprint(seed: "forged")
        let context = try scanContext(seed: "forged")
        let receipt = try JournalLegacyParityScanReceipt(
            context: context,
            sourceFingerprint: fingerprint,
            report: report
        )
        var receiptObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))
                as? [String: Any]
        )
        receiptObject["xd"] = digest("forged-receipt")
        let forgedReceipt = try JSONSerialization.data(withJSONObject: receiptObject)
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                JournalLegacyParityScanReceipt.self,
                from: forgedReceipt
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyParityError,
                .receiptDigestMismatch
            )
        }
    }

    private func exactReport() throws -> JournalLegacyParityReport {
        try JournalLegacyParityReport(
            measurements: JournalLegacyParityDimension.allCases.map(exactMeasurement)
        )
    }

    private func exactMeasurement(
        _ dimension: JournalLegacyParityDimension
    ) throws -> JournalLegacyParityMeasurement {
        let value = digest("exact-\(dimension.rawValue)")
        return try JournalLegacyParityMeasurement(
            dimension: dimension,
            sourceCount: 7,
            targetCount: 7,
            sourceDigest: value,
            targetDigest: value,
            status: .exact
        )
    }

    private func sourceFingerprint(
        seed: String
    ) throws -> JournalLegacySourceFingerprint {
        try JournalLegacySourceFingerprint(
            regularFileCount: 11,
            directoryCount: 3,
            totalByteCount: 42_000,
            canonicalListingDigest: digest("listing-\(seed)"),
            sourcePairSetDigest: digest("pairs-\(seed)"),
            metadataDigest: digest("metadata-\(seed)")
        )
    }

    private func scanContext(
        seed: String
    ) throws -> JournalLegacyParityScanContext {
        try JournalLegacyParityScanContext(
            namespaceID: digest("namespace-\(seed)"),
            migrationEpochDigest: digest("epoch-\(seed)"),
            frozenManifestDigest: digest("manifest-\(seed)"),
            managedTargetIntegrityGeneration: 7
        )
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private struct ContentFreeEnvelope: Codable {
    let fingerprint: JournalLegacySourceFingerprint
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt
    let gate: JournalLegacyParityGateStatus
}
