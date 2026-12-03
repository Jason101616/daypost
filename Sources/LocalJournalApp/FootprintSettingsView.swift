import LocalJournalCore
import SwiftUI
#if os(iOS)
import CoreLocation
import UIKit
#endif

/// Settings › Footprint.
struct FootprintSettingsView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var controller: FootprintController
    @State private var backfill = FootprintPhotoBackfill.shared
    @State private var showingImporter = false
    @State private var exportsOneDay = false
    @State private var exportDate = Date()
    @State private var exported: URL?

    init(controller: FootprintController = FootprintController()) {
        _controller = State(initialValue: controller)
    }

    var body: some View {
        NavigationStack {
            Form {
                #if os(iOS)
                if #available(iOS 18.0, *) { FootprintRecordingSections() }
                #endif
                photoSection
                #if os(iOS)
                if #available(iOS 18.0, *) {
                    Section {
                        Toggle("Live Activity while recording", isOn: Binding(
                            get: { FootprintLiveActivityController.shared.isEnabled },
                            set: { FootprintLiveActivityController.shared.isEnabled = $0 }
                        ))
                        .accessibilityIdentifier("footprint-live-activity")
                    } footer: {
                        Text("Shows today's points and distance on the lock screen and in the Dynamic Island.")
                    }
                }
                #endif
                FootprintSourceSections()
                importSection
                #if os(iOS)
                if #available(iOS 18.0, *) {
                    Section {
                        NavigationLink("Diagnostics") { FootprintDiagnosticsView() }
                            .accessibilityIdentifier("footprint-diagnostics")
                    }
                }
                #endif
                Section {
                    Text("Locations stay on your devices; day summaries sync only through your own iCloud. Deleting a day removes its points, places and trips.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Footprint")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("footprint-settings-done")
                }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: FootprintScreen.importTypes) { result in
            if case let .success(url) = result { controller.importFile(url) }
        }
        .task {
            controller.attach(model)
            #if os(iOS)
            if #available(iOS 18.0, *) { FootprintRecorder.shared.prepare() }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    private var photoSection: some View {
        Section("Photos") {
            Toggle("Add days from photos automatically", isOn: Binding(
                get: { backfill.isEnabled },
                set: { on in
                    backfill.isEnabled = on
                    if on { Task { await allowPhotosAndImport() } }
                }
            ))
            .accessibilityIdentifier("footprint-auto-photos")
            if backfill.isEnabled, !model.mediaLibrary.authorizationState().canRead {
                Button("Allow Photos Access") { Task { await allowPhotosAndImport() } }
            }
            if backfill.isRunning {
                ProgressView(backfill.total > 0 ? "\(backfill.completed) of \(backfill.total) days" : "Reading photos")
            } else if let summary = backfill.lastSummary {
                Text(summary).font(.footnote).foregroundStyle(.secondary)
            }
            Text("Uses only the time and place saved with each photo. Recorded, imported and deleted days are left alone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func allowPhotosAndImport() async {
        var state = model.mediaLibrary.authorizationState()
        if state == .notDetermined {
            state = await model.mediaLibrary.requestAuthorization(timeoutSeconds: 120)
        }
        guard state.canRead else {
            controller.message = "Photos access is off. You can allow it in the Settings app."
            return
        }
        await backfill.run(model: model)
    }

    private var importSection: some View {
        Section("Import and export") {
            Button("Import GPX, CSV, KML or Google Timeline…") { showingImporter = true }
                .disabled(controller.isBusy)
                .accessibilityIdentifier("footprint-import")
            Toggle("Export one day only", isOn: $exportsOneDay)
            if exportsOneDay {
                DatePicker("Day", selection: $exportDate, in: ...Date(), displayedComponents: .date)
            }
            Button("Export as GPX") { export(.gpx) }.disabled(controller.isBusy)
                .accessibilityIdentifier("footprint-export-gpx")
            Button("Export as CSV") { export(.csv) }.disabled(controller.isBusy)
            if let exported {
                ShareLink("Share \(exported.lastPathComponent)", item: exported)
                    .accessibilityIdentifier("footprint-share-export")
            }
            if let progress = controller.progress {
                HStack {
                    ProgressView(progress.total > 0 ? "\(progress.title) · \(progress.completed) of \(progress.total)" : progress.title)
                    Spacer()
                    Button("Stop") { controller.cancel() }
                }
            }
            if let message = controller.message {
                Text(message).font(.footnote).accessibilityIdentifier("footprint-settings-message")
            }
        }
        .onChange(of: exportsOneDay) { exported = nil }
        .onChange(of: exportDate) { exported = nil }
    }

    private func export(_ format: FootprintExport.Format) {
        exported = nil
        let date = exportsOneDay ? FootprintRouter.dayString(forCalendarDate: exportDate) : nil
        Task { exported = await controller.export(format, date: date) }
    }
}

#if os(iOS)
@available(iOS 18.0, *)
private struct FootprintRecordingSections: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.openURL) private var openURL
    private var recorder = FootprintRecorder.shared

    private var isPaused: Bool { recorder.settings.isPaused(at: Date()) }

    var body: some View {
        Section("Recording") {
            Toggle("Record my footprint", isOn: Binding(
                get: { recorder.settings.isOn },
                set: { on in
                    if on { recorder.turnOn(journalRootURL: model.store.rootURL) } else { recorder.stop() }
                }
            ))
            .disabled(!recorder.settings.isOn && !model.canMutateJournal)
            .accessibilityIdentifier("footprint-record-toggle")
            if recorder.settings.isOn {
                if isPaused {
                    Button("Resume Recording") { recorder.resume() }
                } else {
                    Menu("Pause…") {
                        Button("For 1 Hour") { recorder.pause(until: Date().addingTimeInterval(3600)) }
                        Button("Until Tomorrow") {
                            recorder.pause(until: FootprintRecordingSettings.untilTomorrow(from: Date()))
                        }
                        Button("Until I Resume") { recorder.pause(until: .distantFuture) }
                    }
                }
            }
            LabeledContent("Location access") {
                Button(accessText) {
                    if !recorder.requestAuthorization(),
                       let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            }
        }
        Section {
            FootprintModeList(selection: recorder.settings.detail) { recorder.setDetail($0) }
        } header: {
            Text("Mode")
        } footer: {
            Text(FootprintRecordingDetail.estimateNote)
        }
        Section("Night") {
            Toggle("Don't record at night", isOn: Binding(
                get: { recorder.settings.quietStartMinute != nil },
                set: { recorder.setQuietHours(start: $0 ? 23 * 60 : nil, end: $0 ? 7 * 60 : nil) }
            ))
            .accessibilityIdentifier("footprint-night")
            if let start = recorder.settings.quietStartMinute, let end = recorder.settings.quietEndMinute {
                DatePicker("From", selection: time(start) { recorder.setQuietHours(start: $0, end: end) }, displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: time(end) { recorder.setQuietHours(start: start, end: $0) }, displayedComponents: .hourAndMinute)
            }
        }
        placesSection
        Section {
            Toggle("Use photo times to fix gaps", isOn: Binding(
                get: { recorder.settings.usesPhotos }, set: { recorder.setUsesPhotos($0) }
            ))
        }
    }

    private var placesSection: some View {
        let places = recorder.settings.frequentPlaces ?? []
        return Section {
            ForEach(places) { place in
                HStack {
                    Label(place.name, systemImage: place.name == "Home" ? "house" : place.name == "Work" ? "briefcase" : "mappin")
                    Spacer()
                    Button("Remove", role: .destructive) {
                        recorder.setFrequentPlaces(places.filter { $0.id != place.id })
                    }
                    .buttonStyle(.borderless)
                }
            }
            ForEach(["Home", "Work"].filter { name in !places.contains { $0.name == name } }, id: \.self) { name in
                Button("Set \(name) to Where I Am") { add(name) }
                    .disabled(recorder.currentCoordinate == nil)
            }
        } header: {
            Text("Frequent places")
        } footer: {
            Text("Weak signals near these spots are read as being there, so a day at home doesn't wander. You can also set one from any stay on the map.")
        }
    }

    private func add(_ name: String) {
        guard let coordinate = recorder.currentCoordinate else { return }
        recorder.setFrequentPlaces(
            (recorder.settings.frequentPlaces ?? []) + [FootprintFrequentPlace(name: name, coordinate: coordinate)]
        )
        Task {
            _ = await model.saveLocationName(
                clusterKey: FootprintPlaceNames.key(for: coordinate, userNamed: true), name: name
            )
        }
    }

    private func time(_ minute: Int, set: @escaping (Int) -> Void) -> Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date() },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                set((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
            }
        )
    }

    private var accessText: String {
        let precision = recorder.isPrecise ? "Precise" : "Approximate"
        return switch recorder.authorization {
        case .authorizedAlways: "Always · \(precision)"
        case .authorizedWhenInUse: "While Using · \(precision)"
        case .denied, .restricted: "Off"
        default: "Allow"
        }
    }
}
#endif

