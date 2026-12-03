public enum PhotoPermissionState: String, Equatable, Sendable {
    case notDetermined
    case limited
    case authorized
    case denied
    case restricted
    case unknown

    public var canRead: Bool {
        self == .authorized || self == .limited
    }

    public var displayName: String {
        switch self {
        case .notDetermined:
            return "Not requested"
        case .limited:
            return "Limited access"
        case .authorized:
            return "Full access"
        case .denied:
            return "Denied"
        case .restricted:
            return "Restricted"
        case .unknown:
            return "Unknown"
        }
    }
}
