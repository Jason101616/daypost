import Foundation

/// Identifiers that differ between builds of this app. They are set in
/// `Config/Identity.xcconfig`, copied into each app's Info.plist, and read
/// here. The defaults are placeholders, used by `swift test` and by any
/// binary without those keys.
public enum DaypostIdentity {
    public static let defaultBundleIDPrefix = "com.example.daypost"
    public static let defaultICloudContainer = "iCloud.com.example.daypost"

    public static let defaultAppGroup = "group.com.example.daypost"

    public static var appGroup: String {
        value(forKey: "DaypostAppGroup") ?? defaultAppGroup
    }

    public static var bundleIDPrefix: String {
        value(forKey: "DaypostBundleIDPrefix") ?? defaultBundleIDPrefix
    }

    public static var iCloudContainer: String {
        value(forKey: "DaypostICloudContainer") ?? defaultICloudContainer
    }

    public static func bundleIdentifier(_ suffix: String) -> String {
        "\(bundleIDPrefix).\(suffix)"
    }

    private static func value(forKey key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.hasPrefix("$(") else { return nil }
        return value
    }
}
