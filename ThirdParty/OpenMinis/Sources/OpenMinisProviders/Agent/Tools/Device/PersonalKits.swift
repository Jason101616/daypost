// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/{Location,Maps,Clipboard,Media,
// Notification}Offload.m
//
// The frameworks behind PersonalTools.swift, iPhone only, following
// upstream's handlers. [Daypost] async/await instead of semaphores; the
// clipboard image is sent to the model as a small JPEG rather than saved to
// a path; notifications are limited to the Assistant's own.
#if os(iOS)
import Foundation
import CoreLocation
import MapKit
import UIKit
import MediaPlayer
import AVFoundation
import UserNotifications

// MARK: - Location

public final class CoreLocationProvider: NSObject, LocationProvider, CLLocationManagerDelegate, @unchecked Sendable {
    private var manager: CLLocationManager?
    private var waiting: CheckedContinuation<CLLocation, Error>?
    private var authorizing: CheckedContinuation<Void, Never>?

    public override init() { super.init() }

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    public func current(accuracy: String) async throws -> LocationFix {
        let location = try await request(accuracy: accuracy)
        return LocationFix(
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
            accuracy: location.horizontalAccuracy, altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
            speed: location.speed, course: location.course, floor: location.floor?.level, timestamp: location.timestamp
        )
    }

    @MainActor private func request(accuracy: String) async throws -> CLLocation {
        let manager = CLLocationManager()
        manager.delegate = self
        self.manager = manager
        manager.desiredAccuracy = accuracy == "km" ? kCLLocationAccuracyKilometer : accuracy == "near" ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyBest
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                authorizing = continuation
                manager.requestWhenInUseAuthorization()
            }
        }
        guard [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus) else {
            throw Failure(errorDescription: "Location access denied. The user can allow it in Settings › Privacy & Security › Location Services › Daypost.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            manager.requestLocation()
            // Upstream waits 15 s for a fix.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(15))
                self.fail(Failure(errorDescription: "Location request timed out."))
            }
        }
    }

    @MainActor private func fail(_ error: Error) {
        let continuation = waiting
        waiting = nil
        continuation?.resume(throwing: error)
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager.authorizationStatus != .notDetermined else { return }
        let continuation = authorizing
        authorizing = nil
        continuation?.resume()
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: location)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated { fail(error) }
    }

    /// Upstream's `placemark_to_dict`.
    static func address(_ mark: CLPlacemark) -> PlaceAddress {
        var fields: [String: String] = [:]
        fields["name"] = mark.name
        fields["locality"] = mark.locality
        fields["sub_locality"] = mark.subLocality
        fields["administrative_area"] = mark.administrativeArea
        fields["country"] = mark.country
        fields["country_code"] = mark.isoCountryCode
        fields["postal_code"] = mark.postalCode
        fields["street"] = mark.thoroughfare
        fields["street_number"] = mark.subThoroughfare
        return PlaceAddress(fields: fields, latitude: mark.location?.coordinate.latitude, longitude: mark.location?.coordinate.longitude)
    }

    public func reverse(latitude: Double, longitude: Double) async throws -> [PlaceAddress] {
        try await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: latitude, longitude: longitude)).map(Self.address)
    }

    public func forward(_ address: String) async throws -> [PlaceAddress] {
        try await CLGeocoder().geocodeAddressString(address).map(Self.address)
    }
}

// MARK: - Maps

public final class MapKitService: MapsService, @unchecked Sendable {
    public init() {}

