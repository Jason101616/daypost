import LocalJournalCore
import MapKit
import Observation
import QuartzCore
import SwiftUI

/// Runs the playback clock once per screen refresh. `progress` changes every
/// frame, so only the scrubber reads it; the rest of the screen watches
/// `activeID`, which changes a few times a replay.
@MainActor
@Observable
final class FootprintReplayDriver {
    private(set) var isActive = false
    private(set) var isPlaying = false
    private(set) var progress = 1.0
    private(set) var activeID: String?
    private(set) var clock: Date?
    var speed = 1
    @ObservationIgnored private(set) var track: FootprintReplayTrack?
    /// Called each frame while a replay is showing.
    @ObservationIgnored var onFrame: ((FootprintReplayTrack.Sample, TimeInterval) -> Void)?
    /// Frames drawn, and those that took longer than 25 ms.
    @ObservationIgnored private(set) var frames = 0
    @ObservationIgnored private(set) var slowFrames = 0
    @ObservationIgnored private var last: CFTimeInterval?
    @ObservationIgnored private var resting: TimeInterval = 0
    /// Long enough for the camera to ease the rest of the way.
    private static let settleTime: TimeInterval = 1.5
    #if os(iOS)
    @ObservationIgnored private var link: CADisplayLink?
    #else
    @ObservationIgnored private var link: Task<Void, Never>?
    #endif

    func load(_ track: FootprintReplayTrack) {
        self.track = track
        if isActive {
            publish()
            start()
        }
    }

    func toggle() {
        if !isActive || (!isPlaying && progress >= 1) {
            progress = 0
            frames = 0
            slowFrames = 0
        }
        isActive = true
        isPlaying.toggle()
        publish()
        start()
    }

    /// Dragging pauses playback; the camera eases to where the thumb is.
    func scrub(to value: Double) {
        isActive = true
        isPlaying = false
        progress = value
        publish()
        start()
    }

    func stop() {
        isActive = false
        isPlaying = false
        progress = 1
        activeID = nil
        clock = nil
        endClock()
    }

    private func endClock() {
        #if os(iOS)
        link?.invalidate()
        #else
        link?.cancel()
        #endif
        link = nil
        last = nil
    }

    private func start() {
        resting = 0
        guard link == nil else { return }
        last = nil
        #if os(iOS)
        let proxy = DisplayLinkTarget { [weak self] time in self?.tick(time) }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkTarget.fire(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        #else
        link = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                self?.tick(CACurrentMediaTime())
            }
        }
        #endif
    }

    private func tick(_ time: CFTimeInterval) {
        guard let track else { return }
        let step = last.map { time - $0 } ?? 1.0 / 60
        last = time
        if isPlaying {
            frames += 1
            if step > 0.025 { slowFrames += 1 }
            progress = min(1, progress + min(step, 0.1) * Double(speed) / max(track.duration, 1))
            if progress >= 1 { isPlaying = false }
            publish()
        }
        if let sample = track.sample(progress) { onFrame?(sample, min(step, 0.1)) }
        if !isPlaying {
            resting += min(step, 0.1)
            if resting >= Self.settleTime { endClock() }
        }
    }

    private func publish() {
        guard let track, let sample = track.sample(progress) else { return }
        let id = track.segments[sample.segment].id
        if id != activeID { activeID = id }
        // The clock label to the minute, so it does not redraw every frame.
        if clock.map({ abs($0.timeIntervalSince(sample.time)) >= 60 }) ?? true { clock = sample.time }
    }
}

#if os(iOS)
@MainActor
private final class DisplayLinkTarget: NSObject {
    let body: @MainActor (CFTimeInterval) -> Void
    init(_ body: @escaping @MainActor (CFTimeInterval) -> Void) { self.body = body }

    @objc func fire(_ link: CADisplayLink) {
        body(link.targetTimestamp)
    }
}

