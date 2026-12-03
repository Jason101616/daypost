#if LOCALJOURNAL_CLOUDKIT_AUDIT
import Foundation
@_spi(CloudKitInternalSupport) import LocalJournalCloudKit
@_spi(CloudKitInternalSupport) import LocalJournalCloudKitInternalSupport
import LocalJournalCore

/// Dedicated non-product backend boundary for the Development audit.
enum LocalJournalCloudKitAuditDriver {
    static let marker = "LOCALJOURNAL_CLOUDKIT_AUDIT_BEGIN"
    static let externalStateEnabledByDefault = false

    private enum DriverError: Error {
        case missingApplicationSupport
        case unexpectedTransport
    }

    static func validate(
        _ preflight: CloudKitDevelopmentAuditPreflight
    ) throws -> CloudKitDevelopmentAuditAuthorization {
        try CloudKitDevelopmentAuditGuard.authorize(preflight)
    }

    /// The concrete SDK owner exists only in this explicit Debug audit lane.
    /// The pure authorization is intentionally completed before the production
    /// constructor can reach CKContainer, its private database, or CKSyncEngine.
    static func makeAuthorizedSyncEngineDriver(
        preflight: CloudKitDevelopmentAuditPreflight,
        scope: CloudKitSyncEngineServiceScope,
        initialState: JournalManagedSyncEngineState?,
        sdkBridge: CloudKitConcreteSyncEngineSDKBridge,
        eventSink: CloudKitConcreteSyncEngineDurableEventSink,
        duePendingChangesProvider:
            @escaping CloudKitConcreteDuePendingChangesProvider
    ) throws -> CloudKitConcreteSyncEngineDriver {
        _ = try validate(preflight)
        return try CloudKitConcreteSyncEngineFactory.production(
            sdkBridge: sdkBridge
        ).make(
            preflight: preflight,
            scope: scope,
            mode: .syntheticDevelopment,
            initialState: initialState,
            eventSink: eventSink,
            duePendingChangesProvider: duePendingChangesProvider
        )
    }

    static func runIfRequested() async -> Int32 {
        let process = ProcessInfo.processInfo
        do {
            let result = try await CloudKitDevelopmentAuditCommand.execute(
                arguments: process.arguments,
                environment: process.environment,
                runtimeBundleIdentifier:
                    Bundle.main.bundleIdentifier ?? "",
                runtimePlatform: runtimePlatform,
                makeService: { authorization in
                    let root = try receiptRoot(for: authorization)
                    let receiptStore =
                        try CloudKitDevelopmentAuditFileReceiptStore(
                            rootURL: root,
                            authorization: authorization
                        )
                    let erased = try CloudKitDevelopmentAuditSDKZoneService
                        .productionFactory(authorization)
                    guard let transport =
                        erased as? CloudKitDevelopmentAuditSDKZoneService
                    else {
                        throw DriverError.unexpectedTransport
                    }
                    return CloudKitDevelopmentAuditCommandServiceComposition(
                        authorization: authorization,
                        receiptStore: receiptStore,
                        transport: transport,
                        now: Date()
                    )
                }
            )
            print(result.wireLine)
            return 0
        } catch {
            fputs(
                "LOCALJOURNAL_CLOUDKIT_AUDIT_ERROR_V1\n",
                stderr
            )
            return 2
        }
    }

    private static var runtimePlatform: CloudKitDevelopmentAuditPlatform {
        #if os(macOS)
        .macOS
        #else
        .iPhone
        #endif
    }

    private static func receiptRoot(
        for authorization: CloudKitDevelopmentAuditAuthorization
    ) throws -> URL {
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw DriverError.missingApplicationSupport
        }
        let parent = applicationSupport.appendingPathComponent(
            "LocalJournalCloudKitAuditReceipts",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        let strategy = authorization.isPerRunZone ? "temporary" : "fixed"
        return parent.appendingPathComponent(
            "LocalJournalCloudKitAudit-"
                + "\(authorization.runID.uuidString)-\(strategy)",
            isDirectory: true
        )
    }
}
#endif
