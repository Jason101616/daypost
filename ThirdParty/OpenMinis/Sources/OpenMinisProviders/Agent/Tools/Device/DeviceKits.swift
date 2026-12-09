// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/{WeatherOffloadBridge.swift,
// HomeKitOffload.m, NFCOffload.m, AlarmOffloadBridge.swift}
//
// The frameworks behind DeviceTools.swift, iPhone only. Field names, the
// characteristic maps and AlarmKit's presentation follow upstream.
// [Daypost] Async/await instead of semaphores; NFC reads and writes NDEF only
// (upstream's raw APDU, FeliCa and payment-card commands are not ported);
// alarm labels are kept in UserDefaults instead of a SQLite table.
#if os(iOS)
import Foundation
import CoreLocation

#if canImport(WeatherKit)
import WeatherKit
#endif
#if canImport(HomeKit)
import HomeKit
#endif
#if canImport(CoreNFC)
import CoreNFC
#endif
#if canImport(AlarmKit)
import AlarmKit
import SwiftUI
#endif

// MARK: - WeatherKit

public final class WeatherKitSource: WeatherSource, @unchecked Sendable {
    public init() {}

    public func locate(_ place: String) async throws -> (latitude: Double, longitude: Double, name: String)? {
        let marks = try await CLGeocoder().geocodeAddressString(place)
        guard let mark = marks.first, let location = mark.location else { return nil }
        let name = [mark.name, mark.locality, mark.country].compactMap { $0 }.reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }.joined(separator: ", ")
        return (location.coordinate.latitude, location.coordinate.longitude, name)
    }

    public func weather(latitude: Double, longitude: Double, kind: String, count: Int?) async throws -> DeviceDocument {
        #if canImport(WeatherKit)
        let location = CLLocation(latitude: latitude, longitude: longitude)
        let service = WeatherService.shared
        let hour = DateFormatter()
        hour.dateFormat = "HH:mm"
        let iso = ISO8601DateFormatter()
        switch kind {
        case "hourly":
            let forecast = try await service.weather(for: location, including: .hourly)
            let rows: [[String: Any]] = forecast.forecast.prefix(min(max(count ?? 48, 1), 48)).map { item in
                var entry: [String: Any] = [
                    "hour": hour.string(from: item.date), "date": iso.string(from: item.date),
                    "condition": item.condition.description,
                    "temp_c": item.temperature.converted(to: .celsius).value,
                    "apparent_temp_c": item.apparentTemperature.converted(to: .celsius).value,
                    "humidity": item.humidity, "precip_chance": item.precipitationChance,
                    "precip_amount_mm": item.precipitationAmount.converted(to: .millimeters).value,
                    "wind_speed_kmh": item.wind.speed.converted(to: .kilometersPerHour).value,
                    "wind_direction": item.wind.compassDirection.description,
                    "uv_index": item.uvIndex.value, "cloud_cover": item.cloudCover, "is_daylight": item.isDaylight,
                ]
                if let gust = item.wind.gust { entry["wind_gust_kmh"] = gust.converted(to: .kilometersPerHour).value }
                return entry
            }
            return DeviceDocument(["hourly": rows])
        case "daily":
            let forecast = try await service.weather(for: location, including: .daily)
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            let rows: [[String: Any]] = forecast.forecast.prefix(min(max(count ?? 10, 1), 10)).map { item in
                var entry: [String: Any] = [
                    "date": day.string(from: item.date), "condition": item.condition.description,
                    "high_c": item.highTemperature.converted(to: .celsius).value,
                    "low_c": item.lowTemperature.converted(to: .celsius).value,
                    "precip_chance": item.precipitationChance,
                    "precip_amount_mm": item.precipitationAmount.converted(to: .millimeters).value,
                    "wind_speed_kmh": item.wind.speed.converted(to: .kilometersPerHour).value,
                    "wind_direction": item.wind.compassDirection.description, "uv_index": item.uvIndex.value,
                ]
                if let gust = item.wind.gust { entry["wind_gust_kmh"] = gust.converted(to: .kilometersPerHour).value }
                if let sunrise = item.sun.sunrise { entry["sunrise"] = hour.string(from: sunrise) }
                if let sunset = item.sun.sunset { entry["sunset"] = hour.string(from: sunset) }
                return entry
            }
            return DeviceDocument(["daily": rows])
        case "minute":
            guard let forecast = try await service.weather(for: location, including: .minute) else {
                return DeviceDocument(["available": false, "minutes": [[String: Any]](), "reason": "WeatherKit has no minute-by-minute precipitation for this location right now. Minute data covers only some regions (not mainland China), and is also omitted when no precipitation is expected. Use `hourly` for precipitation chance by hour."])
            }
            let rows: [[String: Any]] = forecast.forecast.map {
                ["date": iso.string(from: $0.date), "minute": hour.string(from: $0.date),
                 "precip_chance": $0.precipitationChance,
                 // Upstream: rainfall rate is a UnitSpeed; m/s × 1000 mm/m × 3600 s/h.
                 "precip_intensity_mmh": $0.precipitationIntensity.converted(to: .metersPerSecond).value * 3_600_000]
            }
            return DeviceDocument(["available": true, "summary": forecast.summary.description, "minutes": rows])
        case "alerts":
            let alerts = try await service.weather(for: location, including: .alerts) ?? []
            let rows: [[String: Any]] = alerts.map {
                ["summary": $0.summary, "severity": $0.severity.description, "source": $0.source,
                 "region": $0.region ?? "", "details_url": $0.detailsURL.absoluteString]
            }
            return DeviceDocument(["count": rows.count, "alerts": rows])
        default:
            let current = try await service.weather(for: location, including: .current)
            var entry: [String: Any] = [
                "condition": current.condition.description,
                "temperature_c": current.temperature.converted(to: .celsius).value,
                "apparent_temperature_c": current.apparentTemperature.converted(to: .celsius).value,
                "humidity": current.humidity,
                "wind_speed_kmh": current.wind.speed.converted(to: .kilometersPerHour).value,
                "wind_direction": current.wind.compassDirection.description,
                "pressure_hpa": current.pressure.converted(to: .hectopascals).value,
                "pressure_trend": current.pressureTrend.description,
                "uv_index": current.uvIndex.value,
                "visibility_km": current.visibility.converted(to: .kilometers).value,
                "dew_point_c": current.dewPoint.converted(to: .celsius).value,
                "cloud_cover": current.cloudCover, "is_daylight": current.isDaylight,
                "location": ["latitude": latitude, "longitude": longitude],
            ]
            if let gust = current.wind.gust { entry["wind_gust_kmh"] = gust.converted(to: .kilometersPerHour).value }
            return DeviceDocument(["current": entry])
        }
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}

