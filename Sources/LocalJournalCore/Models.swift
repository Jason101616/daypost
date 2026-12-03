import Foundation

public enum JournalMediaType: String, Codable, Sendable {
    case photo
    case video
    case unknown
}

public enum MediaAvailabilityStatus: String, Codable, Sendable {
    case localOriginal
    case iCloud
    case downloading
    case lowRes
    case unavailable

    public var displayName: String {
        switch self {
        case .localOriginal:
            return "Local original"
        case .iCloud:
            return "iCloud"
        case .downloading:
            return "Downloading"
        case .lowRes:
            return "Low-res"
        case .unavailable:
            return "Unavailable"
        }
    }

    fileprivate var qualityRank: Int {
        switch self {
        case .unavailable:
            return 0
        case .lowRes:
            return 1
        case .iCloud:
            return 2
        case .downloading:
            return 3
        case .localOriginal:
            return 4
        }
    }
}

public struct MediaAvailabilityResult: Codable, Hashable, Sendable {
    public var status: MediaAvailabilityStatus
    public var progress: Double?
    public var checkedAt: Date
    public var detail: String?

    public init(
        status: MediaAvailabilityStatus,
        progress: Double? = nil,
        checkedAt: Date = Date(),
        detail: String? = nil
    ) {
        self.status = status
        self.progress = progress
        self.checkedAt = checkedAt
        self.detail = detail
    }
}

public struct MediaDeviceIdentifier: Codable, Hashable, Sendable {
    public var localIdentifier: String
    public var displayName: String
    public var lastSeenAt: Date

    public init(
        localIdentifier: String,
        displayName: String = DeviceIdentity.currentName,
        lastSeenAt: Date = Date()
    ) {
        self.localIdentifier = localIdentifier
        self.displayName = displayName
        self.lastSeenAt = lastSeenAt
    }
}

public enum MediaIdentityKey: Hashable, Sendable {
    case resolved(String)
    case global(String)
    case cloud(String)
    case deviceLocal(deviceID: String, localIdentifier: String)
    case externalContentHash(String)
    case externalPath(String)
    case fileFingerprint(String)
}

extension MediaRef {
    /// The ref without the state that changes every time a device looks at it
    /// (when it was last seen, whether its original is downloaded). Two refs
    /// that match here describe the same media, so nothing is worth a new
    /// shared revision when only this state moved.
    public var withoutVolatileState: MediaRef {
        var ref = self
        ref.deviceIdentifiers = ref.deviceIdentifiers.mapValues {
            MediaDeviceIdentifier(
                localIdentifier: $0.localIdentifier,
                displayName: $0.displayName,
                lastSeenAt: .distantPast
            )
        }
        ref.availabilityByDevice = [:]
        ref.availabilityStatus = nil
        ref.availabilityProgress = nil
        ref.availabilityUpdatedAt = nil
        ref.availabilityDetail = nil
        return ref
    }
}

public struct MediaRef: Codable, Hashable, Identifiable, Sendable {
    public var id: String { stableKey }

    public var schemaVersion: Int
    public var globalKey: String?
    public var cloudIdentifier: String?
    public var localIdentifier: String?
    public var originDeviceID: String?
    public var creationDate: Date?
    public var mediaType: JournalMediaType
    public var duration: TimeInterval?
    public var filename: String?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var externalPath: String?
    public var externalBookmark: Data?
    public var externalFileSize: Int64?
    public var externalContentHash: String?
    public var latitude: Double?
    public var longitude: Double?
    public var availabilityStatus: MediaAvailabilityStatus?
    public var availabilityProgress: Double?
    public var availabilityUpdatedAt: Date?
    public var availabilityDetail: String?
    public var deviceIdentifiers: [String: MediaDeviceIdentifier]
    public var availabilityByDevice: [String: MediaAvailabilityResult]

    // Schema v1/v2 did not record which device owned the legacy top-level
    // PhotoKit identifier or availability projection. Keep those values only
    // as opaque round-trip candidates: trusted lookup, matching and
    // availability resolution must continue to use originDeviceID or the
    // per-device maps.
    private var legacyLocalIdentifierCandidate: String?
    private var legacyAvailabilityStatusCandidate: MediaAvailabilityStatus?
    private var legacyAvailabilityProgressCandidate: Double?
    private var legacyAvailabilityUpdatedAtCandidate: Date?
    private var legacyAvailabilityDetailCandidate: String?

    public init(
        schemaVersion: Int = 3,
        globalKey: String? = nil,
        cloudIdentifier: String? = nil,
        localIdentifier: String? = nil,
        originDeviceID: String? = nil,
        creationDate: Date? = nil,
        mediaType: JournalMediaType = .unknown,
        duration: TimeInterval? = nil,
        filename: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        externalPath: String? = nil,
        externalBookmark: Data? = nil,
        externalFileSize: Int64? = nil,
        externalContentHash: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        availabilityStatus: MediaAvailabilityStatus? = nil,
        availabilityProgress: Double? = nil,
        availabilityUpdatedAt: Date? = nil,
        availabilityDetail: String? = nil,
        deviceIdentifiers: [String: MediaDeviceIdentifier] = [:],
        availabilityByDevice: [String: MediaAvailabilityResult] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.globalKey = globalKey
        self.cloudIdentifier = cloudIdentifier
        self.localIdentifier = localIdentifier
        self.originDeviceID = originDeviceID
            ?? ((localIdentifier?.isEmpty == false || availabilityStatus != nil)
                ? DeviceIdentity.currentID
                : nil)
        self.creationDate = creationDate
        self.mediaType = mediaType
        self.duration = duration
        self.filename = filename
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.externalPath = externalPath
        self.externalBookmark = externalBookmark
        self.externalFileSize = externalFileSize
        self.externalContentHash = externalContentHash
        self.latitude = latitude
        self.longitude = longitude
        self.availabilityStatus = availabilityStatus
        self.availabilityProgress = availabilityProgress
        self.availabilityUpdatedAt = availabilityUpdatedAt
        self.availabilityDetail = availabilityDetail
        self.deviceIdentifiers = deviceIdentifiers
        self.availabilityByDevice = availabilityByDevice
        normalizeIdentityForCurrentDevice()
    }