    public func search(_ query: String, latitude: Double?, longitude: Double?, radius: Double, limit: Int) async throws -> [MapPlace] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        var center: CLLocation?
        if let latitude, let longitude {
            let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            request.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: radius * 2, longitudinalMeters: radius * 2)
            center = CLLocation(latitude: latitude, longitude: longitude)
        }
        let response = try await MKLocalSearch(request: request).start()
        return response.mapItems.prefix(limit).map { item in
            let mark = item.placemark
            let address = [mark.subThoroughfare, mark.thoroughfare, mark.locality, mark.administrativeArea, mark.postalCode, mark.country]
                .compactMap { $0 }.joined(separator: ", ")
            let location = CLLocation(latitude: mark.coordinate.latitude, longitude: mark.coordinate.longitude)
            return MapPlace(name: item.name ?? "", address: address, latitude: mark.coordinate.latitude, longitude: mark.coordinate.longitude,
                            phone: item.phoneNumber, url: item.url?.absoluteString, category: item.pointOfInterestCategory?.rawValue,
                            distance: center.map { Int(location.distance(from: $0).rounded()) })
        }
    }

    private func item(_ text: String) async throws -> MKMapItem {
        if let (lat, lon) = MapsTools.coordinate(text) {
            return MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        }
        guard let mark = try await CLGeocoder().geocodeAddressString(text).first, let location = mark.location else {
            throw CoreLocationProvider.Failure(errorDescription: "No place called \"\(text)\" was found.")
        }
        return MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
    }

    public func route(from: String, to: String, mode: String, steps: Bool) async throws -> MapRoute {
        let request = MKDirections.Request()
        request.source = try await item(from)
        request.destination = try await item(to)
        request.transportType = mode == "walking" ? .walking : mode == "transit" ? .transit : .automobile
        let directions = MKDirections(request: request)
        // Transit gives travel times only (MapKit has no transit steps); upstream's eta is the same call.
        if !steps || mode == "transit" {
            let eta = try await directions.calculateETA()
            return MapRoute(distanceMeters: eta.distance, minutes: eta.expectedTravelTime / 60, arrival: eta.expectedArrivalDate)
        }
        guard let route = try await directions.calculate().routes.first else {
            throw CoreLocationProvider.Failure(errorDescription: "No route found.")
        }
        return MapRoute(distanceMeters: route.distance, minutes: route.expectedTravelTime / 60,
                        arrival: Date().addingTimeInterval(route.expectedTravelTime),
                        steps: route.steps.map { ($0.instructions, $0.distance) }, points: route.polyline.pointCount)
    }
}

// MARK: - Clipboard

public final class SystemClipboard: ClipboardAccess, @unchecked Sendable {
    public init() {}

    public func status() async -> ClipboardContents {
        await MainActor.run {
            let board = UIPasteboard.general
            // has* never shows the paste prompt; markers stand in for the values.
            return ClipboardContents(text: board.hasStrings ? "" : nil, url: board.hasURLs ? "" : nil,
                                     image: board.hasImages ? Data() : nil, types: board.types,
                                     itemCount: board.numberOfItems, changeCount: board.changeCount)
        }
    }

    public func read() async -> ClipboardContents {
        await MainActor.run {
            let board = UIPasteboard.general
            var image: Data?
            if board.hasImages, let picture = board.image {
                // [Daypost] Sent to the model like a photo: longest side 1024 px, JPEG.
                let scale = min(1, 1024 / max(picture.size.width, picture.size.height, 1))
                let size = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
                image = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.8) { _ in
                    picture.draw(in: CGRect(origin: .zero, size: size))
                }
            }
            return ClipboardContents(text: board.hasStrings ? board.string : nil, url: board.hasURLs ? board.url?.absoluteString : nil,
                                     image: image, types: board.types, itemCount: board.numberOfItems, changeCount: board.changeCount)
        }
    }

    public func write(_ text: String) async { await MainActor.run { UIPasteboard.general.string = text } }

    public func clear() async { await MainActor.run { UIPasteboard.general.items = [] } }
}

// MARK: - Media

public final class SystemMediaPlayer: MediaPlayer, @unchecked Sendable {
    public init() {}

    static func item(_ item: MPMediaItem) -> MediaItem {
        MediaItem(title: item.title ?? "", artist: item.artist ?? "", album: item.albumTitle ?? "", genre: item.genre,
                  duration: item.playbackDuration, trackNumber: item.albumTrackNumber, playCount: item.playCount)
    }

    public func nowPlaying() async -> (item: MediaItem?, state: String, time: Double) {
        await MainActor.run {
            let player = MPMusicPlayerController.systemMusicPlayer
            let state = switch player.playbackState {
            case .playing: "playing"
            case .paused: "paused"
            case .stopped: "stopped"
            case .interrupted: "interrupted"
            case .seekingForward, .seekingBackward: "seeking"
            @unknown default: "unknown"
            }
            return (player.nowPlayingItem.map(Self.item), state, player.currentPlaybackTime)
        }
    }

    public func volume() async -> Double { Double(AVAudioSession.sharedInstance().outputVolume) }

    public func control(_ command: String) async {
        await MainActor.run {
            let player = MPMusicPlayerController.systemMusicPlayer
            switch command {
            case "play": player.play()
            case "pause": player.pause()
            case "toggle": player.playbackState == .playing ? player.pause() : player.play()
            case "next": player.skipToNextItem()
            case "prev": player.skipToPreviousItem()
            default: break
            }
        }
    }