// MARK: - HomeKit

#if canImport(HomeKit)
@MainActor
private final class HomeManagerBox: NSObject, HMHomeManagerDelegate {
    static let shared = HomeManagerBox()
    private var manager: HMHomeManager?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var ready = false

    /// Upstream's `get_home_manager_sync`: one manager, waited on until it has loaded homes (10 s at most).
    func homes() async -> HMHomeManager {
        if manager == nil {
            let manager = HMHomeManager()
            manager.delegate = self
            self.manager = manager
        }
        if !ready {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(10))
                    self.finish()
                }
            }
        }
        return manager!
    }

    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in self.finish() }
    }

    private func finish() {
        ready = true
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }
}

public final class HomeKitController: HomeController, @unchecked Sendable {
    public init() {}

    // Lock characteristic types removed from the HomeKit SDK in iOS 26 (upstream's HAP UUIDs).
    private static let lockCurrent = "00000021-0000-1000-8000-0026BB765291"
    private static let lockTarget = "00000019-0000-1000-8000-0026BB765291"

    private static let names: [String: String] = [
        HMCharacteristicTypePowerState: "power", HMCharacteristicTypeBrightness: "brightness",
        HMCharacteristicTypeHue: "hue", HMCharacteristicTypeSaturation: "saturation",
        HMCharacteristicTypeCurrentTemperature: "current_temperature",
        HMCharacteristicTypeTargetTemperature: "target_temperature",
        HMCharacteristicTypeCurrentRelativeHumidity: "humidity",
        lockCurrent: "lock_state", lockTarget: "lock_target",
        HMCharacteristicTypeObstructionDetected: "obstruction",
        HMCharacteristicTypeCurrentDoorState: "door_state", HMCharacteristicTypeTargetDoorState: "door_target",
        HMCharacteristicTypeMotionDetected: "motion", HMCharacteristicTypeBatteryLevel: "battery_level",
    ]