    public var stableKey: String {
        resolvedGlobalKey
    }

    public var resolvedGlobalKey: String {
        if let globalKey, !globalKey.isEmpty { return globalKey }
        if let cloudIdentifier, !cloudIdentifier.isEmpty { return "cloud:\(cloudIdentifier)" }
        if let externalContentHash, !externalContentHash.isEmpty { return "hash:\(externalContentHash)" }
        if let fingerprint = fileFingerprint { return "fingerprint:\(fingerprint)" }
        if let externalPath, !externalPath.isEmpty { return "path:\(externalPath)" }
        if let localIdentifier = localIdentifier(forDeviceID: DeviceIdentity.currentID), !localIdentifier.isEmpty {
            return "device-local:\(DeviceIdentity.currentID):\(localIdentifier)"
        }
        if let originDeviceID,
           let originLocalIdentifier = nonEmpty(deviceIdentifiers[originDeviceID]?.localIdentifier) {
            return "device-local:\(originDeviceID):\(originLocalIdentifier)"
        }
        if let fallbackDeviceIdentifier = deviceIdentifiers
            .filter({ !$0.value.localIdentifier.isEmpty })
            .sorted(by: { $0.key < $1.key })
            .first {
            return "device-local:\(fallbackDeviceIdentifier.key):\(fallbackDeviceIdentifier.value.localIdentifier)"
        }
        let datePart = creationDate.map { String(Int($0.timeIntervalSince1970)) } ?? "unknown-date"
        let filenamePart = filename?.isEmpty == false ? filename! : "unnamed"
        let durationPart = duration.map { String(Int($0.rounded())) } ?? "0"
        let widthPart = pixelWidth.map(String.init) ?? "0"
        let heightPart = pixelHeight.map(String.init) ?? "0"
        let sizePart = externalFileSize.map(String.init) ?? "0"
        return "metadata:\(mediaType.rawValue):\(filenamePart):\(datePart):\(durationPart):\(widthPart)x\(heightPart):\(sizePart)"
    }

    public func representsSameMedia(as other: MediaRef) -> Bool {
        !identityKeys.isDisjoint(with: other.identityKeys)
    }

    public var identityKeys: Set<MediaIdentityKey> {
        var keys: Set<MediaIdentityKey> = [.resolved(resolvedGlobalKey)]
        if let globalKey = nonEmpty(globalKey) {
            keys.insert(.global(globalKey))
        }
        if let cloudIdentifier = nonEmpty(cloudIdentifier) {
            keys.insert(.cloud(cloudIdentifier))
        }
        for (deviceID, identifier) in deviceIdentifiers {
            if let localIdentifier = nonEmpty(identifier.localIdentifier) {
                keys.insert(
                    .deviceLocal(
                        deviceID: deviceID,
                        localIdentifier: localIdentifier
                    )
                )
            }
        }
        if let originDeviceID,
           let localIdentifier = nonEmpty(localIdentifier),
           deviceIdentifiers[originDeviceID] == nil {
            keys.insert(
                .deviceLocal(
                    deviceID: originDeviceID,
                    localIdentifier: localIdentifier
                )
            )
        }
        if let externalContentHash = nonEmpty(externalContentHash) {
            keys.insert(.externalContentHash(externalContentHash))
        }
        if let externalPath = nonEmpty(externalPath) {
            keys.insert(.externalPath(externalPath))
        }
        if let fileFingerprint {
            keys.insert(.fileFingerprint(fileFingerprint))
        }
        return keys
    }

    public func mergedPreferringCurrentDeviceData(with newer: MediaRef) -> MediaRef {
        var merged = self
        merged.schemaVersion = max(merged.schemaVersion, newer.schemaVersion, 3)
        merged.globalKey = Self.bestGlobalKey(
            current: nonEmpty(merged.globalKey) ?? merged.resolvedGlobalKey,
            incoming: nonEmpty(newer.globalKey) ?? newer.resolvedGlobalKey
        )
        merged.cloudIdentifier = nonEmpty(newer.cloudIdentifier) ?? nonEmpty(merged.cloudIdentifier)
        merged.creationDate = newer.creationDate ?? merged.creationDate
        merged.mediaType = newer.mediaType == .unknown ? merged.mediaType : newer.mediaType
        merged.duration = newer.duration ?? merged.duration
        merged.filename = nonEmpty(newer.filename) ?? nonEmpty(merged.filename)
        merged.pixelWidth = newer.pixelWidth ?? merged.pixelWidth
        merged.pixelHeight = newer.pixelHeight ?? merged.pixelHeight
        merged.externalPath = nonEmpty(newer.externalPath) ?? nonEmpty(merged.externalPath)
        merged.externalBookmark = newer.externalBookmark ?? merged.externalBookmark
        merged.externalFileSize = newer.externalFileSize ?? merged.externalFileSize
        merged.externalContentHash = nonEmpty(newer.externalContentHash) ?? nonEmpty(merged.externalContentHash)
        merged.latitude = newer.latitude ?? merged.latitude
        merged.longitude = newer.longitude ?? merged.longitude
        merged.deviceIdentifiers.merge(newer.deviceIdentifiers) { _, new in new }
        merged.availabilityByDevice = Self.mergedAvailabilityByDevice(
            current: merged.availabilityByDevice,
            incoming: newer.availabilityByDevice
        )
        merged.preserveLegacyCandidates(from: newer)
        if let currentDeviceLocal = newer.localIdentifier(forDeviceID: DeviceIdentity.currentID) {
            merged.deviceIdentifiers[DeviceIdentity.currentID] = MediaDeviceIdentifier(localIdentifier: currentDeviceLocal)
            merged.localIdentifier = currentDeviceLocal
            merged.originDeviceID = DeviceIdentity.currentID
        } else if let currentDeviceLocal = merged.localIdentifier(forDeviceID: DeviceIdentity.currentID) {
            merged.localIdentifier = currentDeviceLocal
            merged.originDeviceID = DeviceIdentity.currentID
        }
        merged.mergeAvailability(from: newer)
        merged.normalizeIdentityForCurrentDevice()
        return merged
    }

