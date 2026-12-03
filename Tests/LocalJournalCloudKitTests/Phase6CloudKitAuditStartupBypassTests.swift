import Foundation
import XCTest

#if os(macOS)
final class Phase6CloudKitAuditStartupBypassTests: XCTestCase {
    func testDedicatedDiagnosticDelegatesOnlyRequestedAuditToDriver() throws {
        let source = try text(
            "Sources/LocalJournalCloudKitAuditHost/CloudKitAuditDiagnostic.swift"
        )

        XCTAssertTrue(source.contains("#if LOCALJOURNAL_CLOUDKIT_AUDIT"))
        XCTAssertTrue(
            source.contains("static func runIfRequested() async -> Int32?")
        )
        XCTAssertTrue(
            source.contains("LocalJournalCloudKitAuditDriver.runIfRequested()")
        )
        XCTAssertTrue(
            source.contains("LOCALJOURNAL_CLOUDKIT_AUDIT_STARTUP_BYPASS_V1")
        )
        XCTAssertFalse(source.contains("JournalAppModel"))
        XCTAssertFalse(source.contains("FileJournalRepository"))
        XCTAssertFalse(source.contains("PhotoKit"))
    }

    func testDedicatedDriverExecutesTypedCommandWithDurableComposition()
        throws
    {
        let source = try text(
            "Sources/LocalJournalCloudKitAuditHost/CloudKitAuditDriver.swift"
        )

        XCTAssertTrue(source.contains("#if LOCALJOURNAL_CLOUDKIT_AUDIT"))
        XCTAssertTrue(source.contains("import LocalJournalCloudKitInternalSupport"))
        XCTAssertTrue(source.contains("CloudKitDevelopmentAuditCommand.execute"))
        XCTAssertTrue(
            source.contains("CloudKitDevelopmentAuditCommandServiceComposition")
        )
        XCTAssertTrue(source.contains("CloudKitDevelopmentAuditFileReceiptStore"))
        XCTAssertTrue(source.contains("result.wireLine"))
        XCTAssertFalse(source.contains("FileJournalRepository"))
        XCTAssertFalse(source.contains("JournalAppModel"))
        XCTAssertFalse(source.contains("PhotoKit"))
        XCTAssertFalse(source.contains("String(describing: error)"))
        XCTAssertFalse(source.contains("error.localizedDescription"))
        XCTAssertFalse(source.contains("print(error)"))
    }

    func testDedicatedHostHasNoNormalAppStartupSideEffects() throws {
        let host = try text(
            "Sources/LocalJournalCloudKitAuditHost/CloudKitAuditHostApp.swift"
        )
        XCTAssertTrue(host.contains("CloudKitAuditDiagnostic.isRequested"))
        XCTAssertTrue(host.contains("CloudKitAuditDiagnostic.emitStartupMarkers()"))
        XCTAssertTrue(host.contains("Task.detached"))
        XCTAssertTrue(host.contains("dispatchMain()"))
        XCTAssertTrue(host.contains("exit(exitCode)"))
        for forbidden in [
            "InstalledLaunchPerformanceProbe",
            "AppDeviceIdentityAdapter",
            "JournalAppModel",
            "FileJournalRepository",
            "PhotoKit",
        ] {
            XCTAssertFalse(host.contains(forbidden), "host contains \(forbidden)")
        }

        let shippingEntry = try text("Sources/LocalJournalApp/LocalJournalApp.swift")
        XCTAssertFalse(shippingEntry.contains("CloudKitAuditDiagnostic"))
        XCTAssertFalse(shippingEntry.contains("LOCALJOURNAL_CLOUDKIT_AUDIT"))
    }

    private var repositoryRoot: URL {
        if let explicit = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_REPOSITORY_ROOT"
        ], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func text(_ relativePath: String) throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }
}
#endif