    private static let types: [String: String] = [
        "power": HMCharacteristicTypePowerState, "brightness": HMCharacteristicTypeBrightness,
        "hue": HMCharacteristicTypeHue, "saturation": HMCharacteristicTypeSaturation,
        "target_temperature": HMCharacteristicTypeTargetTemperature,
        "lock_target": lockTarget, "door_target": HMCharacteristicTypeTargetDoorState,
    ]

    private static func category(_ accessory: HMAccessory) -> String {
        for service in accessory.services {
            switch service.serviceType {
            case HMServiceTypeLightbulb: return "light"
            case HMServiceTypeFan: return "fan"
            case HMServiceTypeThermostat: return "thermostat"
            case HMServiceTypeLockMechanism: return "lock"
            case HMServiceTypeGarageDoorOpener, HMServiceTypeDoor: return "door"
            case HMServiceTypeWindow, HMServiceTypeWindowCovering: return "blind"
            case HMServiceTypeMotionSensor, HMServiceTypeTemperatureSensor, HMServiceTypeHumiditySensor,
                 HMServiceTypeContactSensor, HMServiceTypeSmokeSensor, HMServiceTypeCarbonMonoxideSensor,
                 HMServiceTypeCarbonDioxideSensor, HMServiceTypeLightSensor, HMServiceTypeOccupancySensor,
                 HMServiceTypeLeakSensor: return "sensor"
            case HMServiceTypeSwitch: return "switch"
            case HMServiceTypeOutlet: return "outlet"
            case HMServiceTypeSpeaker: return "speaker"
            case HMServiceTypeValve, HMServiceTypeIrrigationSystem: return "sprinkler"
            case HMServiceTypeCameraControl, HMServiceTypeCameraRTPStreamManagement: return "camera"
            default: continue
            }
        }
        return "other"
    }

    private static func safe(_ value: Any?) -> Any {
        switch value {
        case nil: return NSNull()
        case let value as String: return value
        case let value as NSNumber: return value
        case let value as Data: return value.base64EncodedString()
        case let value?: return "\(value)"
        }
    }

    @MainActor private func find(_ name: String, in manager: HMHomeManager) -> HMAccessory? {
        let all = manager.homes.flatMap(\.accessories)
        return all.first { $0.name.lowercased() == name.lowercased() } ?? all.first { $0.name.localizedCaseInsensitiveContains(name) }
    }

    public func requestAccess() async -> Bool {
        let manager = await HomeManagerBox.shared.homes()
        return await MainActor.run { manager.authorizationStatus.contains(.authorized) }
    }

    public func accessories() async throws -> [HomeAccessory] {
        let manager = await HomeManagerBox.shared.homes()
        return await MainActor.run {
            manager.homes.flatMap(\.accessories).map {
                HomeAccessory(name: $0.name, room: $0.room?.name ?? "Default Room", category: Self.category($0), reachable: $0.isReachable)
            }
        }
    }

    public func details(_ name: String) async throws -> DeviceDocument? {
        let manager = await HomeManagerBox.shared.homes()
        guard let accessory = await MainActor.run(body: { find(name, in: manager) }) else { return nil }
        // Upstream's read_all_characteristics: refresh every readable value first.
        let readable = await MainActor.run {
            accessory.services.flatMap(\.characteristics).filter { $0.properties.contains(HMCharacteristicPropertyReadable) }
        }
        await withTaskGroup(of: Void.self) { group in
            for characteristic in readable {
                group.addTask { try? await characteristic.readValue() }
            }
        }
        return await MainActor.run {
            var services: [[String: Any]] = []
            for service in accessory.services where service.serviceType != HMServiceTypeAccessoryInformation {
                services.append([
                    "name": service.name, "type": service.serviceType,
                    "characteristics": service.characteristics.map { characteristic -> [String: Any] in
                        var entry: [String: Any] = [
                            "type": Self.names[characteristic.characteristicType] ?? characteristic.characteristicType,
                            "value": Self.safe(characteristic.value),
                            "properties": [characteristic.properties.contains(HMCharacteristicPropertyReadable) ? "readable" : nil,
                                           characteristic.properties.contains(HMCharacteristicPropertyWritable) ? "writable" : nil].compactMap { $0 },
                        ]
                        if let metadata = characteristic.metadata {
                            var meta: [String: Any] = [:]
                            if let value = metadata.minimumValue { meta["min"] = value }
                            if let value = metadata.maximumValue { meta["max"] = value }
                            if let value = metadata.stepValue { meta["step"] = value }
                            if let value = metadata.units { meta["units"] = value }
                            if !meta.isEmpty { entry["metadata"] = meta }
                        }
                        return entry
                    },
                ])
            }
            return DeviceDocument([
                "name": accessory.name, "room": accessory.room?.name ?? "Default Room", "category": Self.category(accessory),
                "reachable": accessory.isReachable, "blocked": accessory.isBlocked,
                "model": accessory.model ?? NSNull(), "manufacturer": accessory.manufacturer ?? NSNull(),
                "firmware_version": accessory.firmwareVersion ?? NSNull(), "services": services,
            ])
        }
    }