    public var resolvedAvailabilityStatus: MediaAvailabilityStatus {
        if externalPath != nil { return .localOriginal }
        if let current = availabilityByDevice[DeviceIdentity.currentID] {
            return current.status
        }
        guard originDeviceID == DeviceIdentity.currentID else { return .iCloud }
        return availabilityStatus ?? .iCloud
    }

    public var availabilityDisplayName: String {
        resolvedAvailabilityStatus.displayName
    }

    public func withAvailability(_ result: MediaAvailabilityResult) -> MediaRef {
        var ref = self
        ref.schemaVersion = max(ref.schemaVersion, 3)
        ref.availabilityStatus = result.status
        ref.availabilityProgress = result.progress
        ref.availabilityUpdatedAt = result.checkedAt
        ref.availabilityDetail = result.detail
        ref.availabilityByDevice[DeviceIdentity.currentID] = result
        ref.projectCurrentDeviceDataToLegacyFields()
        return ref
    }

    public func localIdentifier(forDeviceID deviceID: String = DeviceIdentity.currentID) -> String? {
        if let value = nonEmpty(deviceIdentifiers[deviceID]?.localIdentifier) {
            return value
        }
        guard originDeviceID == deviceID else { return nil }
        return nonEmpty(localIdentifier)
    }

    public func withLocalIdentifier(_ localIdentifier: String, deviceID: String = DeviceIdentity.currentID) -> MediaRef {
        var ref = self
        ref.schemaVersion = max(ref.schemaVersion, 3)
        ref.deviceIdentifiers[deviceID] = MediaDeviceIdentifier(localIdentifier: localIdentifier)
        if deviceID == DeviceIdentity.currentID {
            ref.localIdentifier = localIdentifier
            ref.originDeviceID = deviceID
            ref.projectCurrentDeviceDataToLegacyFields()
        }
        ref.globalKey = nonEmpty(ref.globalKey) ?? ref.resolvedGlobalKey
        return ref
    }

    public var hasLocation: Bool {
        latitude != nil && longitude != nil
    }

    public var locationLabel: String? {
        guard let latitude, let longitude else { return nil }
        return String(format: "%.4f, %.4f", latitude, longitude)
    }

    public var locationClusterKey: String? {
        guard let latitude, let longitude else { return nil }
        return String(format: "%.2f,%.2f", latitude, longitude)
    }

    private var fileFingerprint: String? {
        guard let filename = nonEmpty(filename), let creationDate else { return nil }
        let widthPart = pixelWidth.map(String.init) ?? "0"
        let heightPart = pixelHeight.map(String.init) ?? "0"
        let durationPart = duration.map { String(Int($0.rounded())) } ?? "0"
        return [
            mediaType.rawValue,
            filename.lowercased(),
            String(Int(creationDate.timeIntervalSince1970)),
            widthPart,
            heightPart,
            durationPart
        ].joined(separator: ":")
    }