    public func requestLibraryAccess() async -> Bool {
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: return true
        case .notDetermined: return await MPMediaLibrary.requestAuthorization() == .authorized
        default: return false
        }
    }

    private func query(_ text: String, type: String) -> MPMediaQuery {
        switch type {
        case "album":
            let query = MPMediaQuery.albums()
            query.addFilterPredicate(MPMediaPropertyPredicate(value: text, forProperty: MPMediaItemPropertyAlbumTitle, comparisonType: .contains))
            return query
        case "artist":
            let query = MPMediaQuery.artists()
            query.addFilterPredicate(MPMediaPropertyPredicate(value: text, forProperty: MPMediaItemPropertyArtist, comparisonType: .contains))
            return query
        case "playlist":
            let query = MPMediaQuery.playlists()
            query.addFilterPredicate(MPMediaPropertyPredicate(value: text, forProperty: MPMediaPlaylistPropertyName, comparisonType: .contains))
            return query
        default:
            let query = MPMediaQuery.songs()
            query.addFilterPredicate(MPMediaPropertyPredicate(value: text, forProperty: MPMediaItemPropertyTitle, comparisonType: .contains))
            return query
        }
    }

    public func search(_ text: String, type: String, limit: Int) async -> (items: [MediaItem], total: Int) {
        let items = query(text, type: type).items ?? []
        return (items.prefix(limit).map(Self.item), items.count)
    }

    public func playSearch(_ text: String, type: String) async -> MediaItem? {
        let query = query(text, type: type)
        guard let first = query.items?.first else { return nil }
        await MainActor.run {
            let player = MPMusicPlayerController.systemMusicPlayer
            player.setQueue(with: query)
            player.play()
        }
        return Self.item(first)
    }
}

// MARK: - Notifications

public final class UserNotificationsNotifier: LocalNotifier, @unchecked Sendable {
    public init() {}

    private var center: UNUserNotificationCenter { .current() }

    public func requestAccess() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default: return false
        }
    }

    public func settings() async -> [String: String] {
        let settings = await center.notificationSettings()
        func name(_ setting: UNNotificationSetting) -> String {
            switch setting {
            case .enabled: "enabled"
            case .disabled: "disabled"
            case .notSupported: "not_supported"
            @unknown default: "unknown"
            }
        }
        let status = switch settings.authorizationStatus {
        case .authorized: "authorized"
        case .denied: "denied"
        case .notDetermined: "not_determined"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown"
        }
        return ["authorization_status": status, "alert_enabled": name(settings.alertSetting), "sound_enabled": name(settings.soundSetting),
                "badge_enabled": name(settings.badgeSetting), "lock_screen_enabled": name(settings.lockScreenSetting),
                "notification_center_enabled": name(settings.notificationCenterSetting),
                "critical_alert_enabled": name(settings.criticalAlertSetting)]
    }

    static func note(_ request: UNNotificationRequest) -> LocalNote {
        var note = LocalNote(id: request.identifier, title: request.content.title, body: request.content.body)
        switch request.trigger {
        case let trigger as UNTimeIntervalNotificationTrigger:
            note.interval = trigger.timeInterval
            note.repeats = trigger.repeats
            note.nextDate = trigger.nextTriggerDate()
        case let trigger as UNCalendarNotificationTrigger:
            note.repeats = trigger.repeats
            note.nextDate = trigger.nextTriggerDate()
        default: break
        }
        return note
    }

    public func pending() async -> [LocalNote] {
        await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(LocalNoteTools.prefix) }.map(Self.note)
    }

    public func delivered() async -> [LocalNote] {
        await center.deliveredNotifications().filter { $0.request.identifier.hasPrefix(LocalNoteTools.prefix) }.map {
            var note = Self.note($0.request)
            note.nextDate = $0.date
            note.interval = nil
            return note
        }
    }

    public func schedule(id: String, title: String, body: String, at: Date?, after: Double?, repeats: Bool) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger: UNNotificationTrigger
        if let at {
            let parts: Set<Calendar.Component> = repeats ? [.hour, .minute] : [.year, .month, .day, .hour, .minute, .second]
            trigger = UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents(parts, from: at), repeats: repeats)
        } else {
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(after ?? 1, 1), repeats: repeats)
        }
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    public func cancel(_ ids: [String]) async {
        let own = ids.filter { $0.hasPrefix(LocalNoteTools.prefix) }
        center.removePendingNotificationRequests(withIdentifiers: own)
    }
}
#endif
