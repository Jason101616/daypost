#if LOCALJOURNAL_ICLOUD_AUDIT
import CryptoKit
import Foundation
import LocalJournalCore

enum ICloudAuditDiagnostic {
    private static let allowedBundleIdentifier = DaypostIdentity.bundleIdentifier("LocalJournalICloudAudit")
    private static let auditDirectoryName = "LocalJournalAuditTests"
    private static let ownerFilename = "audit-owner.json"

    private enum Action: String {
        case macWrite = "mac-write"
        case iphoneWrite = "iphone-write"
        case macConverge = "mac-converge"
        case iphoneConverge = "iphone-converge"
        case macCleanup = "mac-cleanup"
        case iphoneCleanupVerify = "iphone-cleanup-verify"
    }

    private struct Owner: Codable, Equatable {
        var schemaVersion: Int
        var runID: UUID
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
    }

    private struct Payload: Codable {
        var ok: Bool
        var action: String
        var platform: String
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
        var runDigest: String
        var observedEntryCount: Int
        var logicalContentDigest: String
        var cleanupVerified: Bool
        var elapsedMilliseconds: Double
    }

    private struct AuditFailure: Error {
        var stage: String
    }

    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_ICLOUD_AUDIT"] == "1"
    }

    static func runIfRequested() async -> Int32? {
        guard isRequested else { return nil }
        let startedAt = DispatchTime.now().uptimeNanoseconds

        do {
            let environment = ProcessInfo.processInfo.environment
            let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
            guard bundleIdentifier == allowedBundleIdentifier else {
                throw AuditFailure(stage: "bundle-allowlist")
            }
            guard let rawAction = environment["LOCALJOURNAL_ICLOUD_AUDIT_ACTION"],
                  let action = Action(rawValue: rawAction),
                  let rawRunID = environment["LOCALJOURNAL_ICLOUD_AUDIT_RUN_ID"],
                  let runID = UUID(uuidString: rawRunID),
                  rawRunID == runID.uuidString
            else {
                throw AuditFailure(stage: "request-contract")
            }
            try validatePlatform(action)

            guard let productionRoot = JournalStore.appICloudRootURL() else {
                throw AuditFailure(stage: "icloud-container-unavailable")
            }
            guard productionRoot.lastPathComponent == "LocalJournal",
                  productionRoot.deletingLastPathComponent().lastPathComponent == "Documents"
            else {
                throw AuditFailure(stage: "icloud-container-shape")
            }
            let documentsRoot = productionRoot.deletingLastPathComponent()
            let auditParent = documentsRoot.appendingPathComponent(
                auditDirectoryName,
                isDirectory: true
            )
            let auditRoot = auditParent.appendingPathComponent(
                runID.uuidString,
                isDirectory: true
            )
            guard auditRoot.deletingLastPathComponent() == auditParent,
                  auditParent.deletingLastPathComponent() == documentsRoot,
                  productionRoot != auditRoot,
                  productionRoot.deletingLastPathComponent() == documentsRoot
            else {
                throw AuditFailure(stage: "root-boundary")
            }

            let owner = Owner(
                schemaVersion: 1,
                runID: runID,
                bundleIdentifier: allowedBundleIdentifier,
                iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier
            )
            var entries: [JournalEntry] = []
            var cleanupVerified = false

            switch action {
            case .macWrite:
                try createOwnedRoot(auditRoot, owner: owner)
                let store = JournalStore(rootURL: auditRoot, deviceName: "audit-mac")
                _ = try store.createEntry(
                    on: auditDate,
                    title: macTitle(runID),
                    body: macBody(runID)
                )
                entries = try requireExactEntries(store, runID: runID, expectedCount: 1)

            case .iphoneWrite:
                try await waitForOwner(at: auditRoot, expected: owner)
                let store = JournalStore(rootURL: auditRoot, deviceName: "audit-iphone")
                _ = try await waitForEntries(store, runID: runID, expectedCount: 1)
                _ = try store.createEntry(
                    on: auditDate,
                    title: iphoneTitle(runID),
                    body: iphoneInitialBody(runID)
                )
                entries = try requireExactEntries(store, runID: runID, expectedCount: 2)

            case .macConverge:
                try await waitForOwner(at: auditRoot, expected: owner)
                let store = JournalStore(rootURL: auditRoot, deviceName: "audit-mac")
                let converged = try await waitForEntries(
                    store,
                    runID: runID,
                    expectedCount: 2
                )
                guard let iphoneEntry = converged.first(where: {
                    $0.sidecar.title == iphoneTitle(runID)
                }) else {
                    throw AuditFailure(stage: "iphone-entry-missing")
                }
                _ = try store.saveText(
                    entryID: iphoneEntry.entryID,
                    title: iphoneEntry.sidecar.title,
                    body: iphoneConvergedBody(runID)
                )
                entries = try requireExactEntries(
                    store,
                    runID: runID,
                    expectedCount: 2,
                    requiresConvergedBody: true
                )

            case .iphoneConverge:
                try await waitForOwner(at: auditRoot, expected: owner)
                let store = JournalStore(rootURL: auditRoot, deviceName: "audit-iphone")
                entries = try await waitForEntries(
                    store,
                    runID: runID,
                    expectedCount: 2,
                    requiresConvergedBody: true
                )

            case .macCleanup:
                try validateOwner(at: auditRoot, expected: owner)
                try FileManager.default.removeItem(at: auditRoot)
                // Remove only the now-empty shared audit parent. A concurrent
                // owned run keeps the directory non-empty, so this best-effort
                // operation cannot remove another run.
                try? FileManager.default.removeItem(at: auditParent)
                cleanupVerified = !FileManager.default.fileExists(atPath: auditRoot.path)
                guard cleanupVerified else {
                    throw AuditFailure(stage: "cleanup-local-verification")
                }

            case .iphoneCleanupVerify:
                cleanupVerified = await waitForAbsence(auditRoot)
                guard cleanupVerified else {
                    throw AuditFailure(stage: "cleanup-propagation")
                }
            }

            let elapsedMilliseconds = Double(
                DispatchTime.now().uptimeNanoseconds - startedAt
            ) / 1_000_000
            emit(
                Payload(
                    ok: true,
                    action: action.rawValue,
                    platform: platformName,
                    bundleIdentifier: bundleIdentifier,
                    iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier,
                    runDigest: sha256(runID.uuidString),
                    observedEntryCount: entries.count,
                    logicalContentDigest: logicalDigest(entries),
                    cleanupVerified: cleanupVerified,
                    elapsedMilliseconds: elapsedMilliseconds
                )
            )
            return 0
        } catch let failure as AuditFailure {
            fputs("LOCALJOURNAL_ICLOUD_AUDIT_ERROR stage=\(failure.stage)\n", stderr)
            fflush(stderr)
            return 2
        } catch {
            fputs("LOCALJOURNAL_ICLOUD_AUDIT_ERROR stage=unexpected\n", stderr)
            fflush(stderr)
            return 2
        }
    }

    private static func validatePlatform(_ action: Action) throws {
        #if os(macOS)
        let allowed: Set<Action> = [.macWrite, .macConverge, .macCleanup]
        #else
        let allowed: Set<Action> = [
            .iphoneWrite,
            .iphoneConverge,
            .iphoneCleanupVerify,
        ]
        #endif
        guard allowed.contains(action) else {
            throw AuditFailure(stage: "platform-action")
        }
    }

    private static func createOwnedRoot(_ root: URL, owner: Owner) throws {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: root.path) else {
            throw AuditFailure(stage: "owned-root-preexists")
        }
        try fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(owner).write(
                to: root.appendingPathComponent(ownerFilename),
                options: [.atomic]
            )
            try validateOwner(at: root, expected: owner)
        } catch {
            try? fileManager.removeItem(at: root)
            throw error
        }
    }

    private static func validateOwner(at root: URL, expected: Owner) throws {
        let ownerURL = root.appendingPathComponent(ownerFilename)
        requestDownloadIfNeeded(ownerURL)
        let data = try Data(contentsOf: ownerURL)
        let observed = try JSONDecoder().decode(Owner.self, from: data)
        guard observed == expected else {
            throw AuditFailure(stage: "ownership-marker")
        }
    }

    private static func waitForOwner(at root: URL, expected: Owner) async throws {
        for _ in 0..<360 {
            requestDownloadIfNeeded(root)
            if (try? validateOwner(at: root, expected: expected)) != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: "ownership-propagation")
    }

    private static func waitForEntries(
        _ store: JournalStore,
        runID: UUID,
        expectedCount: Int,
        requiresConvergedBody: Bool = false
    ) async throws -> [JournalEntry] {
        for _ in 0..<360 {
            requestDownloadsBelow(store.rootURL)
            if let entries = try? requireExactEntries(
                store,
                runID: runID,
                expectedCount: expectedCount,
                requiresConvergedBody: requiresConvergedBody
            ) {
                return entries
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw AuditFailure(stage: "entry-propagation")
    }

    private static func requireExactEntries(
        _ store: JournalStore,
        runID: UUID,
        expectedCount: Int,
        requiresConvergedBody: Bool = false
    ) throws -> [JournalEntry] {
        let entries = try store.loadEntries()
        guard entries.count == expectedCount else {
            throw AuditFailure(stage: "entry-count")
        }
        let byTitle = Dictionary(
            entries.map { ($0.sidecar.title, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard byTitle.count == expectedCount,
              byTitle[macTitle(runID)]?.body == macBody(runID)
        else {
            throw AuditFailure(stage: "mac-content")
        }
        if expectedCount == 2 {
            let expectedBody = requiresConvergedBody
                ? iphoneConvergedBody(runID)
                : iphoneInitialBody(runID)
            guard byTitle[iphoneTitle(runID)]?.body == expectedBody else {
                throw AuditFailure(stage: "iphone-content")
            }
        }
        return entries
    }

    private static func waitForAbsence(_ root: URL) async -> Bool {
        for _ in 0..<360 {
            if !FileManager.default.fileExists(atPath: root.path) {
                return true
            }
            requestDownloadIfNeeded(root.deletingLastPathComponent())
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private static func requestDownloadsBelow(_ root: URL) {
        requestDownloadIfNeeded(root)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isUbiquitousItemKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else { return }
        for case let url as URL in enumerator {
            requestDownloadIfNeeded(url)
        }
    }

    private static func requestDownloadIfNeeded(_ url: URL) {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey])
        guard values?.isUbiquitousItem == true else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    private static var auditDate: Date {
        Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 7, day: 13)
        ) ?? Date(timeIntervalSince1970: 1_783_900_800)
    }

    private static func macTitle(_ runID: UUID) -> String {
        "audit-mac-\(sha256(runID.uuidString).prefix(12))"
    }

    private static func macBody(_ runID: UUID) -> String {
        "mac-write:\(sha256("mac:" + runID.uuidString))"
    }

    private static func iphoneTitle(_ runID: UUID) -> String {
        "audit-iphone-\(sha256(runID.uuidString).prefix(12))"
    }

    private static func iphoneInitialBody(_ runID: UUID) -> String {
        "iphone-write:\(sha256("iphone:" + runID.uuidString))"
    }

    private static func iphoneConvergedBody(_ runID: UUID) -> String {
        iphoneInitialBody(runID) + "\nmac-converged"
    }

    private static func logicalDigest(_ entries: [JournalEntry]) -> String {
        let material = entries
            .map { "\($0.sidecar.title)\u{0}\($0.body)" }
            .sorted()
            .joined(separator: "\u{1e}")
        return sha256(material)
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
    }

    private static var platformName: String {
        #if os(macOS)
        "macOS"
        #else
        "iPhone"
        #endif
    }

    private static func emit(_ payload: Payload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8)
        else { return }
        print("LOCALJOURNAL_ICLOUD_AUDIT_BEGIN")
        print(json)
        print("LOCALJOURNAL_ICLOUD_AUDIT_END")
        fflush(stdout)
    }
}
#endif