    private mutating func mergeAvailability(from newer: MediaRef) {
        guard let newerStatus = newer.resolvedAvailabilityResult?.status else { return }
        if let currentStatus = resolvedAvailabilityResult?.status,
           currentStatus.qualityRank > newerStatus.qualityRank,
           newerStatus != .downloading {
            return
        }
        availabilityStatus = newerStatus
        availabilityProgress = newer.resolvedAvailabilityResult?.progress ?? availabilityProgress
        availabilityUpdatedAt = newer.resolvedAvailabilityResult?.checkedAt ?? availabilityUpdatedAt
        availabilityDetail = nonEmpty(newer.resolvedAvailabilityResult?.detail) ?? availabilityDetail
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private var resolvedAvailabilityResult: MediaAvailabilityResult? {
        if let result = availabilityByDevice[DeviceIdentity.currentID] {
            return result
        }
        guard originDeviceID == DeviceIdentity.currentID else { return nil }
        guard let availabilityStatus else { return nil }
        return MediaAvailabilityResult(
            status: availabilityStatus,
            progress: availabilityProgress,
            checkedAt: availabilityUpdatedAt ?? Date.distantPast,
            detail: availabilityDetail
        )
    }

    private mutating func normalizeIdentityForCurrentDevice() {
        schemaVersion = max(schemaVersion, 3)
        originDeviceID = nonEmpty(originDeviceID)
        if let localIdentifier = nonEmpty(localIdentifier),
           let originDeviceID,
           deviceIdentifiers[originDeviceID] == nil {
            deviceIdentifiers[originDeviceID] = MediaDeviceIdentifier(
                localIdentifier: localIdentifier,
                displayName: originDeviceID == DeviceIdentity.currentID
                    ? DeviceIdentity.currentName
                    : "Other device"
            )
        }
        if let availabilityStatus,
           let originDeviceID,
           availabilityByDevice[originDeviceID] == nil {
            availabilityByDevice[originDeviceID] = MediaAvailabilityResult(
                status: availabilityStatus,
                progress: availabilityProgress,
                checkedAt: availabilityUpdatedAt ?? Date.distantPast,
                detail: availabilityDetail
            )
        }
        projectCurrentDeviceDataToLegacyFields()
        if originDeviceID != DeviceIdentity.currentID {
            localIdentifier = nil
            availabilityStatus = nil
            availabilityProgress = nil
            availabilityUpdatedAt = nil
            availabilityDetail = nil
        }
        globalKey = nonEmpty(globalKey) ?? resolvedGlobalKey
    }

    private mutating func projectCurrentDeviceDataToLegacyFields() {
        let currentDeviceID = DeviceIdentity.currentID
        let currentLocalIdentifier = nonEmpty(deviceIdentifiers[currentDeviceID]?.localIdentifier)
        let currentAvailability = availabilityByDevice[currentDeviceID]
        guard currentLocalIdentifier != nil || currentAvailability != nil else { return }

        originDeviceID = currentDeviceID
        localIdentifier = currentLocalIdentifier
        availabilityStatus = currentAvailability?.status
        availabilityProgress = currentAvailability?.progress
        availabilityUpdatedAt = currentAvailability?.checkedAt
        availabilityDetail = currentAvailability?.detail
    }

    private mutating func preserveLegacyCandidates(from newer: MediaRef) {
        legacyLocalIdentifierCandidate = legacyLocalIdentifierCandidate
            ?? newer.legacyLocalIdentifierCandidate
        legacyAvailabilityStatusCandidate = legacyAvailabilityStatusCandidate
            ?? newer.legacyAvailabilityStatusCandidate
        legacyAvailabilityProgressCandidate = legacyAvailabilityProgressCandidate
            ?? newer.legacyAvailabilityProgressCandidate
        legacyAvailabilityUpdatedAtCandidate = legacyAvailabilityUpdatedAtCandidate
            ?? newer.legacyAvailabilityUpdatedAtCandidate
        legacyAvailabilityDetailCandidate = legacyAvailabilityDetailCandidate
            ?? newer.legacyAvailabilityDetailCandidate
    }

    private static func mergedAvailabilityByDevice(
        current: [String: MediaAvailabilityResult],
        incoming: [String: MediaAvailabilityResult]
    ) -> [String: MediaAvailabilityResult] {
        var merged = current
        for (deviceID, result) in incoming {
            guard let existing = merged[deviceID] else {
                merged[deviceID] = result
                continue
            }
            if existing.status.qualityRank > result.status.qualityRank, result.status != .downloading {
                continue
            }
            merged[deviceID] = result
        }
        return merged
    }

    private static func bestGlobalKey(current: String, incoming: String) -> String {
        func rank(_ key: String) -> Int {
            if key.hasPrefix("cloud:") { return 5 }
            if key.hasPrefix("hash:") { return 4 }
            if key.hasPrefix("fingerprint:") { return 3 }
            if key.hasPrefix("path:") { return 2 }
            if key.hasPrefix("device-local:") { return 1 }
            if key.hasPrefix("metadata:") { return 0 }
            return 1
        }
        return rank(incoming) > rank(current) ? incoming : current
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case globalKey
        case cloudIdentifier
        case localIdentifier
        case originDeviceID
        case creationDate
        case mediaType
        case duration
        case filename
        case pixelWidth
        case pixelHeight
        case externalPath
        case externalBookmark
        case externalFileSize
        case externalContentHash
        case latitude
        case longitude
        case availabilityStatus
        case availabilityProgress
        case availabilityUpdatedAt
        case availabilityDetail
        case deviceIdentifiers
        case availabilityByDevice
        case legacyLocalIdentifierCandidate
        case legacyAvailabilityStatusCandidate
        case legacyAvailabilityProgressCandidate
        case legacyAvailabilityUpdatedAtCandidate
        case legacyAvailabilityDetailCandidate
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        globalKey = try container.decodeIfPresent(String.self, forKey: .globalKey)
        cloudIdentifier = try container.decodeIfPresent(String.self, forKey: .cloudIdentifier)
        localIdentifier = try container.decodeIfPresent(String.self, forKey: .localIdentifier)
        originDeviceID = try container.decodeIfPresent(String.self, forKey: .originDeviceID)
        creationDate = try container.decodeIfPresent(Date.self, forKey: .creationDate)
        mediaType = try container.decodeIfPresent(JournalMediaType.self, forKey: .mediaType) ?? .unknown
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        filename = try container.decodeIfPresent(String.self, forKey: .filename)
        pixelWidth = try container.decodeIfPresent(Int.self, forKey: .pixelWidth)
        pixelHeight = try container.decodeIfPresent(Int.self, forKey: .pixelHeight)
        externalPath = try container.decodeIfPresent(String.self, forKey: .externalPath)
        externalBookmark = try container.decodeIfPresent(Data.self, forKey: .externalBookmark)
        externalFileSize = try container.decodeIfPresent(Int64.self, forKey: .externalFileSize)
        externalContentHash = try container.decodeIfPresent(String.self, forKey: .externalContentHash)
        latitude = try container.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try container.decodeIfPresent(Double.self, forKey: .longitude)
        availabilityStatus = try container.decodeIfPresent(MediaAvailabilityStatus.self, forKey: .availabilityStatus)
        availabilityProgress = try container.decodeIfPresent(Double.self, forKey: .availabilityProgress)
        availabilityUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .availabilityUpdatedAt)
        availabilityDetail = try container.decodeIfPresent(String.self, forKey: .availabilityDetail)
        deviceIdentifiers = try container.decodeIfPresent([String: MediaDeviceIdentifier].self, forKey: .deviceIdentifiers) ?? [:]
        availabilityByDevice = try container.decodeIfPresent([String: MediaAvailabilityResult].self, forKey: .availabilityByDevice) ?? [:]
        legacyLocalIdentifierCandidate = try container.decodeIfPresent(
            String.self,
            forKey: .legacyLocalIdentifierCandidate
        )
        legacyAvailabilityStatusCandidate = try container.decodeIfPresent(
            MediaAvailabilityStatus.self,
            forKey: .legacyAvailabilityStatusCandidate
        )
        legacyAvailabilityProgressCandidate = try container.decodeIfPresent(
            Double.self,
            forKey: .legacyAvailabilityProgressCandidate
        )
        legacyAvailabilityUpdatedAtCandidate = try container.decodeIfPresent(
            Date.self,
            forKey: .legacyAvailabilityUpdatedAtCandidate
        )
        legacyAvailabilityDetailCandidate = try container.decodeIfPresent(
            String.self,
            forKey: .legacyAvailabilityDetailCandidate
        )
        if originDeviceID == nil {
            legacyLocalIdentifierCandidate = legacyLocalIdentifierCandidate ?? localIdentifier
            legacyAvailabilityStatusCandidate = legacyAvailabilityStatusCandidate ?? availabilityStatus
            legacyAvailabilityProgressCandidate = legacyAvailabilityProgressCandidate ?? availabilityProgress
            legacyAvailabilityUpdatedAtCandidate = legacyAvailabilityUpdatedAtCandidate ?? availabilityUpdatedAt
            legacyAvailabilityDetailCandidate = legacyAvailabilityDetailCandidate ?? availabilityDetail
        }
        normalizeIdentityForCurrentDevice()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(globalKey, forKey: .globalKey)
        try container.encodeIfPresent(cloudIdentifier, forKey: .cloudIdentifier)
        try container.encodeIfPresent(
            originDeviceID == nil
                ? localIdentifier ?? legacyLocalIdentifierCandidate
                : localIdentifier,
            forKey: .localIdentifier
        )
        try container.encodeIfPresent(originDeviceID, forKey: .originDeviceID)
        try container.encodeIfPresent(creationDate, forKey: .creationDate)
        try container.encode(mediaType, forKey: .mediaType)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(filename, forKey: .filename)
        try container.encodeIfPresent(pixelWidth, forKey: .pixelWidth)
        try container.encodeIfPresent(pixelHeight, forKey: .pixelHeight)
        try container.encodeIfPresent(externalPath, forKey: .externalPath)
        try container.encodeIfPresent(externalBookmark, forKey: .externalBookmark)
        try container.encodeIfPresent(externalFileSize, forKey: .externalFileSize)
        try container.encodeIfPresent(externalContentHash, forKey: .externalContentHash)
        try container.encodeIfPresent(latitude, forKey: .latitude)
        try container.encodeIfPresent(longitude, forKey: .longitude)
        try container.encodeIfPresent(
            originDeviceID == nil
                ? availabilityStatus ?? legacyAvailabilityStatusCandidate
                : availabilityStatus,
            forKey: .availabilityStatus
        )
        try container.encodeIfPresent(
            originDeviceID == nil
                ? availabilityProgress ?? legacyAvailabilityProgressCandidate
                : availabilityProgress,
            forKey: .availabilityProgress
        )
        try container.encodeIfPresent(
            originDeviceID == nil
                ? availabilityUpdatedAt ?? legacyAvailabilityUpdatedAtCandidate
                : availabilityUpdatedAt,
            forKey: .availabilityUpdatedAt
        )
        try container.encodeIfPresent(
            originDeviceID == nil
                ? availabilityDetail ?? legacyAvailabilityDetailCandidate
                : availabilityDetail,
            forKey: .availabilityDetail
        )
        try container.encode(deviceIdentifiers, forKey: .deviceIdentifiers)
        try container.encode(availabilityByDevice, forKey: .availabilityByDevice)
        try container.encodeIfPresent(
            legacyLocalIdentifierCandidate,
            forKey: .legacyLocalIdentifierCandidate
        )
        try container.encodeIfPresent(
            legacyAvailabilityStatusCandidate,
            forKey: .legacyAvailabilityStatusCandidate
        )
        try container.encodeIfPresent(
            legacyAvailabilityProgressCandidate,
            forKey: .legacyAvailabilityProgressCandidate
        )
        try container.encodeIfPresent(
            legacyAvailabilityUpdatedAtCandidate,
            forKey: .legacyAvailabilityUpdatedAtCandidate
        )
        try container.encodeIfPresent(
            legacyAvailabilityDetailCandidate,
            forKey: .legacyAvailabilityDetailCandidate
        )
    }
}

