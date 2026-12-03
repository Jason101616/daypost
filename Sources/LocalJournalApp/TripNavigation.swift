import LocalJournalCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Turn-by-turn belongs to a maps app; this hands a destination to one.
enum TripNavigationApp: String, CaseIterable, Identifiable {
    case apple, google, amap, baidu

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: "Apple Maps"
        case .google: "Google Maps"
        case .amap: "Amap"
        case .baidu: "Baidu Maps"
        }
    }

    private var scheme: String? {
        switch self {
        case .apple: nil
        case .google: "comgooglemaps"
        case .amap: "iosamap"
        case .baidu: "baidumap"
        }
    }

    /// Apple Maps, plus whichever others this device has.
    @MainActor static var installed: [TripNavigationApp] {
        #if os(iOS)
        allCases.filter { app in
            app.scheme.flatMap { URL(string: "\($0)://") }.map(UIApplication.shared.canOpenURL) ?? true
        }
        #else
        [.apple]
        #endif
    }

    func url(to coordinate: FootprintCoordinate, name: String, mode: TripLegMode?) -> URL? {
        let point = String(format: "%.6f,%.6f", coordinate.latitude, coordinate.longitude)
        var components = URLComponents()
        switch self {
        case .apple:
            components.scheme = "https"
            components.host = "maps.apple.com"
            components.path = "/"
            let flag: String? = switch mode {
            case .walk, .bike: "w"
            case .drive, .ride: "d"
            case .transit: "r"
            case .flight, .train, .ship, .none: nil
            }
            components.queryItems = [URLQueryItem(name: "daddr", value: point)]
                + (flag.map { [URLQueryItem(name: "dirflg", value: $0)] } ?? [])
        case .google:
            components.scheme = "comgooglemaps"
            components.host = ""
            let way = switch mode {
            case .walk: "walking"
            case .bike: "bicycling"
            case .transit, .train, .ship: "transit"
            case .drive, .ride, .flight, .none: "driving"
            }
            components.queryItems = [
                URLQueryItem(name: "daddr", value: point), URLQueryItem(name: "directionsmode", value: way),
            ]
        case .amap:
            components.scheme = "iosamap"
            components.host = "path"
            let way = switch mode {
            case .transit, .train, .ship: "1"
            case .walk: "2"
            case .bike: "3"
            case .drive, .ride, .flight, .none: "0"
            }
            components.queryItems = [
                URLQueryItem(name: "sourceApplication", value: "Daypost"),
                URLQueryItem(name: "dlat", value: String(format: "%.6f", coordinate.latitude)),
                URLQueryItem(name: "dlon", value: String(format: "%.6f", coordinate.longitude)),
                URLQueryItem(name: "dname", value: name),
                // Apple's places in mainland China already carry its offset.
                URLQueryItem(name: "dev", value: "0"),
                URLQueryItem(name: "t", value: way),
            ]
        case .baidu:
            components.scheme = "baidumap"
            components.host = "map"
            components.path = "/direction"
            let way = switch mode {
            case .transit, .train, .ship: "transit"
            case .walk: "walking"
            case .bike: "riding"
            case .drive, .ride, .flight, .none: "driving"
            }
            components.queryItems = [
                URLQueryItem(name: "destination", value: "latlng:\(point)|name:\(name)"),
                URLQueryItem(name: "mode", value: way),
                URLQueryItem(name: "coord_type", value: "gcj02"),
                URLQueryItem(name: "src", value: "ios.daypost.daypost"),
            ]
        }
        return components.url
    }
}

struct TripDestination: Identifiable {
    var id = UUID()
    var name: String
    var coordinate: FootprintCoordinate
    var mode: TripLegMode?
}

extension View {
    /// Asks which maps app should take over.
    func tripDirections(_ destination: Binding<TripDestination?>) -> some View {
        modifier(TripDirectionsDialog(destination: destination))
    }
}

private struct TripDirectionsDialog: ViewModifier {
    @Binding var destination: TripDestination?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Directions to \(destination?.name ?? "")",
            isPresented: Binding(get: { destination != nil }, set: { if !$0 { destination = nil } }),
            titleVisibility: .visible,
            presenting: destination
        ) { target in
            ForEach(TripNavigationApp.installed) { app in
                Button(app.title) {
                    if let url = app.url(to: target.coordinate, name: target.name, mode: target.mode) {
                        openURL(url)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
