import Foundation

public struct JournalMediaFeatureState: Equatable, Sendable {
    public var dayMedia: [MediaRef]
    public var permissionState: PhotoPermissionState
    public var isLoadingDayMedia: Bool
    public var isRequestingPhotoPermission: Bool
    public var lastRefreshAt: Date?

    public init(
        dayMedia: [MediaRef] = [],
        permissionState: PhotoPermissionState = .notDetermined,
        isLoadingDayMedia: Bool = false,
        isRequestingPhotoPermission: Bool = false,
        lastRefreshAt: Date? = nil
    ) {
        self.dayMedia = dayMedia
        self.permissionState = permissionState
        self.isLoadingDayMedia = isLoadingDayMedia
        self.isRequestingPhotoPermission = isRequestingPhotoPermission
        self.lastRefreshAt = lastRefreshAt
    }

    public mutating func reduce(_ action: JournalMediaFeatureAction) {
        switch action {
        case .replaceDayMedia(let refs):
            dayMedia = refs
        case .setPermission(let permission):
            permissionState = permission
        case .setLoading(let isLoading):
            isLoadingDayMedia = isLoading
        case .setRequestingPermission(let isRequesting):
            isRequestingPhotoPermission = isRequesting
        case .markRefreshed(let refs, let date):
            dayMedia = refs
            lastRefreshAt = date
        }
    }
}

public enum JournalMediaFeatureAction: Equatable, Sendable {
    case replaceDayMedia([MediaRef])
    case setPermission(PhotoPermissionState)
    case setLoading(Bool)
    case setRequestingPermission(Bool)
    case markRefreshed(refs: [MediaRef], at: Date)
}