public enum JournalSidecarCodingError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion
    case incompleteVersionedFields
    case revisionDigestMismatch
}

public struct JournalSidecar: Codable, Equatable, Sendable {
    public static let latestSupportedSchemaVersion = 3

    public var schemaVersion: Int
    public var entryID: String
    public var date: String
    public var title: String
    public var isStarred: Bool
    public var pinnedMedia: [MediaRef]
    public var hiddenMedia: [MediaRef]
    public var mediaRefs: [MediaRef]
    public var isTrashed: Bool
    public var lastEditedDevice: String
    /// Verified creation instant projected from authoritative branch history,
    /// or carried transiently while a new entry is being committed. This is
    /// deliberately not part of the canonical sidecar encoding: Build 74 and
    /// earlier branch validators re-encode schema-v3 sidecars byte-for-byte
    /// and cannot safely preserve an unknown top-level key. The journal `date`
    /// remains a day-only filing value and must not be used as a timestamp.
    public var createdAt: Date?
    public var updatedAt: Date
    public var logicalEntryID: EntryID?
    public var revision: PersistedRevision
    public var markdownBodyDigest: String?

    public init(
        schemaVersion: Int = 2,
        entryID: String = "",
        date: String,
        title: String = "",
        isStarred: Bool = false,
        pinnedMedia: [MediaRef] = [],
        hiddenMedia: [MediaRef] = [],
        mediaRefs: [MediaRef] = [],
        isTrashed: Bool = false,
        lastEditedDevice: String = DeviceIdentity.currentName,
        createdAt: Date? = nil,
        updatedAt: Date = Date(),
        logicalEntryID: EntryID? = nil,
        revision: PersistedRevision = .legacy,
        markdownBodyDigest: String? = nil
    ) {
        let hasVersionedFields = logicalEntryID != nil
            || !revision.isLegacy
            || markdownBodyDigest != nil
        self.schemaVersion = hasVersionedFields
            ? max(schemaVersion, Self.latestSupportedSchemaVersion)
            : schemaVersion
        self.entryID = entryID
        self.date = date
        self.title = title
        self.isStarred = isStarred
        self.pinnedMedia = pinnedMedia
        self.hiddenMedia = hiddenMedia
        self.mediaRefs = mediaRefs
        self.isTrashed = isTrashed
        self.lastEditedDevice = lastEditedDevice
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.logicalEntryID = logicalEntryID
        self.revision = revision
        self.markdownBodyDigest = markdownBodyDigest?.lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case entryID
        case date
        case title
        case isStarred
        case pinnedMedia
        case hiddenMedia
        case mediaRefs
        case isTrashed
        case lastEditedDevice
        case updatedAt
        case logicalEntryID
        case revision
        case markdownBodyDigest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard (1...Self.latestSupportedSchemaVersion).contains(decodedSchemaVersion) else {
            throw JournalSidecarCodingError.unsupportedSchemaVersion
        }
        self.schemaVersion = decodedSchemaVersion
        self.entryID = try container.decodeIfPresent(String.self, forKey: .entryID) ?? ""
        self.date = try container.decode(String.self, forKey: .date)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.isStarred = try container.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        self.pinnedMedia = try container.decodeIfPresent([MediaRef].self, forKey: .pinnedMedia) ?? []
        self.hiddenMedia = try container.decodeIfPresent([MediaRef].self, forKey: .hiddenMedia) ?? []
        self.mediaRefs = try container.decodeIfPresent([MediaRef].self, forKey: .mediaRefs) ?? []
        self.isTrashed = try container.decodeIfPresent(Bool.self, forKey: .isTrashed) ?? false
        self.lastEditedDevice = try container.decodeIfPresent(String.self, forKey: .lastEditedDevice) ?? DeviceIdentity.currentName
        self.createdAt = nil
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date.distantPast
        let decodedLogicalEntryID = try container.decodeIfPresent(
            EntryID.self,
            forKey: .logicalEntryID
        )
        let decodedRevision = try container.decodeIfPresent(
            PersistedRevision.self,
            forKey: .revision
        )
        let decodedMarkdownBodyDigest = try container
            .decodeIfPresent(String.self, forKey: .markdownBodyDigest)?
            .lowercased()
        let hasAnyVersionedField = decodedLogicalEntryID != nil
            || decodedRevision != nil
            || decodedMarkdownBodyDigest != nil
            || decodedSchemaVersion >= Self.latestSupportedSchemaVersion

        if hasAnyVersionedField {
            guard let decodedLogicalEntryID,
                  let decodedRevision,
                  decodedRevision.isVersioned,
                  let decodedMarkdownBodyDigest,
                  !decodedMarkdownBodyDigest.isEmpty
            else {
                throw JournalSidecarCodingError.incompleteVersionedFields
            }
            guard decodedMarkdownBodyDigest == decodedRevision.observedDigest else {
                throw JournalSidecarCodingError.revisionDigestMismatch
            }
            self.logicalEntryID = decodedLogicalEntryID
            self.revision = decodedRevision
            self.markdownBodyDigest = decodedMarkdownBodyDigest
            self.schemaVersion = max(
                decodedSchemaVersion,
                Self.latestSupportedSchemaVersion
            )
        } else {
            self.logicalEntryID = nil
            self.revision = .legacy
            self.markdownBodyDigest = nil
            self.schemaVersion = max(decodedSchemaVersion, 2)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        guard (1...Self.latestSupportedSchemaVersion).contains(schemaVersion) else {
            throw JournalSidecarCodingError.unsupportedSchemaVersion
        }
        let hasAnyVersionedField = logicalEntryID != nil
            || !revision.isLegacy
            || markdownBodyDigest != nil
            || schemaVersion >= Self.latestSupportedSchemaVersion
        if hasAnyVersionedField {
            guard logicalEntryID != nil,
                  revision.isVersioned,
                  let markdownBodyDigest,
                  !markdownBodyDigest.isEmpty
            else {
                throw JournalSidecarCodingError.incompleteVersionedFields
            }
            guard markdownBodyDigest == revision.observedDigest else {
                throw JournalSidecarCodingError.revisionDigestMismatch
            }
        }
        let encodedSchemaVersion = hasAnyVersionedField
            ? Self.latestSupportedSchemaVersion
            : schemaVersion
        try container.encode(encodedSchemaVersion, forKey: .schemaVersion)
        try container.encode(entryID, forKey: .entryID)
        try container.encode(date, forKey: .date)
        try container.encode(title, forKey: .title)
        try container.encode(isStarred, forKey: .isStarred)
        try container.encode(pinnedMedia, forKey: .pinnedMedia)
        try container.encode(hiddenMedia, forKey: .hiddenMedia)
        try container.encode(mediaRefs, forKey: .mediaRefs)
        try container.encode(isTrashed, forKey: .isTrashed)
        try container.encode(lastEditedDevice, forKey: .lastEditedDevice)
        try container.encode(updatedAt, forKey: .updatedAt)
        if hasAnyVersionedField {
            try container.encodeIfPresent(logicalEntryID, forKey: .logicalEntryID)
            try container.encode(revision, forKey: .revision)
            try container.encodeIfPresent(markdownBodyDigest, forKey: .markdownBodyDigest)
        }
    }
}

public struct JournalEntryFileSnapshot: Equatable, Sendable {
    public var markdownModificationDate: Date?
    public var markdownFileSize: Int64?
    public var markdownContentDigest: String?
    public var sidecarModificationDate: Date?
    public var sidecarFileSize: Int64?

