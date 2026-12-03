import Foundation
import XCTest
@testable import LocalJournalCloudKit

final class Phase7CloudKitProductionRuntimeCompositionTests: XCTestCase {
    func testBuiltInPolicyRefusesEveryPathBeforeFactoryOrServiceInvocation()
        async
    {
        let composition = CloudKitProductionRuntimeComposition()
        let spy = ProductionRuntimeServiceSpy()

        for capability in CloudKitProductionCapability.allCases {
            await assertRefused(
                composition,
                capability: capability,
                disposition: .builtInDefaultOff,
                spy: spy
            )
        }

        XCTAssertEqual(spy.factoryInvocationCount, 0)
        XCTAssertEqual(spy.serviceInvocationCount, 0)
    }

    func testMissingMalformedAndFuturePersistedPoliciesAllRefuseBeforeFactory()
        async
    {
        let samples: [(Data?, CloudKitProductionCapabilityPolicyDisposition)] = [
            (nil, .missingPersistedState),
            (Data("malformed".utf8), .rejectedPersistedState),
            (
                Data(#"{"policy":"allOff","schemaVersion":2}"#.utf8),
                .rejectedPersistedState
            ),
        ]

        for (persistedState, disposition) in samples {
            let composition = CloudKitProductionRuntimeComposition(
                persistedPolicyState: persistedState
            )
            let spy = ProductionRuntimeServiceSpy()

            for capability in CloudKitProductionCapability.allCases {
                await assertRefused(
                    composition,
                    capability: capability,
                    disposition: disposition,
                    spy: spy
                )
            }

            XCTAssertEqual(spy.factoryInvocationCount, 0)
            XCTAssertEqual(spy.serviceInvocationCount, 0)
        }
    }

    func testValidatedPersistedOffPolicyAlsoRefusesEveryPath() async {
        let composition = CloudKitProductionRuntimeComposition(
            persistedPolicyState: Data(
                #"{"policy":"allOff","schemaVersion":1}"#.utf8
            )
        )
        let spy = ProductionRuntimeServiceSpy()

        for capability in CloudKitProductionCapability.allCases {
            await assertRefused(
                composition,
                capability: capability,
                disposition: .validatedPersistedOff,
                spy: spy
            )
        }

        XCTAssertEqual(spy.factoryInvocationCount, 0)
        XCTAssertEqual(spy.serviceInvocationCount, 0)
    }

    func testRuntimeCompositionSourceHasNoEnableOrCloudKitConstructionPath()
        throws
    {
        let source = try String(
            contentsOf: repositoryRoot()
                .appendingPathComponent("Sources/LocalJournalCloudKit")
                .appendingPathComponent(
                    "CloudKitProductionRuntimeComposition.swift"
                ),
            encoding: .utf8
        )
        let lowercased = source.lowercased()

        XCTAssertFalse(lowercased.contains("enable"))
        XCTAssertFalse(source.contains("= true"))
        XCTAssertFalse(source.contains("return true"))
        XCTAssertFalse(source.contains("externalServiceFactory()"))
        XCTAssertFalse(source.contains("ProcessInfo"))
        XCTAssertFalse(source.contains("UserDefaults"))
        XCTAssertFalse(source.contains("#if"))
        XCTAssertFalse(source.contains("import CloudKit"))
        XCTAssertFalse(source.contains("CKContainer"))
        XCTAssertFalse(source.contains("CKDatabase"))
        XCTAssertFalse(source.contains("CKSyncEngine"))
    }

    func testOfficialSourceConsumesTheAllOffCompositionAndPolicy() throws {
        let source = try String(
            contentsOf: repositoryRoot()
                .appendingPathComponent("Sources/LocalJournalOfficial")
                .appendingPathComponent(
                    "OfficialCloudKitFoundationLink.swift"
                ),
            encoding: .utf8
        )

        XCTAssertTrue(
            source.contains("CloudKitProductionRuntimeComposition(")
        )
        XCTAssertTrue(
            source.contains(
                "capabilityPolicy: CloudKitProductionCapabilityPolicy()"
            )
        )
        XCTAssertFalse(source.contains("import CloudKit"))
        XCTAssertFalse(source.contains("CKContainer"))
        XCTAssertFalse(source.contains("CKDatabase"))
        XCTAssertFalse(source.contains("CKSyncEngine"))
    }

    private func assertRefused(
        _ composition: CloudKitProductionRuntimeComposition,
        capability: CloudKitProductionCapability,
        disposition: CloudKitProductionCapabilityPolicyDisposition,
        spy: ProductionRuntimeServiceSpy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await composition.request(
                capability,
                externalServiceFactory: {
                    spy.recordFactoryInvocation()
                    return {
                        spy.recordServiceInvocation()
                    }
                }
            )
            XCTFail(
                "all-off production composition unexpectedly invoked a service",
                file: file,
                line: line
            )
        } catch {
            XCTAssertEqual(
                error as? CloudKitProductionRuntimeCompositionError,
                .capabilityDisabled(
                    capability: capability,
                    disposition: disposition
                ),
                file: file,
                line: line
            )
        }
        XCTAssertEqual(spy.factoryInvocationCount, 0, file: file, line: line)
        XCTAssertEqual(spy.serviceInvocationCount, 0, file: file, line: line)
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

private final class ProductionRuntimeServiceSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var factoryCount = 0
    private var serviceCount = 0

    var factoryInvocationCount: Int {
        lock.withLock { factoryCount }
    }

    var serviceInvocationCount: Int {
        lock.withLock { serviceCount }
    }

    func recordFactoryInvocation() {
        lock.withLock {
            factoryCount += 1
        }
    }

    func recordServiceInvocation() {
        lock.withLock {
            serviceCount += 1
        }
    }
}
