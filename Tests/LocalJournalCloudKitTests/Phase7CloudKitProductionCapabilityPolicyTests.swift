import Foundation
import XCTest
@testable import LocalJournalCloudKit

final class Phase7CloudKitProductionCapabilityPolicyTests: XCTestCase {
    func testCapabilitySetIsExactlyTheFourIndependentProductionFuses() {
        XCTAssertEqual(
            CloudKitProductionCapability.allCases,
            [.eventPublish, .eventFetch, .mediaTransfer, .purgePublication]
        )
        XCTAssertEqual(
            Set(CloudKitProductionCapability.allCases.map(\.rawValue)),
            Set([
                "eventPublish",
                "eventFetch",
                "mediaTransfer",
                "purgePublication",
            ])
        )
    }

    func testBuiltInDefaultDeniesEveryCapabilityAndExternalMutation() {
        let policy = CloudKitProductionCapabilityPolicy()

        assertAllOff(policy)
        XCTAssertEqual(policy.persistedStateDisposition, .builtInDefaultOff)
    }

    func testEachExplicitPermissionQueryIsFalseWithoutAnImplicitOR() {
        let policy = CloudKitProductionCapabilityPolicy()

        XCTAssertFalse(policy.eventPublish)
        XCTAssertFalse(policy.eventFetch)
        XCTAssertFalse(policy.mediaTransfer)
        XCTAssertFalse(policy.purgePublication)
        XCTAssertFalse(policy.allows(.eventPublish))
        XCTAssertFalse(policy.allows(.eventFetch))
        XCTAssertFalse(policy.allows(.mediaTransfer))
        XCTAssertFalse(policy.allows(.purgePublication))
        XCTAssertFalse(policy.allowsExternalMutation)
    }

    func testMissingPersistedStateFailsClosed() {
        let policy = CloudKitProductionCapabilityPolicy(persistedState: nil)

        assertAllOff(policy)
        XCTAssertEqual(policy.persistedStateDisposition, .missingPersistedState)
    }

    func testValidatedVersionOneAllOffStateRemainsOff() throws {
        let data = try XCTUnwrap(
            #"{"policy":"allOff","schemaVersion":1}"#.data(using: .utf8)
        )
        let policy = CloudKitProductionCapabilityPolicy(persistedState: data)

        assertAllOff(policy)
        XCTAssertEqual(policy.persistedStateDisposition, .validatedPersistedOff)
    }

    func testFutureAndPastVersionsFailClosedAndAreRejected() throws {
        for version in [0, 2, 999] {
            let data = try XCTUnwrap(
                "{\"schemaVersion\":\(version),\"policy\":\"allOff\"}"
                    .data(using: .utf8)
            )
            let policy = CloudKitProductionCapabilityPolicy(persistedState: data)

            assertAllOff(policy)
            XCTAssertEqual(
                policy.persistedStateDisposition,
                .rejectedPersistedState
            )
        }
    }

    func testUnknownPolicyAndUnknownKeysFailClosedAndAreRejected() throws {
        let samples = [
            #"{"schemaVersion":1,"policy":"on"}"#,
            #"{"schemaVersion":1,"policy":"allOff","eventPublish":true}"#,
            #"{"schemaVersion":1,"policy":"allOff","account":"private"}"#,
        ]

        for sample in samples {
            let policy = CloudKitProductionCapabilityPolicy(
                persistedState: try XCTUnwrap(sample.data(using: .utf8))
            )
            assertAllOff(policy)
            XCTAssertEqual(
                policy.persistedStateDisposition,
                .rejectedPersistedState
            )
        }
    }