    public init(
        markdownModificationDate: Date? = nil,
        markdownFileSize: Int64? = nil,
        markdownContentDigest: String? = nil,
        sidecarModificationDate: Date? = nil,
        sidecarFileSize: Int64? = nil
    ) {
        self.markdownModificationDate = markdownModificationDate
        self.markdownFileSize = markdownFileSize
        self.markdownContentDigest = markdownContentDigest
        self.sidecarModificationDate = sidecarModificationDate
        self.sidecarFileSize = sidecarFileSize
    }

    public func hasDifferentMarkdown(from other: JournalEntryFileSnapshot) -> Bool {
        if let markdownContentDigest, let otherContentDigest = other.markdownContentDigest {
            return markdownContentDigest != otherContentDigest
        }
        if markdownContentDigest != nil || other.markdownContentDigest != nil {
            return true
        }
        let isEmptyOrMissing = (markdownFileSize ?? 0) == 0
        let otherIsEmptyOrMissing = (other.markdownFileSize ?? 0) == 0
        if isEmptyOrMissing && otherIsEmptyOrMissing {
            return false
        }
        return markdownModificationDate != other.markdownModificationDate
            || markdownFileSize != other.markdownFileSize
    }
}

public enum DeviceIdentity {
    private struct Value: Sendable {
        var id: String
        var displayName: String
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?