/// The map while replaying. MapKit is driven directly: the marker moves every
/// frame and the camera closes on it with a damped step, never with stacked
/// animations.
struct FootprintReplayMap: UIViewRepresentable {
    var driver: FootprintReplayDriver
    /// Changes when the track does.
    var trackID: String
    var reduceMotion: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .dark
        map.isUserInteractionEnabled = false
        let style = MKStandardMapConfiguration(emphasisStyle: .muted)
        style.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = style
        map.accessibilityIdentifier = "footprint-replay-map"
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.reduceMotion = reduceMotion
        if coordinator.trackID != trackID {
            coordinator.trackID = trackID
            coordinator.show(driver.track, on: map)
        }
        driver.onFrame = { [weak coordinator, weak map, weak driver] sample, step in
            guard let coordinator, let map, let driver else { return }
            coordinator.frame(sample, step: step, on: map)
            map.accessibilityValue = "\(driver.frames) frames, \(driver.slowFrames) slow"
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var trackID = ""
        var reduceMotion = false
        private var track: FootprintReplayTrack?
        private var played: [Int: MKPolylineRenderer] = [:]
        private var lines: [ObjectIdentifier: (segment: Int, isPlayed: Bool)] = [:]
        private let marker = MKPointAnnotation()
        private var center: FootprintCoordinate?
        private var reach = 900.0
        private var segment = -1
        private var drawnAt = 0.0
        private var sinceDraw = 0.0

        func show(_ track: FootprintReplayTrack?, on map: MKMapView) {
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations)
            self.track = track
            played = [:]
            lines = [:]
            center = nil
            segment = -1
            guard let track else { return }
            for (index, item) in track.segments.enumerated() {
                if item.isMove {
                    var points = item.path.map(\.mapCoordinate)
                    for isPlayed in [false, true] {
                        let line = MKPolyline(coordinates: &points, count: points.count)
                        lines[ObjectIdentifier(line)] = (index, isPlayed)
                        map.addOverlay(line)
                    }
                } else {
                    let pin = MKPointAnnotation()
                    pin.coordinate = item.path[0].mapCoordinate
                    pin.title = "place"
                    map.addAnnotation(pin)
                }
            }
            if let first = track.sample(0) {
                marker.coordinate = first.coordinate.mapCoordinate
                marker.title = "marker"
                map.addAnnotation(marker)
            }
        }

        /// How much ground to show: steady for a whole segment.
        private func distance(for item: FootprintReplayTrack.Segment) -> Double {
            guard item.isMove, let first = item.path.first else { return 1_100 }
            let extent = item.path.map { first.distance(to: $0) }.max() ?? 0
            return min(max(extent * 2.6, 1_100), 1_500_000)
        }

        func frame(_ sample: FootprintReplayTrack.Sample, step: TimeInterval, on map: MKMapView) {
            guard let track, sample.segment < track.segments.count else { return }
            let item = track.segments[sample.segment]
            let changed = sample.segment != segment
            sinceDraw += step
            // Routes behind the marker fill in; ahead of it they stay faint.
            // The piece under the marker grows with it, thirty times a second:
            // any lag stays hidden under the marker.
            if changed || sinceDraw >= 1.0 / 30 {
                sinceDraw = 0
                for (index, renderer) in played where changed || index == sample.segment {
                    let end: CGFloat = index < sample.segment ? 1 : index > sample.segment ? 0 : sample.fraction
                    if renderer.strokeEnd != end {
                        renderer.strokeEnd = end
                        renderer.setNeedsDisplay()
                    }
                }
            }
            segment = sample.segment
            let target = distance(for: item)
            if reduceMotion {
                guard changed else { return }
                UIView.transition(with: map, duration: 0.5, options: .transitionCrossDissolve) {
                    self.marker.coordinate = sample.coordinate.mapCoordinate
                    map.setCamera(MKMapCamera(
                        lookingAtCenter: sample.coordinate.mapCoordinate, fromDistance: target * 2, pitch: 0, heading: 0
                    ), animated: false)
                }
                return
            }
            marker.coordinate = sample.coordinate.mapCoordinate
            guard let from = center else {
                center = sample.coordinate
                reach = target
                apply(sample.coordinate, on: map)
                return
            }
            // Critically damped approach: quick on position, gentler on zoom.
            let move = 1 - exp(-step * 4), zoom = 1 - exp(-step * 1.8)
            let next = FootprintCoordinate(
                latitude: from.latitude + (sample.coordinate.latitude - from.latitude) * move,
                longitude: from.longitude + (sample.coordinate.longitude - from.longitude) * move
            )
            let wanted = exp(log(reach) + (log(target) - log(reach)) * zoom)
            // At rest nothing is touched, so the map is not redrawn for nothing.
            guard next.distance(to: from) > 0.05 || abs(wanted - reach) > 0.5 else { return }
            center = next
            reach = wanted
            apply(next, on: map)
        }