    public func set(_ name: String, characteristic: String, value: String) async throws -> DeviceDocument {
        let manager = await HomeManagerBox.shared.homes()
        guard let type = Self.types[characteristic] else { throw HomeError("Unknown characteristic \(characteristic).") }
        let found: (HMAccessory, HMCharacteristic)? = await MainActor.run {
            guard let accessory = find(name, in: manager) else { return nil }
            let target = accessory.services.flatMap(\.characteristics).first {
                $0.characteristicType == type && $0.properties.contains(HMCharacteristicPropertyWritable)
            }
            return target.map { (accessory, $0) }
        }
        guard let (accessory, target) = found else {
            throw HomeError("\"\(name)\" has no writable \(characteristic). Use home_accessory to see what it has.")
        }
        // Upstream's value parsing: booleans for power, numbers otherwise.
        let parsed: Any
        if characteristic == "power" {
            parsed = ["1", "true", "on", "yes"].contains(value.lowercased())
        } else if let number = Double(value) {
            parsed = characteristic == "lock_target" || characteristic == "door_target" ? NSNumber(value: Int(number)) : NSNumber(value: number)
        } else {
            throw HomeError("\(characteristic) needs a number.")
        }
        try await target.writeValue(parsed)
        return await MainActor.run {
            DeviceDocument(["accessory": accessory.name, "characteristic": characteristic, "value": Self.safe(parsed), "status": "ok"])
        }
    }

    public func scenes() async throws -> [(name: String, home: String)] {
        let manager = await HomeManagerBox.shared.homes()
        return await MainActor.run { manager.homes.flatMap { home in home.actionSets.map { ($0.name, home.name) } } }
    }

    public func trigger(_ scene: String) async throws -> DeviceDocument {
        let manager = await HomeManagerBox.shared.homes()
        let found: (HMHome, HMActionSet)? = await MainActor.run {
            for home in manager.homes {
                if let set = home.actionSets.first(where: { $0.name.lowercased() == scene.lowercased() })
                    ?? home.actionSets.first(where: { $0.name.localizedCaseInsensitiveContains(scene) }) {
                    return (home, set)
                }
            }
            return nil
        }
        guard let (home, set) = found else { throw HomeError("No scene called \"\(scene)\".") }
        try await home.executeActionSet(set)
        return await MainActor.run { DeviceDocument(["scene": set.name, "home": home.name, "status": "ok"]) }
    }
}

struct HomeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
#endif

// MARK: - Core NFC

#if canImport(CoreNFC)
public final class CoreNFCReader: NSObject, NFCReader, @unchecked Sendable {
    public override init() { super.init() }

    public var isAvailable: Bool { NFCNDEFReaderSession.readingAvailable }

    public func scan(prompt: String) async throws -> [NFCRecord] {
        let messages = try await NDEFSession.run(prompt: prompt, write: nil)
        return messages.flatMap(\.records).map(Self.record)
    }

    public func write(_ records: [NFCRecord], prompt: String) async throws {
        let payloads = records.compactMap { record -> NFCNDEFPayload? in
            if record.kind == "uri" { return URL(string: record.value).flatMap { NFCNDEFPayload.wellKnownTypeURIPayload(url: $0) } }
            return NFCNDEFPayload.wellKnownTypeTextPayload(string: record.value, locale: Locale.current)
        }
        _ = try await NDEFSession.run(prompt: prompt, write: NFCNDEFMessage(records: payloads))
    }