        func configure(id: String, displayName: String) -> Bool {
            let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedID.isEmpty else { return false }
            let normalizedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return lock.withLock {
                if let value {
                    return value.id == normalizedID
                }
                value = Value(
                    id: normalizedID,
                    displayName: normalizedName.isEmpty ? "Local Device" : normalizedName
                )
                return true
            }
        }

        func current() -> Value {
            lock.withLock {
                if let value {
                    return value
                }
                let fallback = Value(
                    id: UUID().uuidString,
                    displayName: "Local Device"
                )
                value = fallback
                return fallback
            }
        }
    }

    private static let storage = Storage()

    /// App composition installs the persistent, platform-owned identity before
    /// constructing domain models. CLI tools and isolated Core tests receive a
    /// process-scoped fallback without importing a platform persistence API.
    @discardableResult
    public static func configure(id: String, displayName: String) -> Bool {
        storage.configure(id: id, displayName: displayName)
    }

    public static var currentID: String {
        storage.current().id
    }

    public static var currentName: String {
        storage.current().displayName
    }
}

public struct JournalEntry: Identifiable, Equatable, Sendable {
    public var id: String { entryID }

    public var entryID: String
    public var date: Date
    public var dateString: String
    public var body: String
    public var sidecar: JournalSidecar

    public init(
        date: Date,
        body: String = "",
        sidecar: JournalSidecar? = nil,
        entryID: String? = nil,
        calendar: Calendar = .current
    ) {
        self.date = calendar.startOfDay(for: date)
        self.dateString = DateFormatting.dayString(from: self.date, calendar: calendar)
        self.body = body
        var resolvedSidecar = sidecar ?? JournalSidecar(date: self.dateString)
        let resolvedEntryID = entryID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? entryID!.trimmingCharacters(in: .whitespacesAndNewlines)
            : resolvedSidecar.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? self.dateString
                : resolvedSidecar.entryID.trimmingCharacters(in: .whitespacesAndNewlines)
        resolvedSidecar.entryID = resolvedEntryID
        resolvedSidecar.date = self.dateString
        self.entryID = resolvedEntryID
        self.sidecar = resolvedSidecar
    }

    public var title: String {
        let explicit = sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        return body
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }?
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            ?? dateString
    }

    public var displayTitle: String? {
        let explicit = sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return Self.isPlaceholderDateTitle(explicit, dateString: dateString) ? nil : explicit
        }