/// The row in the app's Settings that opens Settings › Footprint.
struct FootprintSettingsSection: View {
    @Environment(JournalAppModel.self) private var model
    @State private var showing = false

    var body: some View {
        GroupBox("Footprint") {
            Button {
                showing = true
            } label: {
                HStack {
                    Label("Recording, places, import and export", systemImage: "shoeprints.fill")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.bold))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-footprint")
        }
        .sheet(isPresented: $showing) {
            FootprintSettingsView().environment(model)
        }
    }
}

#if os(iOS)
extension FootprintRecordingDetail {
    var title: String {
        switch self {
        case .placesOnly: "Power saver"
        case .balanced: "Balanced"
        case .precise: "High accuracy"
        }
    }

    var explanation: String {
        switch self {
        case .placesOnly: "A rough route, a point every 150 m or so."
        case .balanced: "Follows your route while you move and rests while you stay put."
        case .precise: "Keeps locating all the time, even while you are still."
        }
    }

    var batteryEstimate: String {
        switch self {
        case .placesOnly: "Battery estimate: lowest"
        case .balanced: "Battery estimate: moderate, grows with time on the move"
        case .precise: "Battery estimate: heavy, expect to charge during the day"
        }
    }

    static let estimateNote = "These are estimates; Daypost has not measured them on your iPhone. Footprint settings › Diagnostics shows your real drain. Below 20% battery recording drops to Power saver."
}

/// The mode choices, shared by onboarding and settings.
struct FootprintModeList: View {
    var selection: FootprintRecordingDetail
    var choose: (FootprintRecordingDetail) -> Void

    var body: some View {
        ForEach(FootprintRecordingDetail.allCases, id: \.self) { mode in
            Button {
                choose(mode)
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: selection == mode ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selection == mode ? FootprintPalette.night : FootprintPalette.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode == .balanced ? "\(mode.title) (default)" : mode.title)
                            .font(.body.weight(.bold))
                        Text(mode.explanation).font(.footnote)
                        Text(mode.batteryEstimate)
                            .font(.caption)
                            .foregroundStyle(FootprintPalette.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(FootprintPalette.ink)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("footprint-mode-\(mode.rawValue)")
            .accessibilityAddTraits(selection == mode ? .isSelected : [])
        }
    }
}
#endif
