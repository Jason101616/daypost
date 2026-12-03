import AppIntents
import SwiftUI
import WidgetKit

/// A Recording switch for Control Center, the lock screen and the Action button.
@available(iOS 18.0, *)
struct FootprintRecordingControl: ControlWidget {
    struct Value: ControlValueProvider {
        var previewValue: Bool { false }

        func currentValue() async throws -> Bool {
            FootprintWidgetStore.shared?.read()?.recording(at: Date()) == .recording
        }
    }

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "DaypostFootprintRecording", provider: Value()) { isRecording in
            ControlWidgetToggle("Recording", isOn: isRecording, action: SetFootprintRecordingIntent()) { on in
                Label(on ? "On" : "Off", systemImage: on ? "record.circle.fill" : "record.circle")
            }
            .tint(.yellow)
        }
        .displayName("Recording")
        .description("Turn Daypost's footprint recording on or off.")
    }
}