    static func record(_ payload: NFCNDEFPayload) -> NFCRecord {
        let type = String(data: payload.type, encoding: .utf8) ?? ""
        if let url = payload.wellKnownTypeURIPayload() { return NFCRecord(kind: "uri", value: url.absoluteString, typeName: type) }
        let (text, _) = payload.wellKnownTypeTextPayload()
        if let text { return NFCRecord(kind: "text", value: text, typeName: type) }
        let body = String(data: payload.payload, encoding: .utf8) ?? payload.payload.map { String(format: "%02x", $0) }.joined()
        return NFCRecord(kind: "other", value: body, typeName: type)
    }
}

/// One NDEF session: reads the first tag, or writes `write` to it.
private final class NDEFSession: NSObject, NFCNDEFReaderSessionDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<[NFCNDEFMessage], Error>?
    private let message: NFCNDEFMessage?
    private var session: NFCNDEFReaderSession?
    private static var live: Set<NDEFSession> = []
    private static let lock = NSLock()

    private init(write message: NFCNDEFMessage?) { self.message = message }

    static func run(prompt: String, write message: NFCNDEFMessage?) async throws -> [NFCNDEFMessage] {
        let owner = NDEFSession(write: message)
        lock.withLock { _ = live.insert(owner) }
        defer { lock.withLock { _ = live.remove(owner) } }
        return try await withCheckedThrowingContinuation { continuation in
            owner.continuation = continuation
            let session = NFCNDEFReaderSession(delegate: owner, queue: nil, invalidateAfterFirstRead: false)
            session.alertMessage = prompt
            owner.session = session
            session.begin()
        }
    }

    private func finish(_ result: Result<[NFCNDEFMessage], Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    func readerSession(_ session: NFCNDEFReaderSession, didInvalidateWithError error: Error) {
        if let error = error as? NFCReaderError, error.code == .readerSessionInvalidationErrorFirstNDEFTagRead { return }
        finish(.failure(error))
    }

    func readerSession(_ session: NFCNDEFReaderSession, didDetectNDEFs messages: [NFCNDEFMessage]) {}

    func readerSession(_ session: NFCNDEFReaderSession, didDetect tags: [NFCNDEFTag]) {
        guard let tag = tags.first else { return }
        session.connect(to: tag) { [self] error in
            if let error { session.invalidate(errorMessage: "Could not connect to the tag."); finish(.failure(error)); return }
            tag.queryNDEFStatus { [self] status, _, error in
                if let error { session.invalidate(errorMessage: "Could not read the tag."); finish(.failure(error)); return }
                if let message {
                    guard status == .readWrite else {
                        session.invalidate(errorMessage: "This tag cannot be written.")
                        finish(.failure(NFCReaderError(.ndefReaderSessionErrorTagNotWritable)))
                        return
                    }
                    tag.writeNDEF(message) { [self] error in
                        if let error { session.invalidate(errorMessage: "Writing failed."); finish(.failure(error)); return }
                        session.alertMessage = "Written."
                        session.invalidate()
                        finish(.success([]))
                    }
                } else {
                    tag.readNDEF { [self] read, error in
                        if let error = error as? NFCReaderError, error.code == .ndefReaderSessionErrorZeroLengthMessage {
                            session.alertMessage = "The tag is empty."
                            session.invalidate()
                            finish(.success([]))
                            return
                        }
                        if let error { session.invalidate(errorMessage: "Could not read the tag."); finish(.failure(error)); return }
                        session.alertMessage = "Read."
                        session.invalidate()
                        finish(.success(read.map { [$0] } ?? []))
                    }
                }
            }
        }
    }
}
#endif

// MARK: - AlarmKit

public final class AlarmKitScheduler: AlarmScheduler, @unchecked Sendable {
    private let defaults: UserDefaults
    private static let labelsKey = "assistant.alarmLabels"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// AlarmKit does not hand the title back, so labels are kept by id (upstream's AlarmLabelStore).
    private var labels: [String: String] {
        get { defaults.dictionary(forKey: Self.labelsKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.labelsKey) }
    }

