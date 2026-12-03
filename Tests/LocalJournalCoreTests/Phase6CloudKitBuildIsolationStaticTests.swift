import Foundation
import XCTest

final class Phase6CloudKitBuildIsolationStaticTests: XCTestCase {
    private let containerIdentifier = "iCloud.com.example.daypost"

    func testOfficialEntitlementsContainCloudKitCloudDocumentsAndExistingContainer() throws {
        for relativePath in [
            "Config/LocalJournal-iOS.entitlements",
            "Config/LocalJournal-macOS.entitlements",
        ] {
            let entitlements = try plist(relativePath)
            let services = Set(
                entitlements["com.apple.developer.icloud-services"] as? [String] ?? []
            )
            let containers = Set(
                entitlements["com.apple.developer.icloud-container-identifiers"]
                    as? [String] ?? []
            )
            let ubiquityContainers = Set(
                entitlements["com.apple.developer.ubiquity-container-identifiers"]
                    as? [String] ?? []
            )

            XCTAssertEqual(
                services,
                ["CloudDocuments", "CloudKit"],
                "\(relativePath) must add CloudKit without removing CloudDocuments."
            )
            XCTAssertEqual(containers, ["$(DAYPOST_ICLOUD_CONTAINER)"])
            XCTAssertEqual(ubiquityContainers, ["$(DAYPOST_ICLOUD_CONTAINER)"])
        }
    }

    func testFreeLocalAndUITestHostsRemainCloudKitFree() throws {
        let project = try text("project.yml")
        for target in [
            "LocalJournal-iOS-Free",
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
            "LocalJournal-macOS-Local",
            "LocalJournalMacUITests",
        ] {
            let block = try targetBlock(target, in: project)
            for forbidden in [
                "Sources/LocalJournalOfficial",
                "LocalJournalCloudKit-",
                "LOCALJOURNAL_CLOUDKIT_SUPPORT",
                "LOCALJOURNAL_CLOUDKIT_AUDIT",
                "LocalJournalOfficialCloudKitFoundationLinkAnchor",
            ] {
                XCTAssertFalse(
                    block.contains(forbidden),
                    "\(target) unexpectedly contains \(forbidden)."
                )
            }
        }

        for relativePath in [
            "Config/LocalJournal-macOS-local.entitlements",
            "Config/LocalJournal-macOS-UITestHost.entitlements",
            "Config/LocalJournalMacUITests.entitlements",
        ] {
            let entitlements = try plist(relativePath)
            XCTAssertNil(entitlements["com.apple.developer.icloud-services"])
            XCTAssertNil(
                entitlements["com.apple.developer.icloud-container-identifiers"]
            )
            XCTAssertNil(
                entitlements["com.apple.developer.ubiquity-container-identifiers"]
            )
        }
    }

    func testOnlyOfficialTargetsLinkLocalJournalCloudKit() throws {
        let project = try text("project.yml")
        let officialTargets = [
            ("LocalJournal-iOS", "LocalJournalCloudKit-iOS"),
            ("LocalJournal-macOS", "LocalJournalCloudKit-macOS"),
        ]
        for (target, adapter) in officialTargets {
            let block = try targetBlock(target, in: project)
            XCTAssertTrue(block.contains("- path: Sources/LocalJournalOfficial"))
            XCTAssertTrue(block.contains("- target: \(adapter)"))
            XCTAssertTrue(block.contains("LOCALJOURNAL_CLOUDKIT_SUPPORT"))
            XCTAssertTrue(
                block.contains("LocalJournalOfficialCloudKitFoundationLinkAnchor")
            )
            XCTAssertFalse(block.contains("LOCALJOURNAL_CLOUDKIT_AUDIT"))
        }

        let linkedTargets = projectTargetNames(in: project).filter { target in
            guard !target.hasPrefix("LocalJournalCloudKit"),
                  !target.hasPrefix("LocalJournalCloudKitTests") else {
                return false
            }
            return (try? targetBlock(target, in: project))?.contains(
                "- target: LocalJournalCloudKit-"
            ) == true
        }
        XCTAssertEqual(Set(linkedTargets), ["LocalJournal-iOS", "LocalJournal-macOS"])
    }

    func testAuditEntryPointLivesOnlyInDedicatedNonProductHosts() throws {
        let diagnosticPath =
            "Sources/LocalJournalCloudKitAuditHost/CloudKitAuditDiagnostic.swift"
        let diagnostic = try text(diagnosticPath)
        XCTAssertTrue(diagnostic.contains("LOCALJOURNAL_CLOUDKIT_AUDIT"))
        XCTAssertTrue(diagnostic.contains("LOCALJOURNAL_CLOUDKIT_AUDIT_BEGIN"))

        let project = try text("project.yml")
        for platform in ["iOS", "macOS"] {
            let support = try targetBlock(
                "LocalJournalCloudKitInternalSupport-\(platform)",
                in: project
            )
            XCTAssertTrue(
                support.contains(
                    "- path: Sources/LocalJournalCloudKitInternalSupport"
                )
            )
            XCTAssertTrue(
                support.contains("- target: LocalJournalCloudKit-\(platform)")
            )

            let host = try targetBlock(
                "LocalJournalCloudKitAudit-\(platform)",
                in: project
            )
            XCTAssertTrue(
                host.contains("- path: Sources/LocalJournalCloudKitAuditHost")
            )
            XCTAssertTrue(
                host.contains(
                    "- target: LocalJournalCloudKitInternalSupport-\(platform)"
                )
            )
        }

        for relativePath in [
            "Sources/LocalJournalApp/CloudKitAuditDiagnostic.swift",
            "Sources/LocalJournalOfficial/CloudKitOfficialAuditDiagnostic.swift",
        ] {
            XCTAssertFalse(fileExists(relativePath), "shipping source remains: \(relativePath)")
        }

        let appEntry = try text("Sources/LocalJournalApp/LocalJournalApp.swift")
        XCTAssertFalse(appEntry.contains("CloudKitAuditDiagnostic"))
        XCTAssertFalse(appEntry.contains("LOCALJOURNAL_CLOUDKIT_AUDIT"))
    }

    private var repositoryRoot: URL {
        if let explicitRoot = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_REPOSITORY_ROOT"
        ], !explicitRoot.isEmpty {
            return URL(fileURLWithPath: explicitRoot, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func fileExists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(
            atPath: repositoryRoot.appendingPathComponent(relativePath).path
        )
    }

    private func text(_ relativePath: String) throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private func plist(_ relativePath: String) throws -> [String: Any] {
        let data = try Data(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath)
        )
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        )
    }

    private func targetBlock(_ target: String, in project: String) throws -> String {
        let heading = "  \(target):"
        let lines = project.split(separator: "\n", omittingEmptySubsequences: false)
        let start = try XCTUnwrap(
            lines.firstIndex(where: { $0 == Substring(heading) }),
            "Missing target \(target)."
        )
        var end = lines.endIndex
        for index in lines.index(after: start)..<lines.endIndex {
            let line = lines[index]
            if line.hasPrefix("  "),
               !line.hasPrefix("    "),
               line.hasSuffix(":"),
               !line.hasPrefix("  -") {
                end = index
                break
            }
        }
        return lines[start..<end].joined(separator: "\n")
    }

    private func projectTargetNames(in project: String) -> [String] {
        project.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("  "),
                  !line.hasPrefix("    "),
                  line.hasSuffix(":"),
                  line != "targets:" else {
                return nil
            }
            return String(line.dropFirst(2).dropLast())
        }
    }

}