        for rawLine in body.split(whereSeparator: \.isNewline) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = trimmed
                .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            if Self.isPlaceholderDateTitle(normalized, dateString: dateString) {
                return nil
            }
            return normalized
        }

        return nil
    }

    public var excerpt: String {
        let normalizedTitle = title.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        let line = bodyWithoutDuplicateTitleHeading
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .first { candidate in
                if candidate.hasPrefix("#") { return false }
                let normalizedCandidate = candidate
                    .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return normalizedCandidate != normalizedTitle
            }
        guard let line else { return "" }
        if line.count <= 140 { return line }
        let cutoff = line.index(line.startIndex, offsetBy: 140)
        return "\(line[..<cutoff])..."
    }

    public var bodyWithoutDuplicateTitleHeading: String {
        Self.bodyByRemovingLeadingTitleHeading(from: body, title: displayTitle ?? title)
    }

    public static func bodyByRemovingLeadingTitleHeading(from body: String, title: String) -> String {
        let normalizedTitle = normalizedHeadingText(title)
        guard !normalizedTitle.isEmpty else { return body }

        var lines = body.components(separatedBy: "\n")
        guard !lines.isEmpty else { return body }

        var headingIndex = 0
        while headingIndex < lines.count,
              lines[headingIndex].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headingIndex += 1
        }
        guard headingIndex < lines.count else { return body }

        let firstContentLine = lines[headingIndex].trimmingCharacters(in: .whitespaces)
        guard firstContentLine.hasPrefix("#") else { return body }

        let normalizedLine = normalizedHeadingText(firstContentLine)
        guard normalizedLine.compare(normalizedTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else {
            return body
        }

        lines.removeSubrange(0...headingIndex)
        while let first = lines.first,
              first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeFirst()
        }
        return lines.joined(separator: "\n")
    }

    private static func normalizedHeadingText(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^#{1,6}\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var tags: [String] {
        Self.extractTags(from: body)
    }

    public static func extractTags(from text: String) -> [String] {
        var tags: [String] = []
        var seen = Set<String>()

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                continue
            }

            var current = ""
            var isCollecting = false
            var previous: Character?

            func finishTag() {
                guard !current.isEmpty else { return }
                let tag = current.lowercased()
                if !seen.contains(tag) {
                    seen.insert(tag)
                    tags.append(tag)
                }
                current = ""
                isCollecting = false
            }

            for character in line {
                if isCollecting {
                    if Self.isTagCharacter(character) {
                        current.append(String(character).lowercased())
                    } else {
                        finishTag()
                    }
                } else if character == "#", Self.isTagBoundary(previous) {
                    isCollecting = true
                    current = ""
                }
                previous = character
            }
            finishTag()
        }

        return tags
    }

    private static func isTagCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-"
    }

    private static func isTagBoundary(_ character: Character?) -> Bool {
        guard let character else { return true }
        return character.isWhitespace || ",.;:!?()[]{}<>\"'".contains(character)
    }

    private static func isPlaceholderDateTitle(_ value: String, dateString: String) -> Bool {
        let normalized = value
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == dateString
    }

    public var exportMarkdown: String {
        let explicitTitle = sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !explicitTitle.isEmpty else {
            let cleanedBody = bodyWithoutDuplicateTitleHeading
            if cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "# \(dateString)\n"
            }
            return cleanedBody
        }

        let cleanedBody = Self.bodyByRemovingLeadingTitleHeading(from: body, title: explicitTitle)
        let firstLine = cleanedBody
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let normalizedFirstLine = firstLine?
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalizedFirstLine == explicitTitle {
            return cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "# \(explicitTitle)\n"
                : cleanedBody
        }

        let trimmedBody = cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else {
            return "# \(explicitTitle)\n"
        }
        return "# \(explicitTitle)\n\n\(cleanedBody)"
    }

    public var hasUserVisibleContent: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !sidecar.pinnedMedia.isEmpty
        || !sidecar.mediaRefs.isEmpty
    }

    public var visibleMediaRefs: [MediaRef] {
        var refs: [MediaRef] = []
        var seenKeys: Set<MediaIdentityKey> = []
        for hiddenRef in sidecar.hiddenMedia {
            seenKeys.formUnion(hiddenRef.identityKeys)
        }
        for ref in sidecar.pinnedMedia + sidecar.mediaRefs {
            let keys = ref.identityKeys
            guard seenKeys.isDisjoint(with: keys) else { continue }
            seenKeys.formUnion(keys)
            refs.append(ref)
        }
        return refs
    }

    public func isPinned(_ ref: MediaRef) -> Bool {
        sidecar.pinnedMedia.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
    }

    public func isHidden(_ ref: MediaRef) -> Bool {
        sidecar.hiddenMedia.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
    }
}

public struct JournalTemplate: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var body: String
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        body: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.body = body
        self.updatedAt = updatedAt
    }

    public var normalizedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedBody: String {
        body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isUsable: Bool {
        !normalizedTitle.isEmpty && !normalizedBody.isEmpty
    }

    public var insertionSnippet: String {
        normalizedBody
    }
}

public struct JournalLocationName: Codable, Equatable, Identifiable, Sendable {
    public var clusterKey: String
    public var name: String
    public var updatedAt: Date

    public var id: String { clusterKey }

    public init(
        clusterKey: String,
        name: String,
        updatedAt: Date = Date()
    ) {
        self.clusterKey = clusterKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.updatedAt = updatedAt
    }

    public var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isUsable: Bool {
        !clusterKey.isEmpty && !normalizedName.isEmpty
    }
}

public struct JournalStreakSummary: Equatable, Sendable {
    public var currentStreak: Int
    public var longestStreak: Int
    public var totalDays: Int
    public var lastEntryDateString: String?

    public init(
        currentStreak: Int,
        longestStreak: Int,
        totalDays: Int,
        lastEntryDateString: String?
    ) {
        self.currentStreak = currentStreak
        self.longestStreak = longestStreak
        self.totalDays = totalDays
        self.lastEntryDateString = lastEntryDateString
    }

    public var currentStreakLabel: String {
        currentStreak == 1 ? "1 day" : "\(currentStreak) days"
    }

    public var longestStreakLabel: String {
        longestStreak == 1 ? "1 day" : "\(longestStreak) days"
    }
}

public enum JournalStreakCalculator {
    public static func summarize(
        entries: [JournalEntry],
        through date: Date,
        calendar: Calendar = .current
    ) -> JournalStreakSummary {
        let days = Set(entries.map { calendar.startOfDay(for: $0.date) })
        guard !days.isEmpty else {
            return JournalStreakSummary(
                currentStreak: 0,
                longestStreak: 0,
                totalDays: 0,
                lastEntryDateString: nil
            )
        }

        let selectedDay = calendar.startOfDay(for: date)
        var currentStreak = 0
        var cursor = selectedDay
        while days.contains(cursor) {
            currentStreak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }

        let sortedDays = days.sorted()
        var longestStreak = 0
        var activeRun = 0
        var previousDay: Date?
        for day in sortedDays {
            if let previousDay,
               let expected = calendar.date(byAdding: .day, value: 1, to: previousDay),
               calendar.isDate(day, inSameDayAs: expected) {
                activeRun += 1
            } else {
                activeRun = 1
            }
            longestStreak = max(longestStreak, activeRun)
            previousDay = day
        }

        return JournalStreakSummary(
            currentStreak: currentStreak,
            longestStreak: longestStreak,
            totalDays: days.count,
            lastEntryDateString: sortedDays.last.map { DateFormatting.dayString(from: $0, calendar: calendar) }
        )
    }
}

public enum DateFormatting {
    private static let formatterLock = NSLock()
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    public static func dayString(from date: Date, calendar: Calendar = .current) -> String {
        formatterLock.withLock {
            dayFormatter.timeZone = calendar.timeZone
            return dayFormatter.string(from: date)
        }
    }

    public static func day(from string: String, calendar: Calendar = .current) -> Date? {
        formatterLock.withLock {
            dayFormatter.timeZone = calendar.timeZone
            return dayFormatter.date(from: string).map { calendar.startOfDay(for: $0) }
        }
    }
}