    public func requestAccess() async -> Bool {
        #if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { return false }
        switch AlarmManager.shared.authorizationState {
        case .authorized: return true
        case .denied: return false
        default: return (try? await AlarmManager.shared.requestAuthorization()) == .authorized
        }
        #else
        return false
        #endif
    }

    public func setAlarm(at date: Date, label: String, repeats: String) async throws -> String {
        #if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { throw CocoaError(.featureUnsupported) }
        let alert = AlarmPresentation.Alert(
            title: LocalizedStringResource(stringLiteral: label),
            stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.circle")
        )
        let attributes = AlarmAttributes<DaypostAlarmMetadata>(presentation: AlarmPresentation(alert: alert), tintColor: .blue)
        let schedule: Alarm.Schedule
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        let time = Alarm.Schedule.Relative.Time(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
        switch repeats {
        case "daily":
            schedule = .relative(.init(time: time, repeats: .weekly([.sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday])))
        case "weekdays":
            schedule = .relative(.init(time: time, repeats: .weekly([.monday, .tuesday, .wednesday, .thursday, .friday])))
        default:
            schedule = .fixed(date)
        }
        let alarm = try await AlarmManager.shared.schedule(id: UUID(), configuration: .init(schedule: schedule, attributes: attributes))
        labels[alarm.id.uuidString] = label
        return alarm.id.uuidString
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    public func startTimer(seconds: Int, label: String) async throws -> String {
        #if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { throw CocoaError(.featureUnsupported) }
        let alert = AlarmPresentation.Alert(
            title: LocalizedStringResource(stringLiteral: label),
            stopButton: AlarmButton(text: "Done", textColor: .green, systemImageName: "checkmark")
        )
        let attributes = AlarmAttributes<DaypostAlarmMetadata>(presentation: AlarmPresentation(alert: alert), tintColor: .orange)
        let configuration = AlarmManager.AlarmConfiguration(
            countdownDuration: Alarm.CountdownDuration(preAlert: TimeInterval(seconds), postAlert: nil),
            attributes: attributes
        )
        let alarm = try await AlarmManager.shared.schedule(id: UUID(), configuration: configuration)
        labels[alarm.id.uuidString] = label
        return alarm.id.uuidString
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    public func alarms() async throws -> [AlarmInfo] {
        #if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { return [] }
        let alarms = try AlarmManager.shared.alarms
        var labels = labels
        labels = labels.filter { id, _ in alarms.contains { $0.id.uuidString == id } }
        self.labels = labels
        let names: [(Locale.Weekday, String)] = [(.sunday, "Sun"), (.monday, "Mon"), (.tuesday, "Tue"), (.wednesday, "Wed"),
                                                 (.thursday, "Thu"), (.friday, "Fri"), (.saturday, "Sat")]
        return alarms.map { alarm in
            var info = AlarmInfo(id: alarm.id.uuidString, label: labels[alarm.id.uuidString] ?? "", state: {
                switch alarm.state {
                case .countdown: "countdown"
                case .alerting: "alerting"
                case .scheduled: "scheduled"
                case .paused: "paused"
                @unknown default: "\(alarm.state)"
                }
            }())
            if let preAlert = alarm.countdownDuration?.preAlert { info.countdownSeconds = Int(preAlert) }
            switch alarm.schedule {
            case .fixed(let date)?: info.fireDate = date
            case .relative(let relative)?:
                info.time = String(format: "%02d:%02d", relative.time.hour, relative.time.minute)
                if case .weekly(let days) = relative.repeats {
                    info.repeatDays = names.filter { days.contains($0.0) }.map(\.1)
                }
            default: break
            }
            return info
        }
        #else
        return []
        #endif
    }

    public func cancel(_ id: String) async throws {
        #if canImport(AlarmKit)
        guard #available(iOS 26.0, *), let uuid = UUID(uuidString: id) else { throw CocoaError(.featureUnsupported) }
        try AlarmManager.shared.cancel(id: uuid)
        labels[id] = nil
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}

#if canImport(AlarmKit)
@available(iOS 26.0, *)
nonisolated struct DaypostAlarmMetadata: AlarmMetadata {}
#endif
#endif