        private func apply(_ at: FootprintCoordinate, on map: MKMapView) {
            map.setCamera(MKMapCamera(
                lookingAtCenter: at.mapCoordinate, fromDistance: reach * 2, pitch: 0, heading: 0
            ), animated: false)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline, let info = lines[ObjectIdentifier(line)],
                  let item = track?.segments[info.segment] else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.lineCap = .round
            renderer.lineJoin = .round
            renderer.lineWidth = info.isPlayed ? 5 : 3
            // An estimated piece is the same unbroken line, only lighter.
            renderer.strokeColor = info.isPlayed
                ? UIColor(Trail.colors[0]).withAlphaComponent(item.isEstimated ? 0.6 : 1)
                : UIColor(red: 0.36, green: 0.41, blue: 0.70, alpha: item.isEstimated ? 0.55 : 0.9)
            if info.isPlayed {
                renderer.strokeEnd = 0
                played[info.segment] = renderer
            }
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            let isMarker = annotation.title == "marker"
            let name = isMarker ? "marker" : "place"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: name)
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: name)
            view.annotation = annotation
            let side: CGFloat = isMarker ? 22 : 14
            view.frame = CGRect(x: 0, y: 0, width: side, height: side)
            view.backgroundColor = isMarker ? UIColor(FootprintPalette.gold) : .white
            view.layer.cornerRadius = side / 2
            view.layer.borderWidth = isMarker ? 4 : 4
            view.layer.borderColor = isMarker ? UIColor.white.cgColor : UIColor(Trail.colors[1]).cgColor
            view.displayPriority = .required
            view.zPriority = isMarker ? .max : .defaultUnselected
            return view
        }
    }
}
#endif

/// Play, scrub, time and speed. It alone redraws with every frame.
struct FootprintReplayBar: View {
    var driver: FootprintReplayDriver
    var end: Date
    var zone: TimeZone
    /// Called before replay starts or moves, to drop other selections.
    var began: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button {
                began()
                driver.toggle()
            } label: {
                Image(systemName: driver.isPlaying ? "pause.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(FootprintPalette.night)
                    .frame(width: 40, height: 40)
                    .background(FootprintPalette.gold, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(driver.isPlaying ? "Pause replay" : "Replay day")
            .accessibilityIdentifier("replay-play")
            Slider(value: Binding(get: { driver.progress }, set: { value in
                began()
                driver.scrub(to: value)
            }))
            .tint(FootprintPalette.gold)
            .accessibilityLabel("Time of day")
            .accessibilityIdentifier("footprint-scrubber")
            Text(FootprintFormat.time(driver.clock ?? end, zone: zone))
                .font(.footnote.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .accessibilityIdentifier("footprint-scrub-time")
            Button { driver.speed = driver.speed == 4 ? 1 : driver.speed * 2 } label: {
                Text("\(driver.speed)×")
                    .font(.footnote.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(FootprintPalette.gold)
                    .frame(minWidth: 30, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Replay speed \(driver.speed) times")
            .accessibilityIdentifier("footprint-speed")
        }
        .padding(.leading, 6)
        .padding(.trailing, 14)
        .frame(height: 52)
        .background(FootprintPalette.night.opacity(0.92), in: Capsule())
        // So the unplayed track shows against the dark bar.
        .environment(\.colorScheme, .dark)
    }
}
