@_spi(CloudKitInternalSupport) import LocalJournalCloudKit

public extension CloudKitRecordCodec {
    init(
        maximumPayloadByteCount: Int,
        developmentAuditAuthorization:
            CloudKitDevelopmentAuditAuthorization
    ) {
        self.init(
            maximumPayloadByteCount: maximumPayloadByteCount,
            authorizedZoneName: developmentAuditAuthorization.zoneName
        )
    }
}