    func testMalformedMissingAndWrongTypedFieldsFailClosedAndAreRejected() throws {
        let samples = [
            Data(),
            Data("not-json".utf8),
            Data("[]".utf8),
            Data(#"{"schemaVersion":1}"#.utf8),
            Data(#"{"policy":"allOff"}"#.utf8),
            Data(#"{"schemaVersion":true,"policy":"allOff"}"#.utf8),
            Data(#"{"schemaVersion":1,"policy":false}"#.utf8),
            Data(#"{"schemaVersion":1,"policy":"allOff"} trailing"#.utf8),
        ]

        for sample in samples {
            let policy = CloudKitProductionCapabilityPolicy(
                persistedState: sample
            )
            assertAllOff(policy)
            XCTAssertEqual(
                policy.persistedStateDisposition,
                .rejectedPersistedState
            )
        }
    }

    func testNoncanonicalAndDuplicateFieldsFailClosedAndAreRejected() {
        let samples = [
            Data(#"{ "schemaVersion":1,"policy":"allOff"}"#.utf8),
            Data(#"{"schemaVersion":1,"policy":"allOff"}"#.utf8),
            Data(
                #"{"schemaVersion":999,"schemaVersion":1,"policy":"allOff"}"#
                    .utf8
            ),
            Data(
                #"{"schemaVersion":1,"policy":"on","policy":"allOff"}"#
                    .utf8
            ),
            Data(#"{"schemaVersion":1.0,"policy":"allOff"}"#.utf8),
        ]

        for sample in samples {
            let policy = CloudKitProductionCapabilityPolicy(
                persistedState: sample
            )
            assertAllOff(policy)
            XCTAssertEqual(
                policy.persistedStateDisposition,
                .rejectedPersistedState
            )
        }
    }

    func testEncodingIsFixedContentFreeOffStateAndRoundTripsClosed() throws {
        let incoming = Data(
            #"{"schemaVersion":1,"policy":"allOff","account":"private-account","container":"private-container"}"#
                .utf8
        )
        let rejected = CloudKitProductionCapabilityPolicy(
            persistedState: incoming
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(rejected)

        XCTAssertEqual(
            String(decoding: encoded, as: UTF8.self),
            #"{"policy":"allOff","schemaVersion":1}"#
        )
        XCTAssertNil(encoded.range(of: Data("private-account".utf8)))
        XCTAssertNil(encoded.range(of: Data("private-container".utf8)))

        let roundTripped = CloudKitProductionCapabilityPolicy(
            persistedState: encoded
        )
        assertAllOff(roundTripped)
        XCTAssertEqual(
            roundTripped.persistedStateDisposition,
            .validatedPersistedOff
        )
    }

    func testDescriptionAndDebugDescriptionAreConstantAndContentFree() throws {
        let secret = "account-container-namespace-secret"
        let policy = CloudKitProductionCapabilityPolicy(
            persistedState: Data(secret.utf8)
        )

        XCTAssertEqual(
            String(describing: policy),
            "CloudKitProductionCapabilityPolicy(redacted)"
        )
        XCTAssertEqual(
            String(reflecting: policy),
            "CloudKitProductionCapabilityPolicy(redacted)"
        )
        XCTAssertFalse(String(describing: policy).contains(secret))
        XCTAssertFalse(String(reflecting: policy).contains(secret))
        XCTAssertFalse(
            String(describing: policy.persistedStateDisposition)
                .contains(secret)
        )
    }

    func testSourceExposesNoEnablePathRuntimeOverrideOrExternalService() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = repositoryRoot
            .appendingPathComponent("Sources/LocalJournalCloudKit")
            .appendingPathComponent("CloudKitProductionCapabilityPolicy.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let lowercased = source.lowercased()

        XCTAssertFalse(lowercased.contains("enable"))
        XCTAssertFalse(source.contains("= true"))
        XCTAssertFalse(source.contains("return true"))
        XCTAssertFalse(source.contains("||"))
        XCTAssertFalse(source.contains("#if"))
        XCTAssertFalse(source.contains("ProcessInfo"))
        XCTAssertFalse(source.contains("UserDefaults"))
        XCTAssertFalse(source.contains("import CloudKit"))
        XCTAssertFalse(source.contains("CKContainer"))
        XCTAssertFalse(source.contains("CKDatabase"))
        XCTAssertFalse(source.contains("CKSyncEngine"))

        let publicInitializers = source.components(separatedBy: "public init(")
            .count - 1
        XCTAssertEqual(publicInitializers, 2)
    }

    private func assertAllOff(
        _ policy: CloudKitProductionCapabilityPolicy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for capability in CloudKitProductionCapability.allCases {
            XCTAssertFalse(
                policy.allows(capability),
                "unexpected permission for \(capability.rawValue)",
                file: file,
                line: line
            )
        }
        XCTAssertFalse(policy.eventPublish, file: file, line: line)
        XCTAssertFalse(policy.eventFetch, file: file, line: line)
        XCTAssertFalse(policy.mediaTransfer, file: file, line: line)
        XCTAssertFalse(policy.purgePublication, file: file, line: line)
        XCTAssertFalse(
            policy.allowsExternalMutation,
            file: file,
            line: line
        )
    }
}
